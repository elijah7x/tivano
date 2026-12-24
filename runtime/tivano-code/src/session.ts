// One Tivano Code session hosted on Pi's AgentSession.
//
// The extension UI binding (dialog promises, fire-and-forget requests) and the prompt answer are
// ported from Pi (earendil-works/pi, packages/coding-agent/src/modes/rpc/rpc-mode.ts), MIT License,
// Copyright (c) Mario Zechner. Differences: every line carries this session's id, pending dialogs
// are per session, and a withdrawn dialog (abort, close, timeout, signal) is announced with a
// `cancel` request whose `targetId` names the dialog.

import { installRetryPolicy } from "./retry.ts";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync } from "node:fs";
import { dirname, isAbsolute } from "node:path";
import {
	type AgentSession,
	createAgentSession,
	DefaultResourceLoader,
	type ExtensionUIContext,
	type ModelRuntime,
	SessionManager,
	SettingsManager,
} from "@earendil-works/pi-coding-agent";
import { CODEMODE_TOOL, createTivanoCodemodeExtension } from "./codemode.ts";
import { createTivanoExtension, type SessionContext } from "./extension.ts";
import { coordinatorAllowedTools, readOnlyFileKeys } from "./gate.ts";
import { budgetContextFiles } from "./guidance.ts";
import { HydraTracker } from "./hydra.ts";
import { toJsonEvent } from "./jsonEvent.ts";
import { McpBridge } from "./mcp.ts";
import { isKeyless, type PiModel, registerModel } from "./models.ts";
import type {
	AskUserQuestion,
	AskUserResponse,
	BranchMessage,
	ExtensionUIResponseCommand,
	Gate,
	McpResultCommand,
	OpenSessionCommand,
	Output,
	SeedMessage,
	SetModelCommand,
	State,
	ThinkingLevelName,
	TodoItem,
	WireImage,
	WireVideo,
} from "./protocol.ts";

export interface SessionServices {
	modelRuntime: ModelRuntime;
	agentDir: string;
	output: Output;
	/** Resolves when stdout has drained (RPC mode's backpressure wait). */
	waitForOutput: () => Promise<void>;
}

type ThinkingLevel = Parameters<AgentSession["setThinkingLevel"]>[0];
type SessionMessage = Parameters<SessionManager["appendMessage"]>[0];
type PromptImages = NonNullable<NonNullable<Parameters<AgentSession["prompt"]>[1]>["images"]>;

const THINKING_LEVELS = new Set(["off", "minimal", "low", "medium", "high", "xhigh", "max"]);

export function isThinkingLevel(value: unknown): value is ThinkingLevelName {
	return typeof value === "string" && THINKING_LEVELS.has(value);
}

export function normalizeGate(value: unknown): Gate {
	if (!value || typeof value !== "object") throw new Error("gate is required");
	const gate = value as Partial<Gate>;
	const runtimeModes = ["supervised", "autoAcceptEdits", "auto", "fullAccess"];
	const runtimeMode = runtimeModes.includes(gate.runtimeMode as string) ? gate.runtimeMode! : "supervised";
	return {
		runtimeMode,
		interactionMode: gate.interactionMode === "plan" ? "plan" : "build",
		finalReport: gate.finalReport === true,
		systemPrompt: typeof gate.systemPrompt === "string" ? gate.systemPrompt : "",
	};
}

function stringArray(value: unknown): string[] {
	return Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : [];
}

function toPromptImages(images: WireImage[] | undefined): PromptImages | undefined {
	if (!Array.isArray(images) || images.length === 0) return undefined;
	const result = images
		.filter((image) => image && typeof image.data === "string" && typeof image.mimeType === "string")
		.map((image) => ({ type: "image" as const, data: image.data, mimeType: image.mimeType }));
	return result.length > 0 ? (result as PromptImages) : undefined;
}

