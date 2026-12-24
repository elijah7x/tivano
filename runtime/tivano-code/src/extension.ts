// The compiled-in Tivano extension: the only extension a runtime session loads.
// Gate (tool_call), prompt additions (before_agent_start), MCP and search tools, and the Hydra budget.

import type { ExtensionAPI, ExtensionFactory } from "@earendil-works/pi-coding-agent";
import { registerAskUserTool } from "./askUser.ts";
import { CODEMODE_TOOL } from "./codemode.ts";
import {
	canonical,
	COORDINATOR_BUILTIN_TOOLS,
	createGateHandler,
	resolveToolPath,
} from "./gate.ts";
import { ObservedHashStore } from "./hashline.ts";
import { registerHashlineTools } from "./hashlineTools.ts";
import type { HydraTracker } from "./hydra.ts";
import { type McpBridge, registerMcpTools } from "./mcp.ts";
import { registerSearchTools } from "./search.ts";
import { registerTodoTool } from "./todo.ts";
import { registerWebTools } from "./webTools.ts";
import { patchHeaders, patchRequest } from "./wire.ts";
import type {
	AskUserQuestion,
	AskUserResponse,
	Gate,
	McpTool,
	ModelConfig,
	ThinkingLevelName,
	TodoItem,
	WireVideo,
} from "./protocol.ts";

/** Per-session state the extension reads; owned and updated by the session host. */
export interface SessionContext {
	readonly sessionId: string;
	readonly cwd: string;
	/** Replaced in place by `set_gate`; read on every tool call and run start. */
	gate: Gate;
	/** Comparison keys of the thread's read-only files (see gate.ts). */
	readonly readOnlyFiles: Set<string>;
	readonly additionalDirectories: string[];
	readonly mcpTools: McpTool[];
	readonly mcp: McpBridge;
	readonly hydra: HydraTracker | null;
	/** Locks this session to the coordinator's read-only + workspace tool allow list. */
	readonly coordinator: boolean;
	/** From the current model config; updated by `set_model`. */
	model: ModelConfig;
	thinkingLevel: ThinkingLevelName;
	/** The current endpoint takes no API key; updated by `set_model`. */
	keyless: boolean;
	/** Uploaded Gemini videos for the active prompt turn; cleared when the run settles. */
	turnVideos: { prompt: string; videos: WireVideo[] } | null;
	/** Persists the thread's structured todo list into the session file. */
	persistTodos: (items: TodoItem[]) => void;
	/** Sends structured questions through the `ask_user` extension UI dialog. */
	askUser: (questions: AskUserQuestion[], opts?: { signal?: AbortSignal }) => Promise<AskUserResponse>;
}

const FINAL_REPORT_PROMPT = "Reply with your final report now: no tools, one message.";
const PLAN_MODE_PROMPT =
	"You are in plan mode: read-only. Do not edit files or run commands that change anything; investigate, then end with the plan as markdown.";

/** The prompt additions for the current gate, in the order the Pi provider's gate adds them. */
export function promptAdditions(ctx: SessionContext): string[] {
	const gate = ctx.gate;
	const extra: string[] = [];
	if (gate.finalReport) extra.push(FINAL_REPORT_PROMPT);
	if (gate.interactionMode === "plan") extra.push(PLAN_MODE_PROMPT);
	if (typeof gate.systemPrompt === "string" && gate.systemPrompt.length > 0) extra.push(gate.systemPrompt);
	const directories = ctx.additionalDirectories.filter((directory) => typeof directory === "string" && directory.length > 0);
	if (directories.length > 0) extra.push("Additional directories you may read: " + directories.join(", "));
	return extra;
}

const PI_PREAMBLE = "You are a coding assistant running inside pi, a coding agent harness.";
const TIVANO_PREAMBLE = "You are Tivano Code, the coding agent built into Tivano, a macOS app.";
/** Pi's pointers to its own docs, which the app does not ship. */
const PI_DOCS_SECTION = /<docs>\nPi documentation [\s\S]*?\n<\/docs>\n*/;

/** Pi's system prompt as Tivano Code's: its own name, and no pointers to Pi's docs. */
export function tivanoSystemPrompt(prompt: string): string {
	return prompt.replace(PI_PREAMBLE, TIVANO_PREAMBLE).replace(PI_DOCS_SECTION, "");
}

/** Mirrors Pi's `sanitizeSurrogates` so prompt text matches `convertMessages` even with unpaired surrogates. */
function sanitizeSurrogates(text: string): string {
	return text.replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g, "");
}

