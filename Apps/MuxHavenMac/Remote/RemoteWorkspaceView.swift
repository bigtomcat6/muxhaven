#if os(macOS)
import SwiftUI
import AppKit
import MuxHavenCore
import MuxHavenHost
struct RemoteWorkspaceView: View {
    @Bindable var model: RemoteWorkspaceModel
    let profile: TerminalProfile
    /// Optional window owner. The device-keyed window passes a closure so closing
    /// its NSWindow also releases the registry entry and disconnects only that
    /// remote client. Standalone/test views keep the exact local close behavior.
    var onClose: (@MainActor () -> Void)?
    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.selected }, set: { model.select($0) })) {
                ForEach(model.sessions, id: \.reference) { session in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.title)
                        if let group = session.groupDisplay { Text(group).font(.caption).foregroundStyle(.secondary) }
                    }.tag(session.reference)
                }
            }.navigationSplitViewColumnWidth(min: 180, ideal: 230, max: 340)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(connectionText).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(Strings.reconnectDevice) { Task { await model.reconnect() } }
                        .disabled(model.state.connection == .connecting || model.reconnecting)
                }.padding(12)
                if let failure = model.failure { NoticeBar(.warning, symbol: "exclamationmark.triangle", text: failure) }
                if let session = model.selectedSession {
                    let selectionEpoch = model.selectionEpoch
                    let terminalHost = RemoteWorkspaceTerminalHost(model: model, reference: session.reference,
                                                                  selectionEpoch: selectionEpoch)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.title).font(.headline)
                            Text(session.workingDirectoryDisplay).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            if let status = status(session) { StatusIndicator(spec: status, showsText: true) }
                        }
                        Spacer()
                        Text(controlText).foregroundStyle(model.inputEnabled ? .primary : .secondary)
                        if model.inputEnabled {
                            Button(Strings.releaseControl) { Task { await model.releaseControl() } }
                        } else {
                            Button(Strings.requestControl) { Task { await model.requestControl() } }
                                .disabled(!model.synchronized || isWaiting)
                        }
                    }.padding(12)
                    Text(Strings.remoteGridControlsPending).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
                    TerminalAttachmentView(host: terminalHost,
                        terminalID: session.reference.terminalID,
                        profile: profile, allowsInput: model.inputEnabled,
                        allowsLinkActivation: false,
                        inputAuthorization: { model.inputAuthorization(for: session.reference.terminalID) },
                        requiresInputAuthorization: true,
                        onDetach: { terminalHost.close() },
                        onUnavailable: { if model.selectionEpoch == selectionEpoch { model.unavailable() } })
                        .id(selectionEpoch)
                } else {
                    ContentUnavailableView(Strings.chooseRemoteSession, systemImage: "network")
                }
            }.padding(0)
        }
        .navigationTitle(model.label.isEmpty ? Strings.remoteWorkspace : model.label)
        .navigationSubtitle(model.deviceID.fingerprint)
        .task { await model.connect() }
        .background(RemoteWindowLifecycle {
            model.invalidateInput()
            if let onClose { onClose() }
            else { Task { await model.close() } }
        })
        .accessibilityIdentifier("remote-workspace")
    }
    private var connectionText: String {
        switch model.state.connection {
        case .disconnected: Strings.remoteDisconnected
        case .connecting: Strings.remoteConnecting
        case .connected: Strings.remoteConnected
        case .failed(let failure): Strings.remoteFailure(failure)
        }
    }
    private var isWaiting: Bool { if case .waiting = model.control { true } else { false } }
    private var controlText: String {
        switch model.control {
        case .controlling: model.inputEnabled ? Strings.remoteControlling : Strings.remoteSynchronizing
        case .waiting: Strings.waitingApproval
        case .failed(let failure): Strings.remoteFailure(failure)
        case .readOnly: model.synchronized ? Strings.remoteReadOnly : Strings.remoteSynchronizing
        }
    }
    private func status(_ session: RemoteSessionDescriptor) -> StatusIndicatorSpec? {
        let process: TerminalProcessState
        switch session.process {
        case .starting: process = .starting
        case .running: process = .running
        case .interrupted: process = .interrupted
        case .terminating: process = .terminating
        case .exited: process = .exited(code: session.exitCode)
        case .failedToStart: process = .failedToStart(reason: "")
        case .unavailable: process = .unavailable
        }
        return StatusIndicatorSpec.make(label: StatusLabel.label(for: session.activity), process: process)
    }
}
/// SwiftUI has no synchronous window-close callback. This narrow bridge owns one observer and
/// closes only the remote workspace represented by that exact NSWindow.
struct RemoteWindowLifecycle: NSViewRepresentable {
    let close: @MainActor () -> Void
    func makeNSView(context: Context) -> Observer { Observer(close: close) }
    func updateNSView(_ view: Observer, context: Context) {}
    final class Observer: NSView {
        let close: @MainActor () -> Void
        private var observer: NSObjectProtocol?
        private var hadWindow = false
        private var closed = false
        init(close: @escaping @MainActor () -> Void) { self.close = close; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func viewDidMoveToWindow() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else {
                // SwiftUI removed the workspace without closing its window. Treat that as the
                // same terminal-view teardown so the client connection and grant are released.
                if hadWindow { notifyClose() }
                return
            }
            hadWindow = true
            observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.notifyClose() }
            }
        }
        private func notifyClose() {
            guard !closed else { return }
            closed = true
            close()
        }
        isolated deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
#endif
