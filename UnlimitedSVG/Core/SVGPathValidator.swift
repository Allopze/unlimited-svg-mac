import Foundation

/// A single normalized SVG path command and its exact parameter tuple.
public struct SVGPathCommand: Equatable, Sendable {
    public let letter: Character
    public let values: [Double]

    public init(letter: Character, values: [Double]) {
        self.letter = letter
        self.values = values
    }
}

/// The result of parsing, repairing, and normalizing an SVG path `d` string.
public struct SVGPathValidationResult: Equatable, Sendable {
    public let commands: [SVGPathCommand]
    public let normalized: String
    public let repairedIssues: Int

    public init(commands: [SVGPathCommand], normalized: String, repairedIssues: Int) {
        self.commands = commands
        self.normalized = normalized
        self.repairedIssues = repairedIssues
    }
}

/// Compliant SVG path data tokenizer, grammar repairer, and formatter.
public enum SVGPathValidator: Sendable {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Parses SVG path `d` data, drops malformed/truncated parameter tuples, splits multi-tuple
    /// commands cleanly, and formats the normalized path string.
    public static func parseAndNormalize(
        _ d: String,
        decimalPlaces: Int? = nil,
        minify: Bool = false
    ) -> SVGPathValidationResult {
        let scalars = Array(d.unicodeScalars)
        let count = scalars.count
        var index = 0

        var commands: [SVGPathCommand] = []
        var repairedIssues = 0
        var currentCommand: Character?
        var currentValues: [Double] = []
        var sawStrayBeforeCommand = false

        func flush(_ letter: Character, values: [Double]) {
            guard let arity = commandArity(letter) else { return }
            if arity == 0 {
                commands.append(SVGPathCommand(letter: letter, values: []))
                if !values.isEmpty {
                    repairedIssues += 1
                }
                return
            }
            let fullCount = (values.count / arity) * arity
            if fullCount == 0 {
                repairedIssues += 1
                return
            }
            if fullCount < values.count {
                repairedIssues += 1
            }
            var offset = 0
            var isFirst = true
            while offset < fullCount {
                let slice = Array(values[offset..<(offset + arity)])
                let emitted: Character
                if isFirst {
                    emitted = letter
                    isFirst = false
                } else if letter == "M" {
                    emitted = "L"
                } else if letter == "m" {
                    emitted = "l"
                } else {
                    emitted = letter
                }
                commands.append(SVGPathCommand(letter: emitted, values: slice))
                offset += arity
            }
        }

        while index < count {
            skipDelimiters(in: scalars, at: &index)
            guard index < count else { break }

            let scalar = scalars[index]
            let ch = Character(scalar)

            if commandArity(ch) != nil {
                if sawStrayBeforeCommand {
                    repairedIssues += 1
                    sawStrayBeforeCommand = false
                }
                if let active = currentCommand {
                    flush(active, values: currentValues)
                    currentValues.removeAll(keepingCapacity: true)
                }
                currentCommand = ch
                index += 1
                continue
            }

            if let active = currentCommand,
               (active == "A" || active == "a"),
               (currentValues.count % 7 == 3 || currentValues.count % 7 == 4) {
                if scalar == "0" || scalar == "1" {
                    currentValues.append(scalar == "0" ? 0.0 : 1.0)
                    index += 1
                    continue
                }
                // Invalid arc flag breaks alignment for this tuple; flush complete tuples and discard remainder until next command.
                let completeCount = (currentValues.count / 7) * 7
                if completeCount > 0 {
                    flush(active, values: Array(currentValues.prefix(completeCount)))
                }
                repairedIssues += 1
                currentValues.removeAll(keepingCapacity: true)
                currentCommand = nil
                if scanNumber(in: scalars, at: &index) == nil {
                    index += 1
                }
                continue
            }

            if let number = scanNumber(in: scalars, at: &index) {
                if let active = currentCommand {
                    if active == "Z" || active == "z" {
                        flush(active, values: [])
                        currentCommand = nil
                        sawStrayBeforeCommand = true
                    } else {
                        currentValues.append(number)
                    }
                } else {
                    sawStrayBeforeCommand = true
                }
                continue
            }

            repairedIssues += 1
            index += 1
        }

        if sawStrayBeforeCommand {
            repairedIssues += 1
        }
        if let active = currentCommand {
            flush(active, values: currentValues)
        }

        let normalized = serialize(commands, decimalPlaces: decimalPlaces, minify: minify)
        return SVGPathValidationResult(commands: commands, normalized: normalized, repairedIssues: repairedIssues)
    }

    /// Parses a comma/whitespace-separated SVG numeric list (used for `points`, etc.).
    static func parseNumericList(_ text: String) -> [Double] {
        let scalars = Array(text.unicodeScalars)
        let count = scalars.count
        var index = 0
        var numbers: [Double] = []
        while index < count {
            skipDelimiters(in: scalars, at: &index)
            guard index < count else { break }
            if let value = scanNumber(in: scalars, at: &index) {
                numbers.append(value)
            } else {
                index += 1
            }
        }
        return numbers
    }

