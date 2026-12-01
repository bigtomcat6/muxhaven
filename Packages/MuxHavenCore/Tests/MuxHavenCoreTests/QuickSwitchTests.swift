import Foundation
import Testing
@testable import MuxHavenCore

struct QuickSwitchTests {
    private func candidate(_ n: Int, _ fields: [String] = ["same"], needs: Bool = false,
                           working: Bool = false, ended: Bool = false) -> QuickSwitchCandidate {
        let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
        return QuickSwitchCandidate(id: TerminalSessionID(id), recordID: id, fields: fields,
                                    needsYou: needs, working: working, ended: ended)
    }

    private func results(_ values: [QuickSwitchCandidate], _ query: String = "", filter: QuickSwitchFilter = .all,
                         recents: [UUID] = [], limit: Int = 50) -> [TerminalSessionID] {
        QuickSwitchMatcher.results(candidates: values, query: query, filter: filter, recentIDs: recents, limit: limit)
    }

    @Test func exactPrefixSubstringSubsequenceOrder() {
        let exact = candidate(4, ["cat"]), prefix = candidate(3, ["catapult"])
        let substring = candidate(2, ["bobcat"]), subsequence = candidate(1, ["cobalt"])
        #expect(results([subsequence, substring, prefix, exact], "CaT") == [exact.id, prefix.id, substring.id, subsequence.id])
        #expect(QuickSwitchMatcher.matchTier(fields: ["dog"], query: "cat") == nil)
    }

    @Test func allTokensMustMatch() {
        let yes = candidate(2, ["alpha", "b r a n c h"]), no = candidate(1, ["alpha"])
        #expect(results([no, yes], "alpha branch") == [yes.id])
        #expect(QuickSwitchMatcher.matchTier(fields: yes.fields, query: "alpha branch") == 3)
    }

    @Test func chineseAndDiacriticsAreSearchable() {
        let value = candidate(1, ["杭州", "CAFÉ", "Équipe"])
        #expect(results([value], "杭州 cafe") == [value.id])
        #expect(QuickSwitchMatcher.matchTier(fields: value.fields, query: "equipe") == 0)
    }

    @Test func filtersUseProvidedTruth() {
        let falseWorking = candidate(1, ["Working"]), needs = candidate(2, needs: true)
        let working = candidate(3, working: true), ended = candidate(4, ended: true)
        let all = [falseWorking, needs, working, ended]
        #expect(results(all, filter: .working) == [working.id])
        #expect(results(all, filter: .needsYou) == [needs.id])
        #expect(results(all, filter: .ended) == [ended.id])
    }

    @Test func recentThenUUIDBreaksTies() {
        let a = candidate(1), b = candidate(2), c = candidate(3)
        #expect(results([b, c, a], "same", recents: [c.recordID]) == [c.id, a.id, b.id])
        #expect(results([c, a, b], "same", recents: [c.recordID]) == [c.id, a.id, b.id])
    }

    @Test func emptyQueryUsesRecents() {
        let a = candidate(1), b = candidate(2), c = candidate(3)
        #expect(results([a, b, c], " \n ", recents: [b.recordID, c.recordID]) == [b.id, c.id, a.id])
    }

    @Test func queryAndResultsAreBounded() {
        let query = String(repeating: "界", count: 256)
        let value = candidate(1, [query])
        #expect(results([value], query + "suffix") == results([value], query))
        #expect(results([value], query) == [value.id])
        let many = (1...100).map { candidate($0) }
        #expect(results(many, limit: 1_000).count == 50)
        #expect(results(many, limit: -1).isEmpty)
        #expect(results([value, value], query) == [value.id])
    }
}
