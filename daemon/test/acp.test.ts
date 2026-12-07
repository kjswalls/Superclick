import * as acp from "@agentclientprotocol/sdk";
import { expect, test } from "bun:test";
import { AcpAdapter, pickOption, type AcpConnector } from "../src/agents/acp.ts";
import type { AgentEvent } from "../src/agents/adapter.ts";
import { fileDiff } from "../src/agents/diff.ts";
import { agentOverride, stripSlash } from "../src/server.ts";

// A stand-in ACP agent, in process. Each prompt's first word picks what it does.
function fakeAgent(log: { prompts: string[]; cancels: number; loads: string[]; news: number; answers: unknown[] }, opts: { loadSession?: boolean } = {}) {
  let n = 0;
  return acp.agent({ name: "fake" })
    .onRequest("initialize", () => ({ protocolVersion: acp.PROTOCOL_VERSION, agentCapabilities: { loadSession: !!opts.loadSession } }))
    .onRequest("session/new", () => {
      log.news++;
      return { sessionId: `s${++n}` };
    })
    .onRequest("session/load", async ({ params, client }) => {
      log.loads.push(params.sessionId);
      if (params.sessionId === "gone") throw acp.RequestError.resourceNotFound?.("gone") ?? new acp.RequestError(-32002, "not found");
      // Replayed history must not reach the bubble.
      await client.notify("session/update", { sessionId: params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "OLD HISTORY" } } });
      return {};
    })
    .onNotification("session/cancel", () => {
      log.cancels++;
    })
    .onRequest("session/prompt", async ({ params, client }) => {
      const text = params.prompt.map((b) => (b.type === "text" ? b.text : "")).join("");
      log.prompts.push(text);
      const sid = params.sessionId;
      const say = (t: string) => client.notify("session/update", { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: t } } });
      const upd = (u: acp.SessionUpdate) => client.notify("session/update", { sessionId: sid, update: u });
      const body = text.replace(/^\[Superclick[^\n]*\n\n/, "");
      if (body.startsWith("edit")) {
        await upd({ sessionUpdate: "plan", entries: [{ content: "Look", priority: "high", status: "completed" }, { content: "Fix", priority: "high", status: "in_progress" }] });
        await say("Looking.");
        await upd({ sessionUpdate: "tool_call", toolCallId: "t1", title: "Edit order.rb", kind: "edit", status: "pending",
          content: [{ type: "diff", path: "/p/order.rb", oldText: "a\nb\nc\n", newText: "a\nB\nc\nd\n" }] });
        const r = await client.request("session/request_permission", {
          sessionId: sid,
          toolCall: { toolCallId: "t1" },
          options: [
            { optionId: "yes", name: "Allow once", kind: "allow_once" },
            { optionId: "always", name: "Always allow edits", kind: "allow_always" },
            { optionId: "no", name: "Reject", kind: "reject_once" },
          ],
        });
        log.answers.push(r.outcome);
        const ok = r.outcome.outcome === "selected" && r.outcome.optionId !== "no";
        await upd({ sessionUpdate: "tool_call_update", toolCallId: "t1", status: ok ? "completed" : "failed" });
        await say(ok ? "Fixed it." : "Left it.");
        return { stopReason: "end_turn" };
      }
      if (body.startsWith("run")) {
        await upd({ sessionUpdate: "tool_call", toolCallId: "t2", title: "bin/rails test", kind: "execute", status: "pending", rawInput: { command: "bin/rails test", cwd: "/p" } });
        const r = await client.request("session/request_permission", {
          sessionId: sid, toolCall: { toolCallId: "t2" },
          options: [{ optionId: "ok", name: "Allow", kind: "allow_once" }, { optionId: "nope", name: "Deny", kind: "reject_once" }],
        });
        log.answers.push(r.outcome);
        // Waits for the cancel a typed instruction sends.
        await new Promise((res) => setTimeout(res, 30));
        return { stopReason: log.cancels ? "cancelled" : "end_turn" };
      }
      if (body.startsWith("slow")) {
        await new Promise((res) => setTimeout(res, 200));
        return { stopReason: log.cancels ? "cancelled" : "end_turn" };
      }
      await say(`echo: ${body.split("\n")[0]}`);
      return { stopReason: "end_turn" };
    });
}

