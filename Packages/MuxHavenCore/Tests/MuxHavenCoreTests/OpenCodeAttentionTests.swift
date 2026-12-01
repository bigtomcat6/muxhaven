import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeAttentionTests {
    @Test func requestIdentityIncludesOwnerAndKind() {
        let bridge = UUID()
        let a = OpenCodeAttentionKey(bridgeID: bridge, kind: .permission, requestID: "req", sessionID: .init("ses-a"))
        let b = OpenCodeAttentionKey(bridgeID: bridge, kind: .permission, requestID: "req", sessionID: .init("ses-b"))
        #expect(Set([a, b]).count == 2)
    }
    @Test func oldestUsesAdmissionOrderForEqualTimes() {
        let bridge = UUID(), time = Date(timeIntervalSince1970: 10)
        let a = OpenCodeAttentionTarget(key: .init(bridgeID: bridge, kind: .form, requestID: "a", sessionID: .init("ses-a")), rootSessionID: .init("ses-a"), firstObservedAt: time, admissionOrder: 1)
        let b = OpenCodeAttentionTarget(key: .init(bridgeID: bridge, kind: .form, requestID: "b", sessionID: .init("ses-b")), rootSessionID: .init("ses-b"), firstObservedAt: time, admissionOrder: 2)
        let state = OpenCodeAttentionState(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true, targets: [b, a])
        #expect(state.oldest == a)
    }
}
