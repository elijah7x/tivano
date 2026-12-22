// The runtime host: startup isolation, the shared ModelRuntime, and command dispatch for every
// Tivano Code session of the app (wire protocol v1, docs/architecture/tivano-code-runtime.md).

import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { type CreateModelRuntimeOptions, ModelRuntime } from "@earendil-works/pi-coding-agent";
import packageJson from "../package.json" with { type: "json" };
import {
	type Command,
	type ExtensionUIResponseCommand,
	type McpResultCommand,
	type OpenSessionCommand,
	type Output,
	PI_VERSION,
	PROTOCOL_VERSION,
	type Response,
} from "./protocol.ts";
import { errorMessage, RuntimeSession, type SessionServices } from "./session.ts";

type CredentialStore = NonNullable<CreateModelRuntimeOptions["credentials"]>;
type Credential = NonNullable<Awaited<ReturnType<CredentialStore["read"]>>>;
type CredentialInfo = Awaited<ReturnType<CredentialStore["list"]>>[number];
type AuthOptions = Parameters<CredentialStore["read"]>[1];

/** Settings the runtime owns in its agent dir (no secrets). */
export const AGENT_SETTINGS = {
	defaultProjectTrust: "never",
	images: { autoResize: false },
	enableSkillCommands: false,
} as const;

/**
 * Credential storage that never touches disk. Runtime API keys live in ModelRuntime's own
 * in-memory overlay (RuntimeCredentials); this store only backs `modify` writes such as OAuth
 * refreshes, which Tivano's BYOK providers never make.
 */
export class InMemoryCredentialStore implements CredentialStore {
	private readonly entries = new Map<string, Credential>();
	private readonly queues = new Map<string, Promise<unknown>>();

	private serialized<T>(providerId: string, task: () => Promise<T>): Promise<T> {
		const previous = this.queues.get(providerId) ?? Promise.resolve();
		const next = previous.catch(() => undefined).then(task);
		const tail = next.catch(() => undefined);
		this.queues.set(providerId, tail);
		void tail.then(() => {
			if (this.queues.get(providerId) === tail) this.queues.delete(providerId);
		});
		return next;
	}

	async read(providerId: string, options?: AuthOptions): Promise<Credential | undefined> {
		options?.signal?.throwIfAborted();
		const credential = this.entries.get(providerId);
		return credential ? structuredClone(credential) : undefined;
	}

	async list(options?: AuthOptions): Promise<readonly CredentialInfo[]> {
		options?.signal?.throwIfAborted();
		return [...this.entries].map(([providerId, credential]) => ({ providerId, type: credential.type }) as CredentialInfo);
	}

	modify(
		providerId: string,
		fn: (current: Credential | undefined) => Promise<Credential | undefined>,
		options?: AuthOptions,
	): Promise<Credential | undefined> {
		return this.serialized(providerId, async () => {
			options?.signal?.throwIfAborted();
			const current = this.entries.get(providerId);
			const updated = await fn(current ? structuredClone(current) : undefined);
			if (updated !== undefined) this.entries.set(providerId, structuredClone(updated));
			const result = this.entries.get(providerId);
			return result ? structuredClone(result) : undefined;
		});
	}

	delete(providerId: string, options?: AuthOptions): Promise<void> {
		return this.serialized(providerId, async () => {
			options?.signal?.throwIfAborted();
			this.entries.delete(providerId);
		});
	}
}

export class StartupError extends Error {}

export interface HostIO {
	output: Output;
	waitForOutput: () => Promise<void>;
}

type CommandId = string | number | undefined;

/** Delay after the last session closes before a full collection returns its memory. */
const RECLAIM_DELAY_MS = 1000;
type BunGlobal = { Bun?: { gc(force: boolean): void; shrink?(): void } };

/** Commands answered without a response line. */
const SILENT_COMMANDS = new Set(["extension_ui_response", "mcp_result"]);

export class Host {
	private readonly io: HostIO;
	private services!: SessionServices;
	private readonly sessions = new Map<string, RuntimeSession>();
	private readonly opening = new Map<string, Promise<RuntimeSession | undefined>>();
	private shuttingDown = false;
	private reclaimTimer: ReturnType<typeof setTimeout> | undefined;

	constructor(io: HostIO) {
		this.io = io;
	}

