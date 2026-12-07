import type { Database } from "bun:sqlite";
import type { AgentAdapter, AgentSession } from "./agents/adapter.ts";
import type { Summarizer } from "./agents/quick.ts";
import type { Project, ProjectRegistry } from "./projects.ts";

export { gitRoot } from "./projects.ts";

export interface SessionInfo {
  projectId: string;
  agent: string;
  summary: string;
  updatedAt: number;
}

/**
 * One long-lived agent session per project (SPEC: "each project is a folder
 * with its own long-lived agent session"). The agent's session id and the
 * running summary are saved, so a restarted daemon picks the conversation up again.
 */
export class SessionManager {
  /** Keyed by project id and agent name: a request can go to a project's other agent (/openclaw). */
  private sessions = new Map<string, AgentSession>();
  private readonly adapters: AgentAdapter[];
  /** Summary updates run one after another per project, so two finishing turns can't overwrite each other. */
  private summaryChain = new Map<string, Promise<void>>();

  /** The first adapter is the default, for projects whose agent isn't available. */
  constructor(
    adapters: AgentAdapter | AgentAdapter[],
    private readonly registry: ProjectRegistry,
    private readonly db: Database,
    private readonly summarizer?: Summarizer,
  ) {
    this.adapters = Array.isArray(adapters) ? adapters : [adapters];
    if (!this.adapters.length) throw new Error("SessionManager needs an agent adapter");
  }

  /** The default agent's name. */
  get agentName(): string {
    return this.adapters[0]!.name;
  }

  get agentNames(): string[] {
    return this.adapters.map((a) => a.name);
  }

  /** The adapter for a name, ignoring case and spaces ("openclaw", "Claude Code", "claudecode"), or undefined. */
  adapterNamed(name: string): AgentAdapter | undefined {
    const key = (n: string) => n.toLowerCase().replace(/[^a-z0-9]/g, "");
    const k = key(name);
    return this.adapters.find((a) => key(a.name) === k) ?? (k === "claude" ? this.adapters.find((a) => key(a.name) === "claudecode") : undefined);
  }

  /** The agent a request runs on: the one asked for, else the project's own, else the default. */
  agentFor(project: Project, override?: string): AgentAdapter {
    return (override ? this.adapterNamed(override) : undefined) ?? this.adapterNamed(project.agent) ?? this.adapters[0]!;
  }

  session(project: Project, override?: string): AgentSession {
    const adapter = this.agentFor(project, override);
    const key = `${project.id}\u0000${adapter.name}`;
    let s = this.sessions.get(key);
    if (!s) {
      s = adapter.startSession({
        cwd: this.registry.folder(project),
        resumeId: this.savedSessionId(project.id, adapter.name),
        onSessionId: (id) => this.saveSessionId(project.id, adapter.name, id),
        projectId: project.id,
      });
      this.sessions.set(key, s);
    }
    return s;
  }

  /**
   * Ends a project's sessions (it was removed, or its folder changed): their
   * turns stop and their approvals are denied. The next request starts fresh
   * sessions in the new folder rather than loading the old conversations, so a
   * stopping turn's late output can't land in the new session.
   */
  drop(projectId: string) {
    this.db.query("DELETE FROM agent_sessions WHERE project_id = ?").run(projectId);
    this.db.query("UPDATE sessions SET sdk_session_id = NULL WHERE project_id = ?").run(projectId);
    for (const [key, s] of this.sessions) {
      if (key.split("\u0000")[0] !== projectId) continue;
      s.cancel();
      this.sessions.delete(key);
    }
  }

  private savedSessionId(projectId: string, agent: string): string | undefined {
    const row = this.db.query("SELECT session_id FROM agent_sessions WHERE project_id = ? AND agent = ?").get(projectId, agent) as { session_id: string } | null;
    if (row) return row.session_id;
    // Saved before there was more than one agent: only Claude Code's, in sessions.
    const old = this.db.query("SELECT sdk_session_id FROM sessions WHERE project_id = ? AND agent = ?").get(projectId, agent) as { sdk_session_id: string | null } | null;
    return old?.sdk_session_id ?? undefined;
  }

  private saveSessionId(projectId: string, agent: string, id: string) {
    if (!this.registry.get(projectId)) return;
    this.db.query("INSERT OR REPLACE INTO agent_sessions (project_id, agent, session_id, updated_at) VALUES (?, ?, ?, ?)")
      .run(projectId, agent, id, Date.now());
  }

  summary(projectId: string): string {
    const row = this.db.query("SELECT summary FROM sessions WHERE project_id = ?").get(projectId) as { summary: string } | null;
    return row?.summary ?? "";
  }

  info(): SessionInfo[] {
    const rows = this.db.query("SELECT project_id, agent, summary, updated_at FROM sessions").all() as
      { project_id: string; agent: string; summary: string; updated_at: number }[];
    return rows.map((r) => ({ projectId: r.project_id, agent: r.agent, summary: r.summary, updatedAt: r.updated_at }));
  }

  /** Updates the running summary after a turn. Never blocks the reply; a failed model call keeps the last summary. */
  updateSummary(projectId: string, request: string, answer: string): Promise<void> {
    const next = (this.summaryChain.get(projectId) ?? Promise.resolve()).then(() => this.writeSummary(projectId, request, answer), () => {});
    this.summaryChain.set(projectId, next);
    return next;
  }

  private async writeSummary(projectId: string, request: string, answer: string): Promise<void> {
    if (!this.registry.get(projectId)) return;
    const previous = this.summary(projectId);
    const fallback = `Last asked: ${request.split("\n")[0]!.slice(0, 160)}`;
    const next = (await this.summarizer?.summarize(previous, request, answer).catch(() => undefined)) ?? (previous || fallback);
    this.db.query(
      "INSERT INTO sessions (project_id, agent, summary, updated_at) VALUES (?, ?, ?, ?) " +
      "ON CONFLICT (project_id) DO UPDATE SET summary = excluded.summary, updated_at = excluded.updated_at",
    ).run(projectId, this.agentName, next, Date.now());
  }

  /** Every live session, for approvals that arrive by id. */
  all(): AgentSession[] {
    return [...this.sessions.values()];
  }
}