function parsePromptVideos(videos: unknown): { ok: true; videos: WireVideo[] | undefined } | { ok: false; error: string } {
	if (videos === undefined || videos === null) return { ok: true, videos: undefined };
	if (!Array.isArray(videos)) return { ok: false, error: "videos must be an array" };
	if (videos.length === 0) return { ok: true, videos: undefined };
	const result: WireVideo[] = [];
	for (const entry of videos) {
		if (!entry || typeof entry !== "object") {
			return { ok: false, error: "Each video must have a non-empty mimeType and fileUri." };
		}
		const record = entry as Record<string, unknown>;
		if (
			typeof record.mimeType !== "string" ||
			record.mimeType.trim().length === 0 ||
			typeof record.fileUri !== "string" ||
			record.fileUri.trim().length === 0
		) {
			return { ok: false, error: "Each video must have a non-empty mimeType and fileUri." };
		}
		result.push({ mimeType: record.mimeType, fileUri: record.fileUri });
	}
	return { ok: true, videos: result };
}

const ZERO_USAGE = {
	input: 0,
	output: 0,
	cacheRead: 0,
	cacheWrite: 0,
	totalTokens: 0,
	cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
};

function seedMessage(seed: SeedMessage, model: PiModel): SessionMessage | undefined {
	if (!seed || typeof seed.text !== "string" || seed.text.trim().length === 0) return undefined;
	const timestamp = Date.now();
	if (seed.role === "user") {
		return { role: "user", content: [{ type: "text", text: seed.text }], timestamp } as SessionMessage;
	}
	if (seed.role === "assistant") {
		return {
			role: "assistant",
			content: [{ type: "text", text: seed.text }],
			api: model.api,
			provider: model.provider,
			model: model.id,
			usage: ZERO_USAGE,
			stopReason: "stop",
			timestamp,
		} as unknown as SessionMessage;
	}
	return undefined;
}

/** `null` keeps the session in memory; otherwise open the file, or create it at exactly that path. */
function openSessionManager(sessionFile: string | null, cwd: string): SessionManager {
	if (sessionFile === null || sessionFile === undefined) return SessionManager.inMemory(cwd);
	if (typeof sessionFile !== "string" || !isAbsolute(sessionFile)) {
		throw new Error("sessionFile must be an absolute path or null");
	}
	mkdirSync(dirname(sessionFile), { recursive: true });
	// SessionManager.open keeps an explicit path: an existing file is loaded, a missing one becomes a
	// new session that Pi writes to exactly this path once it holds a user or assistant message.
	return SessionManager.open(sessionFile, dirname(sessionFile), cwd);
}

function parseAskUserResponse(response: ExtensionUIResponseCommand, questions: AskUserQuestion[]): AskUserResponse {
	if (response.cancelled === true) return { cancelled: true };
	const answers: Record<string, string[]> = {};
	if (response.answers && typeof response.answers === "object" && !Array.isArray(response.answers)) {
		for (const [key, value] of Object.entries(response.answers)) {
			if (Array.isArray(value)) {
				answers[key] = value.filter((item): item is string => typeof item === "string");
			}
		}
	}
	const written: Record<string, string> = {};
	if (response.written && typeof response.written === "object" && !Array.isArray(response.written)) {
		for (const [key, value] of Object.entries(response.written)) {
			if (typeof value === "string") written[key] = value;
		}
	}
	const hasAnswers = Object.values(answers).some((items) => items.length > 0);
	const hasWritten = Object.values(written).some((text) => text.trim().length > 0);
	if (hasAnswers || hasWritten) return { cancelled: false, answers, written };
	if (typeof response.value === "string" && response.value.trim().length > 0 && questions.length > 0) {
		return { cancelled: false, answers: { [questions[0]!.id]: [response.value] }, written: {} };
	}
	return { cancelled: true };
}

interface PendingDialog {
	resolve: (response: ExtensionUIResponseCommand) => void;
	/** Resolve with the dialog's default value and announce the withdrawal. */
	cancel: () => void;
}

