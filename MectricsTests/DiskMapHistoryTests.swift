import Foundation
import MetricsKit
import XCTest
@testable import Mectrics

final class DiskMapHistoryTests: XCTestCase {
    private let roots = ["/Users/me/Projects"]
    private let calendar = Calendar(identifier: .gregorian)
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12))!
    }

    private func makeHistory() -> DiskMapHistory {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return DiskMapHistory(directory: directory)
    }

    private func daysAgo(_ days: Int) -> Date {
        calendar.date(byAdding: .day, value: -days, to: now)!
    }

    private func save(_ history: DiskMapHistory, at date: Date, roots: [String]? = nil) throws {
        // A stored day needs no live volume reading or filesystem walk.
        let fixture: [String: Any] = [
            "inventory": [
                "scannedAt": date.timeIntervalSinceReferenceDate,
                "totals": [],
                "unreadable": ["count": 0, "paths": []]
            ] as [String: Any],
            "roots": roots ?? self.roots,
            "bytes": ["apps": 400]
        ]
        let data = try JSONSerialization.data(withJSONObject: fixture)
        try history.save(JSONDecoder().decode(DiskMapHistory.Day.self, from: data))
    }

    func testNineDayScanIsBaselineWhenLastScanWasYesterday() throws {
        let history = makeHistory()
        try save(history, at: daysAgo(9))
        try save(history, at: daysAgo(1))
        let scans = history.load(roots: roots, now: now)
        XCTAssertEqual(scans.latest?.inventory.scannedAt, daysAgo(1))
        XCTAssertEqual(scans.baseline?.inventory.scannedAt, daysAgo(9))
    }

    func testTwentyDayScanAloneHasNoBaseline() throws {
        let history = makeHistory()
        try save(history, at: daysAgo(20))
        let scans = history.load(roots: roots, now: now)
        XCTAssertEqual(scans.latest?.inventory.scannedAt, daysAgo(20))
        XCTAssertNil(scans.baseline)
    }

    func testNewestMatchingScanWinsAcrossDifferentRoots() throws {
        let history = makeHistory()
        try save(history, at: daysAgo(12))
        try save(history, at: daysAgo(9))
        try save(history, at: daysAgo(8), roots: ["/Users/me/Other"])
        XCTAssertEqual(history.load(roots: roots, now: now).baseline?.inventory.scannedAt, daysAgo(9))
        XCTAssertNil(history.load(roots: [], now: now).baseline)
    }

    func testBaselineUsesInclusiveScanTimestampsOnBothBoundaryDays() throws {
        let history = makeHistory()
        try save(history, at: daysAgo(14).addingTimeInterval(-1))
        try save(history, at: daysAgo(7).addingTimeInterval(1))
        XCTAssertNil(history.load(roots: roots, now: now).baseline)
        try save(history, at: daysAgo(14))
        XCTAssertEqual(history.load(roots: roots, now: now).baseline?.inventory.scannedAt, daysAgo(14))
        try save(history, at: daysAgo(7))
        XCTAssertEqual(history.load(roots: roots, now: now).baseline?.inventory.scannedAt, daysAgo(7))
    }

    func testGregorianFileNamesAndNinetyDayRetention() throws {
        let history = makeHistory()
        try save(history, at: daysAgo(90))
        try save(history, at: daysAgo(89))
        try save(history, at: now)
        let names = try FileManager.default.contentsOfDirectory(atPath: history.directory.path)
        XCTAssertEqual(names.sorted(), ["scan-20260918.json", "scan-20261216.json"])
    }
}
