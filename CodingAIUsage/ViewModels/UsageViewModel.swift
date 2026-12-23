import SwiftUI
import Combine

@MainActor
final class UsageViewModel: ObservableObject {
    enum RefreshResult: Equatable {
        case skipped
        case success
        case failure
        case rateLimited(retryAfter: TimeInterval?)
    }

    @Published var claudeUsage: ServiceUsage?
    @Published var codexUsage: ServiceUsage?
    @Published var windsurfUsage: ServiceUsage?
    @Published var errors: [String] = []
    @Published var isRefreshing = false

    @AppStorage("showClaude") var showClaude = true
    @AppStorage("showCodex") var showCodex = true
    @AppStorage("showWindsurf") var showWindsurf = true
    @AppStorage("notificationsEnabled") var notificationsEnabled = false
    @AppStorage("alertThreshold") var alertThreshold: Double = 0.10
    @AppStorage("launchAtLogin") var launchAtLogin = false

    private let claudeService: any ClaudeUsageServing
    private let codexService: any CodexUsageServing
    private let windsurfService: any WindsurfUsageServing
    private let notificationService: NotificationService
    private let claudeAuthLauncher: ClaudeAuthLauncher
    private let launchAtLoginController: LaunchAtLoginControlling
    private let cacheStore: any UsageCacheStoring
    private var hasUnlockedProtectedAccess = false

    // Refreshes happen only on user action: opening the menu bar window or
    // clicking Refresh. Menu-open refreshes are throttled so re-opening the
    // menu repeatedly does not hammer the APIs, and skip a provider while it
    // reports a rate limit.
    private(set) var lastRefreshCompleted: Date?
    private var claudeRateLimitedUntil: Date?
    private var codexRateLimitedUntil: Date?
    /// Services whose current error is a rate limit. Their last reading stays in the menu bar, marked old.
    private var rateLimitedServiceIDs: Set<String> = []
    nonisolated static let menuOpenRefreshThrottle: TimeInterval = 60
    nonisolated static let claudeAutoRefreshStaleInterval: TimeInterval = 900
    nonisolated static let defaultRateLimitPause: TimeInterval = 300

    // Status checks (re-checked every 10 min, on wake, on manual refresh, and on auth errors)
    @Published var claudeInstalled = false
    @Published var claudeLoggedIn = false
    @Published var codexInstalled = false
    @Published var codexLoggedIn = false
    @Published var windsurfInstalled = false
    @Published var windsurfLoggedIn = false
    private var lastPrerequisitesCheck: Date?
    private let prerequisitesCheckInterval: TimeInterval = 600 // Re-check every 10 min
    private var wakeObserver: NSObjectProtocol?

