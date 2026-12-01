#if os(macOS)
import Foundation
import MuxHavenCore
import SwiftUI

enum ConversationPaletteMode: Equatable, Sendable {
    case commands
    case files
    case agents
    case models
    case variants
    case subagents
}

enum ConversationPaletteAction: Equatable, Sendable {
    case copyLast
    case compact
    case showModels
    case showAgents
    case showVariants
    case showSubagents
    case background
    case interrupt
    case runCommand(name: String)
    case selectAgent(String)
    case selectModel(providerID: String, modelID: String, variant: String?)
    case selectVariant(providerID: String, modelID: String, variant: String)
    case insertFile(String)
    case showSession(HarnessSessionID)
}

struct ConversationPaletteItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String?
    let action: ConversationPaletteAction
}

/// Detects the active slash or `@` token from the raw composer text. A completed token
/// (followed by whitespace) no longer opens a menu.
struct ConversationPaletteTrigger: Equatable, Sendable {
    let mode: ConversationPaletteMode
    let query: String

    static func detect(text: String) -> Self? {
        guard let last = text.last, !last.isWhitespace else { return nil }
        if text.hasPrefix("/") {
            guard !text.contains(where: \.isWhitespace) else { return nil }
            return Self(mode: .commands, query: String(text.dropFirst()))
        }
        guard let token = text.split(whereSeparator: \.isWhitespace).last,
              token.hasPrefix("@") else { return nil }
        return Self(mode: .files, query: String(token.dropFirst()))
    }
}

/// Display-side ownership for a location-scoped file lookup. The baseline rechecks only the
/// search token; the authoritative location is recorded but not consulted on invalidation or
/// completion, which is the stale-display defect under test.
struct ConversationFileSearchState: Equatable, Sendable {
    private(set) var token = UUID()
    private(set) var location: OpenCodeLocationContext?
    private(set) var results: [String] = []
    private(set) var inFlight = false

    mutating func begin(location: OpenCodeLocationContext?) -> UUID {
        token = UUID()
        self.location = location
        results = []
        inFlight = location != nil
        return token
    }

    mutating func clearResults() {
        results = []
        inFlight = false
    }

    mutating func reset() {
        token = UUID()
        location = nil
        results = []
        inFlight = false
    }

    mutating func invalidateLocation(_ nextLocation: OpenCodeLocationContext?) {
        guard location != nextLocation else { return }
        token = UUID()
        location = nextLocation
        results = []
        inFlight = false
    }

    mutating func finish(
        token: UUID, location nextLocation: OpenCodeLocationContext?, results: [String]
    ) -> Bool {
        guard token == self.token, location == nextLocation else { return false }
        self.results = results
        inFlight = false
        return true
    }

    func canSelect(_ path: String, location nextLocation: OpenCodeLocationContext?) -> Bool {
        guard location == nextLocation else { return false }
        return results.contains(path)
    }
}

/// Pure palette content built from the current typed Host state. Location-dependent lists and
/// file queries stay disabled until an explicit location context is resolved.
enum ConversationCommandPaletteModel {
    static func canUseOptions(_ state: OpenCodeConversationState?) -> Bool {
        state?.location != nil
    }

    static func items(
        mode: ConversationPaletteMode,
        query: String,
        state: OpenCodeConversationState?,
        files: [String]
    ) -> [ConversationPaletteItem] {
        guard let state else { return [] }
        switch mode {
        case .commands:
            return commands(query: query, state: state)
        case .files:
            guard canUseOptions(state) else { return [] }
            return files
                .filter { matches($0, query: query) }
                .map { path in
                    ConversationPaletteItem(
                        id: "file.\(path)", title: path, detail: nil,
                        action: .insertFile(path)
                    )
                }
        case .agents:
            guard canUseOptions(state) else { return [] }
            return state.options.agents
                .filter { matches($0.name, query: query) }
                .map { agent in
                    ConversationPaletteItem(
                        id: "agent.\(agent.name)", title: agent.name, detail: nil,
                        action: .selectAgent(agent.name)
                    )
                }
        case .models:
            guard canUseOptions(state) else { return [] }
            return state.options.models
                .filter { matches($0.name, query: query) || matches($0.providerName, query: query) }
                .map { model in
                    ConversationPaletteItem(
                        id: "model.\(model.providerID).\(model.id)",
                        title: model.name, detail: model.providerName,
                        action: .selectModel(
                            providerID: model.providerID, modelID: model.id, variant: nil
                        )
                    )
                }
        case .variants:
            guard canUseOptions(state), let model = currentModel(state) else { return [] }
            return model.variants
                .filter { matches($0, query: query) }
                .map { variant in
                    ConversationPaletteItem(
                        id: "variant.\(model.providerID).\(model.id).\(variant)",
                        title: variant, detail: model.name,
                        action: .selectVariant(
                            providerID: model.providerID, modelID: model.id, variant: variant
                        )
                    )
                }
        case .subagents:
            return state.bottom.subagents
                .filter { matches($0.title, query: query) }
                .map { child in
                    ConversationPaletteItem(
                        id: "subagent.\(child.id.rawValue)", title: child.title,
                        detail: child.running ? Strings.working : nil,
                        action: .showSession(child.id)
                    )
                }
        }
    }

