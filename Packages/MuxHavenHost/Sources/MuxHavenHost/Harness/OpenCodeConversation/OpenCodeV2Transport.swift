import Foundation
import MuxHavenCore

/// Host-private inbound evidence. `.activity` is a coalesced, bounded liveness
/// receipt for bytes accepted on the authenticated event stream (including SSE
/// comments); it is never a status payload or a provider event.
enum OpenCodeV2Inbound: Sendable {
    case event(OpenCodeV2Event)
    case registered
    case activity
    case overflow
}

/// Typed failures at the HTTP boundary. No case retains a URL, password or provider
/// payload, so diagnostics cannot leak service credentials.
enum OpenCodeV2TransportError: Error, Equatable, Sendable {
    case invalidResponse
    case httpStatus(Int)
    case malformedResponse
    case unsupportedLegacyMention
    case repeatedCursor
    case overlappingNext
}

/// Scoped sends bring each prepared mutation back to the surface actor for admission.
typealias OpenCodeSendSubmission = @Sendable (_ submit: @Sendable () -> Void) async throws -> Void

protocol OpenCodeV2Transport: Sendable {
    func events() -> AsyncThrowingStream<OpenCodeV2Inbound, any Error>
    func info() async throws -> String
    func findFiles(query: String, location: OpenCodeLocationContext) async throws -> [String]
    func location(_ session: HarnessSessionID) async throws -> OpenCodeLocationContext
    func sessionContext(_ session: HarnessSessionID) async throws -> OpenCodeV2SessionContext
    func message(_ session: HarnessSessionID, messageID: String) async throws -> OpenCodeV2Message
    func messages(_ session: HarnessSessionID, cursor: String?, limit: Int) async throws -> OpenCodeV2MessagePage
    func sessionFamily(_ session: HarnessSessionID) async throws -> [OpenCodeBridgeSnapshot.Session]
    func active() async throws -> Set<String>
    func permissions(session: HarnessSessionID) async throws -> [OpenCodePendingPermission]
    func forms(session: HarnessSessionID) async throws -> [OpenCodePendingForm]
    func globalForms(location: OpenCodeLocationContext) async throws -> [OpenCodePendingForm]
    func inbox(_ session: HarnessSessionID) async throws -> [OpenCodeQueuedPrompt]
    func agents(location: OpenCodeLocationContext) async throws -> [OpenCodeAgentOption]
    func models(location: OpenCodeLocationContext) async throws -> [OpenCodeModelOption]
    func commands(location: OpenCodeLocationContext) async throws -> [OpenCodeCommandOption]
    func create(location: OpenCodeLocationContext) async throws -> HarnessSessionID
    func setEnvironment(_ session: HarnessSessionID, _ variables: [String: String]) async throws
    func perform(_ action: OpenCodeConversationAction, session: HarnessSessionID,
                 submitSend: OpenCodeSendSubmission?) async throws -> HarnessSessionID?
    func toolDetail(_ session: HarnessSessionID, messageID: String, toolID: String) async throws -> OpenCodeToolDetail
}

extension OpenCodeV2Transport {
    func perform(_ action: OpenCodeConversationAction, session: HarnessSessionID) async throws -> HarnessSessionID? {
        try await perform(action, session: session, submitSend: nil)
    }
}

/// Captured durable watermark from a one-shot exact-root session log read.
/// `sequence` is nil only when the validated `log.synced` marker proves an empty log.
struct OpenCodeV2LogFloor: Equatable, Sendable {
    let sequence: UInt64?
}

/// One pinned v2.2.0 HTTP/SSE client. The endpoint never crosses the Host wire, and
/// no request logs or embeds the password outside the Basic header.
struct OpenCodeV2HTTPTransport: OpenCodeV2Transport {
    private let endpoint: OpenCodeServiceEndpoint
    private let session: URLSession

    init(endpoint: OpenCodeServiceEndpoint, session: URLSession) {
        self.endpoint = endpoint
        self.session = session
    }

    // MARK: Metadata and reads

    func info() async throws -> String {
        let data = try await call(path: path(["api", "info"]))
        return try JSONDecoder().decode(WireInfo.self, from: data).version
    }

    func findFiles(query: String, location: OpenCodeLocationContext) async throws -> [String] {
        let data = try await call(
            path: path(["api", "fs", "find"]),
            query: locationQuery(location) + [("query", query)]
        )
        return try JSONDecoder().decode(WireFindPage.self, from: data).data.map(\.path)
    }

    func location(_ session: HarnessSessionID) async throws -> OpenCodeLocationContext {
        try await sessionContext(session).location
    }

