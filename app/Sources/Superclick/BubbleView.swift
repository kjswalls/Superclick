import AppKit
import SuperclickCore
import SwiftUI

/// The bubble, top to bottom: context chips → request → routing chip →
/// reply (with any approval) → actions → footer.
struct BubbleView: View {
    @ObservedObject var model: BubbleModel
    @ObservedObject var daemon: DaemonClient
    var onSubmit: () -> Void
    var onClose: () -> Void
    var onPaste: () -> Void
    var onApproval: (_ approvalID: String, _ allow: Bool, _ option: ApprovalOption?) -> Void
    /// Move the request: a project id or a typed name, and whether the move should teach a rule.
    var onMove: (String?, String?, Bool) -> Void
    var onStop: () -> Void
    var onHeightChange: (CGFloat) -> Void

    @FocusState private var inputFocused: Bool
    static let width: CGFloat = 460
    static let margin: CGFloat = 14 // room for the glow halo and shadow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChipsRow(
                chips: model.chips, width: Self.width - 28, expanded: $model.chipsExpanded,
                onRemove: { chip in
                    if case .item(let kind) = chip.kind { model.remove(kind) }
                },
                onToggle: { _ in model.fullPage.toggle() })
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 2)

            HStack(alignment: .center, spacing: 6) {
                TextField(model.phase == .done ? "Reply…" : "Ask anything…", text: $model.request, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .onSubmit(onSubmit)
                    .disabled(model.isBusy)
                Button(action: onSubmit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(model.request.isEmpty ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(daemon.isConnected ? "Send to \(model.agentName)" : "Copy the request with its context")
                .disabled(model.isBusy || model.request.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.leading, 18)
            .padding(.trailing, 12)
            .padding(.top, 12)
            .padding(.bottom, 14)

            if model.phase != .none {
                ReplyView(model: model, projects: daemon.projects, onPaste: onPaste, onApproval: onApproval,
                          onMove: onMove, onStop: onStop)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
            }

            if let status = model.status {
                Text(status)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }

            Divider().opacity(0.6)
            footer
        }
        .frame(width: Self.width)
        .glass(cornerRadius: 16)
        .rainbowEdge(token: model.glowToken)
        .shadow(color: .black.opacity(0.28), radius: 22, y: 12)
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
        .padding(Self.margin)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
        .onAppear { inputFocused = true }
        .onExitCommand(perform: onClose)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            AgentMark()
            Text(model.agentName)
                .font(.system(size: 12, weight: .medium))
            Text(daemon.state.label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .help(daemon.state.help)
            Spacer()
            if model.phase == .done {
                KeyHint(keys: "⌘↵", label: "paste here")
            } else if model.isBusy {
                KeyHint(keys: "⌘.", label: "stop")
                KeyHint(keys: "esc", label: "hide; keeps working")
            } else {
                KeyHint(keys: "↵", label: daemon.isConnected ? "send" : "copy with context")
            }
            if !model.isBusy { KeyHint(keys: "esc", label: "close") }
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
    }
}

/// The agent's answer as it streams, the approval card, and the actions.
struct ReplyView: View {
    @ObservedObject var model: BubbleModel
    var projects: [ProjectInfo]
    var onPaste: () -> Void
    var onApproval: (_ approvalID: String, _ allow: Bool, _ option: ApprovalOption?) -> Void
    var onMove: (String?, String?, Bool) -> Void
    var onStop: () -> Void
    @FocusState private var replyFocused: Bool
    @FocusState private var moveFocused: Bool
    /// A deliberate move teaches a rule; answering "not sure where this goes" doesn't.
    @State private var moveLearns = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if model.route != nil { routeChip }
                Spacer(minLength: 0)
                if model.isBusy {
                    Button("Stop", action: onStop)
                        .keyboardShortcut(".", modifiers: .command)
                        .controlSize(.small)
                        .help("Stop this request (⌘.)")
                }
            }

            if model.needsRouteChoice, let r = model.route { routeChoice(r) }
            if model.showMove { moveField }

            // ACP agents: the agent's plan, ticking off as it goes.
            // While an approval waits, the plan shrinks to its current step so the card fits.
            if !model.plan.isEmpty { PlanView(steps: model.plan, slim: model.approval != nil) }

            if model.toolCalls.isEmpty {
                ForEach(Array(model.toolLines.enumerated()), id: \.offset) { _, line in
                    Label(line, systemImage: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else {
                // One quiet line per tool call, updated in place with its status (and an edit's size).
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.toolCalls.suffix(model.approval == nil ? 6 : 3)) { ToolCallRow(call: $0) }
                }
            }

            if model.phase == .waiting && model.replyText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Thinking…").foregroundStyle(.secondary)
                }
                .font(.system(size: 13))
            }

            if !model.replyText.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(Self.markdown(model.replyText))
                            .font(.system(size: 13.5))
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxHeight: model.approval == nil ? 320 : 110)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: model.replyText) { _, _ in
                        if model.isBusy { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
            }

            if let a = model.approval { approvalCard(a) }

            if model.phase == .done {
                HStack(spacing: 8) {
                    Button(action: onPaste) {
                        Label("Paste here", systemImage: "arrow.down.doc")
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.answerText, forType: .string)
                    }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .controlSize(.small)
                    Spacer()
                }
            }
        }
    }

    /// "→ shop": tap to move the request to another project (SPEC: one-tap reroute).
    private var routeChip: some View {
        Menu {
            Section("Move to") {
                ForEach(projects.filter { $0.id != model.route?.projectID }) { p in
                    Button(p.name) { onMove(p.id, nil, true) }
                }
            }
            Divider()
            Button("Another project…") {
                model.showMove = true
                moveLearns = true
                moveFocused = true
            }
        } label: {
            Text(model.routeLabel ?? "")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .help((model.routeReason.map { "Why: \($0). " } ?? "") + "Click to move it to another project.")
    }

    /// Low confidence: "shop or Inbox?" with one tap, or type another.
    private func routeChoice(_ r: RouteInfo) -> some View {
        HStack(spacing: 6) {
            Text("Not sure where this goes:")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            // Answering the question moves this request only; it doesn't teach a rule.
            ForEach(r.ask) { p in
                Button(p.name) { onMove(p.id, nil, false) }
            }
            Button("Keep in \(r.project)") { model.settleRoute() }
            Button("Other…") {
                model.showMove = true
                moveLearns = false
                moveFocused = true
            }
            .buttonStyle(.borderless)
        }
        .controlSize(.small)
    }

    private var moveField: some View {
        HStack(spacing: 6) {
            TextField("Project name, existing or new", text: $model.moveName)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12.5))
                .focused($moveFocused)
                .onSubmit(submitMove)
            Button("Move", action: submitMove)
                .disabled(model.moveName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel") { model.showMove = false }
                .buttonStyle(.borderless)
        }
        .controlSize(.small)
    }

    private func submitMove() {
        let name = model.moveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let p = projects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            onMove(p.id, nil, moveLearns)
        } else {
            onMove(nil, name, moveLearns)
        }
    }

    private func approvalCard(_ a: PendingApproval) -> some View {
        let typed = !model.approvalReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color(hex: 0xD2832A))
                Text(a.options.isEmpty ? "\(a.tool) needs your OK" : a.summary)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let kind = a.kind.flatMap(Self.kindLabel) {
                    Text(kind)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.12)))
                }
                Spacer()
                if model.approvals.count > 1 {
                    Text("1 of \(model.approvals.count)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            if !a.diffs.isEmpty || a.command != nil {
                // The change itself: a diff for each file, or the command and where it runs.
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let c = a.command { CommandBlock(command: c) }
                        ForEach(Array(a.diffs.enumerated()), id: \.offset) { _, d in DiffBlock(diff: d, cwd: model.route?.cwd) }
                    }
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
                // Anything else the agent sent (its note, env, flags), whole: nothing is approved unseen.
                if let extra = a.extra, !extra.isEmpty {
                    ScrollView {
                        Text(extra)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 90)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                // The whole input, never cut short: the end of a command is where trouble hides.
                ScrollView {
                    Text(a.detail.isEmpty ? a.summary : a.detail)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            if !typed {
                if a.options.isEmpty {
                    HStack(spacing: 6) {
                        Button("Allow") { onApproval(a.id, true, nil) }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: .command)
                        Button("Deny") { onApproval(a.id, false, nil) }
                        Spacer()
                    }
                    .controlSize(.small)
                } else {
                    // The agent's own choices, in a row when they fit and stacked when they don't.
                    // The first "allow once" is the default (⌘↩); no other button takes that key.
                    let primary = a.options.first { $0.kind == "allow_once" }?.id
                    let buttons = ForEach(a.options) { o in
                        OptionButton(option: o, primary: o.id == primary) { onApproval(a.id, o.isAllow, o) }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            buttons
                            Spacer(minLength: 0)
                        }
                        VStack(alignment: .leading, spacing: 4) { buttons }
                    }
                    .controlSize(.small)
                }
            }
            // Every choice also takes typed input (DECISIONS).
            HStack(spacing: 6) {
                TextField("Or tell \(model.agentName) what to do instead…", text: $model.approvalReply)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .focused($replyFocused)
                    .onSubmit { if typed { onApproval(a.id, false, nil) } }
                if typed {
                    Button("Send instead") { onApproval(a.id, false, nil) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(Color(hex: 0xF0B04B, opacity: 0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(hex: 0xF0B04B, opacity: 0.3)))
    }

    /// App-owned words for ACP's tool kinds; anything else isn't shown.
    static func kindLabel(_ kind: String) -> String? {
        ["read": "read", "edit": "edit", "delete": "delete", "move": "move", "search": "search",
         "execute": "command", "fetch": "web", "think": "think", "switch_mode": "mode"][kind]
    }

    /// Inline Markdown (bold, code, links) with the line breaks kept.
    static func markdown(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}

/// The engraved copper plate for Claude Code: our own generic spark glyph
/// cut into a metal-tinted tile (DECISIONS, mockup round 4).
struct AgentMark: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(LinearGradient(colors: [Color(hex: 0xE7B08C), Color(hex: 0xC98059)], startPoint: .top, endPoint: .bottom))
            .frame(width: 18, height: 18)
            .overlay {
                Image(systemName: "sparkle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x6E3416))
                    .shadow(color: .white.opacity(0.35), radius: 0, y: 0.6)
            }
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
    }
}

struct KeyHint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 16)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            Text(label)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
    }
}