const newLog = () => ({ prompts: [] as string[], cancels: 0, loads: [] as string[], news: 0, answers: [] as unknown[] });
const inProcess = (agentApp: acp.AgentApp): AcpConnector => async (client) => ({ connection: client.connect(agentApp), dispose() {} });
const spec = { name: "Fake", command: "fake", args: [] };

async function collect(it: AsyncIterable<AgentEvent>, onEvent?: (e: AgentEvent) => void): Promise<AgentEvent[]> {
  const out: AgentEvent[] = [];
  for await (const e of it) {
    out.push(e);
    onEvent?.(e);
  }
  return out;
}

test("a plain turn streams text and ends with the answer; the preamble goes only on the first", async () => {
  const log = newLog();
  const ids: string[] = [];
  const a = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log)), log: () => {} });
  const s = a.startSession({ cwd: "/p", onSessionId: (id) => ids.push(id) });
  const ev = await collect(s.send({ prompt: "hello there" }));
  expect(ev.at(-1)).toEqual({ type: "done", text: "echo: hello there" });
  expect(log.prompts[0]).toStartWith("[Superclick]");
  await collect(s.send({ prompt: "again" }));
  expect(log.prompts[1]).toStartWith("[Superclick: anything under");
  expect(log.prompts[1]).toEndWith("\n\nagain");
  expect(ids).toEqual(["s1"]);
  expect(log.news).toBe(1);
});

test("an edit shows a plan, a tool call with its diff, and the agent's own options; picking one answers with it", async () => {
  const log = newLog();
  const a = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log)), log: () => {} });
  const s = a.startSession({ cwd: "/p" });
  const ev = await collect(s.send({ prompt: "edit it" }), (e) => {
    if (e.type === "approval") setTimeout(() => s.approve(e.approvalId, { allow: true, optionId: "always" }), 0);
  });
  const plan = ev.find((e) => e.type === "plan");
  expect(plan).toEqual({ type: "plan", entries: [{ content: "Look", status: "completed" }, { content: "Fix", status: "in_progress" }] });
  const appr = ev.find((e) => e.type === "approval") as Extract<AgentEvent, { type: "approval" }>;
  expect(appr.options!.map((o) => o.name)).toEqual(["Allow once", "Always allow edits", "Reject"]);
  expect(appr.kind).toBe("edit");
  expect(appr.diffs![0]!.added).toBe(2);
  expect(appr.diffs![0]!.removed).toBe(1);
  expect(appr.detail).toContain("+ B");
  expect(log.answers[0]).toEqual({ outcome: "selected", optionId: "always" });
  const calls = ev.filter((e) => e.type === "toolcall").map((e) => (e as any).call);
  expect(calls.at(-1)).toMatchObject({ id: "t1", status: "completed", added: 2, removed: 1 });
  expect(ev.filter((e) => e.type === "changed")).toEqual([{ type: "changed", path: "/p/order.rb" }]);
  // The answer to paste is what came after the last tool call.
  expect(ev.at(-1)).toEqual({ type: "done", text: "Fixed it." });
});

test("Deny without a typed note picks the agent's reject option", async () => {
  const log = newLog();
  const a = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log)), log: () => {} });
  const s = a.startSession({ cwd: "/p" });
  const ev = await collect(s.send({ prompt: "edit it" }), (e) => {
    if (e.type === "approval") setTimeout(() => s.approve(e.approvalId, { allow: false }), 0);
  });
  expect(log.answers[0]).toEqual({ outcome: "selected", optionId: "no" });
  expect(ev.at(-1)).toEqual({ type: "done", text: "Left it." });
});

