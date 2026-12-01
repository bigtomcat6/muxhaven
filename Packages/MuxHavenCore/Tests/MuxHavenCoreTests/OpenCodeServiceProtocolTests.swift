import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeServiceProtocolTests {
    private let host = UUID()
    private var launch: OpenCodeServiceLaunch { .init(terminalID: TerminalSessionID(), bridgeID: UUID()) }

    @Test(arguments: ["2.1.4", "2.2.0", "2.2.1", "2.2.5", "2.2.7", "2.2.99", "2.3.0", "2.3.99", "2.4.0", "2.4.99"])
    func roundTripEveryOperation(version: String) throws {
        let launch = launch
        let ticket = OpenCodeServiceTicket(hostGeneration: host, serviceGeneration: UUID(), leaseID: UUID(), launch: launch)
        let acquire = OpenCodeServiceAcquire(hostGeneration: host, launch: launch, authorization: UUID(),
            executablePath: "/synthetic/opencode", reportedVersion: version, workingDirectory: "/synthetic/project", environment: ["HOME": "/synthetic/home"])
        for operation in [OpenCodeServiceRequest.Operation.acquire(acquire), .awaitReady(ticket), .bind(ticket), .release(ticket), .cancel(UUID())] {
            let request = OpenCodeServiceRequest(id: UUID(), operation: operation)
            let framed = try OpenCodeServiceWire.encodeRequest(request)
            #expect(try OpenCodeServiceWire.decodeRequest(Data(framed.dropFirst(4))) == request)
            let header = framed.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            #expect(header == framed.count - 4)
        }
        let endpoint = OpenCodeServiceEndpoint(url: URL(string: "http://127.0.0.1:12345")!, password: "synthetic-private")
        for body in [OpenCodeServiceResponse.Body.reserved(ticket), .ready(ticket, endpoint.url), .bound(ticket, endpoint), .released, .failure(.cancelled)] {
            let response = OpenCodeServiceResponse(id: UUID(), body: body)
            #expect(try OpenCodeServiceWire.decodeResponse(Data(OpenCodeServiceWire.encodeResponse(response).dropFirst(4))) == response)
        }
    }

    @Test(arguments: ["1.19.4", "2.1.5", "2.2.5-beta", "2.2.5+build", "2.3.0-beta", "2.3.0+build",
                      "2.4.0-rc.1", "2.4.0+build.7", "2.5.0", "2.10.0"])
    func unsupportedVersionsCannotAcquireSharedService(version: String) throws {
        let acquire = OpenCodeServiceAcquire(hostGeneration: host, launch: launch, authorization: UUID(),
            executablePath: "/synthetic/opencode", reportedVersion: version, workingDirectory: "/synthetic/project", environment: [:])
        let request = OpenCodeServiceRequest(id: UUID(), operation: .acquire(acquire))
        #expect(throws: OpenCodeServiceError.unsupported) { try OpenCodeServiceWire.encodeRequest(request) }
        let payload = try JSONEncoder().encode(request)
        #expect(throws: OpenCodeServiceError.unsupported) { try OpenCodeServiceWire.decodeRequest(payload) }
    }

    @Test(arguments: ["2.2.0", "2.2.99", "2.3.0", "2.3.99", "2.4.0", "2.4.99"])
    func nativeTabProfileAdmitsStableMinorsThrough24(version: String) {
        #expect(OpenCodeLaunchProfile.supportsNativeTabs(in: version))
        #expect(OpenCodeLaunchProfile.v2_1_4.accepts(version))
    }

    @Test(arguments: ["2.4.0-rc.1", "2.4.0+build.7", "2.5.0", "2.10.0", "2.4", "v2.4.0"])
    func nativeTabProfileRejectsSuffixesAndUnlistedMinors(version: String) {
        #expect(!OpenCodeLaunchProfile.supportsNativeTabs(in: version))
        #expect(!OpenCodeLaunchProfile.v2_1_4.accepts(version))
    }

    @Test func rejectsUnknownRevisionTagsAndMalformedIDs() throws {
        let request = OpenCodeServiceRequest(id: UUID(), operation: .cancel(UUID()))
        let data = Data(try OpenCodeServiceWire.encodeRequest(request).dropFirst(4))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for replacement: [String: Any] in [["revision": 2], ["type": "foreign"], ["id": "invalid"]] {
            let malformed = try JSONSerialization.data(withJSONObject: object.merging(replacement) { _, new in new })
            #expect(throws: (any Error).self) { try OpenCodeServiceWire.decodeRequest(malformed) }
        }
    }

    @Test func rejectsZeroAndOversizedFrames() throws {
        for bytes in [Data(), Data(repeating: 32, count: 65_537)] {
            #expect(throws: (any Error).self) { try OpenCodeServiceWire.decodeRequest(bytes) }
        }
        let acquire = OpenCodeServiceAcquire(hostGeneration: host, launch: launch, authorization: UUID(),
            executablePath: "/bad\0path", reportedVersion: "2.2.0", workingDirectory: "/project", environment: [:])
        #expect(throws: (any Error).self) { try OpenCodeServiceWire.encodeRequest(.init(id: UUID(), operation: .acquire(acquire))) }
    }

    @Test func credentialsOnlyExistInBoundPrivateResponse() throws {
        let ticket = OpenCodeServiceTicket(hostGeneration: host, serviceGeneration: UUID(), leaseID: UUID(), launch: launch)
        let url = URL(string: "http://127.0.0.1:12345")!
        for body in [OpenCodeServiceResponse.Body.reserved(ticket), .ready(ticket, url), .failure(.unavailable)] {
            let bytes = try OpenCodeServiceWire.encodeResponse(.init(id: UUID(), body: body))
            #expect(!String(decoding: bytes, as: UTF8.self).contains("password"))
        }
        for bad in ["http://0.0.0.0:12345", "https://127.0.0.1:12345", "http://name:secret@127.0.0.1:12345", "http://127.0.0.1:12345/foreign"] {
            let endpoint = OpenCodeServiceEndpoint(url: URL(string: bad)!, password: "private")
            #expect(throws: (any Error).self) { try OpenCodeServiceWire.encodeResponse(.init(id: UUID(), body: .bound(ticket, endpoint))) }
        }
    }
}