export class RuntimeSession {
	readonly id: string;
	private readonly services: SessionServices;
	private readonly ctx: SessionContext;
	private session!: AgentSession;
	private readonly dialogs = new Map<string, PendingDialog>();
	private unsubscribers: (() => void)[] = [];
	/** The delta being merged (see emitCoalescing) and its flush timer. */
	private pendingDelta: { key: string; text: string; line: Record<string, unknown> & { type: string } } | undefined;
	private deltaTimer: ReturnType<typeof setTimeout> | undefined;
	/** Set by a quiet close: the id now belongs to a new session. */
	private muted = false;
	private closed = false;
	private modelChange: Promise<unknown> = Promise.resolve();

	private constructor(id: string, services: SessionServices, ctx: SessionContext) {
		this.id = id;
		this.services = services;
		this.ctx = ctx;
	}

	// -----------------------------------------------------------------------------------------
	// Open
	// -----------------------------------------------------------------------------------------

	static async open(command: OpenSessionCommand, services: SessionServices): Promise<RuntimeSession> {
		const id = command.session;
		const cwd = command.cwd;
		if (typeof cwd !== "string" || !isAbsolute(cwd)) throw new Error("cwd must be an absolute path");
		if (!existsSync(cwd)) throw new Error(`cwd does not exist: ${cwd}`);
		if (command.thinkingLevel !== null && command.thinkingLevel !== undefined && !isThinkingLevel(command.thinkingLevel)) {
			throw new Error(`Invalid thinking level: ${String(command.thinkingLevel)}`);
		}
		const gate = normalizeGate(command.gate);
		const model = await registerModel(services.modelRuntime, command.model, command.apiKey);

		let host: RuntimeSession | undefined;
		const coordinator = command.coordinator === true;
		const emitSessionLine = (line: Record<string, unknown> & { type: string }) => host?.emit(line);
		const mcp = new McpBridge((line) => emitSessionLine(line));
		const hydra = !coordinator && command.hydra && typeof command.hydra === "object"
			? new HydraTracker(command.hydra, (text) => host?.steerFromBudget(text))
			: null;
		const ctx: SessionContext = {
			sessionId: id,
			cwd,
			gate,
			readOnlyFiles: readOnlyFileKeys(stringArray(command.readOnlyFiles), cwd),
			additionalDirectories: stringArray(command.additionalDirectories),
			mcpTools: Array.isArray(command.mcpTools) ? command.mcpTools : [],
			mcp,
			hydra,
			coordinator,
			model: command.model,
			thinkingLevel: command.thinkingLevel ?? "off",
			keyless: isKeyless(command.apiKey),
			turnVideos: null,
			persistTodos: (items) => host?.persistTodos(items),
			askUser: (questions, opts) => (host ? host.askUser(questions, opts) : Promise.resolve({ cancelled: true })),
		};
		host = new RuntimeSession(id, services, ctx);

		const agentDir = services.agentDir;
		// Project settings (`.pi/settings.json`), packages, SYSTEM.md and APPEND_SYSTEM.md stay out:
		// the project is never trusted. Context files (AGENTS.md, CLAUDE.md) load as Pi finds them,
		// within a prompt budget (guidance.ts).
		const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted: false });
		const extensionFactories = coordinator
			? [{ name: "tivano", factory: createTivanoExtension(ctx), hidden: true }]
			: [
					// Codemode first: it writes its prompt section, then Tivano appends to the finished prompt.
					{ name: "codemode", factory: createTivanoCodemodeExtension(), hidden: true },
					{ name: "tivano", factory: createTivanoExtension(ctx), hidden: true },
				];
		const resourceLoader = new DefaultResourceLoader({
			cwd,
			agentDir,
			settingsManager,
			extensionFactories,
			agentsFilesOverride: ({ agentsFiles }) => ({ agentsFiles: budgetContextFiles(agentsFiles) }),
			noExtensions: true,
			noSkills: true,
			noPromptTemplates: true,
			noThemes: true,
		});
		await resourceLoader.reload();
		// reload() re-reads settings and drops overrides, so apply them afterwards.
		// Pi leaves its search tools off; Tivano's run without ripgrep or fd (search.ts).
		const searchTools = ["+grep", "+find", "+ls"];
		const defaultTools = coordinator
			? [...searchTools, "-bash", "-edit", "-write"]
			: [`+${CODEMODE_TOOL}`, ...searchTools, ...(command.deniesShell === true ? ["-bash"] : [])];
		settingsManager.applyOverrides({ defaultTools } as Parameters<SettingsManager["applyOverrides"]>[0]);

		const sessionManager = openSessionManager(command.sessionFile, cwd);
		if (sessionManager.buildSessionContext().messages.length === 0 && Array.isArray(command.seedMessages)) {
			const seeds = command.seedMessages
				.map((seed) => seedMessage(seed, model))
				.filter((message): message is SessionMessage => message !== undefined);
			if (seeds.length > 0) {
				sessionManager.appendModelChange(model.provider, model.id);
				for (const message of seeds) sessionManager.appendMessage(message);
			}
		}

		const { session } = await createAgentSession({
			cwd,
			agentDir,
			model,
			thinkingLevel: isThinkingLevel(command.thinkingLevel) ? (command.thinkingLevel as ThinkingLevel) : undefined,
			modelRuntime: services.modelRuntime,
			resourceLoader,
			sessionManager,
			settingsManager,
			excludeTools: coordinator ? ["bash", "edit", "write"] : command.deniesShell === true ? ["bash"] : undefined,
		});
		host.session = session;
		ctx.thinkingLevel = session.thinkingLevel;
		installRetryPolicy(session);
		try {
			await host.bind();
			if (coordinator) {
				const allowed = coordinatorAllowedTools(ctx);
				const filterable = session as unknown as {
					getActiveToolNames?: () => string[];
					setActiveToolsByName?: (names: string[]) => void;
				};
				if (typeof filterable.getActiveToolNames === "function" && typeof filterable.setActiveToolsByName === "function") {
					filterable.setActiveToolsByName(filterable.getActiveToolNames().filter((name) => allowed.has(name)));
				}
			}
		} catch (error) {
			host.dispose();
			throw error;
		}
		return host;
	}

	/** Subscribe before binding (as RPC mode does) so session_start output reaches Tivano. */
	private async bind(): Promise<void> {
		const session = this.session;
		this.unsubscribers.push(
			session.subscribe((event) => {
				let line: Record<string, unknown>;
				try {
					line = toJsonEvent(event);
				} catch (error) {
					this.services.output({ type: "runtime_error", session: this.id, message: errorMessage(error) });
					return;
				}
				this.emitCoalescing(line as Record<string, unknown> & { type: string });
				if (event.type === "message_end" && event.message.role === "user") {
					const userMessage = event.message;
					// Pi persists the user message synchronously right after emitting `message_end`.
					queueMicrotask(() => {
						if (this.closed || this.muted || !this.session) return;
						const branch = this.session.sessionManager.getBranch();
						for (let i = branch.length - 1; i >= 0; i--) {
							const entry = branch[i];
							if (entry && entry.type === "message" && entry.message === userMessage) {
								this.emitCoalescing({ type: "user_entry", entryId: entry.id });
								return;
							}
						}
					});
				}
			}),
		);
		const agent = (session as unknown as { agent?: { subscribe?: (listener: () => Promise<void>) => () => void } }).agent;
		if (agent && typeof agent.subscribe === "function") {
			this.unsubscribers.push(agent.subscribe(async () => {
				await this.services.waitForOutput();
			}));
		}
		await session.bindExtensions({
			uiContext: this.createUIContext(),
			mode: "rpc",
			shutdownHandler: () => {
				// Extensions cannot shut the shared runtime down.
			},
			onError: (error) => {
				const record = error as unknown as Record<string, unknown>;
				this.emit({
					type: "extension_error",
					extensionPath: record.extensionPath,
					event: record.event,
					error: String(record.error ?? "Extension error"),
				});
			},
		});
	}

	// -----------------------------------------------------------------------------------------
	// Output
	// -----------------------------------------------------------------------------------------

	/**
	 * Session events go out through here: consecutive text, thinking, and tool-argument deltas
	 * of one content block are merged for up to DELTA_FLUSH_MS (the classic engine's 30 ms
	 * StreamCoalescer), so a fast stream costs Tivano one line per flush rather than one per
	 * token. Any other line writes the pending delta first, keeping the order.
	 */
	private emitCoalescing(line: Record<string, unknown> & { type: string }): void {
		const delta = mergeableDelta(line);
		const pending = this.pendingDelta;
		if (delta && pending && pending.key === delta.key && pending.text.length + delta.text.length <= DELTA_MAX_CHARS) {
			pending.text += delta.text;
			pending.line = line;
			return;
		}
		this.flushDelta();
		if (!delta) {
			this.write(line);
			return;
		}
		this.pendingDelta = { key: delta.key, text: delta.text, line };
		this.deltaTimer = setTimeout(() => this.flushDelta(), DELTA_FLUSH_MS);
	}

	/** Writes the pending merged delta, if any: the latest line (and its usage) with the merged text. */
	private flushDelta(): void {
		if (this.deltaTimer) {
			clearTimeout(this.deltaTimer);
			this.deltaTimer = undefined;
		}
		const pending = this.pendingDelta;
		if (!pending) return;
		this.pendingDelta = undefined;
		const event = pending.line.assistantMessageEvent as Record<string, unknown>;
		this.write({ ...pending.line, assistantMessageEvent: { ...event, delta: pending.text } });
	}

	/** Write one session-scoped line after any pending delta, so lines keep their order. */
	emit(line: Record<string, unknown> & { type: string }): void {
		this.flushDelta();
		this.write(line);
	}

	/** Nothing is written after close. */
	private write(line: Record<string, unknown> & { type: string }): void {
		if (this.closed || this.muted) return;
		this.services.output({ ...line, session: this.id } as Parameters<Output>[0]);
	}

	// -----------------------------------------------------------------------------------------
	// Extension UI (ported from rpc-mode.ts)
	// -----------------------------------------------------------------------------------------

	private announceCancel(targetId: string): void {
		this.emit({ type: "extension_ui_request", id: randomUUID(), method: "cancel", targetId });
	}

	private createDialogPromise<T>(
		opts: { signal?: AbortSignal; timeout?: number } | undefined,
		defaultValue: T,
		request: Record<string, unknown> & { method: string },
		parseResponse: (response: ExtensionUIResponseCommand) => T,
	): Promise<T> {
		if (this.closed || opts?.signal?.aborted) return Promise.resolve(defaultValue);
		const id = randomUUID();
		return new Promise<T>((resolve) => {
			let timeoutId: ReturnType<typeof setTimeout> | undefined;
			const cleanup = () => {
				if (timeoutId) clearTimeout(timeoutId);
				opts?.signal?.removeEventListener("abort", onWithdraw);
				this.dialogs.delete(id);
			};
			const onWithdraw = () => {
				if (!this.dialogs.has(id)) return;
				cleanup();
				this.announceCancel(id);
				resolve(defaultValue);
			};
			opts?.signal?.addEventListener("abort", onWithdraw, { once: true });
			if (opts?.timeout) timeoutId = setTimeout(onWithdraw, opts.timeout);
			this.dialogs.set(id, {
				resolve: (response) => {
					cleanup();
					resolve(parseResponse(response));
				},
				cancel: onWithdraw,
			});
			this.emit({ type: "extension_ui_request", id, ...request });
		});
	}

	private createUIContext(): ExtensionUIContext {
		const self = this;
		const fireAndForget = (request: Record<string, unknown> & { method: string }) => {
			self.emit({ type: "extension_ui_request", id: randomUUID(), ...request });
		};
		const ui = {
			select: (title: string, options: string[], opts?: { signal?: AbortSignal; timeout?: number }) =>
				self.createDialogPromise<string | undefined>(opts, undefined, { method: "select", title, options, timeout: opts?.timeout }, (r) =>
					r.cancelled ? undefined : "value" in r ? r.value : undefined),
			confirm: (title: string, message: string, opts?: { signal?: AbortSignal; timeout?: number }) =>
				self.createDialogPromise<boolean>(opts, false, { method: "confirm", title, message, timeout: opts?.timeout }, (r) =>
					r.cancelled ? false : "confirmed" in r ? r.confirmed === true : false),
			input: (title: string, placeholder?: string, opts?: { signal?: AbortSignal; timeout?: number }) =>
				self.createDialogPromise<string | undefined>(opts, undefined, { method: "input", title, placeholder, timeout: opts?.timeout }, (r) =>
					r.cancelled ? undefined : "value" in r ? r.value : undefined),
			editor: (title: string, prefill?: string) =>
				self.createDialogPromise<string | undefined>(undefined, undefined, { method: "editor", title, prefill }, (r) =>
					r.cancelled ? undefined : "value" in r ? r.value : undefined),
			notify(message: string, type?: "info" | "warning" | "error") {
				fireAndForget({ method: "notify", message, notifyType: type });
			},
			onTerminalInput() {
				return () => {};
			},
			setStatus(key: string, text: string | undefined) {
				fireAndForget({ method: "setStatus", statusKey: key, statusText: text });
			},
			setWorkingMessage(_message?: string) {},
			setWorkingVisible(_visible: boolean) {},
			setWorkingIndicator(_options?: unknown) {},
			setHiddenThinkingLabel(_label?: string) {},
			setWidget(key: string, content: unknown, options?: { placement?: string }) {
				if (content === undefined || Array.isArray(content)) {
					fireAndForget({ method: "setWidget", widgetKey: key, widgetLines: content, widgetPlacement: options?.placement });
				}
			},
			setFooter(_factory: unknown) {},
			setHeader(_factory: unknown) {},
			setTitle(title: string) {
				fireAndForget({ method: "setTitle", title });
			},
			async custom() {
				return undefined;
			},
			pasteToEditor(text: string) {
				this.setEditorText(text);
			},
			setEditorText(text: string) {
				fireAndForget({ method: "set_editor_text", text });
			},
			getEditorText() {
				return "";
			},
			addAutocompleteProvider() {},
			setEditorComponent() {},
			getEditorComponent() {
				return undefined;
			},
			get theme() {
				// No TUI in the runtime; the Tivano extension never draws.
				return undefined;
			},
			getAllThemes() {
				return [];
			},
			getTheme(_name: string) {
				return undefined;
			},
			setTheme(_theme: unknown) {
				return { success: false, error: "Theme switching not supported in RPC mode" };
			},
			getToolsExpanded() {
				return false;
			},
			setToolsExpanded(_expanded: boolean) {},
		};
		return ui as unknown as ExtensionUIContext;
	}

	/** Withdraw every pending dialog: each resolves with its default and Tivano gets a `cancel`. */
	private cancelDialogs(): void {
		for (const dialog of [...this.dialogs.values()]) dialog.cancel();
	}

	handleUIResponse(command: ExtensionUIResponseCommand): void {
		const pending = this.dialogs.get(command.id);
		if (!pending) return;
		this.dialogs.delete(command.id);
		pending.resolve(command);
	}

	handleMcpResult(command: McpResultCommand): void {
		this.ctx.mcp.resolve(command.id, command.content, command.isError);
	}

	persistTodos(items: TodoItem[]): void {
		if (this.closed || !this.session) return;
		this.session.sessionManager.appendCustomEntry("tivano-todo", { items });
	}

	askUser(questions: AskUserQuestion[], opts?: { signal?: AbortSignal }): Promise<AskUserResponse> {
		return this.createDialogPromise<AskUserResponse>(
			opts,
			{ cancelled: true },
			{ method: "ask_user", questions },
			(response) => parseAskUserResponse(response, questions),
		);
	}

	// -----------------------------------------------------------------------------------------
	// Commands
	// -----------------------------------------------------------------------------------------

	state(): State {
		const session = this.session;
		const model = session.model;
		return {
			sessionId: this.id,
			sessionFile: session.sessionFile ?? null,
			model: model ? { provider: model.provider, id: model.id, contextWindow: model.contextWindow } : null,
			thinkingLevel: session.thinkingLevel,
			isStreaming: session.isStreaming,
			messageCount: session.messages.length,
		};
	}

	/** Commands that use the model wait for a `set_model` still in flight. */
	async settled(): Promise<void> {
		await this.modelChange.catch(() => undefined);
	}

	/**
	 * Answer like RPC mode: success once prompt preflight accepted the message, failure when it
	 * rejected it. Fails at once while the session is streaming.
	 */
	prompt(
		message: unknown,
		images: WireImage[] | undefined,
		videos: unknown,
		respond: (result: { ok: true } | { ok: false; error: string }) => void,
	): void {
		let answered = false;
		const answer = (result: { ok: true } | { ok: false; error: string }) => {
			if (answered) return;
			answered = true;
			respond(result);
		};
		if (typeof message !== "string") {
			answer({ ok: false, error: "message must be a string" });
			return;
		}
		if (this.session.isStreaming) {
			answer({ ok: false, error: "The session is busy: wait for the current turn to finish, or steer it." });
			return;
		}
		const parsedVideos = parsePromptVideos(videos);
		if (!parsedVideos.ok) {
			answer({ ok: false, error: parsedVideos.error });
			return;
		}
		if (parsedVideos.videos && this.session.model?.api !== "google-generative-ai") {
			answer({ ok: false, error: "This model does not take videos." });
			return;
		}
		this.ctx.hydra?.reset();
		// Kept in memory only so file URIs never reach the session file; cleared when this run
		// settles and at the start of any later prompt.
		const turnVideos = parsedVideos.videos ? { prompt: message, videos: parsedVideos.videos } : null;
		this.ctx.turnVideos = turnVideos;
		void this.session
			.prompt(message, {
				images: toPromptImages(images),
				// Tivano sends literal text: no extension commands, skills, or prompt templates.
				expandPromptTemplates: false,
				source: "rpc",
				preflightResult: () => answer({ ok: true }),
			})
			.catch((error: unknown) => answer({ ok: false, error: errorMessage(error) }))
			.finally(() => {
				if (turnVideos && this.ctx.turnVideos === turnVideos) this.ctx.turnVideos = null;
			});
	}

	async steer(message: unknown): Promise<void> {
		if (typeof message !== "string") throw new Error("message must be a string");
		await this.session.steer(message, undefined, { source: "rpc" });
	}

	async followUp(message: unknown): Promise<void> {
		if (typeof message !== "string") throw new Error("message must be a string");
		await this.session.followUp(message, undefined, { source: "rpc" });
	}

	/** Hydra notes go in as steering, only while a run is going. */
	steerFromBudget(text: string): void {
		if (this.closed || !this.session || !this.session.isStreaming) return;
		void this.session.steer(text, undefined, { source: "extension" }).catch((error: unknown) => {
			this.services.output({ type: "runtime_error", session: this.id, message: `Hydra budget note failed: ${errorMessage(error)}` });
		});
	}

	async abort(): Promise<void> {
		this.cancelDialogs();
		await this.session.abort();
	}

	async compact(): Promise<void> {
		this.ctx.turnVideos = null;
		await this.session.compact();
	}

	getBranchMessages(): BranchMessage[] {
		const messages: BranchMessage[] = [];
		for (const entry of this.session.sessionManager.getBranch()) {
			if (entry.type !== "message" || entry.message.role !== "user") continue;
			const content = entry.message.content;
			let text = "";
			if (typeof content === "string") {
				text = content;
			} else if (Array.isArray(content)) {
				const parts: string[] = [];
				for (const block of content) {
					if (block && typeof block === "object" && block.type === "text" && typeof block.text === "string") {
						parts.push(block.text);
					}
				}
				text = parts.join("");
			}
			messages.push({ entryId: entry.id, text });
		}
		return messages;
	}

	async branch(entryId: unknown): Promise<{ cancelled: boolean; state: State }> {
		if (typeof entryId !== "string" || entryId.length === 0) {
			throw new Error("entryId must be a non-empty string");
		}
		if (this.session.isStreaming) {
			throw new Error("Cannot rewind while streaming");
		}
		if (!this.session.sessionManager.getBranch().some((entry) => entry.id === entryId)) {
			throw new Error(`Entry is not on the active branch: ${entryId}`);
		}
		this.ctx.turnVideos = null;
		const result = await this.session.navigateTree(entryId);
		if (!result.cancelled && this.session.sessionManager.getEntries().length > 0) {
			this.session.sessionManager.appendCustomEntry("tivano-rewind", { rewoundFrom: entryId });
		}
		return { cancelled: result.cancelled, state: this.state() };
	}

	async setModel(command: SetModelCommand): Promise<State> {
		if (command.thinkingLevel !== null && command.thinkingLevel !== undefined && !isThinkingLevel(command.thinkingLevel)) {
			throw new Error(`Invalid thinking level: ${String(command.thinkingLevel)}`);
		}
		const change = (async () => {
			const model = await registerModel(this.services.modelRuntime, command.model, command.apiKey);
			await this.session.setModel(model);
			this.ctx.model = command.model;
			this.ctx.keyless = isKeyless(command.apiKey);
			if (isThinkingLevel(command.thinkingLevel)) this.session.setThinkingLevel(command.thinkingLevel as ThinkingLevel);
			this.ctx.thinkingLevel = this.session.thinkingLevel;
		})();
		this.modelChange = change;
		await change;
		return this.state();
	}

	setThinkingLevel(level: unknown): void {
		if (!isThinkingLevel(level)) throw new Error(`Invalid thinking level: ${String(level)}`);
		this.session.setThinkingLevel(level as ThinkingLevel);
		this.ctx.thinkingLevel = this.session.thinkingLevel;
	}

	setGate(gate: unknown): void {
		this.ctx.gate = normalizeGate(gate);
	}

	// -----------------------------------------------------------------------------------------
	// Close
	// -----------------------------------------------------------------------------------------

	/**
	 * Withdraw pending dialogs and MCP calls, stop events, and dispose the Pi session.
	 * `quiet` writes nothing more under this id: a new session is taking it over.
	 */
	close(options?: { quiet?: boolean }): void {
		if (this.closed) return;
		if (options?.quiet) this.muted = true;
		this.flushDelta();
		this.cancelDialogs();
		this.ctx.mcp.cancelAll("The session was closed.");
		this.dispose();
	}

	private dispose(): void {
		if (this.deltaTimer) clearTimeout(this.deltaTimer);
		this.deltaTimer = undefined;
		this.pendingDelta = undefined;
		this.ctx.turnVideos = null;
		this.closed = true;
		for (const unsubscribe of this.unsubscribers.splice(0)) {
			try {
				unsubscribe();
			} catch {
				// Already detached.
			}
		}
		this.ctx.mcp.cancelAll("The session was closed.");
		try {
			this.session?.dispose();
		} catch (error) {
			this.services.output({ type: "runtime_error", session: this.id, message: `dispose failed: ${errorMessage(error)}` });
		}
	}
}