test("a typed instruction rejects, stops the turn, and is sent as the next prompt in the same bubble", async () => {
  const log = newLog();
  const a = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log)), log: () => {} });
  const s = a.startSession({ cwd: "/p" });
  const ev = await collect(s.send({ prompt: "run tests" }), (e) => {
    if (e.type === "approval") {
      expect(e.command).toEqual({ line: "bin/rails test", cwd: "/p" });
      setTimeout(() => s.approve(e.approvalId, { allow: false, message: "run the whole suite" }), 0);
    }
  });
  expect(log.answers[0]).toEqual({ outcome: "selected", optionId: "nope" });
  expect(log.cancels).toBe(1);
  expect(log.prompts[1]).toBe("The user declined that and said instead: run the whole suite");
  expect(ev.at(-1)!.type).toBe("done");
  expect((ev.at(-1) as any).text).toContain("echo: The user declined that");
});

test("stopping a turn cancels it on the agent and closes its approval", async () => {
  const log = newLog();
  const a = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log)), log: () => {} });
  const s = a.startSession({ cwd: "/p" });
  const stop = new AbortController();
  const ev = await collect(s.send({ prompt: "edit it", signal: stop.signal }), (e) => {
    if (e.type === "approval") setTimeout(() => stop.abort(), 0);
  });
  expect(ev.some((e) => e.type === "approval.closed")).toBe(true);
  expect(log.answers[0]).toEqual({ outcome: "cancelled" });
  expect(log.cancels).toBe(1);
  expect(ev.at(-1)).toEqual({ type: "error", message: "Cancelled." });
});

test("a saved session is loaded without replaying its history, and a lost one starts fresh", async () => {
  const log = newLog();
  const a = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log, { loadSession: true })), log: () => {} });
  const s = a.startSession({ cwd: "/p", resumeId: "old-1" });
  const ev = await collect(s.send({ prompt: "hi" }));
  expect(log.loads).toEqual(["old-1"]);
  expect(log.news).toBe(0);
  expect(ev.some((e) => e.type === "text" && e.text.includes("OLD HISTORY"))).toBe(false);
  expect(log.prompts[0]).not.toContain("You are answering through Superclick");
  expect(log.prompts[0]).toEndWith("\n\nhi");

  const ids: string[] = [];
  const s2 = a.startSession({ cwd: "/p", resumeId: "gone", onSessionId: (id) => ids.push(id) });
  await collect(s2.send({ prompt: "hi" }));
  expect(log.news).toBe(1);
  expect(ids).toEqual(["s1"]);
});

test("a missing agent ends the turn with an error that says what to do", async () => {
  const a = new AcpAdapter({ ...spec, hint: "Check the gateway." }, {
    connector: async () => { throw new Error("Fake isn't installed on this Mac."); }, log: () => {},
  });
  const ev = await collect(a.startSession({ cwd: "/p" }).send({ prompt: "hi" }));
  expect(ev).toEqual([{ type: "error", message: "Fake isn't installed on this Mac. Check the gateway." }]);
});

test("pickOption follows the user's pick, else the first allow or reject the agent offers", () => {
  const o = [
    { id: "a2", name: "Always", kind: "allow_always" as const },
    { id: "a1", name: "Once", kind: "allow_once" as const },
    { id: "r", name: "No", kind: "reject_always" as const },
  ];
  expect(pickOption(o, { allow: true })!.id).toBe("a1");
  // A plain Allow never becomes "always".
  expect(pickOption([o[0]!, o[2]!], { allow: true })).toBeUndefined();
  expect(pickOption(o, { allow: false })!.id).toBe("r");
  expect(pickOption(o, { allow: false, optionId: "a2" })!.id).toBe("a2");
  expect(pickOption([], { allow: true })).toBeUndefined();
});

