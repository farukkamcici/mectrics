import Foundation

public enum DiskCategory: String, Codable, CaseIterable, Sendable {
    case apps, developer, code, caches, containers, mail, media, systemData
    case macOS, swap, snapshots, unaccounted, free

    var name: String {
        switch self {
        case .apps: "Apps"
        case .developer: "Developer"
        case .code: "Code folders"
        case .caches: "Caches"
        case .containers: "Containers & app data"
        case .mail: "Mail & Messages"
        case .media: "Media & documents"
        case .systemData: "System Data"
        case .macOS: "macOS"
        case .swap: "Swap"
        case .snapshots: "Snapshots & purgeable"
        case .unaccounted: "Unaccounted"
        case .free: "Free"
        }
    }
}

public struct DiskFolder: Codable, Sendable {
    public let path: String
    public let bytes: Int64
}

public struct DiskCategoryTotal: Codable, Sendable, Identifiable {
    public let id: DiskCategory
    public let name: String
    public let bytes: Int64
    public let topFolders: [DiskFolder]

    init(_ id: DiskCategory, bytes: Int64, folders: [DiskFolder] = []) {
        self.id = id
        name = id.name
        self.bytes = bytes
        topFolders = folders
    }
}

public struct DiskAccessGaps: Codable, Sendable {
    public internal(set) var count = 0
    public internal(set) var paths: [String] = []

    mutating func record(_ path: String) {
        count += 1
        if paths.count < 32 { paths.append(path) }
    }
}

/// Only the folder inventory is reused between openings. Preserve the original
/// allocations so a second reconciliation never scales an already scaled value.
public struct DiskInventory: Codable, Sendable {
    public let scannedAt: Date
    let totals: [DiskCategoryTotal]
    let unreadable: DiskAccessGaps
}

public struct DiskMapReport: Codable, Sendable {
    public let version: Int
    public let scannedAt: Date
    public let container: DiskContainer
    public let categories: [DiskCategoryTotal]
    public let unaccountedBytes: Int64
    public let purgeableBytes: Int64
    public let snapshotBytes: Int64
    public let snapshotCount: Int?
    public let unreadable: DiskAccessGaps
    public let swap: DiskSwap
    public let excessAllocatedBytes: Int64

    public init(inventory: DiskInventory, live: DiskVolumeReading) {
        version = 1
        scannedAt = inventory.scannedAt
        unreadable = inventory.unreadable
        let disk = live.container
        container = disk
        swap = live.swap
        snapshotCount = live.snapshotCount
        // tmutil reports snapshot names only. Any reclaimable blocks are
        // already in the important-usage estimate, never add them twice.
        snapshotBytes = 0
        let data = disk.dataBytes
        let allocated = inventory.totals.reduce(Int64(0)) { $0 + $1.bytes }
        excessAllocatedBytes = max(0, allocated - data)
        let remaining = max(0, data - allocated)
        purgeableBytes = min(remaining, live.purgeableBytes)
        unaccountedBytes = remaining - purgeableBytes

        // APFS clones can share physical blocks. Apportion the available
        // budget by cumulative allocation to avoid losing rounding bytes.
        var running: Int64 = 0
        var attributed: Int64 = 0
        var rows: [DiskCategoryTotal] = []
        for entry in inventory.totals {
            running += entry.bytes
            let end = allocated > data
                ? data.dividingFullWidthProduct(running, by: allocated) : running
            rows.append(DiskCategoryTotal(entry.id, bytes: end - attributed, folders: entry.topFolders))
            attributed = end
        }
        // Container metadata takes space outside CapacityInUse on each volume.
        // Keep it with the OS, never inflate free space or the Data budget.
        let system = disk.capacityBytes - disk.freeBytes - disk.vmBytes - data
        rows.append(DiskCategoryTotal(.macOS, bytes: system))
        rows.append(DiskCategoryTotal(.swap, bytes: disk.vmBytes))
        rows.append(DiskCategoryTotal(.snapshots, bytes: purgeableBytes))
        rows.append(DiskCategoryTotal(.unaccounted, bytes: unaccountedBytes))
        rows.append(DiskCategoryTotal(.free, bytes: disk.freeBytes))
        categories = rows
    }
}

private extension Int64 {
    func dividingFullWidthProduct(_ multiplier: Int64, by divisor: Int64) -> Int64 {
        divisor.dividingFullWidth(multipliedFullWidth(by: multiplier)).quotient
    }
}
