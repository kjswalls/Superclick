import Foundation
import SuperclickCore

/// Where the coordinator sent a request, and why (M3).
struct RouteInfo: Equatable {
    var projectID: String
    var project: String
    /// The folder the project's session runs in, for showing diff paths relative to it.
    var cwd: String?
    var agent: String
    var reason: String
    /// explicit, path, rule, recent, model or fallback.
    var step: String
    var confidence: Double?
    /// Low confidence: projects to offer with one tap.
    var ask: [ProjectRef]
}

/// A request's state as the daemon holds it, sent after the app reconnects.
struct RunSnapshot {
    var id: String
    /// The first line of what was asked.
    var asked: String
    var route: RouteInfo?
    var text: String
    var tools: [String]
    var approvals: [PendingApproval]
    var toolCalls: [ToolCallLine] = []
    var plan: [PlanStep] = []
    /// running, done or failed.
    var status: String
    var final: String?
    var error: String?
    var endedAt: Date?
}

struct ProjectRef: Equatable, Identifiable, Hashable {
    var id: String
    var name: String
}

struct ProjectRule: Equatable, Identifiable {
    var id: Int
    var kind: String
    var pattern: String
    var source: String
}

/// One "while you were away" card: a project's activity since you left (M4).
struct CatchUpCard: Identifiable, Equatable {
    struct Request: Identifiable, Equatable {
        var id: String
        var text: String
        /// running, waiting, done or failed.
        var status: String
        var startedAt: Date
        var endedAt: Date?
        var ran: [String]
        var changed: [String]
        var answer: String?
        var waiting: [PendingApproval]
    }
    var id: String { projectID }
    var projectID: String
    var project: String
    var summary: String
    var requests: [Request]
}

/// An agent the daemon can drive, and whether it's installed on this Mac.
struct AgentStatus: Equatable, Identifiable {
    var name: String
    var installed: Bool
    var path: String?
    var version: String?
    var installCommand: String?
    var installURL: String?
    var id: String { name }
}

/// A project as the daemon's registry holds it.
struct ProjectInfo: Equatable, Identifiable {
    static let inboxID = "inbox"
    var id: String
    var name: String
    var paths: [String]
    var description: String
    var summary: String
    var updatedAt: Date?
    var rules: [ProjectRule]
    /// The project's default agent ("Claude Code", "OpenClaw"); "/openclaw" in a request overrides it.
    var agent: String = "Claude Code"
    var isInbox: Bool { id == Self.inboxID }
}

/// What the daemon reports about one request.
enum ReplyEvent {
    /// Sent first on every run, and again when the request is moved to another project.
    case accepted(route: RouteInfo?, note: String)
    case delta(String)
    case tool(String)
    case approval(PendingApproval)
    /// ACP agents: a tool call's latest state (replace the line with the same id).
    case toolCall(ToolCallLine)
    /// ACP agents: the whole plan, each time it changes.
    case plan([PlanStep])
    /// The daemon no longer knew that approval (it timed out, or the daemon restarted), so it was denied.
    case approvalExpired(String)
    /// Someone answered it, here or in another window or a notification: drop it quietly.
    case approvalResolved(String)
    /// A move to another project didn't happen; the request keeps running where it was.
    case moveFailed(String)
    /// After a reconnect: the request's state as the daemon has it.
    case resync(RunSnapshot)
    case done(String)
    case error(String)
}

/// Talks to the local daemon over its WebSocket (DECISIONS: Swift app plus a
/// TypeScript daemon). The daemon runs the agent sessions and streams replies
/// back. Without it, the bubble still copies the request with its context.
@MainActor
final class DaemonClient: ObservableObject {
    enum State: Equatable {
        case notRunning, connecting, connected(version: String)

        var label: String {
            switch self {
            case .notRunning: return "· daemon off"
            case .connecting: return "· connecting…"
            case .connected: return "· daemon on"
            }
        }

        var help: String {
            switch self {
            case .notRunning:
                return "The Superclick daemon isn't running, so Enter copies the request with its context instead of asking Claude Code. Start it with `bun run start` in daemon/."
            case .connecting: return "Connecting to the Superclick daemon…"
            case .connected(let v): return "Connected to the Superclick daemon \(v)."
            }
        }
    }

    static let port = 47811

