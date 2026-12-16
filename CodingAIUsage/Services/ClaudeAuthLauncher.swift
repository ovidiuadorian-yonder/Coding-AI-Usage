import Foundation

struct ClaudeAuthLauncher {
    // Intentionally uses a login shell so the Terminal window inherits the user's full PATH
    // and environment. This is the opposite of the CLI usage probe, which runs the binary
    // directly to avoid shell startup overhead and side effects.
    static let reauthCommand = "/bin/zsh -lc 'claude auth login --claudeai'"

    static func appleScript(command: String = reauthCommand) -> String {
        let escapedCommand = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        return """
        tell application "Terminal"
            activate
            do script "\(escapedCommand)"
        end tell
        """
    }

    /// Opens Claude Code in the usage probe's folder so the user can answer its one-time trust
    /// prompt there. A normal launch, not `--safe-mode`: trust granted this way is known to be
    /// persisted and honoured by the safe-mode probe.
    static func probeSetupCommand(directory: String) -> String {
        let quoted = "'" + directory.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "cd \(quoted) && claude"
    }

    func launchReauthentication() throws {
        try runInTerminal(Self.reauthCommand)
    }

    func launchProbeSetup(directory: String) throws {
        try runInTerminal(Self.probeSetupCommand(directory: directory))
    }

    private func runInTerminal(_ command: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", Self.appleScript(command: command)]
        try process.run()
    }
}