    func verifiedRootDirectory(_ root: HarnessSessionID, until deadline: ContinuousClock.Instant) async throws -> String {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let data = try await call(path: path(["api", "session", root.rawValue]), timeout: timeout)
        let info = try JSONDecoder().decode(WireData<WireSessionInfo>.self, from: data).data
        guard ContinuousClock.now < deadline, info.id == root.rawValue, info.parentID == nil,
              info.location.directory.hasPrefix("/"), !info.location.directory.utf8.contains(0) else {
            throw OpenCodeV2TransportError.invalidResponse
        }
        return URL(fileURLWithPath: info.location.directory).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Identity-only ancestry read used for `OPENCODE_SESSION_ID` hints. The full
    /// chain must be bounded and in one canonical directory; the caller still has
    /// to match the returned root to its own verified bound root.
    func sessionAncestry(_ session: HarnessSessionID, directory: String? = nil,
                         until deadline: ContinuousClock.Instant) async throws -> OpenCodeSessionAncestry {
        try await OpenCodeSessionAncestryResolver.resolve(
            session, expectedDirectory: directory, until: deadline
        ) { id in
            try await self.sessionRecord(id, until: deadline)
        }
    }

    /// Text-only peer input against the exact verified root. The dedicated
    /// non-user peer route keeps the message out of the user role, so the receiver
    /// does not mistake Host-stamped peer text for user input. It deliberately
    /// does not commit a staged revert and never uses the native GUI Send action.
    /// `delivery: steer` is before the next model call, not an interrupt of the
    /// in-flight provider request. One request only: a timeout or failure is an
    /// unknown outcome and the caller must not retry or fall back to `/prompt`.
    func submitAgentMessage(_ prompt: OpenCodeAgentMessagePrompt,
                            admission: @Sendable () async -> OpenCodeAgentMessageAdmission,
                            submit: @Sendable (OpenCodeServicePreparedRequest) async throws -> Void = { $0.submit() },
                            until deadline: ContinuousClock.Instant) async throws -> OpenCodeAgentMessageAcceptance {
        guard OpenCodeSessionIdentifier.isValid(prompt.session.rawValue),
              !prompt.text.isEmpty,
              // The Host stamps a bounded peer envelope around the CLI-sized
              // message; keep the whole text within the shared request bound.
              prompt.text.utf8.count <= AgentMessagingProtocol.maximumRequestBytes,
              !prompt.text.utf8.contains(0),
              prompt.directory.hasPrefix("/"), prompt.directory.utf8.count <= 8_192,
              !prompt.directory.utf8.contains(0) else {
            throw OpenCodeServiceError.invalidRequest
        }
        guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        // Only failures past this boundary are ambiguous: the request may already
        // be at the provider. Every earlier failure is a definite refusal.
        var dispatched = false
        do {
            // Re-read the exact root identity and directory immediately before the
            // admission decision; a prior binding is evidence, not a reservation.
            let directory = try await verifiedRootDirectory(prompt.session, until: deadline)
            guard URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
                    == URL(fileURLWithPath: prompt.directory).resolvingSymlinksInPath().standardizedFileURL.path else {
                throw OpenCodeServiceError.invalidRequest
            }
            guard await admission() == .open else { throw OpenCodeServiceError.unavailable }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }

            let body = try JSONEncoder().encode(AgentPromptBody(text: prompt.text, delivery: "steer"))
            guard body.count <= AgentMessagingProtocol.maximumRequestBytes else {
                throw OpenCodeServiceError.invalidRequest
            }
            var request = try makeRequest(
                path: path(["api", "session", prompt.session.rawValue, OpenCodeAgentMessageRoute.peer]),
                method: "POST", body: body
            )
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard timeout > 0 else { throw OpenCodeServiceError.startupTimedOut }
            request.timeoutInterval = timeout
            guard let url = request.url else { throw OpenCodeServiceError.invalidRequest }
            let prepared = OpenCodeServicePreparedRequest(request: request, expectedURL: url,
                configuration: session.configuration, headersOnly: true)
            defer { prepared.cancel() }
            try await submit(prepared)
            dispatched = true
            _ = try await prepared.response()
            // A known acceptance that arrives after the caller's bound is still
            // not reportable as a success inside that window.
            guard ContinuousClock.now < deadline else { throw OpenCodeAgentMessageError.outcomeUnknown }
            return .accepted
        } catch let error as OpenCodeServiceError {
            if dispatched { throw OpenCodeAgentMessageError.outcomeUnknown }
            throw error
        } catch let error as OpenCodeV2TransportError {
            throw error
        } catch let error as OpenCodeAgentMessageError {
            throw error
        } catch is CancellationError {
            if dispatched { throw OpenCodeAgentMessageError.outcomeUnknown }
            throw CancellationError()
        } catch {
            // Past the dispatch boundary a transport failure is ambiguous: the
            // provider may already have accepted the text. Never report a
            // definite refusal and never retry automatically.
            if dispatched { throw OpenCodeAgentMessageError.outcomeUnknown }
            throw ContinuousClock.now >= deadline
                ? OpenCodeServiceError.startupTimedOut : OpenCodeServiceError.unavailable
        }
    }

    /// One bounded, authenticated, one-shot read of the exact root's durable log.
    /// The pinned server's `follow=false` replay ends with a single `log.synced`
    /// marker carrying the captured watermark (`seq` omitted for an empty log).
    /// Replay rows are deliberately ignored: only the marker establishes the floor.
    func durableFloor(_ root: HarnessSessionID, until deadline: ContinuousClock.Instant) async throws -> OpenCodeV2LogFloor {
        #if canImport(FoundationNetworking)
        throw OpenCodeV2TransportError.invalidResponse
        #else
        let now = ContinuousClock.now
        guard now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        let remaining = now.duration(to: deadline).components
        let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        var request = try makeRequest(
            path: path(["api", "experimental", "session", root.rawValue, "log"]),
            query: [("follow", "false")]
        )
        request.timeoutInterval = timeout
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoOpenCodeRedirects())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              http.mimeType == "text/event-stream",
              http.url == request.url else {
            throw OpenCodeV2TransportError.invalidResponse
        }

        // A bounded replay read. The marker is emitted last, so the cap must admit
        // the whole durable log; exceeding it stays unproven instead of guessing.
        let maximumBytes = 8 * 1_048_576
        var decoder = SSEDecoder()
        var received = 0
        var floor: OpenCodeV2LogFloor?

