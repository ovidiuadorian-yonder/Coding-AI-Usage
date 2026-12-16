import XCTest
@testable import CodingAIUsage

/// Claude Code 2.1.3xx stopped printing plan limits for a non-interactive `claude /usage`: without a
/// terminal it prints session cost instead. The limits now only appear on the interactive screen,
/// which positions every word with cursor escapes, so the probe runs under a pseudo-terminal and
/// the output has to be rendered as a terminal would before it can be parsed.
final class ClaudeTerminalProbeTests: XCTestCase {
    private let esc = "\u{1B}"

    /// Shaped on a real 2.1.347 capture: words placed with CHA (`ESC[nG`), SGR colours, and
    /// `\r\r\n` line endings from the TTY's output translation.
    private var interactiveUsageCapture: String {
        let e = esc
        return [
            "\(e)[3G\(e)[1mCurrent\(e)[11Gsession\(e)[22m\r\r\n",
            "\(e)[3G\(e)[48;5;102m\(e)[38;5;153m████████        \(e)[54G\(e)[39m\(e)[49m32%\(e)[58Gused\r\r\n",
            "\(e)[3G\(e)[38;5;246mResets\(e)[10G2:10pm\(e)[17G(Europe/Bucharest)\(e)[36G·\(e)[38G2h\(e)[41G41m\(e)[39m\r\r\n",
            "\r\r\n",
            "\(e)[3G\(e)[1mCurrent\(e)[11Gweek\(e)[16G(all\(e)[21Gmodels)\(e)[22m\r\r\n",
            "\(e)[3G██┃██████▌      \(e)[54G19%\(e)[58Gused\r\r\n",
            "\(e)[3GResets\(e)[10GDec\(e)[14G23\(e)[17Gat\(e)[20G4am\(e)[24G(Europe/Bucharest)\r\r\n",
            "\r\r\n",
            "\(e)[3G\(e)[1mCurrent\(e)[11Gweek\(e)[16G(Fable)\(e)[22m\r\r\n",
            "\(e)[3G  ┃      \(e)[54G0%\(e)[57Gused\r\r\n",
            "\(e)[3GResets\(e)[10GDec\(e)[14G23\(e)[17Gat\(e)[20G4am\(e)[24G(Europe/Bucharest)\r\r\n",
            "\(e)[3GRefreshing\(e)[14Gusage…\r\r\n"
        ].joined()
    }

    // MARK: - TerminalScreen

    func testRenderTurnsColumnPositioningIntoSpaces() {
        let rendered = TerminalScreen.render("\(esc)[3G\(esc)[1mCurrent\(esc)[11Gsession\(esc)[22m\r\r\n")
        XCTAssertEqual(rendered, "  Current session")
    }

    func testRenderAppliesInPlaceRedraws() {
        // Write a line, move up one row, rewrite the digits: the screen shows the latest value.
        let raw = "  31% used\r\n\(esc)[1A\(esc)[3G33\r\n"
        XCTAssertEqual(TerminalScreen.render(raw), "  33% used")
    }

    func testRenderSkipsOSCAndPrivateCSISequences() {
        let raw = "\(esc)]0;title\u{07}\(esc)[>0q\(esc)[?25lhello\(esc)[?25h"
        XCTAssertEqual(TerminalScreen.render(raw), "hello")
    }

    func testRenderErasesToEndOfLine() {
        XCTAssertEqual(TerminalScreen.render("abcdef\r\(esc)[3G\(esc)[K"), "ab")
    }

    func testRenderLeavesPlainTextUnchanged() {
        let text = "Current session\n20% used\nCurrent week (all models)\n60% left"
        XCTAssertEqual(TerminalScreen.render(text), text)
    }

    // MARK: - Parser on interactive output

    func testParserReadsInteractiveTerminalCapture() throws {
        let usage = try ClaudeCLIUsageParser().parse(interactiveUsageCapture)

        XCTAssertEqual(usage.fiveHourWindow?.remainingPercent, 68)
        XCTAssertEqual(usage.weeklyWindow?.remainingPercent, 81, "must read 'all models', not the Fable row")
        XCTAssertNotNil(usage.fiveHourWindow?.resetTime)
        XCTAssertNotNil(usage.weeklyWindow?.resetTime)
    }

