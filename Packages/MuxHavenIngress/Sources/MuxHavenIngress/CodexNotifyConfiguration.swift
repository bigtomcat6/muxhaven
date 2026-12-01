import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A read-only, fail-closed view of the top-level Codex notify command.
/// Missing files/keys are absent; empty arrays remain distinct from absence.
public enum CodexNotifyConfiguration: Equatable, Sendable {
    case absent
    case arguments([String])
    case unreadable

    /// Accepts only an explicit location; never discovers or writes global configuration.
    /// Supported TOML: single-line basic/literal strings, multiline arrays, booleans,
    /// decimal integers, comments and ordinary/array table headers (including dotted/quoted keys).
    /// Multiline strings, dotted assignments, inline tables, floats and dates
    /// are deliberately unreadable, even if an earlier notify was understood.
    /// Limits: 1 MiB UTF-8 file, 32 table components and 16 value levels. Files must
    /// be owned by this user, single-link and not group/world writable. Like the
    /// capture kit, nonempty notify entries without NUL are required; [] is valid.
    public static func read(from fileURL: URL) -> Self {
        do {
            guard let data = try configBytes(fileURL) else { return .absent }
            guard let text = String(data: data, encoding: .utf8) else { return .unreadable }
            var parser = NotifyTOML(text)
            return try parser.parse()
        } catch { return .unreadable }
    }
}

private enum NotifyReadError: Error { case rejected }

private func configBytes(_ url: URL) throws -> Data? {
    guard url.isFileURL, url.path.hasPrefix("/"), !url.path.utf8.contains(0),
          !url.absoluteString.lowercased().contains("%00") else { throw NotifyReadError.rejected }
    var parts = url.pathComponents.filter { $0 != "/" }
    guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { throw NotifyReadError.rejected }
    #if canImport(Darwin)
    // macOS system aliases only; all user-controlled components remain no-follow.
    if parts.first == "var" || parts.first == "tmp" { parts.insert("private", at: 0) }
    #endif
    var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw NotifyReadError.rejected }
    defer { close(directory) }
    for part in parts.dropLast() {
        let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else {
            if errno == ENOENT { return nil }
            throw NotifyReadError.rejected
        }
        close(directory)
        directory = next
    }
    let file = openat(directory, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else {
        if errno == ENOENT { return nil }
        throw NotifyReadError.rejected
    }
    defer { close(file) }
    let limit = 1_048_576
    var before = stat()
    guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
          before.st_nlink == 1, before.st_uid == geteuid(), before.st_mode & 0o022 == 0,
          before.st_size >= 0, before.st_size <= limit else { throw NotifyReadError.rejected }
    var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
    while data.count <= limit {
        let count = read(file, &buffer, min(buffer.count, limit + 1 - data.count))
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw NotifyReadError.rejected }
        if count == 0 { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    var after = stat()
    guard data.count <= limit, data.count == before.st_size, fstat(file, &after) == 0,
          before.st_size == after.st_size, before.st_mode == after.st_mode,
          before.st_nlink == after.st_nlink, before.st_uid == after.st_uid else { throw NotifyReadError.rejected }
    #if canImport(Darwin)
    guard before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
          before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw NotifyReadError.rejected }
    #else
    guard before.st_mtim.tv_sec == after.st_mtim.tv_sec, before.st_mtim.tv_nsec == after.st_mtim.tv_nsec,
          before.st_ctim.tv_sec == after.st_ctim.tv_sec, before.st_ctim.tv_nsec == after.st_ctim.tv_nsec else { throw NotifyReadError.rejected }
    #endif
    return data
}

private struct NotifyTOML {
    private indirect enum Value {
        case string(String), array([Value]), scalar
    }

    private final class Table {
        enum Entry {
            case value, table(Table), array(Table)
        }

        // TOML keys compare decoded bytes, not Swift's canonical Unicode equivalence.
        var entries: [Data: Entry] = [:]
        var explicitlyDefined = false

        func define(path: [String], isArray: Bool) throws -> Table {
            var parent = self
            for component in path.dropLast() {
                let key = Data(component.utf8)
                if let entry = parent.entries[key] {
                    switch entry {
                    case .table(let child), .array(let child): parent = child
                    case .value: throw NotifyReadError.rejected
                    }
                } else {
                    let child = Table()
                    parent.entries[key] = .table(child)
                    parent = child
                }
            }
            guard let name = path.last else { throw NotifyReadError.rejected }
            let key = Data(name.utf8)
            let table: Table
            if isArray {
                if let entry = parent.entries[key] {
                    guard case .array = entry else { throw NotifyReadError.rejected }
                }
                // Later headers can address only the most recent array element.
                table = Table()
                parent.entries[key] = .array(table)
            } else if let entry = parent.entries[key] {
                guard case .table(let existing) = entry, !existing.explicitlyDefined else {
                    throw NotifyReadError.rejected
                }
                table = existing
            } else {
                table = Table()
                parent.entries[key] = .table(table)
            }
            table.explicitlyDefined = true
            return table
        }
    }

    private let scalars: [Unicode.Scalar]
    private var position = 0
    private var current: Unicode.Scalar? { position < scalars.count ? scalars[position] : nil }

