import fs from "node:fs";
// Fork-only proof fixture for PR #216302 (iOS first-page history cap).
// Starts an isolated REAL gateway from this checkout, seeds one large synthetic
// session, and fronts the gateway with a logging WebSocket proxy:
//
//   app (simulator) -> ws://127.0.0.1:19895 (proxy, logs frames) -> ws://127.0.0.1:19890 (gateway)
//
// The proxy records every chat.history request's params and every response's
// wire size to a JSONL log, which the CI job exports as the request-log
// artifact. The seeded transcript is synthetic; no real session data is used.
//
// Run: node --import ./scripts/tsx.mjs scripts/fork-ios-history-proof-gateway.mts
// Env: PROOF_READY_FILE (default ./fork-ios-history-proof-ready.json),
//      PROOF_LOG_FILE (default ./fork-ios-history-proof-requests.jsonl)
// Terminates on SIGINT/SIGTERM with instance cleanup.
import { createServer } from "node:http";
import path from "node:path";
import { WebSocketServer, WebSocket } from "ws";
import { replaceSessionEntry } from "../src/config/sessions/session-accessor.js";
import { replaceTranscriptEvents } from "../src/config/sessions/session-accessor.sqlite-transcript-write.test-support.js";
import { waitForSessionTranscriptProjection } from "../src/config/sessions/session-transcript-reconcile.js";
import { createOpenClawTestInstance } from "../test/helpers/openclaw-test-instance.js";
import { realisticTranscriptText } from "../test/helpers/session-archive.js";

const GATEWAY_PORT = 19890;
const PROXY_PORT = 19895;
const SESSION_KEY = "agent:main:ios-history-proof";
const SESSION_ID = "ios-history-proof";
const SESSION_LABEL = "History proof chat";
const MESSAGE_COUNT = 800;
const BYTES_PER_MESSAGE = 3000;
const GATEWAY_TOKEN = "ios-history-proof-token";

const readyFile = process.env.PROOF_READY_FILE ?? "fork-ios-history-proof-ready.json";
const logFile = process.env.PROOF_LOG_FILE ?? "fork-ios-history-proof-requests.jsonl";

const PARTS_PER_MESSAGE = 10;

function messageText(index: number): string {
  // Every paragraph carries its message index, so some marker is on screen wherever the reader is.
  const marker = `HISTORY-PROOF-M${String(index).padStart(3, "0")}`;
  return Array.from(
    { length: PARTS_PER_MESSAGE },
    (_, part) =>
      `${marker}-P${part} ` +
      realisticTranscriptText(
        BYTES_PER_MESSAGE / PARTS_PER_MESSAGE,
        index * PARTS_PER_MESSAGE + part + 1,
      ),
  ).join("\n\n");
}

function buildEvents() {
  return Array.from({ length: MESSAGE_COUNT }, (_, i) => ({
    type: "message" as const,
    id: `m-${i}`,
    parentId: i ? `m-${i - 1}` : null,
    message: {
      role: i % 2 === 0 ? "user" : "assistant",
      content: [
        {
          type: "text" as const,
          text: messageText(i),
        },
      ],
    },
  }));
}

type HistoryPage = { messages?: unknown; hasMore?: unknown; olderCursor?: unknown };

type FrameRecord = {
  ts: string;
  dir: "app-to-gateway" | "gateway-to-app";
  bytes: number;
  method?: string;
  event?: unknown;
  id?: unknown;
  chatHistory?: {
    sessionKey?: unknown;
    maxBytes?: unknown;
    limit?: unknown;
    offset?: unknown;
    hasCursor: boolean;
    hasMessageId: boolean;
  };
  bundledHistory?: { key?: unknown; maxBytes?: unknown };
  chatHistoryResponse?: {
    ok?: unknown;
    messages?: number;
    hasMore?: unknown;
    hasOlderCursor: boolean;
  };
};

const log = fs.createWriteStream(logFile, { flags: "w" });
let chatHistoryRequestCount = 0;

function record(frame: FrameRecord) {
  log.write(`${JSON.stringify(frame)}\n`);
}

