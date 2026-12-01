#if os(macOS)
import Foundation
import Observation
import MuxHavenCore

@MainActor @Observable final class SSHObservationModel {
    var alias = "mac-m4"
    var helper = "/Applications/MuxHaven.app/Contents/Helpers/muxhaven-observe"
    var selectedID: TerminalSessionID? {
        didSet { if selectedID != oldValue { preview = nil; previewAt = nil } }
    }
    private(set) var sessions: [SSHObservationSession] = []
    private(set) var hello: SSHObservationHello?
    private(set) var preview: SSHObservationPreview?
    private(set) var fetchedAt: Date?
    private(set) var previewAt: Date?
    private(set) var source = ""
    private(set) var isStale = true
    private(set) var connecting = false
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var transport: (any SSHObservationTransport)?
    @ObservationIgnored private var epoch = UUID()

    deinit { task?.cancel(); transport?.close() }

    func reconnect() {
        close()
        do {
            let client = try SSHObservationClient(alias: alias, helper: helper)
            connect(client, source: alias)
        } catch { problem = Strings.observationInvalidConfiguration }
    }

    func close() {
        epoch = UUID(); task?.cancel(); task = nil
        transport?.close(); transport = nil
        isStale = true; connecting = false
    }

    func connect(_ client: any SSHObservationTransport, source: String) {
        close()
        let token = epoch
        transport = client; connecting = true; problem = nil
        self.source = source; sessions = []; selectedID = nil
        hello = nil; fetchedAt = nil; preview = nil; previewAt = nil
        task = Task { [weak self] in
            do {
                let greeting = try await Self.request(.hello(), client: client)
                guard case .hello(let hello) = greeting.body, hello.isCompatible,
                      let generation = greeting.generation else { throw SSHObservationClientError.incompatibleHost }
                guard self?.epoch == token, !Task.isCancelled else { return }
                self?.hello = hello
                while !Task.isCancelled {
                    let response = try await Self.request(.list(generation: generation), client: client)
                    do {
                        // Release the model before the polling sleep; the task must
                        // not keep a closed window alive through its own task slot.
                        guard let self else { client.close(); return }
                        guard self.epoch == token, !Task.isCancelled else { return }
                        guard case .sessions(let sessions) = response.body,
                              Set(sessions.map(\.id)).count == sessions.count else { throw SSHObservationWireError.responseMismatch }
                        self.sessions = sessions; self.fetchedAt = Date()
                        self.isStale = false; self.connecting = false
                        if !sessions.contains(where: { $0.id == self.selectedID }) {
                            self.selectedID = sessions.first(where: { $0.process.isLive })?.id
                        }
                        if let selected = self.selectedID,
                           sessions.contains(where: { $0.id == selected && $0.process.isLive }) {
                            let reply = try await Self.request(.preview(selected, generation: generation), client: client)
                            guard self.epoch == token, !Task.isCancelled else { return }
                            if self.selectedID == selected, case .preview(let preview) = reply.body {
                                self.preview = preview; self.previewAt = Date()
                            }
                        } else {
                            self.preview = nil; self.previewAt = nil
                        }
                    }
                    try await Task.sleep(for: .seconds(SSHObservationWire.pollInterval))
                }
            } catch {
                guard let self, self.epoch == token, !Task.isCancelled else { return }
                self.isStale = true; self.connecting = false
                self.problem = (error as? SSHObservationClientError).map(Strings.observationError) ?? Strings.observationDisconnected
                client.close()
            }
        }
    }

    private static func request(_ request: SSHObservationRequest, client: any SSHObservationTransport) async throws -> SSHObservationResponse {
        let response = try await client.exchange(request)
        try response.correlates(with: request)
        if case .failure(let failure) = response.body { throw SSHObservationClientError.remote(failure.code) }
        return response
    }
}
#endif