/** Attach the turn's uploaded Gemini videos once to the matching user prompt entry in `contents`. */
function attachTurnVideos(
	body: Record<string, unknown>,
	turnVideos: { prompt: string; videos: WireVideo[] },
): Record<string, unknown> | undefined {
	if (turnVideos.videos.length === 0 || !Array.isArray(body.contents)) return undefined;
	const targetPrompt = sanitizeSurrogates(turnVideos.prompt);
	const contents = body.contents as unknown[];
	let matchIndex = -1;
	for (let index = contents.length - 1; index >= 0; index -= 1) {
		const entry = contents[index];
		if (!entry || typeof entry !== "object") continue;
		const record = entry as Record<string, unknown>;
		if (record.role !== "user" || !Array.isArray(record.parts)) continue;
		const parts = record.parts as unknown[];
		if (parts.some((part) => part && typeof part === "object" && "functionResponse" in (part as Record<string, unknown>))) {
			continue;
		}
		if (parts.some((part) => part && typeof part === "object" && (part as Record<string, unknown>).text === targetPrompt)) {
			matchIndex = index;
			break;
		}
	}
	if (matchIndex < 0) return undefined;
	const target = contents[matchIndex] as Record<string, unknown>;
	const existingParts = target.parts as unknown[];
	const videoParts = turnVideos.videos.map((video) => ({
		fileData: { mimeType: video.mimeType, fileUri: video.fileUri },
	}));
	const nextContents = contents.slice();
	nextContents[matchIndex] = { ...target, parts: [...existingParts, ...videoParts] };
	return { ...body, contents: nextContents };
}

export function createTivanoExtension(ctx: SessionContext): ExtensionFactory {
	return (pi: ExtensionAPI) => {
		const observedHashes = new ObservedHashStore();
		const builtinApi = ctx.coordinator
			? (Object.create(pi, {
					registerTool: {
						value: ((tool: Parameters<typeof pi.registerTool>[0]) => {
							if (COORDINATOR_BUILTIN_TOOLS.has(tool.name)) pi.registerTool(tool);
						}) as typeof pi.registerTool,
					},
				}) as typeof pi)
			: pi;
		registerMcpTools(pi, ctx);
		registerHashlineTools(builtinApi, ctx.cwd, observedHashes);
		registerSearchTools(builtinApi, ctx.cwd, observedHashes);
		registerWebTools(builtinApi);
		registerTodoTool(builtinApi, ctx);
		if (!ctx.hydra && !ctx.coordinator) registerAskUserTool(pi, ctx);

		pi.on("before_agent_start", async (event) => {
			return { systemPrompt: [tivanoSystemPrompt(event.systemPrompt), ...promptAdditions(ctx)].join("\n\n") };
		});

		pi.on("tool_call", createGateHandler(ctx));

		// Pi needs a key to send, so a keyless endpoint gets a placeholder (models.ts); `null`
		// tells the OpenAI and Anthropic clients to drop the auth header they would build from it.
		pi.on("before_provider_headers", async (event) => {
			patchHeaders(event.headers as Record<string, string | null>, ctx.model, ctx.keyless);
		});

		pi.on("before_provider_request", async (event) => {
			const payload = event.payload;
			if (!payload || typeof payload !== "object") return;
			const body = payload as Record<string, unknown>;
			const changed = patchRequest(body, ctx.model, ctx.thinkingLevel);
			if (ctx.turnVideos) return attachTurnVideos(body, ctx.turnVideos) ?? (changed ? body : undefined);
			return changed ? body : undefined;
		});

		pi.on("tool_result", async (event) => {
			if (event.toolName === "write" && !event.isError) {
				const rawPath = event.input?.path;
				if (typeof rawPath === "string" && rawPath.length > 0) {
					observedHashes.invalidate(canonical(resolveToolPath(rawPath, ctx.cwd)));
				}
			}
		});

		if (ctx.hydra) {
			const hydra = ctx.hydra;
			// Pacing and wrap-up count completed tools; the hard stop also counts admissions at the
			// gate (see HydraTracker.admit), and the time limits are checked there too.
			pi.on("tool_execution_end", async (event) => {
				// A script's nested calls each end here themselves.
				if (event.toolName !== CODEMODE_TOOL) hydra.onToolEnd(event.toolName, event.isError);
			});
		}
	};
}
