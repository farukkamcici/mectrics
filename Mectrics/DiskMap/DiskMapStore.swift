import Foundation
import MetricsKit
import Observation

/// One file per scan day. The inventory holds just the totals and largest
/// folders. A comparison always uses the original reconciled category sizes.
struct DiskMapHistory {
    struct Day: Codable, Sendable {
        let inventory: DiskInventory
        let roots: [String]
        let bytes: [String: Int64]

        init(inventory: DiskInventory, roots: [String], report: DiskMapReport) {
            self.inventory = inventory
            self.roots = roots
            bytes = Dictionary(uniqueKeysWithValues: report.categories.map { ($0.id.rawValue, $0.bytes) })
        }
    }

    let directory: URL
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }()

    private func files() -> [URL] {
        let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (urls ?? []).filter { $0.lastPathComponent.range(of: #"^scan-[0-9]{8}\.json$"#, options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func name(_ date: Date) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "scan-%04d%02d%02d.json", day.year!, day.month!, day.day!)
    }

    func save(_ day: Day) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let date = day.inventory.scannedAt
        try JSONEncoder().encode(day).write(to: directory.appendingPathComponent(name(date)), options: .atomic)
        let oldest = name(calendar.date(byAdding: .day, value: -89, to: date)!)
        for (index, file) in files().enumerated() where index >= 90 || file.lastPathComponent < oldest {
            try FileManager.default.removeItem(at: file)
        }
    }

    func load(roots: [String], now: Date = Date()) -> (latest: Day?, baseline: Day?) {
        func read(_ url: URL) -> Day? {
            guard let data = try? Data(contentsOf: url),
                  let day = try? JSONDecoder().decode(Day.self, from: data),
                  day.roots == roots else { return nil }
            return day
        }
        let oldest = calendar.date(byAdding: .day, value: -14, to: now)!
        let newest = calendar.date(byAdding: .day, value: -7, to: now)!
        let scans = files()
        // Daily files sort newest first. Check the actual scan time on both boundary days.
        let baseline = scans.lazy.compactMap(read).first {
            (oldest...newest).contains($0.inventory.scannedAt)
        }
        return (scans.first.flatMap(read), baseline)
    }
}

@MainActor @Observable
final class DiskMapStore {
    private(set) var report: DiskMapReport?
    private(set) var live: DiskVolumeReading?
    private(set) var baseline: [String: Int64] = [:]
    private(set) var roots = UserDefaults.standard.stringArray(forKey: DiskMap.rootsKey) ?? DiskMap.defaultRoots
    private(set) var busy = false
    private(set) var failed = false
    private(set) var saveFailed = false
    @ObservationIgnored private var worker: Task<Void, Never>?

    func changeRoots(_ paths: [String]) {
        roots = paths
        UserDefaults.standard.set(paths, forKey: DiskMap.rootsKey)
        report = nil
        refresh(force: true)
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        busy = false
    }

    func refresh(force: Bool = false) {
        cancel()
        busy = true
        failed = false
        worker = Task.detached(priority: .utility) { [weak self, roots] in
            let history = DiskMapHistory(directory: URL.applicationSupportDirectory.appending(path: "Mectrics/DiskMap"))
            let cache = history.load(roots: roots)
            do {
                let volumes = try DiskVolumeReading.read()
                try Task.checkCancellation()
                let cached = cache.latest?.inventory
                let scan = force || cached.map { !Calendar.current.isDateInToday($0.scannedAt) } ?? true
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.live = volumes
                    self.baseline = cache.baseline?.bytes ?? [:]
                    if let cached {
                        self.report = DiskMapReport(inventory: cached, live: volumes)
                    }
                    self.busy = scan
                }
                guard scan else { return }
                let inventory = try DiskMap.walk(codeRoots: roots)
                let current = try DiskVolumeReading.read()
                try Task.checkCancellation()
                let report = DiskMapReport(inventory: inventory, live: current)
                let day = DiskMapHistory.Day(inventory: inventory, roots: roots, report: report)
                let saved = (try? history.save(day)) != nil
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.live = current
                    self.report = report
                    self.busy = false
                    self.saveFailed = !saved
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.busy = false
                    self.failed = true
                }
            }
        }
    }
}