    init(
        claudeService: (any ClaudeUsageServing)? = nil,
        codexService: (any CodexUsageServing)? = nil,
        windsurfService: (any WindsurfUsageServing)? = nil,
        notificationService: NotificationService? = nil,
        claudeAuthLauncher: ClaudeAuthLauncher = ClaudeAuthLauncher(),
        launchAtLoginController: LaunchAtLoginControlling = SystemLaunchAtLoginController(),
        cacheStore: (any UsageCacheStoring)? = nil,
        autostart: Bool = true
    ) {
        self.claudeService = claudeService ?? ClaudeUsageService()
        self.codexService = codexService ?? CodexUsageService()
        self.windsurfService = windsurfService ?? WindsurfUsageService()
        self.notificationService = notificationService ?? NotificationService()
        self.claudeAuthLauncher = claudeAuthLauncher
        self.launchAtLoginController = launchAtLoginController
        self.cacheStore = cacheStore ?? UserDefaultsUsageCacheStore()
        syncLaunchAtLoginState()
        restoreCachedUsage()

        guard autostart else { return }

        if notificationsEnabled {
            self.notificationService.requestPermission()
        }
        // On wake, only invalidate stale local state — never fetch. The next
        // fetch happens when the user opens the menu or clicks Refresh.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.claudeService.invalidateCredentialCache()
                self.lastPrerequisitesCheck = nil
            }
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    func refresh(
        userInitiated: Bool = false,
        allowProviderCache: Bool = false
    ) async {
        // A second refresh while one runs would start a second Claude CLI probe and race the
        // first one's results; the running refresh already covers it.
        guard !isRefreshing else { return }
        isRefreshing = true
        errors.removeAll()

        if userInitiated {
            hasUnlockedProtectedAccess = true
        }

        guard hasUnlockedProtectedAccess else {
            isRefreshing = false
            return
        }

        // A failed check is repeated every time, so a login or install is noticed at once.
        let needsPrereqCheck = lastPrerequisitesCheck == nil || hasPrerequisiteError ||
            Date().timeIntervalSince(lastPrerequisitesCheck!) > prerequisitesCheckInterval
        if needsPrereqCheck {
            await checkPrerequisitesAsync()
            lastPrerequisitesCheck = Date()
        }

        async let claudeResult: RefreshResult = fetchClaude(isMenuOpen: allowProviderCache)
        async let codexResult: RefreshResult = fetchCodex(isMenuOpen: allowProviderCache)
        async let windsurfResult: RefreshResult = fetchWindsurf()
        let (claude, codex, _) = await (claudeResult, codexResult, windsurfResult)

        let now = Date()
        lastRefreshCompleted = now
        claudeRateLimitedUntil = Self.rateLimitPause(after: claude, current: claudeRateLimitedUntil, now: now)
        codexRateLimitedUntil = Self.rateLimitPause(after: codex, current: codexRateLimitedUntil, now: now)
        isRefreshing = false
    }

    func manualRefresh() {
        Task { @MainActor in
            await performManualRefresh()
        }
    }

    func performManualRefresh() async {
        lastPrerequisitesCheck = nil
        await refresh(userInitiated: true, allowProviderCache: false)
    }

    /// Called when the menu bar window opens. Refreshes at most once per
    /// `menuOpenRefreshThrottle` and skips providers whose rate limit is in
    /// effect — the explicit Refresh button bypasses both guards.
    func refreshOnMenuOpen() {
        Task { @MainActor in
            // Guard inside the task: refresh() flips isRefreshing before its
            // first suspension, so a second open trigger queued behind this
            // one sees it and bails instead of double-fetching.
            guard canRefreshOnMenuOpen(now: Date()) else { return }

            await refresh(userInitiated: true, allowProviderCache: true)
        }
    }

