#if os(macOS)
import SwiftUI
import MuxHavenCore

struct SSHObservationView: View {
    @State private var model = SSHObservationModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField(Strings.observationAlias, text: $model.alias).frame(width: 150)
                TextField(Strings.observationHelper, text: $model.helper)
                Button(Strings.reconnect) { model.reconnect() }
            }
            Text(Strings.observationDisclaimer).font(.callout).foregroundStyle(.secondary)
            if model.connecting { ProgressView().controlSize(.small) }
            if let problem = model.problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            if model.isStale { Label(Strings.observationStale, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if let hello = model.hello {
                Text("\(model.source) · Host \(hello.hostID.uuidString) · \(hello.hostVersion ?? "—") (\(hello.hostBuild ?? "—")) · wire \(hello.hostWireVersion) · status \(hello.statusRevision ?? 0)")
                    .font(.caption).textSelection(.enabled)
                if !hello.supportsReliableStatus { Text(Strings.observationOldStatus).foregroundStyle(.orange) }
            }
            if let date = model.fetchedAt {
                LabeledContent(Strings.lastObservation) { Text(date, format: .dateTime.hour().minute().second()) }.font(.caption)
            }
            HSplitView {
                List(model.sessions, selection: $model.selectedID) { session in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.customName ?? session.title).lineLimit(1)
                        Text(session.workingDirectory).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        HStack {
                            Text((session.activity?.harness ?? session.harness).displayName)
                            Text(Strings.processLabel(session.process))
                            if let spec = StatusIndicatorSpec.make(label: session.statusLabel, process: session.process) {
                                StatusIndicator(spec: spec, showsElapsed: false, showsText: true)
                            }
                        }.font(.caption)
                    }.tag(session.id)
                }.frame(minWidth: 260)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let session = model.sessions.first(where: { $0.id == model.selectedID }),
                           let result = session.activity?.status.lastTurnResult {
                            LabeledContent(Strings.previousTurnResult, value: Strings.turnResult(result.status))
                        }
                        Text(Strings.observationPreview).font(.headline)
                        if let date = model.previewAt {
                            Text(date, format: .dateTime.hour().minute().second()).font(.caption)
                        }
                        Text(model.preview?.lines.joined(separator: "\n") ?? Strings.observationNoPreview)
                            .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.padding()
                }.frame(minWidth: 300)
            }
        }
        .padding().frame(minWidth: 760, minHeight: 420)
        .onDisappear { model.close() }
    }
}
#endif