	/** Isolate the agent dir and create the shared, offline, in-memory ModelRuntime. */
	async start(): Promise<void> {
		const agentDir = process.env.PI_CODING_AGENT_DIR;
		if (!agentDir || agentDir.trim().length === 0) {
			throw new StartupError("PI_CODING_AGENT_DIR is not set");
		}
		mkdirSync(agentDir, { recursive: true });
		writeFileSync(join(agentDir, "settings.json"), JSON.stringify(AGENT_SETTINGS, null, 2) + "\n");
		const modelRuntime = await ModelRuntime.create({
			credentials: new InMemoryCredentialStore(),
			modelsPath: null,
			allowModelNetwork: false,
			refreshOnCreate: false,
		});
		this.services = {
			modelRuntime,
			agentDir,
			output: this.io.output,
			waitForOutput: this.io.waitForOutput,
		};
	}

	// -----------------------------------------------------------------------------------------
	// Dispatch
	// -----------------------------------------------------------------------------------------

	/** Handle one stdin line. Commands run concurrently; output stays ordered through one writer. */
	handleLine(line: string): void {
		if (line.trim().length === 0) return;
		let parsed: unknown;
		try {
			parsed = JSON.parse(line);
		} catch (error) {
			this.respondError(undefined, undefined, "parse", `Failed to parse command: ${errorMessage(error)}`);
			return;
		}
		if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
			this.respondError(undefined, undefined, "parse", "A command must be a JSON object");
			return;
		}
		const command = parsed as Command & Record<string, unknown>;
		void this.dispatch(command).catch((error: unknown) => {
			this.io.output({ type: "runtime_error", message: `Command failed: ${errorMessage(error)}` });
		});
	}

	private async dispatch(command: Command & Record<string, unknown>): Promise<void> {
		const type = typeof command.type === "string" ? command.type : undefined;
		// Echo the command id exactly as sent.
		const id = typeof command.id === "string" || typeof command.id === "number" ? command.id : undefined;
		const sessionId = typeof command.session === "string" && command.session.length > 0 ? command.session : undefined;

		if (!type) {
			this.respondError(sessionId, id, "unknown", "Malformed command: missing type");
			return;
		}

		if (SILENT_COMMANDS.has(type)) {
			if (!sessionId || typeof command.id !== "string") return;
			const session = await this.lookup(sessionId);
			if (!session) return;
			if (type === "extension_ui_response") session.handleUIResponse(command as ExtensionUIResponseCommand);
			else session.handleMcpResult(command as McpResultCommand);
			return;
		}

		if (type === "hello") {
			this.respondSuccess(undefined, id, "hello", {
				protocol: PROTOCOL_VERSION,
				runtimeVersion: packageJson.version,
				piVersion: PI_VERSION,
			});
			return;
		}

		if (!KNOWN_SESSION_COMMANDS.has(type)) {
			this.respondError(sessionId, id, type, `Unknown command: ${type}`);
			return;
		}
		if (!sessionId) {
			this.respondError(undefined, id, type, `Malformed command: ${type} needs a session`);
			return;
		}

		if (type === "open_session") {
			await this.openSession(command as OpenSessionCommand, sessionId, id);
			return;
		}

		const session = await this.lookup(sessionId);
		if (!session) {
			this.respondError(sessionId, id, type, `Unknown session: ${sessionId}`);
			return;
		}

		try {
			switch (type) {
				case "close_session": {
					this.sessions.delete(sessionId);
					session.close();
					this.respondSuccess(sessionId, id, type, {});
					this.scheduleReclaim();
					return;
				}
				case "prompt": {
					await session.settled();
					session.prompt(command.message, command.images as never, command.videos as never, (result) => {
						if (result.ok) this.respondSuccess(sessionId, id, type, {});
						else this.respondError(sessionId, id, type, result.error);
					});
					return;
				}
				case "steer": {
					await session.settled();
					await session.steer(command.message);
					this.respondSuccess(sessionId, id, type, {});
					return;
				}
				case "follow_up": {
					await session.settled();
					await session.followUp(command.message);
					this.respondSuccess(sessionId, id, type, {});
					return;
				}
				case "abort": {
					await session.abort();
					this.respondSuccess(sessionId, id, type, {});
					return;
				}
				case "compact": {
					await session.settled();
					await session.compact();
					this.respondSuccess(sessionId, id, type, {});
					return;
				}
				case "set_model": {
					const state = await session.setModel(command as never);
					this.respondSuccess(sessionId, id, type, state);
					return;
				}
				case "set_thinking_level": {
					await session.settled();
					session.setThinkingLevel(command.level);
					this.respondSuccess(sessionId, id, type, {});
					return;
				}
				case "set_gate": {
					session.setGate(command.gate);
					this.respondSuccess(sessionId, id, type, {});
					return;
				}
				case "get_state": {
					await session.settled();
					this.respondSuccess(sessionId, id, type, session.state());
					return;
				}
				case "get_branch_messages": {
					await session.settled();
					this.respondSuccess(sessionId, id, type, { messages: session.getBranchMessages() });
					return;
				}
				case "branch": {
					await session.settled();
					const result = await session.branch(command.entryId);
					this.respondSuccess(sessionId, id, type, result);
					return;
				}
			}
		} catch (error) {
			this.respondError(sessionId, id, type, errorMessage(error));
		}
	}

	/** The open session, waiting for one still opening; undefined when there is none. */
	private async lookup(sessionId: string): Promise<RuntimeSession | undefined> {
		const open = this.sessions.get(sessionId);
		if (open) return open;
		const opening = this.opening.get(sessionId);
		return opening ? await opening : undefined;
	}

	/**
	 * Once the last session closes, a full collection a second later hands the freed sessions' pages back
	 * to the system (otherwise the collector keeps them for reuse until memory pressure). Never runs while
	 * a session is open, so it cannot stall a stream.
	 */
	private scheduleReclaim(): void {
		clearTimeout(this.reclaimTimer);
		if (this.sessions.size > 0 || this.opening.size > 0) return;
		this.reclaimTimer = setTimeout(() => {
			this.reclaimTimer = undefined;
			if (this.sessions.size > 0 || this.opening.size > 0) return;
			const bun = (globalThis as BunGlobal).Bun;
			bun?.gc(true);
			bun?.shrink?.();
		}, RECLAIM_DELAY_MS);
	}

	private async openSession(command: OpenSessionCommand, sessionId: string, id: CommandId): Promise<void> {
		clearTimeout(this.reclaimTimer);
		// Tivano reopens a thread whose earlier session it never stopped (its channel is already
		// gone): the earlier session is closed quietly and the new one takes over the id.
		const earlier = this.sessions.get(sessionId) ?? (await this.opening.get(sessionId));
		if (earlier) {
			this.sessions.delete(sessionId);
			earlier.close({ quiet: true });
		}
		if (this.sessions.has(sessionId) || this.opening.has(sessionId)) {
			this.respondError(sessionId, id, "open_session", `Session already open: ${sessionId}`);
			return;
		}
		const opening = RuntimeSession.open(command, this.services).then(
			(session) => session,
			(error: unknown) => {
				this.respondError(sessionId, id, "open_session", errorMessage(error));
				return undefined;
			},
		);
		this.opening.set(sessionId, opening);
		const session = await opening;
		this.opening.delete(sessionId);
		if (!session) return;
		if (this.shuttingDown) {
			session.close();
			this.respondError(sessionId, id, "open_session", "The runtime is shutting down");
			return;
		}
		this.sessions.set(sessionId, session);
		try {
			this.respondSuccess(sessionId, id, "open_session", session.state());
		} catch (error) {
			this.respondError(sessionId, id, "open_session", errorMessage(error));
		}
	}

	// -----------------------------------------------------------------------------------------
	// Responses
	// -----------------------------------------------------------------------------------------

	private respondSuccess(session: string | undefined, id: CommandId, command: string, data: unknown): void {
		const response: Response = { type: "response", session, id, command, success: true, data };
		this.io.output(response);
	}

	private respondError(session: string | undefined, id: CommandId, command: string, error: string): void {
		const response: Response = { type: "response", session, id, command, success: false, error };
		this.io.output(response);
	}

	// -----------------------------------------------------------------------------------------
	// Shutdown
	// -----------------------------------------------------------------------------------------

	/** Close every session (stdin end or SIGTERM). */
	async shutdown(): Promise<void> {
		if (this.shuttingDown) return;
		this.shuttingDown = true;
		clearTimeout(this.reclaimTimer);
		const pending = [...this.opening.values()];
		for (const session of this.sessions.values()) session.close();
		this.sessions.clear();
		const late = await Promise.all(pending.map((opening) => opening.catch(() => undefined)));
		for (const session of late) session?.close();
		await this.services?.modelRuntime.settleCredentialWrites().catch(() => undefined);
	}
}

const KNOWN_SESSION_COMMANDS = new Set([
	"open_session",
	"close_session",
	"prompt",
	"steer",
	"follow_up",
	"abort",
	"compact",
	"set_model",
	"set_thinking_level",
	"set_gate",
	"get_state",
	"get_branch_messages",
	"branch",
]);