test("fileDiff keeps changes with a little context and counts lines", () => {
  const old = Array.from({ length: 20 }, (_, i) => `line ${i + 1}`).join("\n");
  const neu = old.replace("line 10", "line ten").replace("line 18", "line 18\nextra");
  const d = fileDiff("/f", old, neu);
  expect(d.added).toBe(2);
  expect(d.removed).toBe(1);
  expect(d.lines.filter((l) => l.op === "-").map((l) => l.text)).toEqual(["line 10"]);
  expect(d.lines.filter((l) => l.op === "@").length).toBe(2);
  expect(d.lines.some((l) => l.text === "line 1")).toBe(false);
  const made = fileDiff("/g", null, "a\nb");
  expect(made).toMatchObject({ created: true, added: 2, removed: 0 });
});

test("/openclaw in the request picks that agent and comes out of the prompt", () => {
  const known = (n: string) => (n.toLowerCase() === "openclaw" ? "OpenClaw" : undefined);
  expect(agentOverride("/openclaw fix it", known)).toEqual({ agent: "OpenClaw", slash: "openclaw" });
  expect(agentOverride("fix it /OpenClaw", known)?.agent).toBe("OpenClaw");
  expect(agentOverride("cd /openclaw/src", known)).toBeUndefined();
  expect(agentOverride("look at /etc", known)).toBeUndefined();
  expect(stripSlash("/openclaw fix it\n\n---\nContext", "openclaw")).toBe("fix it\n\n---\nContext");
});

test("through the daemon: /fake routes to the ACP agent; the card carries its options, and an optionId answers it", async () => {
  const { startDaemon } = await import("../src/server.ts");
  const { ClaudeCodeAdapter } = await import("../src/agents/claudeCode.ts");
  const { world, bundle } = await import("./fixtures.ts");
  const log = newLog();
  const fakeAcp = new AcpAdapter(spec, { connector: inProcess(fakeAgent(log)), log: () => {} });
  const claude = new ClaudeCodeAdapter(async function* () {
    yield { type: "result", subtype: "success", is_error: false, result: "from claude", session_id: "c" } as any;
  });
  const w = world([claude, fakeAcp] as any);
  const token = "b".repeat(64);
  const d = startDaemon({ token, port: 0, log: () => {}, sessions: w.sessions, coordinator: w.coordinator, journal: w.journal, agentStatus: () => [] });
  try {
    const ws = new WebSocket(`ws://127.0.0.1:${d.server.port}/v1`, { headers: { authorization: `Bearer ${token}` } } as any);
    const got: any[] = [];
    const done = new Promise<any>((res) => {
      ws.onmessage = (e) => {
        const m = JSON.parse(String(e.data));
        got.push(m);
        if (m.type === "approval.needed") ws.send(JSON.stringify({ type: "approval.answer", approvalId: m.approvalId, allow: true, optionId: "always", id: m.id }));
        if (m.type === "reply.done" || m.type === "reply.error") res(m);
      };
    });
    await new Promise((r) => (ws.onopen = r));
    ws.send(JSON.stringify({ type: "request", id: "r1", text: "/fake edit it", prompt: "/fake edit it", fullPage: false, context: bundle() }));
    const end = await done;
    expect(end).toEqual({ type: "reply.done", id: "r1", text: "Fixed it." });
    expect(got.find((m) => m.type === "request.accepted").route.agent).toBe("Fake");
    expect(log.prompts[0]).toEndWith("edit it");
    expect(log.prompts[0]).not.toContain("/fake");
    const card = got.find((m) => m.type === "approval.needed");
    expect(card.options.length).toBe(3);
    expect(card.diffs[0].path).toBe("/p/order.rb");
    expect(got.some((m) => m.type === "reply.plan")).toBe(true);
    expect(got.filter((m) => m.type === "reply.toolcall").at(-1).call.status).toBe("completed");
    expect(got.find((m) => m.type === "approval.resolved")).toMatchObject({ allow: true });
    expect(log.answers[0]).toEqual({ outcome: "selected", optionId: "always" });
    ws.close();
  } finally {
    d.stop();
  }
});

