import Foundation

public enum QuickSwitchFilter: CaseIterable, Hashable, Sendable {
    case all, needsYou, working, ended
}

public struct QuickSwitchCandidate: Equatable, Sendable {
    public let id: TerminalSessionID
    public let recordID: UUID
    public let fields: [String]
    public let needsYou: Bool
    public let working: Bool
    public let ended: Bool

    public init(id: TerminalSessionID, recordID: UUID, fields: [String], needsYou: Bool, working: Bool, ended: Bool) {
        self.id = id; self.recordID = recordID; self.fields = fields
        self.needsYou = needsYou; self.working = working; self.ended = ended
    }
}

public enum QuickSwitchMatcher {
    public static func boundedQuery(_ query: String) -> String {
        String(query.unicodeScalars.prefix(256))
    }

    public static func matchTier(fields: [String], query: String) -> Int? {
        tier(fields: fields.map(fold), tokens: tokens(query))
    }

    public static func results(candidates: [QuickSwitchCandidate], query: String, filter: QuickSwitchFilter,
                               recentIDs: [UUID], limit: Int = 50) -> [TerminalSessionID] {
        let limit = max(0, min(50, limit))
        guard limit > 0 else { return [] }
        var recents: [UUID: Int] = [:]
        for id in recentIDs where recents[id] == nil {
            recents[id] = recents.count
            if recents.count == 20 { break }
        }
        let tokens = tokens(query)
        var seen = Set<TerminalSessionID>()
        let matched = candidates.compactMap { candidate -> (QuickSwitchCandidate, Int)? in
            guard seen.insert(candidate.id).inserted else { return nil }
            switch filter {
            case .all: break
            case .needsYou: guard candidate.needsYou else { return nil }
            case .working: guard candidate.working else { return nil }
            case .ended: guard candidate.ended else { return nil }
            }
            return tier(fields: candidate.fields.map(fold), tokens: tokens).map { (candidate, $0) }
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            let ar = recents[a.0.recordID] ?? Int.max, br = recents[b.0.recordID] ?? Int.max
            if ar != br { return ar < br }
            if a.0.recordID != b.0.recordID { return a.0.recordID.uuidString < b.0.recordID.uuidString }
            return a.0.id.rawValue.uuidString < b.0.id.rawValue.uuidString
        }
        return matched.prefix(limit).map { $0.0.id }
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func tokens(_ query: String) -> [String] {
        fold(boundedQuery(query)).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func tier(fields: [String], tokens: [String]) -> Int? {
        var worst = 0
        for token in tokens {
            var best: Int?
            for field in fields {
                let value: Int?
                if field == token { value = 0 }
                else if field.hasPrefix(token) { value = 1 }
                else if field.contains(token) { value = 2 }
                else {
                    var remaining = token.unicodeScalars.makeIterator()
                    var next = remaining.next()
                    for scalar in field.unicodeScalars where scalar == next {
                        next = remaining.next()
                        if next == nil { break }
                    }
                    value = next == nil ? 3 : nil
                }
                if let value { best = min(best ?? 3, value) }
                if best == 0 { break }
            }
            guard let best else { return nil }
            worst = max(worst, best)
        }
        return worst
    }
}
