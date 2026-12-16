import Foundation
@testable import MetricsKit

func diskMapFixture(snapshotCount: Int? = 2) throws -> DiskMapReport {
    let plist: [String: Any] = ["Containers": [
        ["ContainerReference": "disk3", "CapacityCeiling": 10_000_000_000, "CapacityFree": 100,
         "Volumes": [["Name": "Data", "Roles": ["Data"], "DeviceIdentifier": "disk3s1", "CapacityInUse": 800]]]
    ]]
    let live = try DiskVolumeReading.read(device: "disk3s1", purgeable: 20, memory: ["swapUsed": 5, "swapTotal": 10]) {
        path, _ in
        if path == "/usr/bin/tmutil" {
            guard let snapshotCount else { throw DiskMapError.unavailable }
            return Data((0..<snapshotCount).map { "com.apple.TimeMachine.\($0).local\n" }.joined().utf8)
        }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    }
    let folder = DiskFolder(path: "/Applications/Example.app", bytes: 400)
    var gaps = DiskAccessGaps()
    gaps.record("/private/locked")
    let inventory = DiskInventory(scannedAt: Date(timeIntervalSince1970: 0),
                                  totals: [DiskCategoryTotal(.apps, bytes: 400, folders: [folder])],
                                  unreadable: gaps)
    return DiskMapReport(inventory: inventory, live: live)
}
