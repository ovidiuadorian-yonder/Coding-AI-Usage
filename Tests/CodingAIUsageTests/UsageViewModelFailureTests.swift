import AppKit
import SwiftUI
import XCTest
@testable import CodingAIUsage

/// How failures are shown: old readings must stay visible but never look current.
@MainActor
final class UsageViewModelFailureTests: XCTestCase {
    private let settingsKeys = ["showClaude", "showCodex", "showWindsurf", "notificationsEnabled"]
    private var savedSettings: [String: Any] = [:]

    override func setUp() async throws {
        for key in settingsKeys {
            savedSettings[key] = UserDefaults.standard.object(forKey: key)
        }
        UserDefaults.standard.set(false, forKey: "notificationsEnabled")
    }

    override func tearDown() async throws {
        for key in settingsKeys {
            UserDefaults.standard.set(savedSettings[key], forKey: key)
        }
    }

    // MARK: - Missing login

    func testLoggedOutErrorSurvivesASecondMenuOpenRefresh() async {
        let viewModel = makeViewModel(codex: CodexStub([], loggedIn: false), claude: nil)

        await menuOpenRefresh(viewModel)
        await menuOpenRefresh(viewModel)

        XCTAssertTrue(viewModel.errors.contains("Codex: not logged in"), "\(viewModel.errors)")
    }

    func testLoggedOutServiceMarksItsCachedReading() async {
        let viewModel = makeViewModel(codex: CodexStub([], loggedIn: false), claude: nil)

        await menuOpenRefresh(viewModel)

        XCTAssertEqual(viewModel.codexUsage?.error, "Codex: not logged in")
        XCTAssertEqual(viewModel.codexUsage?.windows.count, 1)
        XCTAssertFalse(viewModel.menuBarPlainText.contains("CX"), viewModel.menuBarPlainText)
    }

    func testServiceThatIsNotLoggedInDoesNotResetTheUpdatedLabel() async {
        let codex = CodexStub([], loggedIn: false)
        let claudeReadAt = Date().addingTimeInterval(-840)
        let claude = ClaudeStub([.success(reading("claude", used: 0.10, at: claudeReadAt))])
        let viewModel = makeViewModel(codex: codex, claude: claude, cachesCodex: false)

        await menuOpenRefresh(viewModel)

        XCTAssertEqual(viewModel.codexUsage?.error, "Codex: not logged in")
        XCTAssertEqual(viewModel.lastUpdated, claudeReadAt)
    }

    func testLoggingInIsNoticedOnTheNextMenuOpen() async {
        let codex = CodexStub([.success(reading("codex", used: 0.10))], loggedIn: false)
        let viewModel = makeViewModel(codex: codex, claude: nil)

        await menuOpenRefresh(viewModel)
        await codex.logIn()
        await menuOpenRefresh(viewModel)

        XCTAssertNil(viewModel.codexUsage?.error)
        XCTAssertEqual(viewModel.codexUsage?.primaryWindow?.remainingPercent, 90)
    }

    // MARK: - Failed fetches

    func testRepeatedClaudeFailuresKeepTheLastReading() async {
        let failure = UsageError.networkError("Claude Code: CLI usage probe failed")
        let viewModel = makeViewModel(codex: nil, claude: ClaudeStub([.failure(failure)]))

        await viewModel.performManualRefresh()
        await viewModel.performManualRefresh()

        XCTAssertEqual(viewModel.claudeUsage?.error, "Claude Code: CLI usage probe failed")
        XCTAssertEqual(viewModel.claudeUsage?.primaryWindow?.remainingPercent, 60)
        XCTAssertEqual(viewModel.claudeUsage?.lastUpdated, Self.cachedAt, "the reading's age must not be reset")
    }