    static func formatNumber(_ value: Double, decimalPlaces: Int?, minify: Bool) -> String {
        guard value.isFinite else { return "0" }
        let formatted: String
        if let decimalPlaces, abs(value) < 1e15 {
            let dp = min(4, max(0, decimalPlaces))
            let factor = pow(10.0, Double(dp))
            var rounded = (value * factor).rounded() / factor
            if rounded == 0 { rounded = 0 }
            formatted = String(format: "%.\(dp)f", locale: posixLocale, rounded)
        } else {
            let clean = value == 0 ? 0.0 : value
            formatted = String(clean)
        }
        var result = stripTrailingDecimalZeros(formatted)
        if result == "-0" { result = "0" }
        if minify {
            if result.hasPrefix("0.") {
                result.removeFirst()
            } else if result.hasPrefix("-0.") {
                result.remove(at: result.index(after: result.startIndex))
            }
        }
        return result
    }

    private static func serialize(
        _ commands: [SVGPathCommand],
        decimalPlaces: Int?,
        minify: Bool
    ) -> String {
        guard !commands.isEmpty else { return "" }
        if !minify {
            return commands.map { command in
                guard !command.values.isEmpty else { return String(command.letter) }
                let formattedArgs = command.values.map {
                    formatNumber($0, decimalPlaces: decimalPlaces, minify: false)
                }
                return ([String(command.letter)] + formattedArgs).joined(separator: " ")
            }.joined(separator: " ")
        }

        var output = ""
        for command in commands {
            output.append(command.letter)
            let isArc = command.letter == "A" || command.letter == "a"
            var previousArg: String?
            for (index, value) in command.values.enumerated() {
                let formatted: String
                if isArc && (index == 3 || index == 4) {
                    formatted = value != 0 ? "1" : "0"
                } else {
                    formatted = formatNumber(value, decimalPlaces: decimalPlaces, minify: true)
                }
                if let prev = previousArg {
                    let prevWasArcFlag = isArc && (index - 1 == 3 || index - 1 == 4)
                    let startsWithMinus = formatted.hasPrefix("-")
                    let startsWithUnambiguousDot = formatted.hasPrefix(".") && prev.contains(".")
                    if !prevWasArcFlag && !startsWithMinus && !startsWithUnambiguousDot {
                        output.append(" ")
                    }
                }
                output.append(formatted)
                previousArg = formatted
            }
        }
        return output
    }

    private static func stripTrailingDecimalZeros(_ text: String) -> String {
        guard !text.contains("e") && !text.contains("E") && text.contains(".") else {
            return text
        }
        var trimmed = text
        while trimmed.last == "0" {
            trimmed.removeLast()
        }
        if trimmed.last == "." {
            trimmed.removeLast()
        }
        return trimmed
    }

    private static func commandArity(_ letter: Character) -> Int? {
        switch letter {
        case "M", "m", "L", "l", "T", "t": 2
        case "H", "h", "V", "v": 1
        case "C", "c": 6
        case "S", "s", "Q", "q": 4
        case "A", "a": 7
        case "Z", "z": 0
        default: nil
        }
    }

    private static func skipDelimiters(in scalars: [Unicode.Scalar], at index: inout Int) {
        while index < scalars.count {
            let s = scalars[index]
            if s == "," || isWhitespace(s) {
                index += 1
            } else {
                break
            }
        }
    }

    private static func scanNumber(in scalars: [Unicode.Scalar], at index: inout Int) -> Double? {
        let count = scalars.count
        let start = index
        guard start < count else { return nil }

        if scalars[index] == "+" || scalars[index] == "-" {
            index += 1
        }

        var intDigits = 0
        while index < count && isDigit(scalars[index]) {
            intDigits += 1
            index += 1
        }

        if index < count && scalars[index] == "." {
            if intDigits == 0 && (index + 1 >= count || !isDigit(scalars[index + 1])) {
                index = start
                return nil
            }
            index += 1
            while index < count && isDigit(scalars[index]) {
                index += 1
            }
        } else if intDigits == 0 {
            index = start
            return nil
        }

        if index < count && (scalars[index] == "e" || scalars[index] == "E") {
            var expIndex = index + 1
            if expIndex < count && (scalars[expIndex] == "+" || scalars[expIndex] == "-") {
                expIndex += 1
            }
            if expIndex < count && isDigit(scalars[expIndex]) {
                index = expIndex
                while index < count && isDigit(scalars[index]) {
                    index += 1
                }
            }
        }

        let token = String(String.UnicodeScalarView(scalars[start..<index]))
        guard let value = Double(token), value.isFinite else {
            return nil
        }
        return value
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar >= "0" && scalar <= "9"
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar.properties.isWhitespace
    }
}