    private static func commands(
        query: String, state: OpenCodeConversationState
    ) -> [ConversationPaletteItem] {
        var result: [ConversationPaletteItem] = [
            .init(id: "local.copy", title: "/copy", detail: Strings.openCodeCopyLastReply,
                  action: .copyLast),
            .init(id: "local.compact", title: "/compact", detail: Strings.openCodeCompactConversation,
                  action: .compact),
            .init(id: "local.models", title: "/models", detail: Strings.openCodeShowModels,
                  action: .showModels),
            .init(id: "local.agents", title: "/agents", detail: Strings.openCodeShowAgents,
                  action: .showAgents),
            .init(id: "local.variants", title: "/variants", detail: Strings.openCodeShowVariants,
                  action: .showVariants),
            .init(id: "local.subagents", title: "/subagents", detail: Strings.openCodeShowSubagents,
                  action: .showSubagents)
        ]
        if state.bottom.running {
            result.append(.init(
                id: "local.background", title: "/background",
                detail: Strings.openCodeMoveBackground, action: .background
            ))
            result.append(.init(
                id: "local.interrupt", title: "/interrupt",
                detail: Strings.openCodeInterruptHint, action: .interrupt
            ))
        }
        for command in state.options.commands {
            let item = ConversationPaletteItem(
                id: "server.\(command.name)", title: "/\(command.name)",
                detail: command.description, action: .runCommand(name: command.name)
            )
            result.append(item)
        }
        return result.filter { matches($0.title, query: query) || matches($0.detail, query: query) }
    }

    static func currentModel(_ state: OpenCodeConversationState) -> OpenCodeModelOption? {
        let bottom = state.bottom
        return state.options.models.first { model in
            let providerMatches = bottom.provider.isEmpty
                || model.providerName == bottom.provider || model.providerID == bottom.provider
            let modelMatches = bottom.model.isEmpty
                || model.name == bottom.model || model.id == bottom.model
            return providerMatches && modelMatches && !model.variants.isEmpty
        }
    }

    private static func matches(_ value: String?, query: String) -> Bool {
        guard let value else { return query.isEmpty }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return value.localizedCaseInsensitiveContains(trimmed)
    }
}

/// A small keyboard-navigable palette. It owns no Host or provider parsing; the caller passes
/// items derived from typed state and interprets the selected action with the current owner.
struct ConversationCommandPalette: View {
    let mode: ConversationPaletteMode
    @Binding var query: String
    let items: [ConversationPaletteItem]
    let isLoading: Bool
    let onSelect: (ConversationPaletteItem) -> Void
    let onCancel: () -> Void

    @State private var highlighted = 0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                TextField(Strings.openCodePaletteSearch, text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(.body, design: .monospaced))
                    .focused($focused)
                    .onSubmit(selectHighlighted)
                    .onMoveCommand(perform: move)
                    .onExitCommand(perform: onCancel)
                if isLoading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider().overlay(Color(nsColor: NightSlate.raisedBorder))
            if items.isEmpty {
                Text(isLoading ? Strings.openCodeLoading : Strings.openCodePaletteEmpty)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            Button {
                                onSelect(item)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(item.title)
                                        .font(.system(.body, design: .monospaced))
                                    Spacer(minLength: 12)
                                    if let detail = item.detail {
                                        Text(detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                                .background(
                                    index == highlighted
                                        ? Color(nsColor: NightSlate.selection) : Color.clear
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .background(Color(nsColor: NightSlate.raised))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color(nsColor: NightSlate.raisedBorder), lineWidth: 1)
        )
        .onAppear { focused = true }
        .onChange(of: items) {
            if highlighted >= items.count { highlighted = max(0, items.count - 1) }
        }
    }

    private var icon: String {
        switch mode {
        case .files: "doc.text.magnifyingglass"
        case .agents, .models, .variants, .subagents: "slider.horizontal.3"
        case .commands: "terminal"
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        guard !items.isEmpty else { return }
        switch direction {
        case .up:
            highlighted = highlighted == 0 ? items.count - 1 : highlighted - 1
        case .down:
            highlighted = highlighted == items.count - 1 ? 0 : highlighted + 1
        default:
            break
        }
    }

    private func selectHighlighted() {
        guard items.indices.contains(highlighted) else { return }
        onSelect(items[highlighted])
    }
}
#endif
