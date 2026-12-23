import Foundation

struct ClaudeCLIExecutionResult {
    let exitCode: Int32
    let output: String
}

protocol ClaudeUsageServing: Sendable {
    func fetchUsage() async throws -> ServiceUsage
    func checkInstalled() async -> Bool
    func hasCredentialFile() async -> Bool
    func invalidateCredentialCache() async
}

actor ClaudeUsageService: ClaudeUsageServing {
    typealias NetworkClient = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias CLIExecutor = @Sendable (_ binaryPath: String, _ arguments: [String]) -> ClaudeCLIExecutionResult
    typealias BinaryLocator = @Sendable () -> String?

    private let credentialLoader: ClaudeCredentialLoader
    private let networkClient: NetworkClient
    private let diagnostic: DiagnosticRecorder
    private let cliExecutor: CLIExecutor
    private let claudeBinaryLocator: BinaryLocator
    private let cliParser = ClaudeCLIUsageParser()
    private let apiURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private let userAgent = "claude-code/2.1.173"

    init(
        credentialLoader: ClaudeCredentialLoader = ClaudeCredentialLoader(),
        networkClient: @escaping NetworkClient = { request in
            try await URLSession.shared.data(for: request)
        },
        cliExecutor: @escaping CLIExecutor = { binaryPath, arguments in
            ClaudeUsageService.defaultCLIExecutor(binaryPath: binaryPath, arguments: arguments)
        },
        claudeBinaryLocator: @escaping BinaryLocator = {
            ClaudeUsageService.defaultClaudeBinaryLocator()
        },
        diagnostic: @escaping DiagnosticRecorder = DiagnosticLog.claude
    ) {
        self.credentialLoader = credentialLoader
        self.networkClient = networkClient
        self.diagnostic = diagnostic
        self.cliExecutor = cliExecutor
        self.claudeBinaryLocator = claudeBinaryLocator
    }

    func fetchUsage() async throws -> ServiceUsage {
        // A credentials *file* is preferred when one exists: reading it needs no Keychain ACL, so
        // it cannot prompt, and the JSON API carries more than the CLI screen does. On macOS no
        // such file normally exists — Claude Code keeps credentials in the Keychain, which this
        // app deliberately never reads — so the CLI is the working path here.
        if let credentials = try credentialLoader.loadCredentials(),
           !credentialLoader.isExpired(credentials) {
            do {
                return try await performUsageRequest(accessToken: credentials.accessToken)
            } catch let error as UsageError {
                guard case .authExpired = error else { throw error }

                // A 401 can simply mean the CLI rotated the file token since we cached it. Re-read
                // once and retry; a file read costs nothing and cannot prompt for Keychain access.
                // `performUsageRequest` already invalidated the cache, so this reload hits disk.
                guard let reloaded = try credentialLoader.loadCredentials(forceRefresh: true),
                      reloaded.accessToken != credentials.accessToken else {
                    throw error
                }
                return try await performUsageRequest(accessToken: reloaded.accessToken)
            }
        }

        // An expired file token falls through rather than being refreshed. Refreshing would
        // present a grant the `claude` CLI also owns and rotates, which is what produced the
        // observed 429s from the token endpoint.
        if let claudePath = claudeBinaryLocator() {
            return try await fetchUsageViaCLI(binaryPath: claudePath)
        }

        throw UsageError.noCredentials("Claude Code: not logged in")
    }

    func checkInstalled() async -> Bool {
        claudeBinaryLocator() != nil
    }

    func hasCredentialFile() async -> Bool {
        credentialLoader.hasCredentialFile()
    }

    func invalidateCredentialCache() async {
        credentialLoader.invalidateCache()
    }

    /// Arguments for the interactive usage screen. Since 2.1.3xx a non-interactive `claude /usage`
    /// prints session cost rather than plan limits, so the probe runs the interactive CLI under a
    /// pseudo-terminal. `--safe-mode` and `--strict-mcp-config` keep that launch light: no hooks,
    /// plugins or MCP servers start (~2s per probe instead of ~3s), and none of the user's hooks fire.
    static let cliUsageArguments = ["--safe-mode", "--strict-mcp-config", "/usage"]

    private func fetchUsageViaCLI(binaryPath: String) async throws -> ServiceUsage {
        let executor = cliExecutor
        // The probe blocks for a second or more; keep it off the actor's cooperative thread.
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: executor(binaryPath, Self.cliUsageArguments))
            }
        }
        if result.output.isEmpty && result.exitCode != 0 {
            throw UsageError.networkError("Claude Code: CLI usage probe failed")
        }

        do {
            return try cliParser.parse(result.output)
        } catch let error as UsageError {
            throw error
        } catch {
            throw UsageError.networkError("Claude Code: unexpected CLI usage output")
        }
    }

    private func performUsageRequest(accessToken: String) async throws -> ServiceUsage {
        var request = URLRequest(url: apiURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await networkClient(request)
        } catch {
            throw UsageError.networkError("Claude Code: \(error.localizedDescription)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw UsageError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200:
            let decoder = JSONDecoder()
            let usage = try decoder.decode(ClaudeUsageResponse.self, from: data)
            return usage.toServiceUsage()
        case 401, 403:
            logEndpoint("usage", status: httpResponse.statusCode, response: httpResponse)
            credentialLoader.invalidateCache()
            throw UsageError.authExpired("Claude Code: session expired - please re-login in Claude Code")
        case 429:
            logEndpoint("usage", status: 429, response: httpResponse)
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Double($0) }
            throw UsageError.rateLimited(retryAfter: retryAfter)
        default:
            logEndpoint("usage", status: httpResponse.statusCode, response: httpResponse)
            throw UsageError.httpError(httpResponse.statusCode)
        }
    }

    /// Emits one machine-greppable line per logged response, tagged with the endpoint that produced
    /// it. `endpoint=usage` is api.anthropic.com; `endpoint=token` is platform.claude.com.
    ///
    /// Every line shares the shape `endpoint=… status=… retry-after=… [extra]`, so a single parser
    /// covers all of them — including the successful-refresh line carrying the rotation signal.
    private func logEndpoint(
        _ endpoint: String,
        status: Int,
        response: HTTPURLResponse,
        extra: String? = nil
    ) {
        let retryAfter = DiagnosticLog.retryAfter(response.value(forHTTPHeaderField: "Retry-After"))
        var line = "endpoint=\(endpoint) status=\(status) retry-after=\(retryAfter)"
        if let extra {
            line += " " + extra
        }
        diagnostic(line)
    }

    /// Native installer first: a copy left behind in the other folders by an earlier npm or
    /// Homebrew install may be too old for the usage probe.
    static func claudeSearchPaths(homeDirectory: String = NSHomeDirectory()) -> [String] {
        [
            homeDirectory + "/.local/bin/claude",
            "/usr/local/bin/claude",
            "/opt/homebrew/bin/claude"
        ]
    }

    private static func defaultClaudeBinaryLocator() -> String? {
        for path in claudeSearchPaths() where isTrustworthyExecutable(atPath: path) {
            return path
        }

        // Fall back to `which` for other installation paths (e.g. nvm, custom prefix).
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        process.arguments = ["claude"]
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return isTrustworthyExecutable(atPath: path) ? path : nil
        } catch {
            return nil
        }
    }

    /// Whether a resolved `claude` path is safe to execute.
    ///
    /// Hardening, not a fix for a known exploit: executing a binary someone else can overwrite
    /// crosses no privilege boundary here, since planting one already requires code execution as
    /// this user. But the CLI went from last-resort fallback to the primary Claude source in this
    /// change, so the path is now taken on every refresh and is worth a cheap sanity check.
    ///
    /// Rejects a world- or group-writable binary, and one whose containing directory is writable
    /// by other users — the classic way a dropped file becomes a hijack. A directory writable by
    /// the `admin` group is accepted: Homebrew sets its bin directory up that way, and admins can
    /// already replace anything. Other groups are not (`staff` holds every local account). A path
    /// writable only by this user is accepted: `~/.local/bin` is a legitimate install location and
    /// sits inside the same trust boundary as the app itself.
    ///
    /// Installers put a symlink on the search path, so the file it leads to is checked as well.
    static func isTrustworthyExecutable(
        atPath path: String,
        fileManager: FileManager = .default
    ) -> Bool {
        guard !path.isEmpty, fileManager.isExecutableFile(atPath: path) else {
            return false
        }

        func isWritableByOthers(_ itemPath: String, allowingAdminGroup: Bool = false) -> Bool {
            guard let attributes = try? fileManager.attributesOfItem(atPath: itemPath),
                  let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value else {
                // Unreadable attributes: fail closed rather than execute something unverifiable.
                return true
            }
            let groupWrite: UInt16 = 0o020
            let otherWrite: UInt16 = 0o002
            let adminGroupID = 80
            if allowingAdminGroup, (attributes[.groupOwnerAccountID] as? NSNumber)?.intValue == adminGroupID {
                return permissions & otherWrite != 0
            }
            return permissions & (groupWrite | otherWrite) != 0
        }

        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return [path, resolvedPath].allSatisfy { itemPath in
            let directory = (itemPath as NSString).deletingLastPathComponent
            return !isWritableByOthers(itemPath) && !isWritableByOthers(directory, allowingAdminGroup: true)
        }
    }

    /// An empty folder the app owns, used as the probe's working directory. Claude Code only draws
    /// its interactive screen in a folder the user has trusted, so this folder is trusted once
    /// (see `ClaudeAuthLauncher.launchProbeSetup`) and nothing is ever put in it.
    static func probeDirectory(fileManager: FileManager = .default) -> String {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let directory = base.appendingPathComponent("CodingAIUsage/ClaudeUsageProbe", isDirectory: true)
        try? fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory.path
    }

    private static func defaultCLIExecutor(binaryPath: String, arguments: [String]) -> ClaudeCLIExecutionResult {
        PseudoTerminalRunner.run(
            executable: binaryPath,
            arguments: arguments,
            workingDirectory: probeDirectory(),
            timeout: 20,
            isComplete: ClaudeCLIUsageParser.isCompleteScreen
        )
    }
}
