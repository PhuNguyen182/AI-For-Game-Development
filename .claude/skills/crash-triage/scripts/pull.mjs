#!/usr/bin/env node
// Thin MCP stdio client for the read-only Crashlytics tools of a pinned firebase-tools. Writes nothing to disk.
//   stdin:  {"calls": [{"tool": "<allowlisted tool>", "arguments": {...}}]}
//   stdout: {"ok": true, "results": [<parsed answer per call>]}  or  {"ok": false, "error": "<message>"}
// All calls share one server. Any failed call fails the whole request. Called by crash_triage.py.
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";

const VERSION = "15.32.1";
const PACKAGE = `firebase-tools@${VERSION}`;
const TOOLS = ["crashlytics_get_report", "crashlytics_batch_get_events", "crashlytics_list_events"];
// Event fields firebase-tools renders as prose. They are not YAML and would mis-parse ("Type: message" is a mapping).
const RAW_EVENT_TEXT = new Set(["logs", "breadcrumbs", "threads", "exceptions", "errors"]);
const CALL_TIMEOUT_MS = 120000;
const INSTALL_TIMEOUT_MS = 240000;

// firebase-tools logs every API response body, event payloads included, to ~/.cache/firebase/firebase-debug.log.
// The server is started with that logger replaced by a no-op; if the hook point is gone, it does not start.
const BOOT = `
const path = require("path");
const dir = process.argv[1];
const logger = require(path.join(dir, "lib", "logger.js"));
if (typeof logger.useFileLogger !== "function") { process.stderr.write("crash-triage: cannot disable the firebase-tools debug log"); process.exit(97); }
logger.useFileLogger = () => "";
const bin = path.join(dir, "lib", "bin", "firebase.js");
process.argv = [process.execPath, bin, "mcp", "--tools", ${JSON.stringify(TOOLS.join(","))}];
process.execArgv = [];
require(bin);
`;

function npxCommand() {
  if (process.platform !== "win32") return { file: "npx", prefix: [] };
  // npx is npx.cmd on Windows: run its JS entry with node, so no argument passes through cmd.exe.
  const dirs = [path.dirname(process.execPath), ...(process.env.PATH || "").split(path.delimiter)];
  for (const dir of dirs) {
    if (!dir) continue;
    const cli = path.join(dir, "node_modules", "npm", "bin", "npx-cli.js");
    if (existsSync(cli)) return { file: process.execPath, prefix: [cli] };
  }
  throw new Error("npx-cli.js not found: install Node.js with npm");
}

function findFirebaseTools(cwd) {
  const { file, prefix } = npxCommand();
  const res = spawnSync(file, [...prefix, "-y", "-p", PACKAGE, "--", "node", "-p", "process.env.PATH"], {
    cwd, encoding: "utf8", timeout: INSTALL_TIMEOUT_MS, stdio: ["ignore", "pipe", "pipe"], windowsHide: true,
  });
  if (res.error) throw new Error(`npx failed: ${res.error.message}`);
  if (res.status !== 0) throw new Error(`npx could not provide ${PACKAGE}: ${(res.stderr || "").trim().slice(-400)}`);
  for (const bin of res.stdout.trim().split(path.delimiter)) {
    const dir = path.resolve(bin, "..", "firebase-tools");
    try {
      if (JSON.parse(readFileSync(path.join(dir, "package.json"), "utf8")).version === VERSION) return dir;
    } catch {
      // not this PATH entry
    }
  }
  throw new Error(`npx ran but ${PACKAGE} is not on its PATH`);
}

function serverEnv() {
  const env = { ...process.env };
  for (const key of Object.keys(env)) {
    if (["DEBUG", "FIREBASE_DEBUG_PATH", "FIREBASE_MCP_DEBUG_LOG"].includes(key.toUpperCase())) delete env[key];
  }
  return env;
}

