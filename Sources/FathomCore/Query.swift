import Foundation

public struct QueryError: Error, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum Comparison: Equatable, Sendable { case eq, lt, le, gt, ge, range }

/// Parsed query. `.all` matches everything (empty query).
public indirect enum QueryNode: Equatable {
    case all
    case and([QueryNode])
    case or([QueryNode])
    case not(QueryNode)
    case text(TextTerm)
    case ext(Set<String>)
    case size(Comparison, Int64, Int64)       // lower, upper (inclusive) for .range
    case modified(Comparison, Int64, Int64)   // unix seconds; ranges are [lo, hi)
    case kind(isFolder: Bool)
    case parent(String)                       // direct children of folder
    case inFolder(String)                     // anywhere below folder
}

public struct TextTerm: Equatable {
    public var pattern: String
    public var matchPath = false
    public var caseSensitive = false
    public var wholeName = false
    public var regex = false
    public var onlyFiles = false
    public var onlyFolders = false
    public var hasWildcards: Bool { !regex && (pattern.contains("*") || pattern.contains("?")) }
}

/// Parser for a documented subset of Everything's search syntax.
///
/// Grammar (OR binds tighter than AND, as in Everything):
///   query  := and
///   and    := or (WS or)*
///   or     := unary ('|' unary)*
///   unary  := '!' unary | '<' and '>' | term
///   term   := modifier* (filter | text)
public struct QueryParser {
    public init() {}

    public static let modifiers: Set<String> = ["case", "nocase", "wfn", "wholefilename", "nowfn", "path", "nopath", "regex", "file", "files", "folder", "folders", "dir"]

    /// Type macros mapping to extension lists (Everything-style names).
    public static let macros: [String: [String]] = [
        "audio": ["aac", "aif", "aiff", "alac", "flac", "m4a", "mp3", "ogg", "opus", "wav", "wma"],
        "video": ["avi", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "webm", "wmv"],
        "pic":   ["bmp", "gif", "heic", "heif", "ico", "jpeg", "jpg", "png", "psd", "raw", "svg", "tif", "tiff", "webp", "cr2", "nef", "dng"],
        "doc":   ["doc", "docx", "key", "md", "numbers", "odt", "pages", "pdf", "ppt", "pptx", "rtf", "txt", "xls", "xlsx", "csv"],
        "zip":   ["7z", "bz2", "dmg", "gz", "rar", "tar", "tgz", "xz", "zip", "zst"],
        "exe":   ["app", "command", "sh", "pkg", "dylib", "tool"],
    ]

    public func parse(_ input: String) throws -> QueryNode {
        var lex = Lexer(Array(input))
        let tokens = try lex.tokens()
        var p = Parser(tokens: tokens, now: Date())
        let node = try p.parseAnd()
        if p.pos < tokens.count {
            if case .close = tokens[p.pos] { throw QueryError("Unmatched '>' — groups are written <a | b>") }
            throw QueryError("Unexpected input")
        }
        return node
    }

    // MARK: Lexer

    enum Token: Equatable { case word(String), or, not, open, close }

    struct Lexer {
        let c: [Character]; var i = 0
        init(_ c: [Character]) { self.c = c }
        mutating func tokens() throws -> [Token] {
            var out: [Token] = []
            while i < c.count {
                let ch = c[i]
                if ch.isWhitespace { i += 1; continue }
                if ch == "|" { out.append(.or); i += 1; continue }
                if ch == "!" { out.append(.not); i += 1; continue }
                if ch == "<" { out.append(.open); i += 1; continue }
                if ch == ">" { out.append(.close); i += 1; continue }
                out.append(.word(try word()))
            }
            return out
        }
        /// Reads one term. Quotes group spaces and operators literally. Inside a
        /// filter value (after ':'), '<' and '>' are comparison operators.
        mutating func word() throws -> String {
            var s = ""; var inFilter = false
            while i < c.count {
                let ch = c[i]
                if ch == "\"" {
                    i += 1
                    var closed = false
                    while i < c.count { if c[i] == "\"" { closed = true; i += 1; break }; s.append(c[i]); i += 1 }
                    if !closed { throw QueryError("Missing closing quote") }
                    continue
                }
                if ch.isWhitespace || ch == "|" { break }
                // '<'/'>' are comparison operators only directly after "key:".
                if ch == ">" || ch == "<" {
                    guard inFilter, let last = s.last, ":<>=".contains(last) else { break }
                }
                if ch == ":" { inFilter = true }
                s.append(ch); i += 1
            }
            return s
        }
    }

    // MARK: Parser

    struct Parser {
        let tokens: [Token]; var pos = 0
        let now: Date

        init(tokens: [Token], now: Date) { self.tokens = tokens; self.now = now }