    func testRepeatedCodexFailuresKeepTheLastReading() async {
        for failure in [UsageError.networkError("Codex: offline"), .authExpired("Codex: session expired")] {
            let viewModel = makeViewModel(codex: CodexStub([.failure(failure)]), claude: nil)

            await viewModel.performManualRefresh()
            await viewModel.performManualRefresh()

            XCTAssertEqual(viewModel.codexUsage?.error, failure.localizedDescription)
            XCTAssertEqual(viewModel.codexUsage?.primaryWindow?.remainingPercent, 60)
        }
    }

    func testFailedReadingDoesNotColourTheMenuBar() async {
        let viewModel = makeViewModel(
            codex: CodexStub([.failure(UsageError.networkError("Codex: offline"))]),
            claude: nil,
            cachedUse: 0.95
        )

        await viewModel.performManualRefresh()

        XCTAssertEqual(viewModel.worstLevel, .normal)
    }

    func testRowWithAnErrorStillDrawsItsWindows() {
        func height(windows: [UsageWindow]) -> CGFloat {
            let usage = ServiceUsage(id: "codex", displayName: "Codex", shortLabel: "CX",
                                     windows: windows, lastUpdated: Self.cachedAt, error: "Codex: offline")
            return NSHostingView(rootView: ServiceRowView(usage: usage).frame(width: 320)).fittingSize.height
        }

        XCTAssertGreaterThan(height(windows: reading("codex", used: 0.4).windows), height(windows: []))
    }

    // MARK: - Rate limits

    func testRateLimitPausesOnlyTheLimitedService() async {
        let codex = CodexStub([.failure(UsageError.rateLimited(retryAfter: 600))])
        let claude = ClaudeStub([.success(reading("claude", used: 0.10, at: .distantPast))])
        let viewModel = makeViewModel(codex: codex, claude: claude)

        await menuOpenRefresh(viewModel)
        await menuOpenRefresh(viewModel)

        let codexFetches = await codex.fetchCount
        let claudeFetches = await claude.fetchCount
        XCTAssertEqual(codexFetches, 1, "a limited service must not be retried during its pause")
        XCTAssertEqual(claudeFetches, 2)
        XCTAssertEqual(viewModel.codexUsage?.error, "Codex: rate limited - try again in 600s")
        XCTAssertEqual(viewModel.codexUsage?.primaryWindow?.remainingPercent, 60)
    }

    func testPausedServiceShowsItsRateLimitAfterLoggingBackIn() async throws {
        let codex = CodexStub([.failure(UsageError.rateLimited(retryAfter: 600))])
        let viewModel = makeViewModel(codex: codex, claude: nil, autostart: true)

        await menuOpenRefresh(viewModel)
        await codex.logOut()
        // Waking makes the next refresh check the login again.
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        await menuOpenRefresh(viewModel)
        XCTAssertEqual(viewModel.codexUsage?.error, "Codex: not logged in")
        await codex.logIn()
        await menuOpenRefresh(viewModel)

        XCTAssertEqual(viewModel.codexUsage?.error, "Codex: rate limited - try again in 600s")
    }

    func testPausedServiceReappearsWhenSwitchedBackOn() async {
        let limited = UsageError.rateLimited(retryAfter: 600)
        let viewModel = makeViewModel(codex: CodexStub([.failure(limited)]), claude: ClaudeStub([.failure(limited)]))

        await menuOpenRefresh(viewModel)
        viewModel.showCodex = false
        viewModel.showClaude = false
        await menuOpenRefresh(viewModel)
        viewModel.showCodex = true
        viewModel.showClaude = true
        await menuOpenRefresh(viewModel)

        XCTAssertEqual(viewModel.displayedServices.map(\.error), [
            "Claude Code: rate limited - try again in 600s",
            "Codex: rate limited - try again in 600s"
        ])
    }

    func testRateLimitedServiceDoesNotBlockMenuOpen() async {
        let codex = CodexStub([.failure(UsageError.rateLimited(retryAfter: 600))])
        let viewModel = makeViewModel(codex: codex, claude: nil)

        await menuOpenRefresh(viewModel)

        XCTAssertTrue(viewModel.canRefreshOnMenuOpen(now: Date().addingTimeInterval(61)))
    }