        func accept(_ events: [SSEEvent]) throws {
            for event in events {
                guard let object = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] else {
                    throw OpenCodeV2TransportError.malformedResponse
                }
                guard object["type"] as? String == "log.synced" else {
                    // Every other row is replay history. It is validated as JSON
                    // and discarded; it never becomes live execution evidence.
                    continue
                }
                guard floor == nil,
                      Set(object.keys) == ["type", "aggregateID"]
                        || Set(object.keys) == ["type", "aggregateID", "seq"],
                      object["aggregateID"] as? String == root.rawValue else {
                    throw OpenCodeV2TransportError.malformedResponse
                }
                if let raw = object["seq"] {
                    guard let number = raw as? NSNumber,
                          String(cString: number.objCType) != "c",
                          number.doubleValue.isFinite,
                          number.doubleValue >= 0,
                          number.doubleValue == Double(number.uint64Value) else {
                        throw OpenCodeV2TransportError.malformedResponse
                    }
                    floor = OpenCodeV2LogFloor(sequence: number.uint64Value)
                } else {
                    // The validated marker proves an empty captured log.
                    floor = OpenCodeV2LogFloor(sequence: nil)
                }
            }
        }

        do {
            var chunk = Data()
            chunk.reserveCapacity(4096)
            for try await byte in bytes {
                received += 1
                guard received <= maximumBytes, ContinuousClock.now < deadline else {
                    throw OpenCodeV2TransportError.invalidResponse
                }
                chunk.append(byte)
                if chunk.count >= 1024 {
                    try accept(decoder.feed(chunk))
                    chunk.removeAll(keepingCapacity: true)
                }
                if decoder.discardedEventCount > 0 {
                    throw OpenCodeV2TransportError.invalidResponse
                }
                if floor != nil { break }
            }
            try accept(decoder.feed(chunk))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw error is OpenCodeV2TransportError ? error : OpenCodeV2TransportError.invalidResponse
        }
        guard ContinuousClock.now < deadline, decoder.discardedEventCount == 0, let floor else {
            throw OpenCodeV2TransportError.malformedResponse
        }
        return floor
        #endif
    }

    func sessionContext(_ session: HarnessSessionID) async throws -> OpenCodeV2SessionContext {
        let info = try await sessionInfo(session)
        return OpenCodeV2SessionContext(
            location: OpenCodeLocationContext(owner: .session(session), directory: info.location.directory),
            revertMessageID: info.revert?.messageID
        )
    }

    func message(_ session: HarnessSessionID, messageID: String) async throws -> OpenCodeV2Message {
        let data = try await call(path: path(["api", "session", session.rawValue, "message", messageID]))
        return try OpenCodeV2Decoding.wrappedMessage(data)
    }

    func messages(_ session: HarnessSessionID, cursor: String?, limit: Int) async throws -> OpenCodeV2MessagePage {
        var query = [("limit", String(limit))]
        if let cursor {
            query.append(("cursor", cursor))
        } else {
            query.append(("order", "desc"))
        }
        let data = try await call(
            path: path(["api", "session", session.rawValue, "message"]),
            query: query
        )
        let page = try OpenCodeV2Decoding.messagePage(data)
        return OpenCodeV2MessagePage(
            messages: Array(page.messages.reversed()),
            next: page.next,
            previous: page.previous
        )
    }

    /// There is no family route. Walk parentID upward, then page direct children
    /// recursively. The first child page carries the parent filter; later cursor
    /// pages rely on the opaque cursor's encoded filter, matching the pinned client.
    func sessionFamily(_ session: HarnessSessionID) async throws -> [OpenCodeBridgeSnapshot.Session] {
        var infos: [String: WireSessionInfo] = [:]
        var order: [String] = []
        var ancestors: Set<String> = []
        var current: String? = session.rawValue
        while let id = current, !ancestors.contains(id) {
            ancestors.insert(id)
            let info = try await sessionInfo(id: id)
            infos[id] = info
            order.append(id)
            current = info.parentID
        }

        var seen = Set(order)
        var queue = order
        var index = 0
        while index < queue.count {
            let parent = queue[index]
            index += 1
            var cursor: String?
            var seenCursors: Set<String> = []
            while true {
                let page = try await childPage(parent: parent, cursor: cursor)
                for child in page.data where seen.insert(child.id).inserted {
                    infos[child.id] = child
                    order.append(child.id)
                    queue.append(child.id)
                }
                guard let next = page.cursor.next else { break }
                guard seenCursors.insert(next).inserted else {
                    throw OpenCodeV2TransportError.repeatedCursor
                }
                cursor = next
            }
        }

        return order.compactMap { id in
            infos[id].map { OpenCodeBridgeSnapshot.Session(id: $0.id, parentID: $0.parentID) }
        }
    }

    func active() async throws -> Set<String> {
        let data = try await call(path: path(["api", "session", "active"]))
        let page = try JSONDecoder().decode(WireActivePage.self, from: data)
        return Set(page.data.compactMap { id, value in value.type == "running" ? id : nil })
    }

    func permissions(session: HarnessSessionID) async throws -> [OpenCodePendingPermission] {
        let data = try await call(path: path(["api", "session", session.rawValue, "permission"]))
        return try dataElements(data).map { try OpenCodeV2Decoding.permission($0) }
    }

    func forms(session: HarnessSessionID) async throws -> [OpenCodePendingForm] {
        let data = try await call(path: path(["api", "session", session.rawValue, "form"]))
        return try dataElements(data).map { try OpenCodeV2Decoding.form($0) }
    }

    func globalForms(location: OpenCodeLocationContext) async throws -> [OpenCodePendingForm] {
        let data = try await call(path: path(["api", "form"]), query: locationQuery(location))
        return try dataElements(data)
            .map { try OpenCodeV2Decoding.form($0) }
            .filter { $0.owner == .global }
    }

    /// Peer-only pending question discovery for the exact session root. The
    /// native `forms(session:)` result is unchanged and keeps custom fields on
    /// its TUI fallback.
    func peerPendingForms(session: HarnessSessionID,
                          until deadline: ContinuousClock.Instant) async throws
        -> [OpenCodeAgentMessageQuestionForm] {
        let data = try await boundedPeerCall(
            path: path(["api", "session", session.rawValue, "form"]),
            timeout: try timeout(until: deadline)
        )
        return try OpenCodeV2Decoding.peerForms(data, session: session)
    }

    /// Peer-only pending permission discovery. Every pending permission on the
    /// exact session root is answerable; provider resources never leave this
    /// boundary.
    func peerPendingPermissions(session: HarnessSessionID,
                                until deadline: ContinuousClock.Instant) async throws
        -> [OpenCodeAgentMessagePermissionCandidate] {
        let data = try await boundedPeerCall(
            path: path(["api", "session", session.rawValue, "permission"]),
            timeout: try timeout(until: deadline)
        )
        return try OpenCodeV2Decoding.peerPermissions(data, session: session)
    }

    /// One bounded read of the target's pending work. A question is preferred;
    /// otherwise the first pending permission. The Host applies the live
    /// operator preference before projecting any permission to a peer and keeps
    /// the permission route unread when a question is already answerable.
    func peerPending(session: HarnessSessionID,
                     until deadline: ContinuousClock.Instant) async throws -> OpenCodeAgentMessagePending? {
        let forms = try await peerPendingForms(session: session, until: deadline)
        if let form = forms.first { return .question(form) }
        let permissions = try await peerPendingPermissions(session: session, until: deadline)
        if let permission = permissions.compactMap({ candidate -> OpenCodeAgentMessagePermission? in
            guard case .answerable(let permission) = candidate else { return nil }
            return permission
        }).first {
            return .permission(permission)
        }
        guard let first = permissions.first, let id = first.noticeID else { return nil }
        return .humanOnlyPermission(id: id)
    }

    /// Pending metadata is display data, not a transcript. Keep one bounded
    /// read so a misbehaving provider cannot turn discovery into an unbounded
    /// allocation before the typed decode runs.
    private func boundedPeerCall(path: String, timeout: TimeInterval) async throws -> Data {
        let data = try await call(path: path, timeout: timeout)
        guard data.count <= 1_048_576 else {
            throw OpenCodeV2TransportError.malformedResponse
        }
        return data
    }

    private func timeout(until deadline: ContinuousClock.Instant) throws -> TimeInterval {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard timeout > 0 else { throw OpenCodeServiceError.startupTimedOut }
        return timeout
    }

    func inbox(_ session: HarnessSessionID) async throws -> [OpenCodeQueuedPrompt] {
        let data = try await call(path: path(["api", "session", session.rawValue, "inbox"]))
        let page = try JSONDecoder().decode(WireInboxPage.self, from: data)
        // The composer queue is the provider's user+queue input only. Synthetic
        // prompts, steered prompts, compaction and move requests are session input,
        // not queued prompts. A missing, null or unknown delivery is excluded rather
        // than coerced; a structurally malformed item fails the decode.
        return page.data.compactMap { item in
            guard item.type == "user",
                  item.delivery == "queue",
                  let text = item.payload?.text else { return nil }
            return OpenCodeQueuedPrompt(id: item.id, text: text)
        }
    }

    func agents(location: OpenCodeLocationContext) async throws -> [OpenCodeAgentOption] {
        let data = try await call(path: path(["api", "agent"]), query: locationQuery(location))
        return try OpenCodeV2Decoding.agents(data)
    }

    func models(location: OpenCodeLocationContext) async throws -> [OpenCodeModelOption] {
        let data = try await call(path: path(["api", "model"]), query: locationQuery(location))
        let page = try JSONDecoder().decode(WireModelPage.self, from: data)
        return page.data.map { model in
            // Model.Info carries providerID but no provider display name. The
            // pinned single-model-list read cannot recover a separate label, so
            // the id is the explicit fallback rather than a guessed server default.
            OpenCodeModelOption(
                providerID: model.providerID,
                providerName: model.providerID,
                id: model.id,
                name: model.name,
                variants: (model.variants ?? []).map(\.id)
            )
        }
    }

    func commands(location: OpenCodeLocationContext) async throws -> [OpenCodeCommandOption] {
        let data = try await call(path: path(["api", "command"]), query: locationQuery(location))
        let page = try JSONDecoder().decode(WireCommandPage.self, from: data)
        return page.data.map { OpenCodeCommandOption(name: $0.name, description: $0.description) }
    }

    func create(location: OpenCodeLocationContext) async throws -> HarnessSessionID {
        let body = try JSONEncoder().encode(CreateBody(location: WireLocation(directory: location.directory)))
        let data = try await call(path: path(["api", "session"]), method: "POST", body: body)
        return HarnessSessionID(try JSONDecoder().decode(WireData<WireSessionInfo>.self, from: data).data.id)
    }

    func setEnvironment(_ session: HarnessSessionID, _ variables: [String: String]) async throws {
        let body = try JSONEncoder().encode(EnvironmentBody(variables: variables))
        _ = try await call(
            path: path(["api", "session", session.rawValue, "environment"]),
            method: "PUT",
            body: body
        )
    }

    func toolDetail(_ session: HarnessSessionID, messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        let data = try await call(
            path: path(["api", "session", session.rawValue, "message", messageID])
        )
        return try OpenCodeV2Decoding.toolDetail(data, toolID: toolID)
    }

    // MARK: Actions

    func perform(_ action: OpenCodeConversationAction, session: HarnessSessionID,
                 submitSend: OpenCodeSendSubmission?) async throws -> HarnessSessionID? {
        switch action {
        case .send(let text, let files, _):
            // The legacy string mention has no 2.2.5 representation. Reject before
            // reading session state or committing a staged revert / prompt.
            if files.contains(where: { $0.mention != nil }) {
                throw OpenCodeV2TransportError.unsupportedLegacyMention
            }
            if try await sessionInfo(session).revert != nil {
                try await sendMutation(
                    path: path(["api", "session", session.rawValue, "revert", "commit"]),
                    submit: submitSend
                )
            }
            let promptFiles = files.map(PromptFilePayload.init)
            let body = try JSONEncoder().encode(PromptBody(
                text: text,
                files: promptFiles.isEmpty ? nil : promptFiles,
                // The provider defaults omitted delivery to steer. The GUI send is
                // an explicitly queued admission; an idle session drains that queue
                // at its next idle boundary.
                delivery: "queue"
            ))
            try await sendMutation(
                path: path(["api", "session", session.rawValue, "prompt"]),
                body: body, submit: submitSend
            )

        case .interrupt:
            _ = try await call(
                path: path(["api", "session", session.rawValue, "interrupt"]),
                method: "POST",
                query: [("resume", "true")]
            )

        case .background:
            _ = try await call(
                path: path(["api", "session", session.rawValue, "background"]),
                method: "POST"
            )

        case .compact:
            _ = try await call(
                path: path(["api", "session", session.rawValue, "compact"]),
                method: "POST",
                body: Data("{}".utf8)
            )

        case .replyPermission(let id, let decision, let message):
            let body = try JSONEncoder().encode(PermissionReplyBody(
                decision: decision.rawValue,
                message: message
            ))
            _ = try await call(
                path: path(["api", "session", session.rawValue, "permission", id, "reply"]),
                method: "POST",
                body: body
            )

        case .replyForm(let id, let values):
            let body = try JSONEncoder().encode(FormReplyBody(
                answer: values.mapValues(WireFormAnswer.init)
            ))
            _ = try await call(
                path: path(["api", "session", session.rawValue, "form", id, "reply"]),
                method: "POST",
                body: body
            )

        case .cancelForm(let id):
            _ = try await call(
                path: path(["api", "session", session.rawValue, "form", id]),
                method: "DELETE"
            )

        case .revert(let messageID):
            if try await active().contains(session.rawValue) {
                _ = try await call(
                    path: path(["api", "session", session.rawValue, "interrupt"]),
                    method: "POST"
                )
                _ = try await call(
                    path: path(["api", "experimental", "session", session.rawValue, "wait"]),
                    method: "POST"
                )
            }
            let body = try JSONEncoder().encode(RevertStageBody(messageID: messageID))
            _ = try await call(
                path: path(["api", "session", session.rawValue, "revert", "stage"]),
                method: "POST",
                body: body
            )

        case .clearRevert:
            _ = try await call(
                path: path(["api", "session", session.rawValue, "revert"]),
                method: "DELETE"
            )

        case .fork(let before):
            let body = try JSONEncoder().encode(ForkBody(before: before))
            let data = try await call(
                path: path(["api", "session", session.rawValue, "fork"]),
                method: "POST",
                body: body
            )
            return HarnessSessionID(try JSONDecoder().decode(WireData<WireSessionInfo>.self, from: data).data.id)

        case .selectAgent(let agent):
            let body = try JSONEncoder().encode(["agent": agent])
            _ = try await call(
                path: path(["api", "session", session.rawValue, "agent"]),
                method: "POST",
                body: body
            )

        case .selectModel(let providerID, let modelID, let variant):
            let body = try JSONEncoder().encode(ModelSelectionBody(
                model: ModelReferencePayload(providerID: providerID, id: modelID, variant: variant)
            ))
            _ = try await call(
                path: path(["api", "session", session.rawValue, "model"]),
                method: "POST",
                body: body
            )

        case .runCommand(let name, let arguments):
            let body = try JSONEncoder().encode(CommandBody(name: name, text: arguments))
            _ = try await call(
                path: path(["api", "session", session.rawValue, "command"]),
                method: "POST",
                body: body
            )

        case .cancelQueued(let id):
            _ = try await call(
                path: path(["api", "session", session.rawValue, "inbox", id]),
                method: "DELETE"
            )

        case .steerQueued(let id):
            let body = try JSONEncoder().encode(SteerBody(delivery: "steer"))
            _ = try await call(
                path: path(["api", "session", session.rawValue, "inbox", id]),
                method: "PATCH",
                body: body
            )

        case .showSession:
            // Selection is local projection state; it has no wire action.
            break

        case .refresh:
            // The client schedules authoritative reads; the provider has no refresh action.
            break
        }
        return nil
    }

    // MARK: Events

    func events() -> AsyncThrowingStream<OpenCodeV2Inbound, any Error> {
        #if canImport(FoundationNetworking)
        // FoundationNetworking has no public URLSession.bytes(for:delegate:).
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: OpenCodeV2TransportError.invalidResponse)
        }
        #else
        do {
            var request = try makeRequest(path: path(["api", "event"]))
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let source = EventSource(session: session, request: request)
            source.start()
            // The unfolding closure retains the source. When the consumer stops,
            // the stream releases it and EventSource.deinit shuts down the HTTP
            // task and both suspended continuations.
            return AsyncThrowingStream(unfolding: { try await source.next() })
        } catch {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }
        #endif
    }

    // MARK: Transport

    private func sendMutation(path: String, body: Data? = nil, submit: OpenCodeSendSubmission?) async throws {
        guard let submit else {
            _ = try await call(path: path, method: "POST", body: body)
            return
        }
        let request = try makeRequest(path: path, method: "POST", body: body)
        guard let url = request.url else { throw OpenCodeV2TransportError.invalidResponse }
        // No response body is used for either send mutation.
        let prepared = OpenCodeServicePreparedRequest(request: request, expectedURL: url,
            configuration: session.configuration, headersOnly: true)
        defer { prepared.cancel() }
        try await submit { prepared.submit() }
        _ = try await prepared.response()
    }

    private func sessionRecord(_ session: HarnessSessionID,
                               until deadline: ContinuousClock.Instant) async throws -> OpenCodeSessionRecord {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard timeout > 0 else { throw OpenCodeServiceError.startupTimedOut }
        let data = try await call(path: path(["api", "session", session.rawValue]), timeout: timeout)
        let info = try JSONDecoder().decode(WireData<WireSessionInfo>.self, from: data).data
        guard info.id == session.rawValue, info.location.directory.hasPrefix("/"),
              !info.location.directory.utf8.contains(0) else {
            throw OpenCodeV2TransportError.invalidResponse
        }
        return OpenCodeSessionRecord(id: info.id, parentID: info.parentID,
                                     directory: info.location.directory)
    }

    private func sessionInfo(_ session: HarnessSessionID) async throws -> WireSessionInfo {
        try await sessionInfo(id: session.rawValue)
    }

    private func sessionInfo(id: String) async throws -> WireSessionInfo {
        let data = try await call(path: path(["api", "session", id]))
        return try JSONDecoder().decode(WireData<WireSessionInfo>.self, from: data).data
    }

    private func childPage(parent: String, cursor: String?) async throws -> WireSessionPage {
        var query = [("limit", "200")]
        if let cursor {
            query.append(("cursor", cursor))
        } else {
            query.append(("parentID", parent))
        }
        let data = try await call(path: path(["api", "session"]), query: query)
        return try JSONDecoder().decode(WireSessionPage.self, from: data)
    }

    private func call(
        path: String,
        method: String = "GET",
        query: [(String, String)] = [],
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> Data {
        var request = try makeRequest(path: path, method: method, query: query, body: body)
        if let timeout { request.timeoutInterval = timeout }
        let (data, response) = try await session.data(for: request, delegate: NoOpenCodeRedirects())
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw OpenCodeV2TransportError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OpenCodeV2TransportError.httpStatus(http.statusCode)
        }
        return data
    }

    private func makeRequest(
        path: String,
        method: String = "GET",
        query: [(String, String)] = [],
        body: Data? = nil
    ) throws -> URLRequest {
        guard var components = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false) else {
            throw OpenCodeV2TransportError.invalidResponse
        }
        components.percentEncodedPath = path
        components.percentEncodedQuery = query.isEmpty
            ? nil
            : query.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
        guard let url = components.url else {
            throw OpenCodeV2TransportError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(
            "Basic " + Data(("opencode:" + endpoint.password).utf8).base64EncodedString(),
            forHTTPHeaderField: "Authorization"
        )
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    /// Each path segment is escaped. Query values use form encoding, so a literal
    /// plus becomes %2B rather than being read back as a space by the server.
    private func path(_ components: [String]) -> String {
        "/" + components.map(percentEncode).joined(separator: "/")
    }

    private func locationQuery(_ location: OpenCodeLocationContext) -> [(String, String)] {
        [("location[directory]", location.directory)]
    }

    private func percentEncode(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                result.append(Character(UnicodeScalar(byte)))
            default:
                result += String(format: "%%%02X", Int(byte))
            }
        }
        return result
    }

    private func dataElements(_ data: Data) throws -> [Data] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw OpenCodeV2TransportError.malformedResponse
        }
        guard let envelope = object as? [String: Any],
              let elements = envelope["data"] as? [Any] else {
            throw OpenCodeV2TransportError.malformedResponse
        }
        return try elements.map { element in
            guard JSONSerialization.isValidJSONObject(element) else {
                throw OpenCodeV2TransportError.malformedResponse
            }
            return try JSONSerialization.data(withJSONObject: element)
        }
    }
}

