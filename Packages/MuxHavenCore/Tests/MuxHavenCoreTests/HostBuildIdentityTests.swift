import Foundation
import MuxHavenCore
import Testing

struct HostBuildIdentityTests {
    @Test func keyRequiresExactly64LowercaseHexadecimalBytes() throws {
        let value = String(repeating: "abcdef0123456789", count: 4)
        let key = try HostBuildKey(rawValue: value)
        #expect(key.rawValue == value)

        for invalid in [String(value.dropLast()), value + "0", value.uppercased(), "", "g" + String(value.dropFirst())] {
            #expect(throws: HostBuildIdentityError.self) { try HostBuildKey(rawValue: invalid) }
        }
    }

    @Test func identityRoundTripsThroughCodable() throws {
        let key = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
        let identity = HostBuildIdentity(key: key, inputsSchema: 1)
        let decoded = try JSONDecoder().decode(HostBuildIdentity.self, from: JSONEncoder().encode(identity))
        #expect(decoded == identity)
        #expect(decoded.key == key)
        #expect(decoded.inputsSchema == 1)
    }

    @Test func malformedIdentityJSONThrows() {
        let data = Data(#"{"key":"not-a-key","inputsSchema":1}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(HostBuildIdentity.self, from: data) }
        let wrongType = Data(#"{"key":17,"inputsSchema":1}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(HostBuildIdentity.self, from: wrongType) }
    }
}