        mutating func parseAnd() throws -> QueryNode {
            var parts: [QueryNode] = []
            while pos < tokens.count {
                if case .close = tokens[pos] { break }
                if case .or = tokens[pos] { throw QueryError("'|' needs a term on both sides") }
                parts.append(try parseOr())
            }
            if parts.isEmpty { return .all }
            return parts.count == 1 ? parts[0] : .and(parts)
        }

        mutating func parseOr() throws -> QueryNode {
            var parts = [try parseUnary()]
            while pos < tokens.count, case .or = tokens[pos] {
                pos += 1
                guard pos < tokens.count else { throw QueryError("'|' needs a term on both sides") }
                parts.append(try parseUnary())
            }
            return parts.count == 1 ? parts[0] : .or(parts)
        }

        mutating func parseUnary() throws -> QueryNode {
            guard pos < tokens.count else { throw QueryError("Expected a search term") }
            switch tokens[pos] {
            case .not:
                pos += 1
                guard pos < tokens.count else { throw QueryError("'!' must be followed by a term") }
                return .not(try parseUnary())
            case .open:
                pos += 1
                let inner = try parseAnd()
                guard pos < tokens.count, case .close = tokens[pos] else { throw QueryError("Missing '>' to close group") }
                pos += 1
                return inner
            case .close: throw QueryError("Unmatched '>'")
            case .or: throw QueryError("'|' needs a term on both sides")
            case .word(let w):
                pos += 1
                return try parseTerm(w)
            }
        }

        func parseTerm(_ raw: String) throws -> QueryNode {
            var term = TextTerm(pattern: "")
            var rest = Substring(raw)
            // Strip leading modifiers like case:wfn:path:
            while let colon = rest.firstIndex(of: ":") {
                let key = rest[..<colon].lowercased()
                let value = rest[rest.index(after: colon)...]
                if QueryParser.modifiers.contains(key) {
                    switch key {
                    case "case": term.caseSensitive = true
                    case "nocase": term.caseSensitive = false
                    case "wfn", "wholefilename": term.wholeName = true
                    case "nowfn": term.wholeName = false
                    case "path": term.matchPath = true
                    case "nopath": term.matchPath = false
                    case "regex": term.regex = true
                    case "file", "files": term.onlyFiles = true
                    case "folder", "folders", "dir": term.onlyFolders = true
                    default: break
                    }
                    rest = value
                    if term.regex { break }    // regex body may contain ':'
                    continue
                }
                if let f = try filter(key, String(value)) {
                    return wrap(f, term)
                }
                break   // unknown "x:y" is plain text, like Everything
            }
            term.pattern = String(rest)
            if term.pattern.isEmpty {
                if term.regex { throw QueryError("regex: needs a pattern") }
                if term.onlyFiles { return .kind(isFolder: false) }
                if term.onlyFolders { return .kind(isFolder: true) }
                return .all
            }
            if term.regex {
                guard term.pattern.count <= 512 else { throw QueryError("Regex is too long (max 512 characters)") }
                do { _ = try NSRegularExpression(pattern: term.pattern) }
                catch { throw QueryError("Invalid regex: \(term.pattern)") }
            }
            if term.pattern.contains("/") { term.matchPath = true }
            return wrap(.text(term), term)
        }

        func wrap(_ n: QueryNode, _ t: TextTerm) -> QueryNode {
            if case .text = n { return n }   // kind restriction applied in matcher
            if t.onlyFiles { return .and([.kind(isFolder: false), n]) }
            if t.onlyFolders { return .and([.kind(isFolder: true), n]) }
            return n
        }

