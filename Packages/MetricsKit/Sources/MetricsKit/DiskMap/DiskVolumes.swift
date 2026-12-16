import Darwin
import Foundation

public struct DiskContainer: Codable, Sendable {
    public struct Volume: Codable, Sendable {
        public let name: String
        public let role: String
        public let usedBytes: Int64
    }

    public let id: String
    public let capacityBytes: Int64
    public let freeBytes: Int64
    public let volumes: [Volume]
    let dataBytes: Int64
    let vmBytes: Int64

    static func parse(_ data: Data, device: String) throws -> Self {
        typealias Dictionary = [String: Any]
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? Dictionary,
              let containers = plist["Containers"] as? [Dictionary] else { throw DiskMapError.unavailable }
        for container in containers {
            guard let entries = container["Volumes"] as? [Dictionary],
                  let boot = entries.first(where: {
                      $0["DeviceIdentifier"] as? String == device &&
                          ($0["Roles"] as? [String])?.contains("Data") == true
                  }) else { continue }
            guard let id = container["ContainerReference"] as? String,
                  let capacity = container["CapacityCeiling"] as? Int64, capacity > 0,
                  let free = container["CapacityFree"] as? Int64, (0...capacity).contains(free),
                  let used = boot["CapacityInUse"] as? Int64, (0...(capacity - free)).contains(used)
            else { throw DiskMapError.unavailable }
            var vm: Int64 = 0
            let volumes = try entries.map { entry -> Volume in
                guard let bytes = entry["CapacityInUse"] as? Int64, (0...capacity).contains(bytes)
                else { throw DiskMapError.unavailable }
                let roles = entry["Roles"] as? [String] ?? []
                if roles.contains("VM") {
                    guard bytes <= capacity - free - used - vm else { throw DiskMapError.unavailable }
                    vm += bytes
                }
                return Volume(name: entry["Name"] as? String ?? entry["DeviceIdentifier"] as? String ?? "",
                              role: roles.joined(separator: ", "), usedBytes: bytes)
            }
            return Self(id: id, capacityBytes: capacity, freeBytes: free, volumes: volumes,
                        dataBytes: used, vmBytes: vm)
        }
        throw DiskMapError.unavailable
    }
}

public struct DiskSwap: Codable, Sendable {
    public let usedBytes: Int64?
    public let totalBytes: Int64?
}

public enum DiskMapError: Error { case unavailable }

public struct DiskVolumeReading: Sendable {
    public let container: DiskContainer
    public let purgeableBytes: Int64
    public let snapshotCount: Int?
    public let swap: DiskSwap
    public let pressure: MemoryPressureLevel?

    public static func read() throws -> Self {
        var info = statfs()
        guard statfs(DiskMap.dataRoot, &info) == 0 else { throw DiskMapError.unavailable }
        let source = withUnsafeBytes(of: info.f_mntfromname) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let device = URL(fileURLWithPath: source).lastPathComponent
        let space = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ])
        let free = space?.volumeAvailableCapacity.map(Int64.init) ?? Int64(info.f_bavail) * Int64(info.f_bsize)
        return try read(device: device, purgeable: max(0, (space?.volumeAvailableCapacityForImportantUsage ?? free) - free),
                        memory: MemoryProvider().sample()?.detail ?? [:], run: command)
    }

    static func read(device: String, purgeable: Int64, memory: [String: Double],
                     run: (String, [String]) throws -> Data) throws -> Self {
        let plist = try run("/usr/sbin/diskutil", ["apfs", "list", "-plist"])
        let disk = try DiskContainer.parse(plist, device: device)
        let snapshots = try? run("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        let count = snapshots.map {
            String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("com.apple.") }.count
        }
        return Self(container: disk, purgeableBytes: max(0, purgeable), snapshotCount: count,
                    swap: DiskSwap(usedBytes: memory["swapUsed"].map(Int64.init),
                                   totalBytes: memory["swapTotal"].map(Int64.init)),
                    pressure: memory["pressureLevel"].flatMap { MemoryPressureLevel(rawValue: Int($0)) })
    }

    private static func command(_ path: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DiskMapError.unavailable }
        return data
    }
}