    @Published private(set) var state: State = .notRunning
    /// Every project, Inbox last. Pushed by the daemon whenever one changes.
    @Published private(set) var projects: [ProjectInfo] = []
    /// The last problem the daemon reported that isn't tied to a request (shown in Projects).
    @Published var lastError: String?
    /// The latest "while you were away" cards, newest request first.
    @Published private(set) var catchUp: [CatchUpCard] = []
    @Published private(set) var catchUpLoaded = false
    /// Which agents are installed (Claude Code for now). Empty until the daemon says.
    @Published private(set) var agents: [AgentStatus] = []
    var claudeCode: AgentStatus? { agents.first { $0.name == "Claude Code" } }
    /// Bumped whenever an approval is asked for, answered or gone, so the catch-up window refetches.
    @Published private(set) var approvalsChanged = 0
    /// A request the daemon is running that no bubble knows about (the app restarted). The
    /// controller makes a bubble for it so its answer and approvals aren't lost.
    var onOrphanRun: ((RunSnapshot) -> Void)?
    /// An agent called what_am_i_looking_at (M5): capture the front window and answer with `sendCapture`.
    var onCaptureRequest: ((_ requestID: String, _ screenshot: Bool, _ fullPage: Bool, _ project: String?) -> Void)?
    /// The agent's turn stopped while the app was capturing.
    var onCaptureCancel: ((_ requestID: String) -> Void)?
    /// An approval left the daemon (answered anywhere, expired, cancelled), whether or not a bubble has it,
    /// so its notification and catch-up card go away.
    var onApprovalGone: ((_ approvalID: String) -> Void)?
    /// Answers given while disconnected (from a notification, say), sent once the daemon is back.
    private var queuedAnswers: [[String: Any]] = []
    private var task: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .ephemeral)
    private var retry: Task<Void, Never>?
    private var handlers: [String: (ReplyEvent) -> Void] = [:]
    /// Requests that were running when the connection dropped, waiting for the daemon's sync.
    private var awaitingSync: Set<String> = []
    private var orphanTimer: Task<Void, Never>?

    /// The daemon writes a random token here (mode 0600) and only accepts
    /// connections that present it, so other local processes and web pages can't talk to it.
    static var tokenURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Superclick/daemon.token")
    }

    func connect() {
        retry?.cancel()
        guard let token = try? String(contentsOf: Self.tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            state = .notRunning
            scheduleRetry()
            return
        }
        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(Self.port)/v1")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 3
        let t = session.webSocketTask(with: req)
        task = t
        state = .connecting
        t.resume()
        send(["type": "hello", "client": "superclick-mac", "version": Self.appVersion])
        receive(on: t)
    }

    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === t else { return }
                switch result {
                case .failure:
                    self.task = nil
                    self.state = .notRunning
                    // Keep running requests: the daemon keeps working, and the sync after a
                    // reconnect brings them up to date. Give up on them if it stays away.
                    self.awaitingSync.formUnion(self.handlers.keys)
                    self.orphanTimer?.cancel()
                    self.orphanTimer = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(30))
                        guard let self, !Task.isCancelled, !self.isConnected else { return }
                        self.failAll("Lost the connection to the Superclick daemon.")
                    }
                    self.scheduleRetry()
                case .success(let message):
                    if case .string(let s) = message { self.handle(s) }
                    self.receive(on: t)
                }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "welcome":
            state = .connected(version: obj["version"] as? String ?? "?")
            let queued = queuedAnswers
            queuedAnswers = []
            queued.forEach(send)
            return
        case "agents":
            agents = (obj["agents"] as? [[String: Any]] ?? []).compactMap { a in
                guard let name = a["name"] as? String else { return nil }
                return AgentStatus(name: name, installed: a["installed"] as? Bool ?? false, path: a["path"] as? String,
                                   version: a["version"] as? String, installCommand: a["installCommand"] as? String,
                                   installURL: a["installURL"] as? String)
            }
            return
        case "projects":
            projects = (obj["projects"] as? [[String: Any]] ?? []).compactMap(Self.project)
            return
        case "error":
            lastError = obj["detail"] as? String ?? obj["error"] as? String
            return
        case "capture.request":
            if let rid = obj["requestId"] as? String {
                onCaptureRequest?(rid, obj["screenshot"] as? Bool ?? true, obj["fullPage"] as? Bool ?? false, obj["project"] as? String)
            }
            return
        case "capture.cancel":
            if let rid = obj["requestId"] as? String { onCaptureCancel?(rid) }
            return
        case "catchup":
            catchUp = (obj["cards"] as? [[String: Any]] ?? []).compactMap(Self.card)
            catchUpLoaded = true
            return
        case "sync":
            orphanTimer?.cancel()
            let runs = (obj["runs"] as? [[String: Any]] ?? [])
            var seen = Set<String>()
            for r in runs {
                guard let id = r["id"] as? String else { continue }
                guard let handler = handlers[id] else {
                    // The controller decides: a new bubble, or re-attaching one that gave up on it.
                    onOrphanRun?(Self.snapshot(r))
                    continue
                }
                seen.insert(id)
                let snap = Self.snapshot(r)
                handler(.resync(snap))
                if snap.status != "running" { handlers[id] = nil }
            }
            for id in awaitingSync where !seen.contains(id) {
                handlers.removeValue(forKey: id)?(.error("This request was lost when the daemon restarted. Ask again."))
            }
            awaitingSync = []
            return
        case "approval.expired", "approval.resolved":
            if let aid = obj["approvalId"] as? String { onApprovalGone?(aid) }
            approvalsChanged += 1
        case "approval.needed":
            approvalsChanged += 1
        default:
            break
        }
        guard let id = obj["id"] as? String, let handler = handlers[id] else { return }
        let str = { (k: String) in obj[k] as? String ?? "" }
        let event: ReplyEvent?
        switch type {
        case "request.accepted":
            event = .accepted(route: (obj["route"] as? [String: Any]).flatMap(Self.route), note: str("note"))
        case "reply.delta": event = .delta(str("text"))
        case "reply.tool": event = .tool(str("summary"))
        case "approval.needed":
            event = Self.approval(obj).map { ReplyEvent.approval($0) }
        case "reply.toolcall":
            event = (obj["call"] as? [String: Any]).flatMap(Self.toolCall).map { ReplyEvent.toolCall($0) }
        case "reply.plan":
            event = .plan(Self.plan(obj["entries"]))
        case "approval.expired": event = .approvalExpired(str("approvalId"))
        case "approval.resolved": event = .approvalResolved(str("approvalId"))
        case "reroute.failed": event = .moveFailed(str("message"))
        case "reply.done": event = .done(str("text"))
        case "reply.error": event = .error(str("message"))
        default: event = nil
        }
        guard let event else { return }
        handler(event)
        if case .done = event { handlers[id] = nil }
        if case .error = event { handlers[id] = nil }
    }

    private static func route(_ r: [String: Any]) -> RouteInfo? {
        guard let id = r["projectId"] as? String, let name = r["project"] as? String else { return nil }
        let ask = (r["ask"] as? [[String: Any]] ?? []).compactMap { a -> ProjectRef? in
            guard let id = a["id"] as? String, let name = a["name"] as? String else { return nil }
            return ProjectRef(id: id, name: name)
        }
        return RouteInfo(projectID: id, project: name, cwd: r["cwd"] as? String, agent: r["agent"] as? String ?? "Claude Code",
                         reason: r["reason"] as? String ?? "", step: r["step"] as? String ?? "",
                         confidence: (r["confidence"] as? NSNumber)?.doubleValue, ask: ask)
    }

    /// An approval as the daemon sends it, with the richer bubble's extras when the agent gives them.
    static func approval(_ a: [String: Any]) -> PendingApproval? {
        guard let id = a["approvalId"] as? String else { return nil }
        let summary = a["summary"] as? String ?? ""
        let options = (a["options"] as? [[String: Any]] ?? []).compactMap { o -> ApprovalOption? in
            guard let oid = o["id"] as? String, let name = o["name"] as? String, let kind = o["kind"] as? String,
                  ["allow_once", "allow_always", "reject_once", "reject_always"].contains(kind) else { return nil }
            return ApprovalOption(id: oid, name: name, kind: kind)
        }
        let diffs = (a["diffs"] as? [[String: Any]] ?? []).compactMap { d -> FileDiffView? in
            guard let path = d["path"] as? String else { return nil }
            let lines = (d["lines"] as? [[String: Any]] ?? []).compactMap { l -> FileDiffView.Line? in
                guard let op = l["op"] as? String, let text = l["text"] as? String else { return nil }
                return FileDiffView.Line(op: op, text: text, n: (l["n"] as? NSNumber)?.intValue)
            }
            return FileDiffView(path: path, added: (d["added"] as? NSNumber)?.intValue ?? 0,
                                removed: (d["removed"] as? NSNumber)?.intValue ?? 0, created: d["created"] as? Bool ?? false,
                                lines: lines, truncated: (d["truncated"] as? NSNumber)?.intValue ?? 0)
        }
        let command = (a["command"] as? [String: Any]).flatMap { c -> CommandView? in
            guard let line = c["line"] as? String else { return nil }
            return CommandView(line: line, cwd: c["cwd"] as? String)
        }
        return PendingApproval(id: id, tool: a["tool"] as? String ?? "", summary: summary,
                               detail: a["detail"] as? String ?? summary, options: options, kind: a["kind"] as? String,
                               diffs: diffs, command: command, extra: a["extra"] as? String)
    }

    private static func toolCall(_ c: [String: Any]) -> ToolCallLine? {
        guard let id = c["id"] as? String else { return nil }
        return ToolCallLine(id: id, title: c["title"] as? String ?? "", kind: c["kind"] as? String ?? "other",
                            status: c["status"] as? String ?? "pending", added: (c["added"] as? NSNumber)?.intValue,
                            removed: (c["removed"] as? NSNumber)?.intValue)
    }

    private static func plan(_ v: Any?) -> [PlanStep] {
        (v as? [[String: Any]] ?? []).compactMap { e in
            guard let content = e["content"] as? String else { return nil }
            return PlanStep(content: content, status: e["status"] as? String ?? "pending")
        }
    }

    private static func snapshot(_ r: [String: Any]) -> RunSnapshot {
        let approvals = (r["approvals"] as? [[String: Any]] ?? []).compactMap(Self.approval)
        return RunSnapshot(id: r["id"] as? String ?? "", asked: r["asked"] as? String ?? "",
                           route: (r["route"] as? [String: Any]).flatMap(Self.route), text: r["text"] as? String ?? "",
                           tools: r["tools"] as? [String] ?? [], approvals: approvals,
                           toolCalls: (r["toolCalls"] as? [[String: Any]] ?? []).compactMap(Self.toolCall),
                           plan: Self.plan(r["plan"]),
                           status: r["status"] as? String ?? "running", final: r["final"] as? String, error: r["error"] as? String,
                           endedAt: (r["endedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) })
    }

    private static func card(_ c: [String: Any]) -> CatchUpCard? {
        guard let pid = c["projectId"] as? String, let name = c["project"] as? String else { return nil }
        let date = { (v: Any?) in (v as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }
        let requests = (c["requests"] as? [[String: Any]] ?? []).compactMap { q -> CatchUpCard.Request? in
            guard let id = q["id"] as? String else { return nil }
            let waiting = (q["waiting"] as? [[String: Any]] ?? []).compactMap(Self.approval)
            return CatchUpCard.Request(
                id: id, text: q["text"] as? String ?? "", status: q["status"] as? String ?? "done",
                startedAt: date(q["startedAt"]) ?? Date(), endedAt: date(q["endedAt"]),
                ran: q["ran"] as? [String] ?? [], changed: q["changed"] as? [String] ?? [],
                answer: q["answer"] as? String, waiting: waiting)
        }
        return CatchUpCard(projectID: pid, project: name, summary: c["summary"] as? String ?? "", requests: requests)
    }

    private static func project(_ p: [String: Any]) -> ProjectInfo? {
        guard let id = p["id"] as? String, let name = p["name"] as? String else { return nil }
        let rules = (p["rules"] as? [[String: Any]] ?? []).compactMap { r -> ProjectRule? in
            guard let id = (r["id"] as? NSNumber)?.intValue, let kind = r["kind"] as? String,
                  let pattern = r["pattern"] as? String else { return nil }
            return ProjectRule(id: id, kind: kind, pattern: pattern, source: r["source"] as? String ?? "user")
        }
        let updated = (p["updatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return ProjectInfo(id: id, name: name, paths: p["paths"] as? [String] ?? [],
                           description: p["description"] as? String ?? "", summary: p["summary"] as? String ?? "",
                           updatedAt: updated, rules: rules, agent: p["agent"] as? String ?? "Claude Code")
    }

    /// Drops every running request with an error, so no bubble waits forever.
    private func failAll(_ message: String) {
        let hs = handlers
        handlers = [:]
        awaitingSync = []
        for h in hs.values { h(.error(message)) }
    }

    private func scheduleRetry() {
        retry?.cancel()
        retry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    /// Sends the request and what's left of its context to the agent. Returns
    /// the request id, or nil when the daemon isn't connected.
    @discardableResult
    func sendRequest(text: String, prompt: String, bundle: ContextBundle, fullPage: Bool, project: String? = nil,
                     onEvent: @escaping (ReplyEvent) -> Void) -> String? {
        guard isConnected,
              let bundleData = try? Self.encoder.encode(bundle),
              let bundleJSON = try? JSONSerialization.jsonObject(with: bundleData) else { return nil }
        let id = UUID().uuidString
        handlers[id] = onEvent
        var msg: [String: Any] = ["type": "request", "id": id, "text": text, "prompt": prompt, "fullPage": fullPage, "context": bundleJSON]
        if let project { msg["project"] = project }
        send(msg)
        return id
    }

    /// Moves a request to another project: an existing one by id, or by a typed name (new if no project has it).
    /// The request's events keep coming to the same handler, starting with a new `accepted`.
    func reroute(requestID: String, projectID: String?, name: String?, learn: Bool = true,
                 onEvent: @escaping (ReplyEvent) -> Void) {
        var msg: [String: Any] = ["type": "request.reroute", "id": requestID]
        if !learn { msg["learn"] = false }
        if let projectID { msg["project"] = projectID }
        if let name, !name.isEmpty { msg["name"] = name }
        handlers[requestID] = onEvent
        send(msg)
    }

    func refreshProjects() { send(["type": "projects.list"]) }

    /// Answers a capture request: the capture as Markdown, a base64 JPEG, or why nothing was captured.
    func sendCapture(requestID: String, markdown: String?, screenshot: String?, refused: String?) {
        var msg: [String: Any] = ["type": "capture.result", "requestId": requestID]
        if let markdown { msg["markdown"] = markdown }
        if let screenshot { msg["screenshot"] = screenshot }
        if let refused { msg["refused"] = refused }
        send(msg)
    }

    func fetchCatchUp(since: Date) {
        catchUpLoaded = false
        send(["type": "catchup.get", "since": (since.timeIntervalSince1970 * 1000).rounded()])
    }

    /// Listens to a request this app didn't start (see onOrphanRun).
    func attach(requestID: String, onEvent: @escaping (ReplyEvent) -> Void) {
        handlers[requestID] = onEvent
    }

    func saveProject(id: String?, name: String, paths: [String]? = nil, description: String? = nil, agent: String? = nil) {
        var p: [String: Any] = ["name": name]
        if let agent { p["agent"] = agent }
        if let id { p["id"] = id }
        if let paths { p["paths"] = paths }
        if let description { p["description"] = description }
        lastError = nil
        send(["type": "projects.save", "project": p])
    }

    func removeProject(id: String) { send(["type": "projects.remove", "id": id]) }

    func saveRule(projectID: String, kind: String, pattern: String) {
        lastError = nil
        send(["type": "rules.save", "projectId": projectID, "kind": kind, "pattern": pattern])
    }

    func removeRule(id: Int) { send(["type": "rules.remove", "id": id]) }

    /// `optionID` is one of the agent's own options (ACP agents); the daemon answers with it.
    func answerApproval(id: String, requestID: String?, allow: Bool, message: String?, optionID: String? = nil) {
        var obj: [String: Any] = ["type": "approval.answer", "approvalId": id, "allow": allow]
        if let optionID, message == nil { obj["optionId"] = optionID }
        if let requestID { obj["id"] = requestID }
        if let message, !message.isEmpty { obj["message"] = message }
        if isConnected { send(obj) } else { queuedAnswers.append(obj) }
    }

    /// Looks for installed agents again (after installing Claude Code, say).
    func checkAgents() { send(["type": "agents.check"]) }

    func cancel(requestID: String) {
        send(["type": "request.cancel", "id": requestID])
    }

    private func send(_ obj: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}