        func filter(_ key: String, _ value: String) throws -> QueryNode? {
            switch key {
            case "ext":
                let exts = value.split(separator: ";", omittingEmptySubsequences: false).map { FileIndex.fold(String($0).trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
                return .ext(Set(exts))
            case "size":
                return try parseSize(value)
            case "dm", "datemodified":
                return try parseDate(value)
            case "parent":
                guard !value.isEmpty else { throw QueryError("parent: needs a folder path") }
                return .parent(Indexer.normalize((value as NSString).expandingTildeInPath))
            case "infolder":
                guard !value.isEmpty else { throw QueryError("infolder: needs a folder path") }
                return .inFolder(Indexer.normalize((value as NSString).expandingTildeInPath))
            default:
                if let exts = QueryParser.macros[key] {
                    let ext = QueryNode.ext(Set(exts))
                    if value.isEmpty { return ext }
                    var t = TextTerm(pattern: value)
                    if value.contains("/") { t.matchPath = true }
                    return .and([ext, .text(t)])
                }
                return nil
            }
        }

        // MARK: values

        func splitOp(_ v: String) -> (Comparison, String) {
            for (p, op) in [("<=", Comparison.le), (">=", .ge), ("<", .lt), (">", .gt), ("=", .eq)] where v.hasPrefix(p) {
                return (op, String(v.dropFirst(p.count)))
            }
            return (.eq, v)
        }

        func parseSize(_ v: String) throws -> QueryNode {
            let kb: Int64 = 1024, mb = kb * 1024
            switch v.lowercased() {
            case "empty": return .size(.eq, 0, 0)
            case "tiny": return .size(.range, 0, 10 * kb)
            case "small": return .size(.range, 10 * kb + 1, 100 * kb)
            case "medium": return .size(.range, 100 * kb + 1, mb)
            case "large": return .size(.range, mb + 1, 16 * mb)
            case "huge": return .size(.range, 16 * mb + 1, 128 * mb)
            case "gigantic": return .size(.gt, 128 * mb, 0)
            default: break
            }
            if let r = v.range(of: "..") {
                let lo = try sizeValue(String(v[..<r.lowerBound])), hi = try sizeValue(String(v[r.upperBound...]))
                return .size(.range, lo, hi)
            }
            let (op, rest) = splitOp(v)
            return .size(op, try sizeValue(rest), 0)
        }

        func sizeValue(_ s: String) throws -> Int64 {
            let t = s.lowercased().trimmingCharacters(in: .whitespaces)
            let units: [(String, Int64)] = [("tb", 1 << 40), ("gb", 1 << 30), ("mb", 1 << 20), ("kb", 1 << 10), ("t", 1 << 40), ("g", 1 << 30), ("m", 1 << 20), ("k", 1 << 10), ("b", 1)]
            for (u, mult) in units where t.hasSuffix(u) {
                guard let n = Double(t.dropLast(u.count)), n >= 0 else { break }   // n >= 0 also rejects NaN
                let v = n * Double(mult)
                // 2^63 is the smallest Double that doesn't fit in Int64 (Double(Int64.max) rounds up to it).
                guard v.isFinite, v < 0x1p63 else { throw QueryError("Size '\(s)' is too large") }
                return Int64(v)
            }
            guard let n = Int64(t), n >= 0 else { throw QueryError("Invalid size '\(s)'. Examples: size:>10mb, size:1kb..2mb, size:large") }
            return n
        }

        func parseDate(_ v: String) throws -> QueryNode {
            if let r = v.range(of: "..") {
                let lo = try dateRange(String(v[..<r.lowerBound])), hi = try dateRange(String(v[r.upperBound...]))
                return .modified(.range, lo.0, hi.1)
            }
            let (op, rest) = splitOp(v)
            let (lo, hi) = try dateRange(rest)
            switch op {
            case .eq, .range: return .modified(.range, lo, hi)
            case .lt: return .modified(.lt, lo, 0)
            case .le: return .modified(.lt, hi, 0)
            case .gt: return .modified(.ge, hi, 0)
            case .ge: return .modified(.ge, lo, 0)
            }
        }

        /// Returns [start, end) unix seconds for a date keyword or literal.
        func dateRange(_ s: String) throws -> (Int64, Int64) {
            let cal = Calendar.current
            let t = s.lowercased()
            func span(_ comp: Calendar.Component, _ offset: Int = 0) -> (Int64, Int64) {
                let iv = cal.dateInterval(of: comp, for: cal.date(byAdding: comp, value: offset, to: now)!)!
                return (Int64(iv.start.timeIntervalSince1970), Int64(iv.end.timeIntervalSince1970))
            }
            switch t {
            case "today": return span(.day)
            case "yesterday": return span(.day, -1)
            case "thisweek": return span(.weekOfYear)
            case "lastweek": return span(.weekOfYear, -1)
            case "thismonth": return span(.month)
            case "lastmonth": return span(.month, -1)
            case "thisyear": return span(.year)
            case "lastyear": return span(.year, -1)
            default: break
            }
            if t.hasPrefix("last"), let n = Int(t.dropFirst(4).dropLast(4)), t.hasSuffix("days") {
                let start = cal.date(byAdding: .day, value: -n, to: cal.startOfDay(for: now))!
                return (Int64(start.timeIntervalSince1970), Int64(now.timeIntervalSince1970) + 1)
            }
            let parts = t.split(separator: "-").map { Int($0) }
            guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else {
                throw QueryError("Invalid date '\(s)'. Examples: dm:today, dm:2024-05, dm:>2024-01-01, dm:last7days")
            }
            var dc = DateComponents(); dc.year = parts[0]; dc.month = parts.count > 1 ? parts[1] : 1; dc.day = parts.count > 2 ? parts[2] : 1
            guard let y = dc.year, y > 1900, let start = cal.date(from: dc) else { throw QueryError("Invalid date '\(s)'") }
            let comp: Calendar.Component = parts.count == 1 ? .year : parts.count == 2 ? .month : .day
            let end = cal.date(byAdding: comp, value: 1, to: start)!
            return (Int64(start.timeIntervalSince1970), Int64(end.timeIntervalSince1970))
        }
    }
}
