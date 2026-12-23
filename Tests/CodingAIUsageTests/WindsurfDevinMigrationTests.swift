import SQLite3
import XCTest
@testable import CodingAIUsage

/// Covers the Windsurf → Devin migration:
/// `docs/superpowers/specs/2026-09-06-windsurf-devin-migration-design.md`.
final class WindsurfDevinMigrationTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("devin-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    @discardableResult
    private func makeStateDB(_ client: String, modified: Date) throws -> URL {
        let url = home
            .appendingPathComponent("Library/Application Support/\(client)/User/globalStorage", isDirectory: true)
            .appendingPathComponent("state.vscdb")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private func locate() -> String? {
        WindsurfUsageService.defaultStateDBLocator(homeDirectory: home.path)
    }

    // MARK: - Part A: client discovery

    func testPrefersDevinWhenItIsNewer() throws {
        try makeStateDB("Windsurf", modified: Date(timeIntervalSince1970: 1_000_000))
        try makeStateDB("Devin", modified: Date(timeIntervalSince1970: 2_000_000))
        XCTAssertEqual(locate()?.contains("/Devin/"), true, locate() ?? "nil")
    }

    func testPrefersWindsurfWhenItIsNewer() throws {
        // A user who has not migrated, or who rolled back, must keep working.
        try makeStateDB("Devin", modified: Date(timeIntervalSince1970: 1_000_000))
        try makeStateDB("Windsurf", modified: Date(timeIntervalSince1970: 2_000_000))
        XCTAssertEqual(locate()?.contains("/Windsurf/"), true, locate() ?? "nil")
    }

    func testResolvesDevinWhenOnlyDevinExists() throws {
        try makeStateDB("Devin", modified: Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(locate()?.contains("/Devin/"), true, locate() ?? "nil")
    }

    func testResolvesWindsurfWhenOnlyWindsurfExists() throws {
        try makeStateDB("Windsurf", modified: Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(locate()?.contains("/Windsurf/"), true, locate() ?? "nil")
    }

    func testResolvesNothingWhenNeitherExists() {
        XCTAssertNil(locate())
    }

    func testTieResolvesToDevin() throws {
        let same = Date(timeIntervalSince1970: 1_500_000)
        try makeStateDB("Windsurf", modified: same)
        try makeStateDB("Devin", modified: same)
        XCTAssertEqual(locate()?.contains("/Devin/"), true, locate() ?? "nil")
    }

    func testNoCredentialsWhenNoClientIsInstalled() async {
        let service = WindsurfUsageService(stateDBLocator: { nil })
        do {
            _ = try await service.fetchUsage()
            XCTFail("expected .noCredentials when no state database is present")
        } catch let error as UsageError {
            guard case .noCredentials = error else {
                return XCTFail("expected .noCredentials, got \(error)")
            }
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // MARK: - Part B: freshness gate

    /// 2026-09-06T21:06:00Z — the instant the live data below was captured.
    private static let now = Date(timeIntervalSince1970: 1_788_735_960)

    private func usage(planEndUnixMillis: Int64?, dailyReset: Int64, weeklyReset: Int64) async throws -> ServiceUsage {
        let dbURL = try makeStateDB("Devin", modified: Self.now)
        try FileManager.default.removeItem(at: dbURL) // placeholder exists only to set the mtime
        let planEnd = planEndUnixMillis.map { "\"endTimestamp\":\($0)," } ?? ""
        let planInfo = """
        {"planName":"Teams","startTimestamp":0,\(planEnd)"usage":{},"billingStrategy":"quota",\
        "quotaUsage":{"dailyRemainingPercent":61,"weeklyRemainingPercent":30,\
        "dailyResetAtUnix":\(dailyReset),"weeklyResetAtUnix":\(weeklyReset)}}
        """
        try createWindsurfStateDatabase(at: dbURL, entries: [
            ("windsurfAuthStatus",
             #"{"apiKey":"sk-ws-test","allowedCommandModelConfigsProtoBinaryBase64":[],"userStatusProtoBinaryBase64":""}"#),
            ("windsurf.settings.cachedPlanInfo", planInfo)
        ])
        let service = WindsurfUsageService(stateDBLocator: { dbURL.path }, now: { Self.now })
        return try await service.fetchUsage()
    }

    func testSourceWithEndedBillingPeriodIsDiscarded() async throws {
        // The real fossil: period ended 2026-05-28, still parsing cleanly, reporting 61%/30%.
        let result = try await usage(
            planEndUnixMillis: 1_779_956_099_000,
            dailyReset: 1_779_868_800,
            weeklyReset: 1_780_214_400
        )
        XCTAssertTrue(result.windows.isEmpty, "stale source must not contribute windows")
        XCTAssertNotNil(result.error)
    }

    func testSourceWithOpenBillingPeriodAndElapsedResetsIsRetained() async throws {
        // The live Devin proto's actual state, and the case the original rule got wrong: both
        // resets are already past while the billing period is still open. It must be kept.
        let result = try await usage(
            planEndUnixMillis: 1_790_662_499_000, // 2026-09-28
            dailyReset: 1_788_508_800,            // 2026-09-04, elapsed
            weeklyReset: 1_788_681_600            // 2026-09-06, elapsed
        )
        XCTAssertEqual(result.windows.count, 2)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.primaryWindow?.remainingPercent, 61)
    }

    func testSourceWithoutBillingPeriodEndIsRetained() async throws {
        // The gate demotes sources proven stale; it does not demand proof of freshness.
        //
        // Only the proto can reach this state: `WindsurfCachedPlanInfo.endTimestamp` is
        // non-optional, so a plan-info blob without it fails to decode entirely rather than
        // arriving unjudgeable. This builds a proto carrying quota and resets but no plan end.
        let proto = protoFields([
            protoVarint(14, 61),                 // daily remaining %
            protoVarint(15, 30),                 // weekly remaining %
            protoVarint(16, 1_851_150_000),      // extra usage micros
            protoVarint(17, 1_788_508_800),      // daily reset, elapsed
            protoVarint(18, 1_788_681_600)       // weekly reset, elapsed
        ])
        let dbURL = try makeStateDB("Devin", modified: Self.now)
        try FileManager.default.removeItem(at: dbURL) // placeholder exists only to set the mtime
        try createWindsurfStateDatabase(at: dbURL, entries: [
            ("windsurfAuthStatus",
             "{\"apiKey\":\"sk-ws-test\",\"allowedCommandModelConfigsProtoBinaryBase64\":[],"
             + "\"userStatusProtoBinaryBase64\":\"\(Data(proto).base64EncodedString())\"}")
        ])

        let service = WindsurfUsageService(stateDBLocator: { dbURL.path }, now: { Self.now })
        let result = try await service.fetchUsage()

        XCTAssertEqual(result.windows.count, 2)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.primaryWindow?.remainingPercent, 61)
    }

    func testStaleJSONSnapshotIsDiscardedAlongsideStalePlanInfo() async throws {
        // Regression: the JSON-candidate path takes its plan end from the cached plan info. When the
        // gate was applied inside `readCachedPlanInfo`, a stale plan info became nil, the JSON
        // snapshot inherited a nil plan end, and the gate then retained it as "cannot be judged" —
        // displaying months-old percentages as current. The gate now runs once on the merged
        // snapshot so this source is judged too.
        let dbURL = try makeStateDB("Devin", modified: Self.now)
        try FileManager.default.removeItem(at: dbURL)
        try createWindsurfStateDatabase(at: dbURL, entries: [
            ("windsurfAuthStatus",
             #"{"apiKey":"sk-ws-test","allowedCommandModelConfigsProtoBinaryBase64":[],"userStatusProtoBinaryBase64":""}"#),
            // Billing period ended 2026-05-28 — the real fossil.
            ("windsurf.settings.cachedPlanInfo",
             #"{"planName":"Teams","startTimestamp":0,"endTimestamp":1779956099000,"usage":{},"billingStrategy":"quota"}"#),
            ("codeium.windsurf",
             #"{"windsurf.state.cachedUsageSnapshot":{"dailyUsagePercent":39,"weeklyUsagePercent":70}}"#)
        ])

        let service = WindsurfUsageService(stateDBLocator: { dbURL.path }, now: { Self.now })
        let result = try await service.fetchUsage()

        XCTAssertTrue(result.windows.isEmpty, "stale JSON snapshot must not be displayed")
        XCTAssertNotNil(result.error)
    }

    // MARK: - Part D: identity

    func testDisplayNameIsDevinWhileServiceIDStaysWindsurf() {
        XCTAssertEqual(WindsurfUsageService.displayName, "Devin")
        XCTAssertEqual(WindsurfUsageService.shortLabel, "D")
        XCTAssertEqual(WindsurfUsageService.serviceID, "windsurf",
                       "renaming this would discard cached snapshots and reset showWindsurf")
    }

    // MARK: - Locked database

    func testLoginCheckWaitsOutABriefDatabaseLock() async throws {
        // The client blocks readers for a moment each time it saves.
        let dbURL = try makeStateDB("Devin", modified: Self.now)
        try FileManager.default.removeItem(at: dbURL)
        try createWindsurfStateDatabase(at: dbURL, entries: [
            ("windsurfAuthStatus",
             #"{"apiKey":"sk-ws-test","allowedCommandModelConfigsProtoBinaryBase64":[],"userStatusProtoBinaryBase64":""}"#)
        ])
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)

        let service = WindsurfUsageService(stateDBLocator: { dbURL.path })
        async let loggedIn = service.isLoggedIn()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sqlite3_exec(writer, "COMMIT", nil, nil, nil), SQLITE_OK)

        let result = await loggedIn
        XCTAssertTrue(result)
    }
}



private func protoVarint(_ number: Int, _ value: UInt64) -> [UInt8] {
    encodeVarint(UInt64(number << 3)) + encodeVarint(value)
}

/// Concatenates already-encoded fields into a flat field sequence. Deliberately not a
/// length-delimited message: the parser reads these anchors at the top level.
private func protoFields(_ parts: [[UInt8]]) -> [UInt8] {
    parts.flatMap { $0 }
}

private func encodeVarint(_ value: UInt64) -> [UInt8] {
    var value = value
    var bytes: [UInt8] = []
    repeat {
        var byte = UInt8(value & 0x7F)
        value >>= 7
        if value != 0 { byte |= 0x80 }
        bytes.append(byte)
    } while value != 0
    return bytes
}
