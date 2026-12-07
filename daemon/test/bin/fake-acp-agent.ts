// A tiny ACP agent over stdio, for testing the real spawn path.
import * as acp from "@agentclientprotocol/sdk";
import { Readable, Writable } from "node:stream";
const app = acp.agent({ name: "stdio-fake" })
  .onRequest("initialize", () => ({ protocolVersion: acp.PROTOCOL_VERSION, agentCapabilities: {} }))
  .onRequest("session/new", ({ params }) => ({ sessionId: `cwd:${params.cwd}` }))
  .onRequest("session/prompt", async ({ params, client }) => {
    process.stderr.write("prompt received\n");
    await client.notify("session/update", { sessionId: params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "pong" } } });
    return { stopReason: "end_turn" };
  });
const conn = app.connect(acp.ndJsonStream(Writable.toWeb(process.stdout) as any, Readable.toWeb(process.stdin) as any));
await conn.closed;
