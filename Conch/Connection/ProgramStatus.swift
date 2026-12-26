import Foundation

/// OSC 7501, the Program Status Protocol: a program prints an escape sequence to say
/// what it is doing, so the terminal can show it without parsing screen contents.
/// We watch the same bytes the terminal draws, so any build, deploy, or agent can
/// drive a tab indicator — no plugin per program.
///
///   ESC ] 7501 ; state=working:app=make:msg=... ST
///
/// The protocol is a published terminal convention, not a Superlogical API.
struct ProgramStatusRecord: Equatable {
    var state: String
    var kind: String?
    var app: String?
    var title: String?
    var message: String?
    var progress: String?
}

/// What a pane shows: the most urgent state across its records.
enum ProgramStatusSummary: Int, Comparable {
    case idle = 0
    case working = 1
    case done = 2
    case error = 3
    case blocked = 4

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    init(state: String) {
        switch state {
        case "working": self = .working
        case "done": self = .done
        case "error": self = .error
        case "blocked": self = .blocked
        default: self = .idle
        }
    }
}

/// Byte-level observer. Data still goes to the terminal untouched; malformed or
/// oversized reports are dropped whole, as the protocol requires.
struct ProgramStatusTracker {
    private(set) var records: [String: ProgramStatusRecord] = [:]

    private enum Scan { case ground, escape, osc, oscEscape }
    private var scan: Scan = .ground
    private var collected: [UInt8] = []

    /// One report is small; anything past this is not a status report.
    private static let limit = 8192

    var summary: ProgramStatusSummary? {
        guard !records.isEmpty else { return nil }
        return records.values.map { ProgramStatusSummary(state: $0.state) }.max()
    }

    mutating func reset() {
        records.removeAll()
        scan = .ground
        collected.removeAll()
    }

    mutating func consume(_ data: Data) {
        for byte in data {
            switch scan {
            case .ground:
                if byte == 0x1B { scan = .escape }
            case .escape:
                if byte == 0x5D { // ]
                    scan = .osc
                    collected.removeAll(keepingCapacity: true)
                } else {
                    scan = byte == 0x1B ? .escape : .ground
                }
            case .osc:
                if byte == 0x07 { // BEL
                    finish()
                } else if byte == 0x1B {
                    scan = .oscEscape
                } else if collected.count < Self.limit {
                    collected.append(byte)
                } else {
                    scan = .ground // oversized: discard
                    collected.removeAll(keepingCapacity: true)
                }
            case .oscEscape:
                if byte == 0x5C { // backslash
                    finish()
                } else {
                    // Not a terminator; the report is malformed as far as we care.
                    scan = .ground
                    collected.removeAll(keepingCapacity: true)
                }
            }
        }
    }

    private mutating func finish() {
        defer {
            scan = .ground
            collected.removeAll(keepingCapacity: true)
        }
        guard let text = String(bytes: collected, encoding: .utf8),
              text.hasPrefix("7501;") else { return }
        let body = String(text.dropFirst(5))
        guard body != "?" else { return } // feature detection
        apply(body)
    }

    private mutating func apply(_ body: String) {
        var pairs: [String: String] = [:]
        for pair in body.split(separator: ":", omittingEmptySubsequences: true) {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<eq].lowercased()
            let value = pair[pair.index(after: eq)...]
            guard !key.isEmpty, key.allSatisfy({ $0.isLowercaseASCIILetter }),
                  value.allSatisfy({ Self.isValueByte($0) }) else { continue }
            pairs[key] = String(value) // last wins
        }

        guard let state = pairs["state"],
              ["idle", "working", "done", "blocked", "error", "clear"].contains(state) else { return }

        let id = pairs["id"] ?? ""
        guard Self.validID(id) else { return }

        if state == "clear" {
            if id.isEmpty {
                records.removeAll()
            } else {
                records = records.filter { $0.key != id && !$0.key.hasPrefix(id + "/") }
            }
            return
        }

        records[id] = ProgramStatusRecord(
            state: state,
            kind: pairs["kind"],
            app: pairs["app"],
            title: Self.decode(pairs["title"]),
            message: Self.decode(pairs["msg"]),
            progress: pairs["progress"]
        )
    }

    private static func isValueByte(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || "_.,+/=-".contains(c))
    }

    private static func validID(_ id: String) -> Bool {
        if id.isEmpty { return true }
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        return segments.allSatisfy { segment in
            (1...32).contains(segment.count) &&
                segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.+-".contains($0)) }
        }
    }

    /// `msg` and `title` are standard base64 of one line of UTF-8.
    private static func decode(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        var padded = value
        while padded.count % 4 != 0 { padded.append("=") }
        guard let data = Data(base64Encoded: padded),
              let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) })
        else { return nil }
        return text
    }
}

private extension Character {
    var isLowercaseASCIILetter: Bool {
        guard let value = asciiValue else { return false }
        return (97...122).contains(value)
    }
}