    func testParserUsesTheLatestFrameWhenThePanelIsRedrawn() throws {
        let stale = "Current session\n10% used\nCurrent week (all models)\n10% used\n"
        let fresh = "Current session\n40% used\nCurrent week (all models)\n50% used\n"
        let usage = try ClaudeCLIUsageParser().parse(stale + "\n" + fresh)

        XCTAssertEqual(usage.fiveHourWindow?.remainingPercent, 60)
        XCTAssertEqual(usage.weeklyWindow?.remainingPercent, 50)
    }

    func testParserReportsCostOnlyOutputAsUnexpected() {
        // What a non-interactive `claude /usage` prints on 2.1.347.
        let output = """
        Estimated cost:        $0.0000
        Total duration (API):  0s
        Usage:                 0 input, 0 output, 0 cache read, 0 cache write
        """
        XCTAssertThrowsError(try ClaudeCLIUsageParser().parse(output)) { error in
            XCTAssertEqual(error as? UsageError, .networkError("Claude Code: unexpected CLI usage output"))
        }
    }

    func testParserRecognisesTheCurrentTrustPrompt() {
        let e = esc
        let output = "\(e)[3GQuick\(e)[9Gsafety\(e)[16Gcheck:\(e)[23GIs\(e)[26Gthis\r\r\n"
            + "\(e)[3G❯\(e)[5GNo,\(e)[9Gexit\r\r\n"
            + "\(e)[5GYes,\(e)[10GI\(e)[12Gtrust\(e)[18Gthis\(e)[23Gfolder\r\r\n"

        XCTAssertThrowsError(try ClaudeCLIUsageParser().parse(output)) { error in
            XCTAssertEqual(error as? UsageError, .networkError(ClaudeCLIUsageParser.trustRequiredMessage))
        }
    }

    // MARK: - Completion detection

    func testCompletionWaitsForTheUsageRefreshToFinish() {
        XCTAssertFalse(ClaudeCLIUsageParser.isCompleteScreen(interactiveUsageCapture),
                       "values shown while 'Refreshing usage…' is on screen may be cached ones")

        let settled = interactiveUsageCapture.replacingOccurrences(of: "Refreshing", with: "")
        XCTAssertTrue(ClaudeCLIUsageParser.isCompleteScreen(settled))
    }

    func testCompletionStopsEarlyOnTheTrustPrompt() {
        XCTAssertTrue(ClaudeCLIUsageParser.isCompleteScreen("Quick safety check\nYes, I trust this folder"))
        XCTAssertFalse(ClaudeCLIUsageParser.isCompleteScreen("Claude Code v2.1.347\n❯ /usage"))
    }

    // MARK: - Pseudo-terminal runner

    func testRunnerGivesTheChildATerminalAndCapturesItsOutput() throws {
        let script = try makeScript("""
        #!/bin/sh
        if [ -t 0 ] && [ -t 1 ]; then echo "tty=yes"; else echo "tty=no"; fi
        pwd
        """)
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path

        let result = PseudoTerminalRunner.run(
            executable: script,
            arguments: [],
            workingDirectory: dir,
            timeout: 10,
            isComplete: { _ in false }
        )

        let screen = TerminalScreen.render(result.output)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(screen.contains("tty=yes"), screen)
        XCTAssertTrue(screen.contains(dir), screen)
    }

    func testRunnerStopsALongRunningChildOnceOutputIsComplete() throws {
        let script = try makeScript("""
        #!/bin/sh
        echo "ready"
        sleep 30
        """)

        let start = Date()
        let result = PseudoTerminalRunner.run(
            executable: script,
            arguments: [],
            workingDirectory: nil,
            timeout: 20,
            isComplete: { $0.contains("ready") }
        )

        XCTAssertTrue(result.output.contains("ready"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "the interactive CLI never exits on its own")
    }

    func testRunnerTimesOut() throws {
        let script = try makeScript("""
        #!/bin/sh
        sleep 30
        """)

        let start = Date()
        _ = PseudoTerminalRunner.run(
            executable: script, arguments: [], workingDirectory: nil, timeout: 1, isComplete: { _ in false }
        )
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    // MARK: - Setup command

    func testProbeSetupCommandOpensClaudeInTheProbeFolder() {
        let command = ClaudeAuthLauncher.probeSetupCommand(directory: "/Users/me/Library/Application Support/X's probe")
        XCTAssertEqual(command, "cd '/Users/me/Library/Application Support/X'\\''s probe' && claude")
    }

    private func makeScript(_ body: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pty-\(UUID().uuidString).sh")
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }
}