    init(_ text: String) {
        scalars = Array(text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars)
    }

    mutating func parse() throws -> CodexNotifyConfiguration {
        guard scalars.allSatisfy({ $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7f) }) else {
            throw NotifyReadError.rejected
        }
        let root = Table()
        var table = root
        var result = CodexNotifyConfiguration.absent
        skipTrivia(multiline: true)
        while current != nil {
            if take("[") {
                let isArray = take("[")
                var path = [try key()]
                spaces()
                while take(".") {
                    guard path.count < 32 else { throw NotifyReadError.rejected }
                    path.append(try key()); spaces()
                }
                guard take("]"), !isArray || take("]"), path.first != "notify" else { throw NotifyReadError.rejected }
                table = try root.define(path: path, isArray: isArray)
            } else {
                let name = try key()
                spaces()
                guard take("=") else { throw NotifyReadError.rejected }
                spaces()
                let value = try value(depth: 0)
                let key = Data(name.utf8)
                guard case nil = table.entries[key] else { throw NotifyReadError.rejected }
                table.entries[key] = .value
                if table === root && name == "notify" {
                    guard case let .array(items) = value else { throw NotifyReadError.rejected }
                    var arguments: [String] = []
                    for item in items {
                        guard case let .string(argument) = item, !argument.isEmpty, !argument.utf8.contains(0) else {
                            throw NotifyReadError.rejected
                        }
                        arguments.append(argument)
                    }
                    result = .arguments(arguments)
                }
            }
            skipTrivia(multiline: false)
            guard current == nil || take("\n") else { throw NotifyReadError.rejected }
            skipTrivia(multiline: true)
        }
        return result
    }

    private mutating func take(_ scalar: Unicode.Scalar) -> Bool {
        guard current == scalar else { return false }
        position += 1
        return true
    }

    private mutating func spaces() {
        while current == " " || current == "\t" { position += 1 }
    }

    private mutating func skipTrivia(multiline: Bool) {
        while true {
            spaces()
            if take("#") { while current != nil && current != "\n" { position += 1 } }
            if multiline && take("\n") { continue }
            return
        }
    }

    private mutating func key() throws -> String {
        spaces()
        if current == "\"" || current == "'" { return try string() }
        let start = position
        while let c = current, (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122)
                || (c.value >= 48 && c.value <= 57) || c == "_" || c == "-" { position += 1 }
        guard position > start else { throw NotifyReadError.rejected }
        return String(String.UnicodeScalarView(scalars[start..<position]))
    }

    private mutating func string() throws -> String {
        let quote = current!
        position += 1
        // Reject triple quotes rather than accidentally scanning their contents as assignments.
        guard !(current == quote && position + 1 < scalars.count && scalars[position + 1] == quote) else {
            throw NotifyReadError.rejected
        }
        var result = String.UnicodeScalarView()
        while let c = current {
            position += 1
            if c == quote { return String(result) }
            guard c != "\n" else { throw NotifyReadError.rejected }
            if c != "\\" || quote == "'" { result.append(c); continue }
            guard let escape = current else { throw NotifyReadError.rejected }
            position += 1
            switch escape {
            case "b": result.append("\u{8}")
            case "t": result.append("\t")
            case "n": result.append("\n")
            case "f": result.append("\u{c}")
            case "r": result.append("\r")
            case "\"", "\\": result.append(escape)
            case "u", "U":
                let count = escape == "u" ? 4 : 8
                guard position + count <= scalars.count else { throw NotifyReadError.rejected }
                let digits = scalars[position..<(position + count)]
                guard digits.allSatisfy({ "0123456789abcdefABCDEF".unicodeScalars.contains($0) }),
                      let value = UInt32(String(String.UnicodeScalarView(digits)), radix: 16),
                      let decoded = Unicode.Scalar(value) else { throw NotifyReadError.rejected }
                result.append(decoded)
                position += count
            default: throw NotifyReadError.rejected
            }
        }
        throw NotifyReadError.rejected
    }

    private mutating func value(depth: Int) throws -> Value {
        guard depth < 16 else { throw NotifyReadError.rejected }
        if current == "\"" || current == "'" { return .string(try string()) }
        if take("[") {
            var items: [Value] = []
            skipTrivia(multiline: true)
            if take("]") { return .array(items) }
            while true {
                items.append(try value(depth: depth + 1))
                skipTrivia(multiline: true)
                if take("]") { return .array(items) }
                guard take(",") else { throw NotifyReadError.rejected }
                skipTrivia(multiline: true)
                if take("]") { return .array(items) }
            }
        }
        let start = position
        while let c = current, !" \t\n#,]".unicodeScalars.contains(c) { position += 1 }
        let token = String(String.UnicodeScalarView(scalars[start..<position]))
        if token == "true" || token == "false" { return .scalar }
        guard token.range(of: #"^[+-]?(0|[1-9](_?[0-9])*)$"#, options: .regularExpression) != nil,
              Int64(token.replacingOccurrences(of: "_", with: "")) != nil else { throw NotifyReadError.rejected }
        return .scalar
    }
}