    func canRefreshOnMenuOpen(now: Date) -> Bool {
        Self.shouldAutoRefreshOnMenuOpen(
            lastRefreshCompleted: lastRefreshCompleted,
            isRefreshing: isRefreshing,
            now: now
        )
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        notificationsEnabled = enabled
        guard enabled else { return }
        notificationService.requestPermission()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAtLoginController.setEnabled(enabled)
        } catch {
            errors.append("Launch at Login: unable to update login item (\(String(describing: error)))")
        }
        syncLaunchAtLoginState()
    }

    func reauthenticateClaude() {
        Task {
            await claudeService.invalidateCredentialCache()
        }
        do {
            try claudeAuthLauncher.launchReauthentication()
        } catch {
            errors.append("Claude Code: unable to launch re-auth flow (\(error.localizedDescription))")
        }
    }

    func setUpClaudeUsageProbe() {
        do {
            try claudeAuthLauncher.launchProbeSetup(directory: ClaudeUsageService.probeDirectory())
        } catch {
            errors.append("Claude Code: unable to open Terminal for setup (\(error.localizedDescription))")
        }
    }

    // MARK: - Menu Bar Text

    var menuBarPlainText: String {
        var parts: [String] = []

        if showClaude, let claude = claudeUsage, isShownInMenuBar(claude), !claude.windows.isEmpty {
            let fh = claude.fiveHourWindow.map { "\($0.remainingPercent)" } ?? "--"
            let w = claude.weeklyWindow.map { "\($0.remainingPercent)" } ?? "--"
            parts.append("CC 5h% \(fh) | w% \(w)" + oldMark(for: claude))
        }

        if showCodex, let codex = codexUsage, isShownInMenuBar(codex), !codex.windows.isEmpty {
            let primary = codex.fiveHourWindow.map { "\($0.remainingPercent)" } ?? "--"
            let secondary = codex.weeklyWindow.map { "\($0.remainingPercent)" } ?? "--"
            parts.append("CX 5h% \(primary) | w% \(secondary)" + oldMark(for: codex))
        }

        if showWindsurf, let windsurf = windsurfUsage, windsurf.error == nil,
           let daily = windsurf.primaryWindow, let weekly = windsurf.secondaryWindow {
            parts.append("W \(daily.compactLabel)% \(daily.remainingPercent) | \(weekly.compactLabel)% \(weekly.remainingPercent)")
        }

        if parts.isEmpty {
            return "Coding Usage"
        }

        return parts.joined(separator: "  ")
    }

    var menuBarAccessibilityLabel: String {
        let summaries = [
            menuBarSummary(for: claudeUsage, visible: showClaude),
            menuBarSummary(for: codexUsage, visible: showCodex),
            menuBarSummary(for: windsurfUsage, visible: showWindsurf)
        ].compactMap { $0 }

        if summaries.isEmpty {
            return "Coding AI usage, no enabled services with available status"
        }

        return "Coding AI usage. " + summaries.joined(separator: ". ")
    }

    var lastUpdated: Date? {
        // A row that only holds an error is dated when it failed, which is not an update.
        [claudeUsage, codexUsage, windsurfUsage]
            .compactMap { $0 }
            .filter { $0.error == nil }
            .map(\.lastUpdated)
            .max()
    }

    var worstLevel: UsageLevel {
        // Only readings the menu bar shows may colour it.
        [claudeUsage, codexUsage, windsurfUsage]
            .compactMap { $0 }
            .filter(isShownInMenuBar)
            .map(\.worstLevel)
            .max() ?? .normal
    }

    var hasCritical: Bool {
        worstLevel == .critical
    }

    var enabledServicesSummary: String {
        let services = [
            (showClaude, "Claude Code"),
            (showCodex, "Codex"),
            (showWindsurf, "Windsurf")
        ]
            .filter(\.0)
            .map(\.1)

        if services.isEmpty {
            return "Enabled: None"
        }

        return "Enabled: " + services.joined(separator: ", ")
    }

    var globalErrors: [String] {
        Self.filteredGlobalErrors(
            allErrors: errors,
            services: [claudeUsage, codexUsage, windsurfUsage].compactMap { $0 }
        )
    }

    var displayedServices: [ServiceUsage] {
        let enabledServices = [
            (showClaude, claudeUsage, "claude", "Claude Code", "CC"),
            (showCodex, codexUsage, "codex", "Codex", "CX"),
            (showWindsurf, windsurfUsage, "windsurf", "Windsurf", "W")
        ]

        return enabledServices.compactMap { isEnabled, usage, id, displayName, shortLabel in
            guard isEnabled else { return nil }
            if let usage { return usage }
            guard !hasUnlockedProtectedAccess else { return nil }
            return Self.waitingUsage(id: id, displayName: displayName, shortLabel: shortLabel)
        }
    }

    // MARK: - Private

    nonisolated static func filteredGlobalErrors(allErrors: [String], services: [ServiceUsage]) -> [String] {
        let serviceErrors = Set(services.compactMap(\.error))
        return allErrors.filter { !serviceErrors.contains($0) }
    }

    /// Drops an error row before a retry, unless it still carries the last known reading.
    nonisolated static func retryingFetchUsage(previous: ServiceUsage?) -> ServiceUsage? {
        guard let previous, previous.error != nil, previous.windows.isEmpty else { return previous }
        return nil
    }

    nonisolated static func waitingUsage(id: String, displayName: String, shortLabel: String) -> ServiceUsage {
        ServiceUsage(
            id: id,
            displayName: displayName,
            shortLabel: shortLabel,
            windows: [],
            lastUpdated: .distantPast,
            error: "Click Refresh to load usage."
        )
    }

    nonisolated static func windsurfFailureUsage(message: String, previous: ServiceUsage?) -> ServiceUsage {
        ServiceUsage(
            id: previous?.id ?? "windsurf",
            displayName: previous?.displayName ?? "Windsurf",
            shortLabel: previous?.shortLabel ?? "W",
            windows: [],
            lastUpdated: Date(),
            error: message,
            footerLines: []
        )
    }

    /// Preserves a provider's last known windows while surfacing an error on the row.
    ///
    /// Replacing the value with empty `windows` loses the reading *and*, because the result is
    /// persisted, discards the cached snapshot that would have survived the next launch.
    nonisolated static func annotatingError(
        _ message: String,
        on previous: ServiceUsage?,
        id: String,
        displayName: String,
        shortLabel: String,
        now: Date = Date()
    ) -> ServiceUsage {
        guard let previous, !previous.windows.isEmpty else {
            return ServiceUsage(
                id: id, displayName: displayName, shortLabel: shortLabel,
                windows: [], lastUpdated: now, error: message
            )
        }

        return ServiceUsage(
            id: previous.id,
            displayName: previous.displayName,
            shortLabel: previous.shortLabel,
            windows: previous.windows,
            lastUpdated: previous.lastUpdated,
            error: message,
            footerLines: previous.footerLines
        )
    }

    nonisolated static func rateLimitPause(
        after result: RefreshResult,
        current: Date?,
        now: Date,
        defaultPause: TimeInterval = UsageViewModel.defaultRateLimitPause
    ) -> Date? {
        switch result {
        case .rateLimited(let retryAfter): return now.addingTimeInterval(retryAfter ?? defaultPause)
        case .skipped: return current
        case .success, .failure: return nil
        }
    }

    /// The rate-limit message with the time left, or nil when no pause is in effect.
    nonisolated private static func pauseMessage(
        until pauseEnd: Date?,
        serviceName: String,
        now: Date = Date()
    ) -> String? {
        guard let pauseEnd, now < pauseEnd else { return nil }
        let secondsLeft = pauseEnd.timeIntervalSince(now).rounded(.up)
        return failureMessage(for: UsageError.rateLimited(retryAfter: secondsLeft), serviceName: serviceName)
    }

    nonisolated static func shouldAutoRefreshOnMenuOpen(
        lastRefreshCompleted: Date?,
        isRefreshing: Bool,
        now: Date,
        throttle: TimeInterval = UsageViewModel.menuOpenRefreshThrottle
    ) -> Bool {
        guard !isRefreshing else { return false }
        if let lastRefreshCompleted, now.timeIntervalSince(lastRefreshCompleted) < throttle { return false }
        return true
    }

    nonisolated static func shouldReuseClaudeSnapshot(
        _ usage: ServiceUsage?,
        now: Date,
        staleInterval: TimeInterval = UsageViewModel.claudeAutoRefreshStaleInterval
    ) -> Bool {
        guard let usage, usage.error == nil, !usage.windows.isEmpty else {
            return false
        }

        return now.timeIntervalSince(usage.lastUpdated) < staleInterval
    }

    private func checkPrerequisitesAsync() async {
        let claudeBinaryInstalled = await claudeService.checkInstalled()
        let claudeHasCredentialFile = await claudeService.hasCredentialFile()
        let claudeStatus = Self.claudePrerequisiteStatus(
            isInstalled: claudeBinaryInstalled,
            hasCredentialFile: claudeHasCredentialFile
        )
        let cxi = await codexService.checkInstalled()
        let cxl = await codexService.isLoggedIn()
        let wi = await windsurfService.checkInstalled()
        let wl = await windsurfService.isLoggedIn()

        claudeInstalled = claudeStatus.installed
        claudeLoggedIn = claudeStatus.loggedIn
        codexInstalled = cxi
        codexLoggedIn = cxl
        windsurfInstalled = wi
        windsurfLoggedIn = wl
    }

    private var claudePrerequisiteError: String? {
        Self.claudePrerequisiteStatus(isInstalled: claudeInstalled, hasCredentialFile: false).error
    }

    private var codexPrerequisiteError: String? {
        if !codexInstalled { return "Codex not installed" }
        return codexLoggedIn ? nil : "Codex: not logged in"
    }

    private var windsurfPrerequisiteError: String? {
        if !windsurfInstalled { return "Windsurf not installed" }
        return windsurfLoggedIn ? nil : "Windsurf: not logged in"
    }

    private var hasPrerequisiteError: Bool {
        (showClaude && claudePrerequisiteError != nil)
            || (showCodex && codexPrerequisiteError != nil)
            || (showWindsurf && windsurfPrerequisiteError != nil)
    }

    private func fetchClaude(isMenuOpen: Bool) async -> RefreshResult {
        guard showClaude else {
            claudeUsage = nil
            return .skipped
        }
        if let error = claudePrerequisiteError {
            markClaudeFailed(error)
            return .skipped
        }
        if isMenuOpen {
            if let message = Self.pauseMessage(until: claudeRateLimitedUntil, serviceName: "Claude Code") {
                markClaudeFailed(message, isRateLimit: true)
                return .skipped
            }
            if Self.shouldReuseClaudeSnapshot(claudeUsage, now: Date()) { return .skipped }
        }
        claudeUsage = Self.retryingFetchUsage(previous: claudeUsage)

        do {
            let usage = try await claudeService.fetchUsage()
            claudeUsage = usage
            cacheStore.save(usage)
            notifyIfEnabled(for: usage)
            return .success
        } catch {
            markClaudeFailed(
                Self.failureMessage(for: error, serviceName: "Claude Code"),
                isRateLimit: Self.isRateLimit(error)
            )
            switch error as? UsageError {
            case .rateLimited(let retryAfter):
                return .rateLimited(retryAfter: retryAfter)
            case .authExpired:
                await claudeService.invalidateCredentialCache()
                lastPrerequisitesCheck = nil // Force re-check login status next poll
                if let claudeUsage { cacheStore.save(claudeUsage) }
                return .failure
            default:
                return .failure
            }
        }
    }

    private func fetchCodex(isMenuOpen: Bool) async -> RefreshResult {
        guard showCodex else {
            codexUsage = nil
            return .skipped
        }
        if let error = codexPrerequisiteError {
            markCodexFailed(error)
            return .skipped
        }
        if isMenuOpen, let message = Self.pauseMessage(until: codexRateLimitedUntil, serviceName: "Codex") {
            markCodexFailed(message, isRateLimit: true)
            return .skipped
        }
        codexUsage = Self.retryingFetchUsage(previous: codexUsage)

        do {
            let usage = try await codexService.fetchUsage()
            codexUsage = usage
            cacheStore.save(usage)
            notifyIfEnabled(for: usage)
            return .success
        } catch {
            markCodexFailed(
                Self.failureMessage(for: error, serviceName: "Codex"),
                isRateLimit: Self.isRateLimit(error)
            )
            switch error as? UsageError {
            case .rateLimited(let retryAfter):
                return .rateLimited(retryAfter: retryAfter)
            case .authExpired:
                lastPrerequisitesCheck = nil
                if let codexUsage { cacheStore.save(codexUsage) }
                return .failure
            default:
                return .failure
            }
        }
    }

    private func markClaudeFailed(_ message: String, isRateLimit: Bool = false) {
        errors.append(message)
        setRateLimited(isRateLimit, id: "claude")
        claudeUsage = Self.annotatingError(
            message, on: claudeUsage, id: "claude", displayName: "Claude Code", shortLabel: "CC"
        )
    }

    private func markCodexFailed(_ message: String, isRateLimit: Bool = false) {
        errors.append(message)
        setRateLimited(isRateLimit, id: "codex")
        codexUsage = Self.annotatingError(
            message, on: codexUsage, id: "codex", displayName: "Codex", shortLabel: "CX"
        )
    }

    private func setRateLimited(_ isLimited: Bool, id: String) {
        if isLimited {
            rateLimitedServiceIDs.insert(id)
        } else {
            rateLimitedServiceIDs.remove(id)
        }
    }

    nonisolated private static func isRateLimit(_ error: Error) -> Bool {
        if case UsageError.rateLimited = error { return true }
        return false
    }

    nonisolated private static func failureMessage(for error: Error, serviceName: String) -> String {
        switch error {
        case UsageError.rateLimited(let retryAfter):
            let retryText = retryAfter.map { " - try again in \(Int($0))s" } ?? " - try again later"
            return "\(serviceName): rate limited\(retryText)"
        case is UsageError:
            return error.localizedDescription
        case is DecodingError:
            return "\(serviceName): unexpected API response format"
        default:
            return "\(serviceName): \(error.localizedDescription)"
        }
    }

    private func fetchWindsurf() async -> RefreshResult {
        guard showWindsurf else {
            windsurfUsage = nil
            return .skipped
        }
        if let error = windsurfPrerequisiteError {
            errors.append(error)
            windsurfUsage = Self.windsurfFailureUsage(message: error, previous: windsurfUsage)
            return .skipped
        }

        do {
            let usage = try await windsurfService.fetchUsage()
            windsurfUsage = usage
            cacheStore.save(usage)
            if let error = usage.error {
                errors.append(error)
            } else {
                notifyIfEnabled(for: usage)
            }
            return .success
        } catch let error as UsageError {
            errors.append(error.localizedDescription)
            windsurfUsage = Self.windsurfFailureUsage(
                message: error.localizedDescription,
                previous: windsurfUsage
            )
            if let windsurfUsage { cacheStore.save(windsurfUsage) }
            return .failure
        } catch is DecodingError {
            let message = "Windsurf: unexpected local state format"
            errors.append(message)
            windsurfUsage = Self.windsurfFailureUsage(message: message, previous: windsurfUsage)
            if let windsurfUsage { cacheStore.save(windsurfUsage) }
            return .failure
        } catch {
            let message = "Windsurf: \(error.localizedDescription)"
            errors.append(message)
            windsurfUsage = Self.windsurfFailureUsage(message: message, previous: windsurfUsage)
            if let windsurfUsage { cacheStore.save(windsurfUsage) }
            return .failure
        }
    }

    nonisolated static func claudePrerequisiteStatus(
        isInstalled: Bool,
        hasCredentialFile: Bool
    ) -> (installed: Bool, loggedIn: Bool, error: String?) {
        let ready = isInstalled || hasCredentialFile
        return (
            installed: ready,
            loggedIn: ready,
            error: ready ? nil : "Claude Code not installed"
        )
    }

    private func notifyIfEnabled(for usage: ServiceUsage) {
        guard notificationsEnabled else { return }
        notificationService.checkAndNotify(service: usage, threshold: alertThreshold)
    }

    private func restoreCachedUsage() {
        claudeUsage = cacheStore.load(id: "claude")
        codexUsage = cacheStore.load(id: "codex")
        windsurfUsage = cacheStore.load(id: "windsurf")
    }

    private func syncLaunchAtLoginState() {
        launchAtLogin = launchAtLoginController.currentStatus()
    }

    /// A reading behind an error is hidden, except during a rate limit, when it is shown marked old.
    private func isShownInMenuBar(_ usage: ServiceUsage) -> Bool {
        usage.error == nil || rateLimitedServiceIDs.contains(usage.id)
    }

    private func oldMark(for usage: ServiceUsage) -> String {
        usage.error == nil ? "" : " (old)"
    }

    private func menuBarSummary(for usage: ServiceUsage?, visible: Bool) -> String? {
        guard visible, let usage else { return nil }

        let windowSummary = usage.windows.map {
            "\($0.name) \($0.remainingPercent) percent remaining"
        }
        .joined(separator: ", ")

        if let error = usage.error {
            guard isShownInMenuBar(usage), !windowSummary.isEmpty else {
                return "\(usage.displayName) unavailable: \(error)"
            }
            return "\(error), old reading: \(windowSummary)"
        }

        guard !windowSummary.isEmpty else {
            return "\(usage.displayName) status unavailable"
        }

        return "\(usage.displayName): \(windowSummary)"
    }
}