    func testManualRefreshBypassesTheRateLimitPause() async {
        let codex = CodexStub([
            .failure(UsageError.rateLimited(retryAfter: 600)),
            .success(reading("codex", used: 0.10))
        ])
        let viewModel = makeViewModel(codex: codex, claude: nil)

        await menuOpenRefresh(viewModel)
        await viewModel.performManualRefresh()

        XCTAssertNil(viewModel.codexUsage?.error)
        XCTAssertEqual(viewModel.codexUsage?.primaryWindow?.remainingPercent, 90)
    }

    func testRateLimitedServicesStayInTheMenuBarMarkedOld() async {
        let limited = UsageError.rateLimited(retryAfter: 600)
        let viewModel = makeViewModel(
            codex: CodexStub([.failure(limited)]),
            claude: ClaudeStub([.failure(limited)]),
            cachedUse: 0.95
        )

        // The first refresh hits the limit; the second is skipped by the pause.
        for _ in 1...2 {
            await menuOpenRefresh(viewModel)

            XCTAssertEqual(viewModel.menuBarPlainText, "CC 5h% 5 | w% -- (old)  CX 5h% 5 | w% -- (old)")
            XCTAssertEqual(viewModel.worstLevel, .critical, "the icon must match the numbers shown")
            XCTAssertTrue(
                viewModel.menuBarAccessibilityLabel.contains(
                    "Codex: rate limited - try again in 600s, old reading: 5-Hour 5 percent remaining"
                ),
                viewModel.menuBarAccessibilityLabel
            )
        }
    }

    func testOldMarkGoesAwayAfterASuccessfulRefresh() async {
        let codex = CodexStub([
            .failure(UsageError.rateLimited(retryAfter: 600)),
            .success(reading("codex", used: 0.10))
        ])
        let viewModel = makeViewModel(codex: codex, claude: nil)

        await menuOpenRefresh(viewModel)
        XCTAssertEqual(viewModel.menuBarPlainText, "CX 5h% 60 | w% -- (old)")
        await viewModel.performManualRefresh()

        XCTAssertEqual(viewModel.menuBarPlainText, "CX 5h% 90 | w% --")
    }

    func testAnotherErrorAfterARateLimitHidesTheOldNumbers() async {
        let codex = CodexStub([
            .failure(UsageError.rateLimited(retryAfter: 600)),
            .failure(UsageError.networkError("Codex: offline"))
        ])
        let viewModel = makeViewModel(codex: codex, claude: nil)

        await menuOpenRefresh(viewModel)
        await viewModel.performManualRefresh()

        XCTAssertEqual(viewModel.menuBarPlainText, "Coding Usage")
    }

    func testRateLimitedServiceWithoutAReadingStaysOutOfTheMenuBar() async {
        let codex = CodexStub([.failure(UsageError.rateLimited(retryAfter: 600))])
        let viewModel = makeViewModel(codex: codex, claude: nil, cachesCodex: false)

        await menuOpenRefresh(viewModel)

        XCTAssertEqual(viewModel.menuBarPlainText, "Coding Usage")
    }

    // MARK: - Percentages

    func testEveryWholePercentageIsShownExactly() {
        for used in 0...100 {
            let window = UsageWindow(id: "w", name: "w", utilization: Double(used) / 100, resetTime: nil)
            XCTAssertEqual(window.remainingPercent, 100 - used)
        }
    }

    func testLevelsChangeBelowTheirThresholdNotAtIt() {
        func level(used: Double) -> UsageLevel {
            UsageWindow(id: "w", name: "w", utilization: used, resetTime: nil).level
        }
        XCTAssertEqual(level(used: 0.90), .warning)
        XCTAssertEqual(level(used: 0.91), .critical)
        XCTAssertEqual(level(used: 0.70), .normal)
        XCTAssertEqual(level(used: 0.71), .warning)
    }