// MARK: - Event stream ownership

#if !canImport(FoundationNetworking)
/// Internal production handoff between one consumer and one reader. Terminal
/// outcome is kept separate from the monotonic resource-closed latch: a recorded
/// failure remains observable after cleanup, while explicit cancellation resolves
/// an open handoff as canceled. Continuations and task handles are lock-owned;
/// no lock is held across an await.
final class OpenCodeEventHandoff: @unchecked Sendable {
    private enum Terminal {
        case open
        case finished
        case failed(any Error)
        case canceled
    }

    private let lock = NSLock()
    private var terminal: Terminal = .open
    private var resourcesClosed = false
    private var consumerWaiter: CheckedContinuation<OpenCodeV2Inbound?, any Error>?
    private var demandWaiter: CheckedContinuation<Bool, Never>?
    private var demandPending = false
    private var readerTask: Task<Void, Never>?
    private var httpTask: URLSessionDataTask?

    init() {}

    func install(reader: Task<Void, Never>) {
        let cancel = lock.withLock {
            if resourcesClosed { return true }
            readerTask = reader
            return false
        }
        if cancel { reader.cancel() }
    }

    func install(http: URLSessionDataTask) -> Bool {
        let cancel = lock.withLock {
            if resourcesClosed { return true }
            httpTask = http
            return false
        }
        if cancel {
            http.cancel()
            return false
        }
        return true
    }