/// One of an ACP agent's own approval choices. Its icon comes from the option's kind, not the agent's
/// wording, so "Always" and "Reject" read the same whatever the agent calls them.
struct OptionButton: View {
    var option: ApprovalOption
    var primary: Bool
    var action: () -> Void

    private var symbol: String {
        switch option.kind {
        case "allow_once": return "checkmark"
        case "allow_always": return "checkmark.seal"
        case "reject_always": return "nosign"
        default: return "xmark"
        }
    }

    /// Superclick's own words for what the button does; the agent's wording only follows in grey.
    private var label: String {
        switch option.kind {
        case "allow_once": return "Allow once"
        case "allow_always": return "Always allow"
        case "reject_always": return "Always reject"
        default: return "Reject"
        }
    }

    private var help: String {
        switch option.kind {
        case "allow_once": return "Allows this once."
        case "allow_always": return "Allows this and similar requests from now on, without asking."
        case "reject_always": return "Rejects this and similar requests from now on."
        default: return "Rejects this."
        }
    }

    var body: some View {
        let agentWords = option.name.caseInsensitiveCompare(label) == .orderedSame ? nil : option.name
        let button = Button(action: action) {
            HStack(spacing: 4) {
                Label(label, systemImage: symbol)
                    .foregroundStyle(option.isAllow ? AnyShapeStyle(primary ? Color.white : Color.primary) : AnyShapeStyle(Color.red))
                if let agentWords {
                    Text("· \(agentWords)")
                        .foregroundStyle(primary ? AnyShapeStyle(Color.white.opacity(0.75)) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .help(help + (agentWords.map { " The agent calls it \u{201C}\($0)\u{201D}." } ?? ""))
        if primary {
            button.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

/// The agent's step list: done steps struck through, the current one in bold.
struct PlanView: View {
    var steps: [PlanStep]
    /// Only the current step (while an approval needs the room).
    var slim = false

    /// At most six steps around the current one, or just the current one when slim.
    private var shown: [PlanStep] {
        let current = steps.firstIndex { $0.status == "in_progress" } ?? steps.firstIndex { $0.status != "completed" } ?? max(steps.count - 1, 0)
        if slim { return steps.isEmpty ? [] : [steps[current]] }
        let start = max(0, min(current - 2, steps.count - 6))
        return Array(steps[start..<min(steps.count, start + 6)])
    }

    var body: some View {
        let done = steps.filter { $0.status == "completed" }.count
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("Plan").font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Text("\(min(done + 1, steps.count)) of \(steps.count)").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusDot(status: step.status)
                    Text(step.content)
                        .font(.system(size: 12.5, weight: step.status == "in_progress" ? .semibold : .regular))
                        .strikethrough(step.status == "completed", color: Color.secondary.opacity(0.5))
                        .foregroundStyle(step.status == "completed" ? .secondary : .primary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Done (green tick), running (spinner), failed (red cross) or waiting (empty ring).
struct StatusDot: View {
    var status: String

    var body: some View {
        Group {
            switch status {
            case "completed":
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(hex: 0x17905F))
            case "in_progress":
                ProgressView().controlSize(.mini).scaleEffect(0.7)
            case "failed":
                Image(systemName: "xmark.circle.fill").foregroundStyle(Color(hex: 0xC8323C))
            default:
                Image(systemName: "circle").foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 11))
        .frame(width: 14, height: 14)
    }
}

struct ToolCallRow: View {
    var call: ToolCallLine

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(status: call.status)
            Text(call.title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if let a = call.added, let r = call.removed {
                Text("+\(a)").foregroundStyle(Color.green)
                Text("−\(r)").foregroundStyle(Color.red)
            }
        }
        .font(.system(size: 11, design: .monospaced))
    }
}

/// A file's diff on the dark code background, as in the round 7 mockup.
struct DiffBlock: View {
    var diff: FileDiffView
    /// The project's folder: paths inside it show relative to it, and paths outside it are flagged.
    var cwd: String?

    private var inside: Bool {
        guard let cwd else { return true }
        let base = cwd.hasSuffix("/") ? cwd : cwd + "/"
        return diff.path.hasPrefix(base)
    }

    /// The whole path (relative inside the project), never shortened to its last parts.
    private var shownPath: String {
        if let cwd, inside { return String(diff.path.dropFirst(cwd.hasSuffix("/") ? cwd.count : cwd.count + 1)) }
        return ProjectRowPath.tilde(diff.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if !inside {
                    Text("outside the project")
                        .foregroundStyle(Color(hex: 0xF0B04B))
                }
                Text(shownPath + (diff.created ? " (new)" : ""))
                    .foregroundStyle(Color(hex: 0x8B90A0))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(diff.path)
                Spacer()
                Text("+\(diff.added)").foregroundStyle(Color(hex: 0x6FD9A8))
                Text("−\(diff.removed)").foregroundStyle(Color(hex: 0xF59AA0))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            Divider().overlay(Color.white.opacity(0.06))
            ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, l in
                if l.op == "@" {
                    Text("@@ \(l.text)")
                        .foregroundStyle(Color(hex: 0x6E7381))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.03))
                } else {
                    HStack(spacing: 0) {
                        Text(l.n.map { "\($0)" } ?? "")
                            .foregroundStyle(Color(hex: 0x4E5260))
                            .frame(width: 28, alignment: .trailing)
                            .padding(.trailing, 6)
                        Text(l.op == " " ? " " : (l.op == "-" ? "−" : "+"))
                            .foregroundStyle(l.op == "+" ? Color(hex: 0x6FD9A8) : Color(hex: 0xF59AA0))
                            .frame(width: 12, alignment: .leading)
                        // Long lines wrap: the end of a line is where trouble hides.
                        Text(l.text)
                            .foregroundStyle(Color(hex: 0xD7DAE0))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .background(l.op == "+" ? Color(hex: 0x2EAA6E, opacity: 0.18) : l.op == "-" ? Color(hex: 0xDC4650, opacity: 0.18) : .clear)
                }
            }
            if diff.truncated > 0 {
                Text("… \(diff.truncated) more lines")
                    .foregroundStyle(Color(hex: 0x6E7381))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
        .background(Color(hex: 0x1E1F24), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// A command to approve, shown whole, and where it runs.
struct CommandBlock: View {
    var command: CommandView

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            (Text("$ ").foregroundColor(Color(hex: 0x6E7381)) + Text(command.line).foregroundColor(Color(hex: 0xD7DAE0)))
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let cwd = command.cwd {
                Text("in \(BubbleModel.shortPath(cwd))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(hex: 0x6E7381))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(hex: 0x1E1F24), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