export function errorMessage(error: unknown): string {
	if (error instanceof Error) return error.message || error.name;
	return String(error);
}

/** Merge window for streaming deltas: the classic engine's StreamCoalescer interval. */
const DELTA_FLUSH_MS = 30;
/** A merged delta never grows past this many characters before it is written. */
const DELTA_MAX_CHARS = 256 * 1024;
const MERGEABLE_DELTAS = new Set(["text_delta", "thinking_delta", "toolcall_delta"]);

/**
 * The merge key and text of a streaming delta line: same delta type, same content block, and
 * no other differing field. Anything else (starts, ends, tool events) is written as is.
 */
function mergeableDelta(line: Record<string, unknown>): { key: string; text: string } | undefined {
	if (line.type !== "message_update") return undefined;
	const event = line.assistantMessageEvent as Record<string, unknown> | undefined;
	if (!event || typeof event.type !== "string" || !MERGEABLE_DELTAS.has(event.type)) return undefined;
	if (typeof event.delta !== "string") return undefined;
	const rest: Record<string, unknown> = {};
	for (const [field, value] of Object.entries(event)) {
		if (field === "delta") continue;
		if (value !== null && typeof value === "object") return undefined;
		rest[field] = value;
	}
	return { key: JSON.stringify(rest), text: event.delta };
}