const instance = await createOpenClawTestInstance({
  name: "ios-history-proof",
  port: GATEWAY_PORT,
  gatewayToken: GATEWAY_TOKEN,
  // The helper's minimal gateway never sends ticks, so the app would reconnect every minute.
  env: { OPENCLAW_TEST_MINIMAL_GATEWAY: undefined, VITEST: undefined },
});

let stopping = false;
async function stop(signal: string) {
  if (stopping) {
    return;
  }
  stopping = true;
  console.log(`[proof-gateway] stopping on ${signal}`);
  try {
    await instance.cleanup();
  } catch (error) {
    console.log(`[proof-gateway] cleanup error: ${(error as Error).message}`);
  }
  log.end();
  process.exit(0);
}
process.on("SIGINT", () => void stop("SIGINT"));
process.on("SIGTERM", () => void stop("SIGTERM"));

// Seed before the gateway starts: parent-side seeds hold leases the child
// startup maintenance must acquire (same ordering as the e2e bench).
const scope = {
  agentId: "main",
  sessionKey: SESSION_KEY,
  sessionId: SESSION_ID,
  storePath: path.join(instance.state.sessionsDir("main"), "sessions.json"),
};
await replaceSessionEntry(scope, {
  sessionId: SESSION_ID,
  updatedAt: Date.now(),
  label: SESSION_LABEL,
});
await replaceTranscriptEvents(scope, [
  { type: "session", version: 3, id: SESSION_ID },
  ...buildEvents(),
]);
await waitForSessionTranscriptProjection(scope);
console.log(
  `[proof-gateway] seeded ${SESSION_KEY}: ${MESSAGE_COUNT} messages x ~${BYTES_PER_MESSAGE} bytes (~${(
    (MESSAGE_COUNT * BYTES_PER_MESSAGE) /
    1024
  ).toFixed(0)} KiB)`,
);

await instance.startGateway();
console.log(`[proof-gateway] gateway ready on ws://127.0.0.1:${GATEWAY_PORT}`);

