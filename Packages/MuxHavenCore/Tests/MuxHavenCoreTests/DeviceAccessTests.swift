import Foundation
import Testing
@testable import MuxHavenCore

@Suite("Device access contracts")
struct DeviceAccessTests {
    @Test func rejectsInvalidEndpointAndPin() throws {
        for address in ["0.0.0.0", "255.255.255.255", "224.1.2.3", "239.255.255.255", "localhost", "mac.local", "127.1", "192.168.1.256", "192.168.01.2", " 192.168.1.2", "::", "ff02::1", "1::2::3", "fe80::1%en0", "::ffff:0.0.0.0", "::ffff:224.1.2.3", "12345::1", "1:2:3:4:5:6:7:8:9"] {
            #expect(throws: (any Error).self) { try LANEndpoint(address: address, port: 9000, scope: nil) }
        }
        #expect(throws: (any Error).self) { try LANEndpoint(address: "192.168.1.2", port: 0, scope: nil) }
        #expect(throws: (any Error).self) { try LANEndpoint(address: "fe80::1", port: 9000, scope: nil) }
        #expect(throws: (any Error).self) { try LANEndpoint(address: "192.168.1.2", port: 9000, scope: "en0") }
        for count in [0, 31, 33] {
            #expect(throws: (any Error).self) { try DeviceID(spkiSHA256: Data(repeating: 0, count: count)) }
        }
        for address in ["192.168.1.2", "10.0.0.1", "127.0.0.1", "2001:db8::1", "fd12::abcd", "::1", "::ffff:192.168.1.2", "1:2:3:4:5:6:7:8"] {
            _ = try LANEndpoint(address: address, port: 65_535, scope: nil)
        }
    }

    @Test func keepsIdentityAcrossAddressChanges() throws {
        let pin = try DeviceID(spkiSHA256: Data(repeating: 3, count: 32))
        let first = try LANEndpoint(address: "192.168.1.2", port: 9000, scope: nil)
        let second = try LANEndpoint(address: "10.0.0.5", port: 9001, scope: nil)
        let host = UUID()
        let saved = try SavedDevice(deviceID: pin, confirmedHostID: host, label: "Office Mac", endpoint: first, state: .paired)
        let updated = try saved.updatingEndpoint(second)
        #expect(saved.id == updated.id)
        #expect(updated.confirmedHostID == host)
        #expect(updated.state == .paired)
        #expect(updated.endpoint == second)
        #expect(throws: (any Error).self) {
            try SavedDevice(deviceID: pin, confirmedHostID: nil, label: String(repeating: "界", count: 86), endpoint: first, state: .pending)
        }
        _ = try SavedDevice(deviceID: pin, confirmedHostID: nil, label: String(repeating: "a", count: 256), endpoint: first, state: .pending)
    }

    @Test func requiresConnectingMacScope() throws {
        let invitationEndpoint = try LANEndpoint(address: "fe80::1", port: 9000, scope: "en7")
        #expect(throws: (any Error).self) { try invitationEndpoint.connectingEndpoint(localScope: nil) }
        let local = try invitationEndpoint.connectingEndpoint(localScope: "en0")
        #expect(local.scope == "en0")
        #expect(local.address == "fe80::1")
        for scope in ["", " en0", "en0%1", "en0/other", "0"] {
            #expect(throws: (any Error).self) { try LANEndpoint(address: "fe80::abcd", port: 9000, scope: scope) }
        }
        _ = try LANEndpoint(address: "febf::1", port: 9000, scope: "4")
        _ = try LANEndpoint(address: "fec0::1", port: 9000, scope: nil)
    }

    @Test func invitationAndDecodedValuesEnforceBounds() throws {
        let pin = try DeviceID(spkiSHA256: Data(repeating: 1, count: 32))
        let endpoint = try LANEndpoint(address: "10.0.0.1", port: 9000, scope: nil)
        let invitation = try PairingInvitation(deviceID: pin, pairingEndpoint: endpoint, serviceEndpoint: endpoint, secret: Data(repeating: 7, count: 32))
        #expect(try JSONDecoder().decode(PairingInvitation.self, from: JSONEncoder().encode(invitation)) == invitation)
        #expect(throws: (any Error).self) {
            try PairingInvitation(deviceID: pin, pairingEndpoint: endpoint, serviceEndpoint: endpoint, secret: Data(repeating: 0, count: 31))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(LANEndpoint.self, from: Data(#"{"address":"0.0.0.0","port":9000}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(DeviceID.self, from: Data(#"{"spkiSHA256":"AA=="}"#.utf8))
        }
    }
}