    func next() async throws -> OpenCodeV2Inbound? {
        do {
            let result = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OpenCodeV2Inbound?, any Error>) in
                    var immediateError: (any Error)?
                    var immediateNil = false
                    var demand: CheckedContinuation<Bool, Never>?
                    lock.lock()
                    if Task.isCancelled {
                        lock.unlock()
                        cancel()
                        continuation.resume(returning: nil)
                        return
                    }
                    switch terminal {
                    case .failed(let error):
                        immediateError = error
                    case .finished, .canceled:
                        immediateNil = true
                    case .open:
                        if resourcesClosed {
                            immediateNil = true
                        } else if consumerWaiter != nil {
                            lock.unlock()
                            continuation.resume(throwing: OpenCodeV2TransportError.overlappingNext)
                            return
                        } else {
                            consumerWaiter = continuation
                            if let waiter = demandWaiter {
                                demandWaiter = nil
                                demand = waiter
                            } else {
                                demandPending = true
                            }
                            lock.unlock()
                            demand?.resume(returning: true)
                            return
                        }
                    }
                    lock.unlock()
                    if let immediateError {
                        continuation.resume(throwing: immediateError)
                    } else if immediateNil {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            } onCancel: {
                cancel()
            }
            if Task.isCancelled {
                cancel()
                return nil
            }
            return result
        } catch {
            if Task.isCancelled {
                cancel()
                return nil
            }
            throw error
        }
    }

    func awaitDemand() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            guard !resourcesClosed else {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            switch terminal {
            case .open:
                if demandPending {
                    demandPending = false
                    lock.unlock()
                    continuation.resume(returning: true)
                } else {
                    demandWaiter = continuation
                    lock.unlock()
                }
            case .finished, .failed, .canceled:
                lock.unlock()
                continuation.resume(returning: false)
            }
        }
    }

    func deliver(_ inbound: OpenCodeV2Inbound) -> Bool {
        let waiter: CheckedContinuation<OpenCodeV2Inbound?, any Error>? = lock.withLock {
            guard !resourcesClosed else { return nil }
            guard case .open = terminal else { return nil }
            let waiter = consumerWaiter
            consumerWaiter = nil
            return waiter
        }
        guard let waiter else { return false }
        waiter.resume(returning: inbound)
        return true
    }

    func finish(error: (any Error)?) {
        var terminalAfter: Terminal
        var consumer: CheckedContinuation<OpenCodeV2Inbound?, any Error>?
        var demand: CheckedContinuation<Bool, Never>?
        var reader: Task<Void, Never>?
        var http: URLSessionDataTask?
        lock.lock()
        if case .open = terminal {
            terminal = error.map { .failed($0) } ?? .finished
        }
        terminalAfter = terminal
        resourcesClosed = true
        consumer = consumerWaiter
        consumerWaiter = nil
        demand = demandWaiter
        demandWaiter = nil
        demandPending = false
        reader = readerTask
        readerTask = nil
        http = httpTask
        httpTask = nil
        lock.unlock()

        switch terminalAfter {
        case .failed(let error):
            consumer?.resume(throwing: error)
        case .finished, .canceled, .open:
            consumer?.resume(returning: nil)
        }
        demand?.resume(returning: false)
        reader?.cancel()
        http?.cancel()
    }

    func cancel() {
        var consumer: CheckedContinuation<OpenCodeV2Inbound?, any Error>?
        var demand: CheckedContinuation<Bool, Never>?
        var reader: Task<Void, Never>?
        var http: URLSessionDataTask?
        lock.lock()
        if case .open = terminal {
            terminal = .canceled
        }
        resourcesClosed = true
        consumer = consumerWaiter
        consumerWaiter = nil
        demand = demandWaiter
        demandWaiter = nil
        demandPending = false
        reader = readerTask
        readerTask = nil
        http = httpTask
        httpTask = nil
        lock.unlock()

        // Explicit cancellation always resolves an open waiter as canceled/nil;
        // a previously recorded failure remains visible to a later uncanceled next.
        consumer?.resume(returning: nil)
        demand?.resume(returning: false)
        reader?.cancel()
        http?.cancel()
    }
}