    func testMissingCodexWeeklyWindowShowsDashes() {
        let viewModel = makeViewModel(codex: CodexStub([]), claude: nil)

        XCTAssertEqual(viewModel.menuBarPlainText, "CX 5h% 60 | w% --")
    }

    // MARK: - Wake

    func testWakingTheMacInvalidatesTheClaudeCredentialCache() async throws {
        let claude = ClaudeStub([])
        let viewModel = makeViewModel(codex: nil, claude: claude, autostart: true)

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000)

        let invalidations = await claude.invalidationCount
        XCTAssertEqual(invalidations, 1)
        withExtendedLifetime(viewModel) {}
    }

    // MARK: - Helpers

    private static let cachedAt = Date(timeIntervalSince1970: 1_700_000_000)

    private func reading(_ id: String, used: Double, at date: Date = Date()) -> ServiceUsage {
        ServiceUsage(
            id: id, displayName: id, shortLabel: id == "codex" ? "CX" : "CC",
            windows: [UsageWindow(id: "five_hour", name: "5-Hour", utilization: used, resetTime: nil)],
            lastUpdated: date, error: nil
        )
    }

    /// Services passed as nil are switched off. The others start with a cached reading.
    private func makeViewModel(
        codex: CodexStub?,
        claude: ClaudeStub?,
        cachedUse: Double = 0.40,
        cachesCodex: Bool = true,
        autostart: Bool = false
    ) -> UsageViewModel {
        let cache = MemoryCache()
        if codex != nil, cachesCodex { cache.save(reading("codex", used: cachedUse, at: Self.cachedAt)) }
        if claude != nil { cache.save(reading("claude", used: cachedUse, at: Self.cachedAt)) }

        let viewModel = UsageViewModel(
            claudeService: claude ?? ClaudeStub([]),
            codexService: codex ?? CodexStub([]),
            cacheStore: cache,
            autostart: autostart
        )
        viewModel.showClaude = claude != nil
        viewModel.showCodex = codex != nil
        viewModel.showWindsurf = false
        return viewModel
    }

    private func menuOpenRefresh(_ viewModel: UsageViewModel) async {
        await viewModel.refresh(userInitiated: true, allowProviderCache: true)
    }
}

private actor ClaudeStub: ClaudeUsageServing {
    private var results: [Result<ServiceUsage, UsageError>]
    private(set) var fetchCount = 0
    private(set) var invalidationCount = 0

    /// Results are returned in order; the last one repeats.
    init(_ results: [Result<ServiceUsage, UsageError>]) { self.results = results }

    func fetchUsage() async throws -> ServiceUsage {
        fetchCount += 1
        return try (results.count > 1 ? results.removeFirst() : results[0]).get()
    }
    func checkInstalled() async -> Bool { true }
    func hasCredentialFile() async -> Bool { false }
    func invalidateCredentialCache() async { invalidationCount += 1 }
}

private actor CodexStub: CodexUsageServing {
    private var results: [Result<ServiceUsage, UsageError>]
    private var loggedIn: Bool
    private(set) var fetchCount = 0

    init(_ results: [Result<ServiceUsage, UsageError>], loggedIn: Bool = true) {
        self.results = results
        self.loggedIn = loggedIn
    }

    func logIn() { loggedIn = true }
    func logOut() { loggedIn = false }
    func fetchUsage() async throws -> ServiceUsage {
        fetchCount += 1
        return try (results.count > 1 ? results.removeFirst() : results[0]).get()
    }
    func checkInstalled() async -> Bool { true }
    func isLoggedIn() async -> Bool { loggedIn }
}

private final class MemoryCache: UsageCacheStoring {
    private var values: [String: ServiceUsage] = [:]
    func load(id: String) -> ServiceUsage? { values[id] }
    func save(_ usage: ServiceUsage) { values[usage.id] = usage }
}
