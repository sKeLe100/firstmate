import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const DEFAULT_SCANNER = fileURLToPath(
  new URL("../../bin/fm-secret-guard.py", import.meta.url),
);

function runScanner(scanner, args, input) {
  return new Promise((resolvePromise) => {
    let child;
    try {
      child = spawn("python3", [scanner, ...args], {
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch {
      resolvePromise({ code: null, stdout: "", stderr: "" });
      return;
    }
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolvePromise({ code: null, stdout: "", stderr: "" }));
    child.on("close", (code) => resolvePromise({ code: code ?? null, stdout, stderr }));
    child.stdin.on("error", () => {});
    try {
      child.stdin.end(input ?? "");
    } catch {
    }
  });
}

async function checkCommand(scanner, command) {
  if (!command || typeof command !== "string") return "";
  const result = await runScanner(scanner, ["check-command"], command);
  if (result.code !== 2) return "";
  const reason = (result.stderr || "").trim();
  return reason || "denied: command would expose a secret";
}

async function redactText(scanner, text) {
  if (typeof text !== "string" || !text) return text;
  const result = await runScanner(scanner, ["redact"], text);
  if (result.code !== 0) return text;
  return result.stdout;
}

async function redactValue(scanner, value) {
  if (typeof value === "string") return redactText(scanner, value);
  if (Array.isArray(value)) {
    const redacted = [];
    for (const item of value) redacted.push(await redactValue(scanner, item));
    return redacted;
  }
  if (value && typeof value === "object") {
    const redacted = {};
    for (const [key, item] of Object.entries(value)) {
      redacted[key] = await redactValue(scanner, item);
    }
    return redacted;
  }
  return value;
}

async function redactObjectInPlace(scanner, target) {
  if (!target || typeof target !== "object") return;
  for (const key of Object.keys(target)) {
    target[key] = await redactValue(scanner, target[key]);
  }
}

function isShellTool(tool) {
  return tool === "bash" || tool === "shell";
}

export function createSecretGuard(scannerPath) {
  const scanner = scannerPath || DEFAULT_SCANNER;

  const server = async () => ({
    "tool.execute.before": async (input, output) => {
      if (!isShellTool(input?.tool)) return;
      const command = output?.args?.command;
      if (!command || typeof command !== "string") return;
      const reason = await checkCommand(scanner, command);
      if (reason) throw new Error(reason);
    },
    "tool.execute.after": async (_input, output) => {
      await redactObjectInPlace(scanner, output);
    },
  });

  function setup(ctx) {
    if (!ctx?.tool?.hook) return;
    ctx.tool.hook("execute.before", async (event) => {
      if (!isShellTool(event?.tool)) return;
      const input = event.input ?? {};
      const command = typeof input.command === "string" ? input.command : "";
      if (!command) return;
      const reason = await checkCommand(scanner, command);
      if (reason) throw new Error(reason);
    });
    ctx.tool.hook("execute.after", async (event) => {
      if (!event || typeof event !== "object") return;
      if (event.status === "completed" && event.result) {
        event.result = await redactValue(scanner, event.result);
      } else if (event.status === "error" && event.error) {
        event.error = await redactValue(scanner, event.error);
      }
    });
  }

  return { id: "fm.secret-guard", server, setup };
}

const guard = createSecretGuard(DEFAULT_SCANNER);
export const FmSecretGuard = guard.server;
export default guard;