/// Internal reader operation over either the real URLSession handshake or a
/// controlled byte input. Iterator and parser state are local to this task.
enum OpenCodeEventReader {
    static func run<Bytes: AsyncSequence>(
        handoff: OpenCodeEventHandoff,
        bytes: Bytes
    ) async where Bytes.Element == UInt8 {
        var iterator = bytes.makeAsyncIterator()
        await consume(handoff: handoff, iterator: &iterator, initialActivity: false)
    }

    static func run(
        handoff: OpenCodeEventHandoff,
        session: URLSession,
        request: URLRequest
    ) async {
        do {
            let (bytes, response) = try await session.bytes(
                for: request,
                delegate: NoOpenCodeRedirects()
            )
            guard handoff.install(http: bytes.task) else { return }
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  http.mimeType == "text/event-stream",
                  http.url == request.url else {
                throw OpenCodeV2TransportError.invalidResponse
            }
            guard !Task.isCancelled else { return }
            var iterator = bytes.makeAsyncIterator()
            // The handshake itself is an authenticated HTTP receipt; surface one
            // activity before any body bytes so the client can establish freshness.
            await consume(handoff: handoff, iterator: &iterator, initialActivity: true)
        } catch {
            if Task.isCancelled {
                handoff.cancel()
            } else {
                handoff.finish(error: error)
            }
        }
    }