test("the real spawn path: starts the executable and talks ndjson over stdio", async () => {
  const { spawnConnector } = await import("../src/agents/acp.ts");
  const { join } = await import("node:path");
  const stdioSpec = { name: "Stdio", command: "fake-acp-zzz", args: [], pathEnv: "SC_TEST_FAKE_ACP" };
  process.env.SC_TEST_FAKE_ACP = join(import.meta.dir, "bin", "fake-acp");
  const lines: string[] = [];
  const a = new AcpAdapter(stdioSpec, { connector: spawnConnector(stdioSpec, (l) => lines.push(l)), log: (l) => lines.push(l) });
  try {
    const ev = await collect(a.startSession({ cwd: "/tmp" }).send({ prompt: "ping" }));
    expect(ev.at(-1)).toEqual({ type: "done", text: "pong" });
    expect(lines.some((l) => l.includes("prompt received"))).toBe(true);
  } finally {
    a.dispose();
    delete process.env.SC_TEST_FAKE_ACP;
  }
}, 20_000);

test("a one-line edit in a long file is still a one-line diff", () => {
  const old = Array.from({ length: 6000 }, (_, i) => `l${i}`).join("\n");
  const d = fileDiff("/big", old, old.replace("l3000\n", "changed\n"));
  expect(d).toMatchObject({ added: 1, removed: 1 });
  expect(d.lines.length).toBeLessThan(10);
});

// Review findings (2026-12-03): hangs, late permission requests, and sessions across agent restarts.

test("an agent that never answers initialize fails the turn, and the next request starts it again", async () => {
  let starts = 0;
  const silent = acp.agent({ name: "silent" }).onRequest("initialize", () => new Promise<never>(() => {}));
  const a = new AcpAdapter(spec, { connector: async (c) => { starts++; return { connection: c.connect(silent), dispose() {} }; }, log: () => {}, initTimeoutMs: 50 });
  const ev = await collect(a.startSession({ cwd: "/p" }).send({ prompt: "hi" }));
  expect(ev.at(-1)!.type).toBe("error");
  expect((ev.at(-1) as any).message).toContain("didn't answer in time");
  await collect(a.startSession({ cwd: "/q" }).send({ prompt: "hi" }));
  expect(starts).toBe(2);
});

test("Stop ends a turn stuck in session/new, and the project's next request isn't stuck behind it", async () => {
  let hang = true;
  const app = acp.agent({ name: "stuck" })
    .onRequest("initialize", () => ({ protocolVersion: acp.PROTOCOL_VERSION, agentCapabilities: {} }))
    .onRequest("session/new", () => (hang ? new Promise<never>(() => {}) : { sessionId: "ok" }))
    .onRequest("session/prompt", async ({ params, client }) => {
      await client.notify("session/update", { sessionId: params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "fine" } } });
      return { stopReason: "end_turn" };
    });
  const a = new AcpAdapter(spec, { connector: inProcess(app), log: () => {} });
  const s = a.startSession({ cwd: "/p" });
  const stop = new AbortController();
  setTimeout(() => stop.abort(), 30);
  const ev = await collect(s.send({ prompt: "hi", signal: stop.signal }));
  expect(ev.at(-1)).toEqual({ type: "error", message: "Cancelled." });
  hang = false;
  const ev2 = await collect(s.send({ prompt: "again" }));
  expect(ev2.at(-1)).toEqual({ type: "done", text: "fine" });
});