// Logging proxy: the app connects here, so the log observes exactly what the
// phone sends and receives. No permessage-deflate: logged frame sizes are the
// uncompressed wire sizes the phone decodes.
const pendingMethods = new Map<unknown, string>();
const server = createServer(async (request, response) => {
  if (request.url === "/setup-code") {
    // The pairing code expires after 10 minutes, so CI asks for one right before the test.
    const qr = await instance.cli([
      "qr",
      "--setup-code-only",
      "--url",
      `ws://127.0.0.1:${PROXY_PORT}`,
    ]);
    const code = qr.stdout.trim().split("\n").at(-1) ?? "";
    response.writeHead(code ? 200 : 500);
    response.end(code || qr.stderr);
    return;
  }
  response.writeHead(404);
  response.end("proof proxy: websocket only");
});
const wss = new WebSocketServer({ server, perMessageDeflate: false });
wss.on("connection", (appSocket: WebSocket, request) => {
  const target = new WebSocket(`ws://127.0.0.1:${GATEWAY_PORT}${request.url ?? ""}`, {
    perMessageDeflate: false,
  });
  const forward = (from: WebSocket, to: WebSocket, dir: FrameRecord["dir"]) => {
    from.on("message", (data: Buffer, isBinary: boolean) => {
      const bytes = data.length;
      // The iOS app sends its JSON requests as binary frames, so parse both kinds.
      {
        let method: string | undefined;
        let event: unknown;
        let id: unknown;
        let chatHistory: FrameRecord["chatHistory"];
        let chatHistoryResponse: FrameRecord["chatHistoryResponse"];
        let bundledHistory: FrameRecord["bundledHistory"];
        try {
          const parsed = JSON.parse(data.toString("utf8")) as {
            method?: string;
            event?: unknown;
            id?: unknown;
            params?: Record<string, unknown>;
            ok?: unknown;
            payload?: HistoryPage & { initialHistory?: { ok?: unknown; payload?: HistoryPage } };
          };
          const isRequest = dir === "app-to-gateway" && typeof parsed.method === "string";
          method = typeof parsed.method === "string" ? parsed.method : undefined;
          event = parsed.event;
          id = parsed.id;
          if (isRequest) {
            pendingMethods.set(id, method!);
          } else if (dir === "gateway-to-app" && id !== undefined) {
            method = pendingMethods.get(id);
            const bundled = parsed.payload?.initialHistory;
            if (method === "chat.history" || bundled) {
              const page = bundled ? bundled.payload : parsed.payload;
              chatHistoryResponse = {
                ok: bundled ? bundled.ok : parsed.ok,
                messages: Array.isArray(page?.messages) ? page.messages.length : undefined,
                hasMore: page?.hasMore,
                hasOlderCursor: typeof page?.olderCursor === "string",
              };
            }
          }
          const initialHistory = parsed.params?.initialHistory;
          if (isRequest && initialHistory && typeof initialHistory === "object") {
            bundledHistory = {
              key: parsed.params?.key,
              maxBytes: (initialHistory as { maxBytes?: unknown }).maxBytes,
            };
          }
          if (isRequest && method === "chat.history") {
            chatHistoryRequestCount += 1;
            chatHistory = {
              sessionKey: parsed.params?.sessionKey,
              maxBytes: parsed.params?.maxBytes,
              limit: parsed.params?.limit,
              offset: parsed.params?.offset,
              hasCursor: parsed.params?.cursor !== undefined && parsed.params?.cursor !== null,
              hasMessageId:
                parsed.params?.messageId !== undefined && parsed.params?.messageId !== null,
            };
          }
        } catch {
          // Non-JSON control frames still count toward wire sizes.
        }
        record({
          ts: new Date().toISOString(),
          dir,
          bytes,
          method,
          event,
          id,
          chatHistory,
          bundledHistory,
          chatHistoryResponse,
        });
      }
      // The app can speak before the gateway leg opens; dropping those frames would hang it.
      if (to.readyState === WebSocket.CONNECTING) {
        to.once("open", () => to.send(data, { binary: isBinary }));
      } else if (to.readyState === WebSocket.OPEN) {
        to.send(data, { binary: isBinary });
      }
    });
    from.on("close", (code: number) => {
      console.log(`[proof-gateway] proxy: ${dir.split("-to-")[0]} side closed code=${code}`);
      if (to.readyState === WebSocket.OPEN) {
        to.close();
      }
    });
    from.on("error", () => {
      if (to.readyState === WebSocket.OPEN) {
        to.close();
      }
    });
  };
  forward(appSocket, target, "app-to-gateway");
  forward(target, appSocket, "gateway-to-app");
  target.on("open", () => {
    console.log("[proof-gateway] proxy: app connection established");
  });
});

await new Promise<void>((resolve) => {
  server.listen(PROXY_PORT, "127.0.0.1", () => resolve());
});
console.log(`[proof-gateway] logging proxy ready on ws://127.0.0.1:${PROXY_PORT}`);

const setupCode = JSON.stringify({ url: `ws://127.0.0.1:${PROXY_PORT}`, token: GATEWAY_TOKEN });
fs.writeFileSync(
  readyFile,
  `${JSON.stringify(
    {
      ready: true,
      gatewayUrl: `ws://127.0.0.1:${GATEWAY_PORT}`,
      proxyUrl: `ws://127.0.0.1:${PROXY_PORT}`,
      token: GATEWAY_TOKEN,
      setupCode,
      sessionKey: SESSION_KEY,
      logFile: path.resolve(logFile),
      seeded: { messages: MESSAGE_COUNT, bytesPerMessage: BYTES_PER_MESSAGE },
    },
    null,
    2,
  )}\n`,
);
console.log(`[proof-gateway] ready file written: ${readyFile}`);
console.log(`[proof-gateway] setup code: ${setupCode}`);

setInterval(() => {
  console.log(`[proof-gateway] alive; chat.history requests so far: ${chatHistoryRequestCount}`);
}, 30_000);
