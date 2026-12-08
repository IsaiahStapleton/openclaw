import fs from "node:fs";
import { createServer } from "node:http";
import path from "node:path";
// Import-resolution probe for scripts/fork-ios-history-proof-gateway.mts.
// Verifies every module the proof script imports resolves under tsx from the
// repo root, without executing the script body (no gateway spawn).
import { WebSocketServer, WebSocket } from "ws";
import { replaceSessionEntry } from "../src/config/sessions/session-accessor.js";
import { replaceTranscriptEvents } from "../src/config/sessions/session-accessor.sqlite-transcript-write.test-support.js";
import { waitForSessionTranscriptProjection } from "../src/config/sessions/session-transcript-reconcile.js";
import { createOpenClawTestInstance } from "../test/helpers/openclaw-test-instance.js";
import { realisticTranscriptText } from "../test/helpers/session-archive.js";

const checks: Array<[string, unknown]> = [
  ["replaceSessionEntry", replaceSessionEntry],
  ["replaceTranscriptEvents", replaceTranscriptEvents],
  ["waitForSessionTranscriptProjection", waitForSessionTranscriptProjection],
  ["createOpenClawTestInstance", createOpenClawTestInstance],
  ["realisticTranscriptText", realisticTranscriptText],
  ["WebSocketServer", WebSocketServer],
  ["WebSocket", WebSocket],
  ["createServer", createServer],
  ["fs", fs],
  ["path", path],
];
for (const [name, value] of checks) {
  if (typeof value !== "function" && typeof value !== "object") {
    throw new Error(`import probe: ${name} did not resolve`);
  }
}
const sample = realisticTranscriptText(300, 1);
console.log(
  JSON.stringify({
    ok: true,
    modules: checks.length,
    sampleBytes: sample.length,
    sampleHead: sample.slice(0, 40),
  }),
);