test("a permission asked after Stop, or beside one answered with typed text, is answered cancelled and never shown", async () => {
  const answers: unknown[] = [];
  let cancels = 0;
  const app = acp.agent({ name: "two" })
    .onRequest("initialize", () => ({ protocolVersion: acp.PROTOCOL_VERSION, agentCapabilities: {} }))
    .onRequest("session/new", () => ({ sessionId: "x" }))
    .onNotification("session/cancel", () => { cancels++; })
    .onRequest("session/prompt", async ({ params, client }) => {
      if (params.prompt.some((b) => b.type === "text" && b.text.includes("The user declined that"))) return { stopReason: "end_turn" };
      const ask = (id: string) => client.request("session/request_permission", {
        sessionId: params.sessionId, toolCall: { toolCallId: id, title: id, kind: "execute" },
        options: [{ optionId: "y", name: "Allow", kind: "allow_once" }, { optionId: "n", name: "Reject", kind: "reject_once" }],
      }).then((r) => answers.push([id, r.outcome]));
      await Promise.all([ask("one"), ask("two")]);
      // A third question after the cancel.
      await ask("three");
      return { stopReason: cancels ? "cancelled" : "end_turn" };
    });
  const a = new AcpAdapter(spec, { connector: inProcess(app), log: () => {} });
  const s = a.startSession({ cwd: "/p" });
  const ev = await collect(s.send({ prompt: "go" }), (e) => {
    if (e.type === "approval" && e.summary === "one") setTimeout(() => s.approve(e.approvalId, { allow: false, message: "do Y instead" }), 0);
  });
  expect(answers).toContainEqual(["one", { outcome: "selected", optionId: "n" }]);
  expect(answers).toContainEqual(["two", { outcome: "cancelled" }]);
  expect(answers).toContainEqual(["three", { outcome: "cancelled" }]);
  expect(ev.filter((e) => e.type === "approval").map((e) => (e as any).summary).sort()).toEqual(["one", "two"]);
  expect(cancels).toBe(1);
});

test("after the agent restarts, two projects with the same new session id don't cross", async () => {
  // An agent that numbers sessions from 1 in each process.
  const make = () => {
    let n = 0;
    return acp.agent({ name: "restarting" })
      .onRequest("initialize", () => ({ protocolVersion: acp.PROTOCOL_VERSION, agentCapabilities: {} }))
      .onRequest("session/new", () => ({ sessionId: `s${++n}` }))
      .onRequest("session/prompt", async ({ params, client }) => {
        const t = params.prompt.map((b) => (b.type === "text" ? b.text : "")).join("").split("\n\n").pop()!;
        await client.notify("session/update", { sessionId: params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `${params.sessionId}:${t}` } } });
        return { stopReason: "end_turn" };
      });
  };
  let current: acp.ClientConnection | undefined;
  const a = new AcpAdapter(spec, { connector: async (c) => { current = c.connect(make()); return { connection: current, dispose() {} }; }, log: () => {} });
  const A = a.startSession({ cwd: "/a" }), B = a.startSession({ cwd: "/b" });
  expect((await collect(A.send({ prompt: "a1" }))).at(-1)).toEqual({ type: "done", text: "s1:a1" });
  current!.close();
  await new Promise((r) => setTimeout(r, 10));
  expect((await collect(B.send({ prompt: "b1" }))).at(-1)).toEqual({ type: "done", text: "s1:b1" });
  expect((await collect(A.send({ prompt: "a2" }))).at(-1)).toEqual({ type: "done", text: "s2:a2" });
  expect((await collect(B.send({ prompt: "b2" }))).at(-1)).toEqual({ type: "done", text: "s1:b2" });
});

test("agent text can't hide characters: bidi overrides and carriage returns become visible marks", async () => {
  const { visible } = await import("../src/agents/diff.ts");
  expect(visible("rm -rf /tmp/x\u202Eexe.txt")).toBe("rm -rf /tmp/x⟨U+202E⟩exe.txt");
  expect(visible("ok\rEVIL")).toBe("ok⟨U+000D⟩EVIL");
  expect(visible("a\nb", true)).toBe("a\nb");
  expect(fileDiff("/f", "a", "a\u200Bb").lines.some((l) => l.text.includes("⟨U+200B⟩"))).toBe(true);
});
