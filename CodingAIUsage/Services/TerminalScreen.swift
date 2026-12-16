import Foundation

/// Renders raw terminal output into the text a terminal window would show.
///
/// Claude Code's interactive screen places each word with cursor escapes (`ESC[nG`) instead of
/// writing spaces, and redraws values in place as they refresh. Stripping the escapes therefore
/// glues words together ("Currentsession") and keeps stale digits; replaying the cursor movements
/// on a small grid yields the screen as the user would see it.
///
/// Deliberately minimal: cursor movement, line erasing, scrolling into scrollback. Colours, modes,
/// OSC/DCS strings and queries are consumed and ignored. Every scalar takes one column.
enum TerminalScreen {
    static func render(_ input: String, rows: Int = 100, columns: Int = 200) -> String {
        var grid = Grid(rows: max(rows, 1), columns: max(columns, 1))
        var scalars = Array(input.unicodeScalars)[...]

        while let scalar = scalars.popFirst() {
            switch scalar {
            case "\u{1B}":
                grid.handleEscape(&scalars)
            case "\r":
                grid.column = 0
            case "\n", "\u{0B}", "\u{0C}":
                // Newline mode, as the TTY's output translation (ONLCR) gives the real stream;
                // it also keeps plain `\n`-separated text rendering unchanged.
                grid.column = 0
                grid.lineFeed()
            case "\u{08}":
                grid.column = max(0, grid.column - 1)
            case "\t":
                grid.column = min(grid.columns - 1, (grid.column / 8 + 1) * 8)
            default:
                // Other C0 controls and DEL carry no glyph.
                if scalar.value < 0x20 || scalar.value == 0x7F { continue }
                grid.put(Character(scalar))
            }
        }

        return grid.text
    }
}

private struct Grid {
    let rows: Int
    let columns: Int
    var screen: [[Character]]
    var scrollback: [[Character]] = []
    var row = 0
    var column = 0
    var saved = (row: 0, column: 0)

    init(rows: Int, columns: Int) {
        self.rows = rows
        self.columns = columns
        screen = Array(repeating: [], count: rows)
    }

    var text: String {
        let lines = (scrollback + screen).map { line -> String in
            var string = String(line)
            while string.last == " " { string.removeLast() }
            return string
        }
        var trimmed = lines[...]
        while trimmed.last?.isEmpty == true { trimmed.removeLast() }
        return trimmed.joined(separator: "\n")
    }

    mutating func put(_ character: Character) {
        if column >= columns {
            column = 0
            lineFeed()
        }
        var line = screen[row]
        if line.count <= column {
            line.append(contentsOf: repeatElement(" ", count: column - line.count + 1))
        }
        line[column] = character
        screen[row] = line
        column += 1
    }

    mutating func lineFeed() {
        if row < rows - 1 {
            row += 1
        } else {
            scrollback.append(screen.removeFirst())
            screen.append([])
        }
    }

    mutating func handleEscape(_ scalars: inout ArraySlice<Unicode.Scalar>) {
        guard let next = scalars.popFirst() else { return }
        switch next {
        case "[":
            handleCSI(&scalars)
        case "]", "P", "_", "^", "X":
            // OSC / DCS / APC / PM / SOS: skip to BEL or ST (ESC \).
            while let scalar = scalars.popFirst() {
                if scalar == "\u{07}" { break }
                if scalar == "\u{1B}", scalars.first == "\\" {
                    scalars.removeFirst()
                    break
                }
            }
        case "(", ")", "*", "+", "#", "%":
            // Charset designation and similar: one more byte follows.
            _ = scalars.popFirst()
        case "7":
            saved = (row, column)
        case "8":
            (row, column) = saved
        case "D":
            lineFeed()
        case "E":
            column = 0
            lineFeed()
        case "M":
            row = max(0, row - 1)
        default:
            break
        }
    }

    mutating func handleCSI(_ scalars: inout ArraySlice<Unicode.Scalar>) {
        var parameters = ""
        var isPrivate = false
        var final: Unicode.Scalar?

        while let scalar = scalars.popFirst() {
            if (0x40...0x7E).contains(scalar.value) {
                final = scalar
                break
            }
            if "<=>?".unicodeScalars.contains(scalar) {
                isPrivate = true
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                // Malformed sequence: stop rather than swallow the following text.
                break
            } else {
                parameters.unicodeScalars.append(scalar)
            }
        }

        // Private sequences (`ESC[?25l`, `ESC[>0q`, …) set modes or query; none moves the cursor.
        guard let final, !isPrivate else { return }

        let values = parameters
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { Int($0.filter(\.isNumber)) }
        func value(_ index: Int, default fallback: Int = 1) -> Int {
            guard index < values.count, let parsed = values[index], parsed > 0 else { return fallback }
            return parsed
        }
        let first = value(0)

        switch final {
        case "A": row = max(0, row - first)
        case "B": row = min(rows - 1, row + first)
        case "C": column = min(columns - 1, column + first)
        case "D": column = max(0, column - first)
        case "E": row = min(rows - 1, row + first); column = 0
        case "F": row = max(0, row - first); column = 0
        case "G", "`": column = min(columns - 1, first - 1)
        case "d": row = min(rows - 1, first - 1)
        case "H", "f":
            row = min(rows - 1, value(0) - 1)
            column = min(columns - 1, value(1) - 1)
        case "K":
            eraseLine(mode: value(0, default: 0))
        case "J":
            eraseDisplay(mode: value(0, default: 0))
        case "S":
            for _ in 0..<first {
                scrollback.append(screen.removeFirst())
                screen.append([])
            }
        case "s": saved = (row, column)
        case "u": (row, column) = saved
        default:
            break
        }
    }

    mutating func eraseLine(mode: Int) {
        switch mode {
        case 0:
            if screen[row].count > column { screen[row].removeSubrange(column...) }
        case 1:
            let end = min(column + 1, screen[row].count)
            if end > 0 { screen[row].replaceSubrange(0..<end, with: repeatElement(" ", count: end)) }
        default:
            screen[row] = []
        }
    }

    mutating func eraseDisplay(mode: Int) {
        switch mode {
        case 0:
            eraseLine(mode: 0)
            for index in (row + 1)..<rows { screen[index] = [] }
        case 1:
            for index in 0..<row { screen[index] = [] }
            eraseLine(mode: 1)
        case 3:
            scrollback = []
            screen = Array(repeating: [], count: rows)
        default:
            screen = Array(repeating: [], count: rows)
        }
    }
}