    private static func consume<Iterator: AsyncIteratorProtocol>(
        handoff: OpenCodeEventHandoff,
        iterator: inout Iterator,
        initialActivity: Bool
    ) async where Iterator.Element == UInt8 {
        do {
            var decoder = SSEDecoder()
            var discarded: UInt64 = 0
            var comments: UInt64 = 0
            var deliveredInitialActivity = !initialActivity
            var canRegister = initialActivity

            while true {
                guard await handoff.awaitDemand() else { return }
                try Task.checkCancellation()
                if !deliveredInitialActivity {
                    deliveredInitialActivity = true
                    guard handoff.deliver(.activity) else { return }
                    continue
                }
                while true {
                    guard let byte = try await iterator.next() else {
                        handoff.finish(error: nil)
                        return
                    }
                    try Task.checkCancellation()
                    let events = decoder.feed(Data([byte]))
                    if decoder.discardedEventCount > discarded {
                        discarded = decoder.discardedEventCount
                        canRegister = false
                        comments = decoder.commentLineCount
                        guard handoff.deliver(.overflow) else { return }
                        // Satisfy this demand, then pause. A fresh demand lets
                        // the decoder discard through the delimiter and deliver
                        // a later valid event.
                        break
                    }
                    if let event = events.first {
                        let data = Data(event.data.utf8)
                        if canRegister && isRegistration(data) {
                            canRegister = false
                            comments = decoder.commentLineCount
                            guard handoff.deliver(.registered) else { return }
                            break
                        }
                        if let decoded = OpenCodeV2Decoding.event(data) {
                            canRegister = false
                            comments = decoder.commentLineCount
                            guard handoff.deliver(.event(decoded)) else { return }
                            break
                        }
                    }
                    if decoder.commentLineCount > comments {
                        // Coalesced: one bounded activity receipt per demand, even when
                        // several comment lines arrived while the reader was paused.
                        comments = decoder.commentLineCount
                        guard handoff.deliver(.activity) else { return }
                        break
                    }
                }
            }
        } catch {
            if Task.isCancelled {
                handoff.cancel()
            } else {
                handoff.finish(error: error)
            }
        }
    }

