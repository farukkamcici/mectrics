import Foundation
@testable import MectricsCLICore
import MetricsKit
import XCTest

private final class OutputCapture: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var stdout = ""
    private(set) var stderr = ""

    var output: CLIOutput {
        CLIOutput(
            standardOutput: { [weak self] message in
                self?.append(message, toStandardError: false)
            },
            standardError: { [weak self] message in
                self?.append(message, toStandardError: true)
            }
        )
    }

    private func append(_ message: String, toStandardError: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if toStandardError {
            stderr += message
        } else {
            stdout += message
        }
    }
}

private final class SequenceProvider: MetricProvider, @unchecked Sendable {
    let id: MetricID
    let isAvailable: Bool
    let cost: SamplingCost = .light
    private var samples: [MetricSample?]

    init(
        id: MetricID,
        isAvailable: Bool = true,
        samples: [MetricSample?]
    ) {
        self.id = id
        self.isAvailable = isAvailable
        self.samples = samples
    }

    func sample() -> MetricSample? {
        guard !samples.isEmpty else { return nil }
        return samples.removeFirst()
    }
}

private final class RequestedMetricsCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Set<MetricID>?

    func set(_ ids: Set<MetricID>) {
        lock.lock()
        value = ids
        lock.unlock()
    }

    func get() -> Set<MetricID>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor
