import Darwin
import Foundation
@testable import MetricsKit
import XCTest

final class DiskMapTests: XCTestCase {
    private func reading(device: String = "disk3s5") throws -> DiskVolumeReading {
        let fixture: [String: Any] = ["Containers": [
            ["ContainerReference": "disk5", "CapacityCeiling": 500, "CapacityFree": 100,
             "Volumes": [["Name": "Other", "DeviceIdentifier": "disk5s1", "Roles": ["Data"], "CapacityInUse": 400]]],
            ["ContainerReference": "disk3", "CapacityCeiling": 1000, "CapacityFree": 200,
             "Volumes": [
                ["Name": "System", "Roles": ["System"], "CapacityInUse": 130],
                ["Name": "Preboot", "Roles": ["Preboot"], "CapacityInUse": 19],
                ["Name": "Data", "DeviceIdentifier": "disk3s5", "Roles": ["Data"], "CapacityInUse": 600],
                ["Name": "VM", "Roles": ["VM"], "CapacityInUse": 50]
             ]]
        ]]
        return try DiskVolumeReading.read(device: device, purgeable: 30, memory: ["swapUsed": 10, "swapTotal": 50]) {
            path, arguments in
            if path == "/usr/sbin/diskutil" {
                XCTAssertEqual(arguments, ["apfs", "list", "-plist"])
                return try PropertyListSerialization.data(fromPropertyList: fixture, format: .xml, options: 0)
            }
            XCTAssertEqual(arguments, ["listlocalsnapshots", "/"])
            return Data("Snapshots for disk /:\ncom.apple.TimeMachine.demo.local\n".utf8)
        }
    }

    func testSelectsMountedDataDeviceAndAccountsForContainerMetadata() throws {
        let live = try reading()
        XCTAssertEqual(live.container.id, "disk3")
        XCTAssertEqual(live.container.volumes.count, 4)
        XCTAssertThrowsError(try reading(device: "missing"))
        XCTAssertEqual(live.snapshotCount, 1)
        let inventory = DiskInventory(scannedAt: Date(), totals: [DiskCategoryTotal(.apps, bytes: 500)],
                                      unreadable: DiskAccessGaps())
        let report = DiskMapReport(inventory: inventory, live: live)
        XCTAssertEqual(report.categories.map(\.bytes), [500, 150, 50, 30, 70, 200])
        XCTAssertEqual(report.categories.reduce(0) { $0 + $1.bytes }, live.container.capacityBytes)
        XCTAssertEqual(report.unaccountedBytes, 70)
        XCTAssertEqual(report.snapshotBytes, 0)
    }

    func testSharedBlocksCannotPushBarPastCapacity() throws {
        let inventory = DiskInventory(scannedAt: Date(), totals: [
            DiskCategoryTotal(.apps, bytes: 700), DiskCategoryTotal(.media, bytes: 301)
        ], unreadable: DiskAccessGaps())
        let report = try DiskMapReport(inventory: inventory, live: reading())
        XCTAssertEqual(report.excessAllocatedBytes, 401)
        XCTAssertEqual(report.unaccountedBytes, 0)
        XCTAssertEqual(report.purgeableBytes, 0)
        XCTAssertEqual(report.categories.reduce(0) { $0 + $1.bytes }, 1000)
        XCTAssertTrue(report.categories.allSatisfy { $0.bytes >= 0 })
    }

    func testStreamingWalkClassifiesAndDeduplicates() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let paths: [DiskCategory: String] = [
            .apps: "Applications/Example.app", .developer: "Users/me/Library/Developer/Xcode/DerivedData",
            .code: "Users/me/Projects/Kit", .caches: "Users/me/Library/Caches/ms-playwright",
            .containers: "Users/me/Library/Group Containers/Example", .mail: "Users/me/Library/Messages",
            .media: "Users/other/Movies", .systemData: "System/Library/AssetsV2"
        ]
        func makeFile(_ path: String) throws -> URL {
            let dir = root.appendingPathComponent(path)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("data")
            try Data(repeating: 42, count: 131072).write(to: file)
            return file
        }
        for path in paths.values { _ = try makeFile(path) }
        let file = root.appendingPathComponent("Applications/Example.app/data")
        try fm.linkItem(at: file, to: root.appendingPathComponent("Applications/Example.app/link"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("Applications/symlink"),
                                  withDestinationURL: root.appendingPathComponent("Users"))
        _ = try makeFile("Volumes/Other")
        _ = try makeFile("private/denied")
        let denied = root.appendingPathComponent("private/denied")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
        for i in 0..<12 { _ = try makeFile("Users/me/Projects/Extra\(i)") }

        let scan = try DiskWalker(home: "/Users/me", codeRoots: ["/Users/me/Projects"]).walk(root: root.path)
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        let allocated = info.st_blocks * 512
        XCTAssertGreaterThan(allocated, 0)
        XCTAssertEqual(scan.totals.count, paths.count)
        for row in scan.totals {
            let expected = row.id == .code ? 13 * allocated : allocated
            XCTAssertGreaterThanOrEqual(row.bytes, expected, row.name)
            XCTAssertLessThan(row.bytes, expected + allocated, row.name)
            XCTAssertFalse(row.topFolders.isEmpty)
            if row.id == .code { XCTAssertEqual(row.topFolders.count, 10) }
        }
        XCTAssertEqual(scan.unreadable.paths, ["/private/denied"])
        XCTAssertEqual(scan.unreadable.count, 1)
    }

    func testHomeDotFoldersAreAppDataOrDeveloperNotMedia() {
        let classifier = DiskClassifier(home: "/Users/me", codeRoots: [])
        let users = classifier.rule(for: "/Users", parent: .init(.systemData, groupChildren: true))!
        let home = classifier.rule(for: "/Users/me", parent: users)!
        XCTAssertEqual(classifier.rule(for: "/Users/me/.claude", parent: home)?.category, .containers)
        XCTAssertEqual(classifier.rule(for: "/Users/me/.cargo", parent: home)?.category, .developer)
        XCTAssertEqual(classifier.rule(for: "/Users/me/.npm", parent: home)?.category, .caches)
        XCTAssertEqual(classifier.rule(for: "/Users/me/Pictures", parent: home)?.category, .media)
        // Only direct children of the home folder are reclassified.
        let pictures = classifier.rule(for: "/Users/me/Pictures", parent: home)!
        XCTAssertNil(classifier.rule(for: "/Users/me/Pictures/.thumbs", parent: pictures))
    }
}