function startServer(dir, cwd) {
  const child = spawn(process.execPath, ["-e", BOOT, dir], { cwd, env: serverEnv(), stdio: ["pipe", "pipe", "pipe"], windowsHide: true });
  const waiting = new Map();
  let nextId = 1;
  let buffer = "";
  let stderr = "";
  let ended = null;
  let ready = false;

  const failAll = (error) => {
    ended = error;
    for (const { reject, timer } of waiting.values()) {
      clearTimeout(timer);
      reject(error);
    }
    waiting.clear();
  };
  const send = (message) => child.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");

  child.stdin.on("error", () => {});
  // Kept only until the handshake is done: afterwards server output may quote API responses.
  child.stderr.on("data", (chunk) => {
    if (!ready) stderr = (stderr + chunk).slice(-400);
  });
  child.on("error", (error) => failAll(new Error(`could not start the MCP server: ${error.message}`)));
  child.on("close", (code) => failAll(new Error(`the MCP server exited with code ${code}${ready || !stderr ? "" : `: ${stderr.trim()}`}`)));
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", (chunk) => {
    buffer += chunk;
    let at;
    while ((at = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, at).trim();
      buffer = buffer.slice(at + 1);
      if (!line) continue;
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        continue;
      }
      if (message.method) {
        if (message.id !== undefined) send({ id: message.id, error: { code: -32601, message: "not supported" } });
        continue;
      }
      const entry = waiting.get(message.id);
      if (!entry) continue;
      waiting.delete(message.id);
      clearTimeout(entry.timer);
      if (message.error) entry.reject(new Error(String(message.error.message || "MCP error").slice(0, 400)));
      else entry.resolve(message.result);
    }
  });

  return {
    request(method, params) {
      if (ended) return Promise.reject(ended);
      const id = nextId++;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          waiting.delete(id);
          reject(new Error(`no answer to ${method} in ${CALL_TIMEOUT_MS / 1000} s`));
        }, CALL_TIMEOUT_MS);
        waiting.set(id, { resolve, reject, timer });
        send({ id, method, params });
      });
    },
    async open() {
      await this.request("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "crash-triage", version: "1" } });
      send({ method: "notifications/initialized" });
      const listed = (await this.request("tools/list", {})).tools.map((t) => t.name).sort();
      if (JSON.stringify(listed) !== JSON.stringify([...TOOLS].sort())) {
        throw new Error(`the MCP server exposes ${listed.join(", ") || "no tools"} instead of the read-only allowlist`);
      }
      ready = true;
    },
    stop() {
      child.kill();
    },
  };
}

function parseNested(yaml, value) {
  if (typeof value !== "string") return value;
  try {
    return yaml.load(value);
  } catch {
    return value;
  }
}

// Both answer shapes are YAML whose values are block strings that hold YAML again. Error messages here never quote the text.
export function parseAnswer(yaml, tool, text) {
  let doc;
  try {
    doc = yaml.load(text);
  } catch {
    throw new Error(`${tool} answered with text that is not YAML`);
  }
  const isMapping = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
  if (tool === "crashlytics_get_report") {
    if (!isMapping(doc)) throw new Error(`${tool} answered with YAML that is not a mapping`);
    const out = {};
    for (const key of ["groups", "usage"]) {
      if (key in doc) out[key] = parseNested(yaml, doc[key]);
    }
    return out;
  }
  if (!Array.isArray(doc)) throw new Error(`${tool} answered with YAML that is not a list`);
  return doc.map((event) => {
    if (!isMapping(event)) return null;
    const out = {};
    for (const [key, value] of Object.entries(event)) {
      out[key] = RAW_EVENT_TEXT.has(key) ? value : parseNested(yaml, value);
    }
    return out;
  });
}

function validate(request) {
  const calls = request && request.calls;
  if (!Array.isArray(calls) || !calls.length) throw new Error("request needs a non-empty calls list");
  for (const call of calls) {
    if (!call || !TOOLS.includes(call.tool)) throw new Error(`tool not in the read-only allowlist: ${String(call && call.tool).slice(0, 80)}`);
  }
  return calls;
}

async function main() {
  const calls = validate(JSON.parse(readFileSync(0, "utf8")));
  // An empty working directory: npx and firebase-tools must not pick up a project's node_modules, .npmrc or firebase.json.
  const cwd = mkdtempSync(path.join(os.tmpdir(), "crash-triage-"));
  let server = null;
  try {
    const dir = findFirebaseTools(cwd);
    const yaml = createRequire(path.join(dir, "package.json"))("js-yaml");
    server = startServer(dir, cwd);
    await server.open();
    const results = [];
    for (const call of calls) {
      const result = await server.request("tools/call", { name: call.tool, arguments: call.arguments });
      const text = (result.content || []).filter((c) => c.type === "text").map((c) => c.text).join("\n");
      if (result.isError) throw new Error(text.trim().slice(0, 600) || `${call.tool} failed`);
      results.push(parseAnswer(yaml, call.tool, text));
    }
    return results;
  } finally {
    if (server) server.stop();
    try {
      rmSync(cwd, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    } catch {
      // the server may hold the empty directory for a moment on Windows
    }
  }
}

if (process.argv[1] && path.basename(process.argv[1]) === "pull.mjs") {
  main()
    .then((results) => ({ ok: true, results }), (error) => ({ ok: false, error: String((error && error.message) || error) }))
    .then((answer) => {
      process.stdout.write(JSON.stringify(answer), () => process.exit(answer.ok ? 0 : 1));
    });
}