final class CLIApplicationTests: XCTestCase {
    func testCheckReturnsAttentionAndKeepsJSONOnStandardOutput() async throws {
        let capture = OutputCapture()
        let configuration = AlertConfiguration(
            thresholdRules: [
                .cpu: AlertRule(enabled: true, thresholdPercent: 80)
            ],
            systemRules: [:]
        )
        let application = CLIApplication(
            output: capture.output,
            providerFactory: { _ in
                [SequenceProvider(id: .cpu, samples: [MetricSample(value: 0.9)])]
            },
            loadConfiguration: { configuration },
            version: "test"
        )

        let exitCode = try await application.check(json: true)

        XCTAssertEqual(exitCode, 1)
        XCTAssertTrue(capture.stderr.isEmpty)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(capture.stdout.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(object["status"] as? String, "attention")
    }

    func testThermalOnlyCheckDoesNotConstructAProvider() async throws {
        let capture = OutputCapture()
        let configuration = AlertConfiguration(
            thresholdRules: [:],
            systemRules: [
                .thermalPressure: SystemAlertRule(
                    enabled: true,
                    thresholdValue: 3
                )
            ]
        )
        let requested = RequestedMetricsCapture()
        let application = CLIApplication(
            output: capture.output,
            providerFactory: { ids in
                requested.set(ids)
                return []
            },
            loadConfiguration: { configuration },
            version: "test"
        )

        _ = try await application.check(json: true)

        XCTAssertEqual(requested.get(), [])
    }

    func testUnavailableRuleNeverBecomesHealthy() async throws {
        let capture = OutputCapture()
        let configuration = AlertConfiguration(
            thresholdRules: [
                .battery: AlertRule(enabled: true, thresholdPercent: 20)
            ],
            systemRules: [:]
        )
        let application = CLIApplication(
            output: capture.output,
            providerFactory: { _ in
                [SequenceProvider(id: .battery, isAvailable: false, samples: [])]
            },
            loadConfiguration: { configuration },
            version: "test"
        )

        let exitCode = try await application.check(json: true)

        XCTAssertEqual(exitCode, 2)
        XCTAssertTrue(capture.stdout.contains("\"status\":\"unavailable\""))
    }

    func testDoctorDegradesForABrokenInstalledCommandLink() throws {
        let capture = OutputCapture()
        let configuration = AlertConfiguration(
            thresholdRules: [
                .cpu: AlertRule(enabled: true, thresholdPercent: 80)
            ],
            systemRules: [:]
        )
        let application = CLIApplication(
            output: capture.output,
            providerFactory: { _ in
                [SequenceProvider(id: .cpu, samples: [])]
            },
            loadConfiguration: { configuration },
            version: "test",
            installedCommandState: { .brokenLink }
        )

        let exitCode = try application.doctor(json: true)

        XCTAssertEqual(exitCode, 2)
        XCTAssertTrue(capture.stdout.contains("\"status\":\"degraded\""))
        XCTAssertTrue(capture.stdout.contains("\"installedCommand\":\"brokenLink\""))
    }

    func testWatchDoesNotActivateFromAReadingAfterSamplingFails() async throws {
        let configuration = AlertConfiguration(
            thresholdRules: [
                .cpu: AlertRule(
                    enabled: true,
                    thresholdPercent: 80,
                    durationSeconds: 1,
                    cooldownSeconds: 0
                )
            ],
            systemRules: [:]
        )
        let provider = SequenceProvider(
            id: .cpu,
            samples: [MetricSample(value: 0.95), nil, nil, nil]
        )
        var records: [WatchStreamRecord] = []
        let session = AlertWatchSession(
            configuration: configuration,
            heartbeatInterval: .seconds(60),
            providerFactory: { _ in [provider] },
            staleAfter: 2,
            onLegacyEvent: { _ in },
            onRecord: { records.append($0) },
            onDiagnostic: { _ in }
        )

        try session.start()
        try await Task.sleep(for: .milliseconds(3_300))
        session.stop()

        XCTAssertFalse(records.contains { $0.type == .alert })
        XCTAssertTrue(records.contains {
            $0.type == .status && $0.status == .degraded
        })
    }
}

extension CLIApplicationTests {
    func testDiskMapJSONAndHumanOutput() throws {
        let capture = OutputCapture()
        let app = CLIApplication(output: capture.output)
        let fixture = try diskMapFixture()
        XCTAssertEqual(try app.diskMap(json: true) { fixture }, 0)
        XCTAssertTrue(capture.stderr.isEmpty)
        XCTAssertEqual(capture.stdout.split(separator: "\n").count, 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(capture.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(object["scannedAt"] as? String, "1970-01-01T00:00:00Z")
        let disk = try XCTUnwrap(object["container"] as? [String: Any])
        XCTAssertEqual(disk["id"] as? String, "disk3")
        XCTAssertEqual(disk["capacityBytes"] as? Int64, 10_000_000_000)
        XCTAssertEqual(disk["freeBytes"] as? Int, 100)
        let volume = try XCTUnwrap((disk["volumes"] as? [[String: Any]])?.first)
        XCTAssertEqual(volume["role"] as? String, "Data")
        XCTAssertEqual(volume["usedBytes"] as? Int, 800)
        let categories = try XCTUnwrap(object["categories"] as? [[String: Any]])
        XCTAssertEqual(categories.map { $0["id"] as? String }, ["apps", "macOS", "swap", "unaccounted", "free"])
        XCTAssertEqual(categories.map { $0["bytes"] as? Int64 }, [400, 9_999_999_100, 0, 400, 100])
        let apps = try XCTUnwrap(categories.first)
        XCTAssertEqual(apps["id"] as? String, "apps")
        XCTAssertEqual(apps["name"] as? String, "Apps")
        XCTAssertEqual(apps["bytes"] as? Int, 400)
        let folder = try XCTUnwrap((apps["topFolders"] as? [[String: Any]])?.first)
        XCTAssertEqual(folder["path"] as? String, "/Applications/Example.app")
        XCTAssertEqual(folder["bytes"] as? Int, 400)
        XCTAssertEqual(object["unaccountedBytes"] as? Int, 400)
        XCTAssertEqual(object["purgeableBytes"] as? Int, 20)
        XCTAssertEqual(object["snapshotCount"] as? Int, 2)
        XCTAssertTrue(object["snapshotBytes"] is NSNull)
        let gaps = try XCTUnwrap(object["unreadable"] as? [String: Any])
        XCTAssertEqual(gaps["count"] as? Int, 1)
        XCTAssertEqual(gaps["paths"] as? [String], ["/private/locked"])
        XCTAssertEqual(object["swap"] as? [String: Int], ["usedBytes": 5, "totalBytes": 10])

        let table = OutputCapture()
        XCTAssertEqual(try CLIApplication(output: table.output).diskMap(json: false) { fixture }, 0)
        XCTAssertTrue(table.stdout.contains("10.00 GB"))
        XCTAssertTrue(table.stdout.contains("/Applications/Example.app"))
        XCTAssertTrue(table.stdout.contains("Unaccounted"))
        XCTAssertTrue(table.stdout.contains("Unaccounted (includes 2 local snapshots)"))
        XCTAssertTrue(table.stdout.contains("About 0.00 GB of used space is purgeable."))
        XCTAssertFalse(table.stdout.contains("Snapshots & purgeable"))
    }

    func testDiskMapSnapshotLabelUsesSingularAndOmitsZeroOrUnknownCounts() throws {
        XCTAssertTrue(try humanDiskMap(diskMapFixture(snapshotCount: 1)).contains("Unaccounted (includes 1 local snapshot)"))
        for count in [0, nil] {
            let text = try humanDiskMap(diskMapFixture(snapshotCount: count))
            XCTAssertTrue(text.contains("Unaccounted"))
            XCTAssertFalse(text.contains("local snapshot"))
        }
    }

    func testDiskMapFailureIsSoftwareErrorWithoutPartialOutput() throws {
        let capture = OutputCapture()
        let app = CLIApplication(output: capture.output)
        XCTAssertEqual(try app.diskMap(json: true) { throw DiskMapError.unavailable }, 70)
        XCTAssertTrue(capture.stdout.isEmpty)
        XCTAssertFalse(capture.stderr.isEmpty)
    }
}