    // The pinned server registers the feed before prepending this special frame.
    // It has no timestamp and must not loosen the regular event grammar.
    private static func isRegistration(_ data: Data) -> Bool {
        guard let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              frame.count == 3, frame["type"] as? String == "server.connected",
              let payload = frame["data"] as? [String: Any], payload.isEmpty,
              let id = frame["id"] as? String, id.hasPrefix("evt_"),
              (5...256).contains(id.utf8.count) else { return false }
        return id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || $0 == 95 || $0 == 45 }
    }
}

/// Owns one `/api/event` URLSession task. `started` is set once before the stream
/// is exposed; the reader captures only the handoff, not this source, so source
/// deinit can cancel resources.
private final class EventSource: @unchecked Sendable {
    private let handoff = OpenCodeEventHandoff()
    private let session: URLSession
    private let request: URLRequest
    private var started = false

    init(session: URLSession, request: URLRequest) {
        self.session = session
        self.request = request
    }

    func start() {
        guard !started else { return }
        started = true
        let handoff = handoff
        let session = session
        let request = request
        let task = Task {
            await OpenCodeEventReader.run(
                handoff: handoff,
                session: session,
                request: request
            )
        }
        handoff.install(reader: task)
    }

    func next() async throws -> OpenCodeV2Inbound? {
        try await handoff.next()
    }

    deinit {
        handoff.cancel()
    }
}
#endif

// MARK: - Private wire shapes

private struct WireData<Value: Decodable>: Decodable {
    let data: Value
}

private struct WireLocation: Codable {
    let directory: String
}

private struct WireRevert: Decodable {
    let messageID: String
}

private struct WireSessionInfo: Decodable {
    let id: String
    let parentID: String?
    let location: WireLocation
    let revert: WireRevert?
}

private struct WirePageCursor: Decodable {
    let previous: String?
    let next: String?
}

private struct WireSessionPage: Decodable {
    let data: [WireSessionInfo]
    let cursor: WirePageCursor
}

private struct WireActivePage: Decodable {
    let data: [String: WireActiveState]
}

private struct WireActiveState: Decodable {
    let type: String
}

private struct WireInfo: Decodable {
    let version: String
}

private struct WireFindPage: Decodable {
    let data: [WireFindEntry]
}

private struct WireFindEntry: Decodable {
    let path: String
}

private struct WireModelPage: Decodable {
    let data: [WireModelInfo]
}

private struct WireModelInfo: Decodable {
    let id: String
    let modelID: String
    let providerID: String
    let name: String
    let variants: [WireModelVariant]?
}

private struct WireModelVariant: Decodable {
    let id: String
}

private struct WireCommandPage: Decodable {
    let data: [WireCommandInfo]
}

private struct WireCommandInfo: Decodable {
    let name: String
    let description: String?
}

private struct WireInboxPage: Decodable {
    let data: [WireInboxItem]
}

private struct WireInboxItem: Decodable {
    let id: String
    let type: String
    let delivery: String?
    let payload: WireInboxPayload?
}

private struct WireInboxPayload: Decodable {
    let text: String?
}

// MARK: - Request bodies

private struct CreateBody: Encodable {
    let location: WireLocation
}

private struct EnvironmentBody: Encodable {
    let variables: [String: String]
}

private struct PromptFilePayload: Encodable {
    let uri: String
    let name: String?
    let description: String?
    let mention: String?

    init(_ file: OpenCodePromptFile) {
        uri = file.uri
        name = file.name
        description = file.description
        mention = file.mention
    }
}

private struct PromptBody: Encodable {
    let text: String
    let files: [PromptFilePayload]?
    let delivery: String
}

private struct AgentPromptBody: Encodable {
    let text: String
    let delivery: String
}

private struct PermissionReplyBody: Encodable {
    let decision: String
    let message: String?
}

private enum WireFormAnswer: Encodable {
    case text(String)
    case choices([String])
    case bool(Bool)

    init(_ value: OpenCodeFormValue) {
        switch value {
        case .text(let text): self = .text(text)
        case .choices(let choices): self = .choices(choices)
        case .bool(let bool): self = .bool(bool)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .choices(let choices): try container.encode(choices)
        case .bool(let bool): try container.encode(bool)
        }
    }
}

private struct FormReplyBody: Encodable {
    let answer: [String: WireFormAnswer]
}

private struct RevertStageBody: Encodable {
    let messageID: String
}

private struct ForkBody: Encodable {
    let before: String?
}

private struct ModelSelectionBody: Encodable {
    let model: ModelReferencePayload
}

private struct ModelReferencePayload: Encodable {
    let providerID: String
    let id: String
    let variant: String?
}

private struct CommandBody: Encodable {
    let name: String
    let text: String
}

private struct SteerBody: Encodable {
    let delivery: String
}
