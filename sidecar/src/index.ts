import { spawn } from "node:child_process";
import readline from "node:readline";
import {
  AuthStorage,
  createAgentSession,
  createCodingTools,
  ModelRegistry,
  SessionManager,
} from "@mariozechner/pi-coding-agent";
import type { Model } from "@mariozechner/pi-ai";

type SidecarRequest = {
  id: string;
  type: "oauth_login" | "auth_status" | "init" | "prompt";
  projectPath?: string;
  text?: string;
};

type SidecarResponse = {
  id?: string;
  type:
    | "oauth_progress"
    | "oauth_ok"
    | "auth_status"
    | "init_ok"
    | "prompt_delta"
    | "tool_start"
    | "tool_update"
    | "tool_end"
    | "prompt_result"
    | "error";
  stage?: "opening_browser" | "logging_in";
  model?: string;
  text?: string;
  error?: string;
};

const authStorage = AuthStorage.create();
const modelRegistry = ModelRegistry.create(authStorage);
let session:
  | Awaited<ReturnType<typeof createAgentSession>>["session"]
  | undefined;
let activePrompt: { requestId: string } | null = null;
let assistantText = "";
let unsubscribe: (() => void) | undefined;

function send(response: SidecarResponse): void {
  process.stdout.write(`${JSON.stringify(response)}\n`);
}

function pickBestOpenAICodexModel(): Model<any> | undefined {
  const candidates = [
    "gpt-5.4",
    "gpt-5.3-codex",
    "gpt-5.4-mini",
    "gpt-5.2-codex",
  ];
  for (const id of candidates) {
    const model = modelRegistry.find("openai-codex", id);
    if (model) return model;
  }
  return undefined;
}

async function handleOAuthLogin(request: SidecarRequest): Promise<void> {
  try {
    await authStorage.login("openai-codex", {
      onAuth(info) {
        send({
          type: "oauth_progress",
          stage: "opening_browser",
          text: info.instructions ?? "Opening browser for OpenAI login...",
        });
        const opener = process.platform === "darwin" ? "open" : "xdg-open";
        spawn(opener, [info.url], { stdio: "ignore", detached: true }).unref();
      },
      onProgress(message) {
        if (message) {
          send({
            type: "oauth_progress",
            stage: "logging_in",
            text: message,
          });
        }
      },
      async onPrompt() {
        throw new Error(
          "Manual OAuth code entry is not supported in Kronos yet. Retry login and complete in browser."
        );
      },
    });
    send({
      id: request.id,
      type: "oauth_ok",
      stage: "logging_in",
    });
  } catch (error) {
    send({
      id: request.id,
      type: "error",
      error: error instanceof Error ? error.message : String(error),
    });
  }
}

function handleAuthStatus(request: SidecarRequest): void {
  send({
    id: request.id,
    type: "auth_status",
    text: authStorage.hasAuth("openai-codex") ? "true" : "false",
  });
}

async function handleInit(request: SidecarRequest): Promise<void> {
  if (!request.projectPath) {
    send({
      id: request.id,
      type: "error",
      error: "Missing projectPath",
    });
    return;
  }

  try {
    const model = pickBestOpenAICodexModel();
    if (!model) {
      throw new Error("Could not find an OpenAI Codex GPT-5 model in ModelRegistry.");
    }
    session?.dispose();
    const result = await createAgentSession({
      cwd: request.projectPath,
      model,
      authStorage,
      modelRegistry,
      tools: createCodingTools(request.projectPath),
      sessionManager: SessionManager.create(request.projectPath),
    });
    session = result.session;
    unsubscribe?.();
    unsubscribe = session.subscribe((event: any) => {
      if (
        activePrompt &&
        event.type === "message_update" &&
        event.assistantMessageEvent?.type === "text_delta"
      ) {
        const delta = event.assistantMessageEvent.delta ?? "";
        assistantText += delta;
        send({
          id: activePrompt.requestId,
          type: "prompt_delta",
          text: delta,
        });
      }

      if (activePrompt && event.type === "tool_execution_start") {
        send({
          id: activePrompt.requestId,
          type: "tool_start",
          text: event.toolName
            ? `Running tool: ${event.toolName}`
            : "Running tool...",
        });
        return;
      }

      if (activePrompt && event.type === "tool_execution_update") {
        const update =
          (typeof event.output === "string" && event.output) ||
          (typeof event.delta === "string" && event.delta) ||
          (typeof event.chunk === "string" && event.chunk) ||
          (typeof event.data === "string" && event.data) ||
          "";
        if (update) {
          send({
            id: activePrompt.requestId,
            type: "tool_update",
            text: update,
          });
        }
        return;
      }

      if (activePrompt && event.type === "tool_execution_end") {
        send({
          id: activePrompt.requestId,
          type: "tool_end",
          text: event.isError ? "Tool finished with error." : "Tool finished.",
        });
      }
    });
    send({
      id: request.id,
      type: "init_ok",
      model: `${model.provider}/${model.id}`,
    });
  } catch (error) {
    send({
      id: request.id,
      type: "error",
      error: error instanceof Error ? error.message : String(error),
    });
  }
}

async function handlePrompt(request: SidecarRequest): Promise<void> {
  if (!session) {
    send({
      id: request.id,
      type: "error",
      error: "Session is not initialized. Call init first.",
    });
    return;
  }
  if (activePrompt) {
    send({
      id: request.id,
      type: "error",
      error: "Another prompt is currently running.",
    });
    return;
  }
  if (!request.text?.trim()) {
    send({
      id: request.id,
      type: "error",
      error: "Prompt text is empty.",
    });
    return;
  }

  activePrompt = { requestId: request.id };
  assistantText = "";
  try {
    await session.prompt(request.text);
    send({
      id: request.id,
      type: "prompt_result",
      text: assistantText.trim(),
    });
  } catch (error) {
    send({
      id: request.id,
      type: "error",
      error: error instanceof Error ? error.message : String(error),
    });
  } finally {
    activePrompt = null;
  }
}

async function handleRequest(request: SidecarRequest): Promise<void> {
  if (request.type === "oauth_login") {
    await handleOAuthLogin(request);
    return;
  }
  if (request.type === "auth_status") {
    handleAuthStatus(request);
    return;
  }
  if (request.type === "init") {
    await handleInit(request);
    return;
  }
  if (request.type === "prompt") {
    await handlePrompt(request);
    return;
  }
  send({ id: request.id, type: "error", error: "Unknown request type." });
}

const rl = readline.createInterface({
  input: process.stdin,
  crlfDelay: Infinity,
});

rl.on("line", (line) => {
  let request: SidecarRequest;
  try {
    request = JSON.parse(line) as SidecarRequest;
  } catch {
    send({
      id: "invalid-json",
      type: "error",
      error: "Invalid JSON payload.",
    });
    return;
  }

  void handleRequest(request);
});

rl.on("close", () => {
  process.exit(0);
});
