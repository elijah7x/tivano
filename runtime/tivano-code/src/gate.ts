// The Tivano gate (`tool_call`): ported from the `tivano-gate` extension in
// Tivano/Services/Providers/PiCLI.swift. Gate state comes from the in-memory session context
// (set by `open_session` / `set_gate`) instead of a gate file. On top of it, file tools that leave
// the project ask first (`outsideAccess`).

import { existsSync, realpathSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionContext, ToolCallEvent } from "@earendil-works/pi-coding-agent";
import { CODEMODE_TOOL } from "./codemode.ts";
import type { SessionContext } from "./extension.ts";
import { BUDGET_SPENT_REASON } from "./hydra.ts";
import { isReadOnlyCommand, readOnly } from "./readOnlyCommands.ts";

export const READ_ONLY_FILE_REASON = "This file is read-only in this thread.";

/** Built-in tools permitted in coordinator sessions (strict allow list). */
export const COORDINATOR_BUILTIN_TOOLS = new Set([
	"read",
	"grep",
	"find",
	"ls",
	"web_fetch",
	"web_search",
	"todo",
]);

/** Built-in mutating or execution tools that coordinator sessions never register or permit. */
export const COORDINATOR_FORBIDDEN_TOOLS = new Set(["bash", "edit", "write", CODEMODE_TOOL]);

export function coordinatorWorkspaceToolNames(ctx: SessionContext): Set<string> {
	const names = new Set<string>();
	for (const tool of ctx.mcpTools) {
		if (tool && typeof tool.name === "string" && tool.name.length > 0 && !COORDINATOR_FORBIDDEN_TOOLS.has(tool.name)) {
			names.add(tool.name);
		}
	}
	return names;
}

export function coordinatorAllowedTools(ctx: SessionContext): Set<string> {
	const allowed = new Set<string>(COORDINATOR_BUILTIN_TOOLS);
	for (const name of coordinatorWorkspaceToolNames(ctx)) {
		allowed.add(name);
	}
	return allowed;
}

type GateResult = { block: true; reason: string } | undefined;

const UNICODE_SPACES = /[\u00A0\u2000-\u200A\u202F\u205F\u3000]/g;

/** Resolve a tool path the way Pi's edit/write tools do (`resolveToCwd`). */
export function resolveToolPath(raw: string, cwd: string): string {
	let path = raw.replace(UNICODE_SPACES, " ");
	if (path.startsWith("@")) path = path.slice(1);
	const home = homedir();
	if (path === "~") path = home;
	else if (path.startsWith("~/")) path = join(home, path.slice(2));
	else if (/^file:\/\//.test(path)) path = fileURLToPath(path);
	return isAbsolute(path) ? resolve(path) : resolve(cwd, path);
}

/**
 * Resolve a `read` path including Pi's macOS screenshot filename fallbacks
 * (narrow NBSP before AM/PM, NFD normalization, curly apostrophe) so the gate
 * checks the exact file `read` will open.
 */
export function resolveReadPathSync(raw: string, cwd: string): string {
	const resolved = resolveToolPath(raw, cwd);
	if (existsSync(resolved)) return resolved;
	const amPm = resolved.replace(/ (AM|PM)\./gi, "\u202F$1.");
	if (amPm !== resolved && existsSync(amPm)) return amPm;
	const nfd = resolved.normalize("NFD");
	if (nfd !== resolved && existsSync(nfd)) return nfd;
	const curly = resolved.replace(/'/g, "\u2019");
	if (curly !== resolved && existsSync(curly)) return curly;
	const nfdCurly = nfd.replace(/'/g, "\u2019");
	if (nfdCurly !== resolved && existsSync(nfdCurly)) return nfdCurly;
	return resolved;
}

/**
 * The real path of `path`, resolving symlinks in its longest existing ancestor when the file
 * itself does not exist yet, so a new file reached through a symlinked directory still matches.
 */
export function canonical(path: string): string {
	let current = path;
	const rest: string[] = [];
	for (;;) {
		try {
			const real = realpathSync(current);
			return rest.length === 0 ? real : join(real, ...rest.reverse());
		} catch {
			const parent = dirname(current);
			if (parent === current) return path;
			rest.push(basename(current));
			current = parent;
		}
	}
}

/** The comparison keys of the thread's read-only files: resolved and, when they exist, real paths. */
export function readOnlyFileKeys(files: string[], cwd: string): Set<string> {
	const keys = new Set<string>();
	for (const file of files) {
		if (typeof file !== "string" || file.length === 0) continue;
		const resolved = resolveToolPath(file, cwd);
		keys.add(resolved);
		keys.add(canonical(resolved));
	}
	return keys;
}

function matchesReadOnlyPath(resolved: string, target: string, ctx: SessionContext): boolean {
	if (ctx.readOnlyFiles.size === 0) return false;
	if (ctx.readOnlyFiles.has(resolved) || ctx.readOnlyFiles.has(target)) return true;
	// Symlinks may have changed since the session opened: compare against the keys' real paths now.
	for (const key of ctx.readOnlyFiles) {
		if (canonical(key) === target) return true;
	}
	return false;
}

function isReadOnlyFile(input: Record<string, unknown> | undefined, ctx: SessionContext): boolean {
	if (ctx.readOnlyFiles.size === 0) return false;
	const raw = input?.path;
	if (typeof raw !== "string" || raw.length === 0) return false;
	const resolved = resolveToolPath(raw, ctx.cwd);
	return matchesReadOnlyPath(resolved, canonical(resolved), ctx);
}

const FILE_CHANGE_TOOLS = new Set(["edit", "write"]);

/** Files Pi writes for the model to read back: the full text of truncated output (`output-files.js`). */
const PI_OUTPUT_FILE = /^pi-(?:bash|codemode)-[0-9a-f]{16}\.[a-z0-9]+$/;

function isWithin(root: string, path: string): boolean {
	return path === root || path.startsWith(root.endsWith(sep) ? root : root + sep);
}

/**
 * Whether a file tool's path really lies outside what the session may access without asking:
 * `cwd` for reads and changes, plus `additionalDirectories`, `readOnlyFiles`, and Pi's own
 * output files for reads only. Symlinks count as what they point to.
 */
export function outsideAccess(
	toolName: string,
	input: Record<string, unknown> | undefined,
	ctx: SessionContext,
): { kind: "outsideRead" | "outsideChange"; path: string } | undefined {
	const changes = FILE_CHANGE_TOOLS.has(toolName);
	const kind = changes ? "outsideChange" : "outsideRead";
	if (!changes && !readOnly.has(toolName)) return undefined;
	const raw = input?.path;
	// Without a path the listing and search tools use the session's folder; the others fail in Pi.
	if (typeof raw !== "string" || raw.length === 0) return undefined;
	let resolved: string;
	let target: string;
	try {
		resolved = toolName === "read" ? resolveReadPathSync(raw, ctx.cwd) : resolveToolPath(raw, ctx.cwd);
		target = canonical(resolved);
	} catch {
		return { kind, path: raw };
	}
	const allowedDirectories = changes ? [ctx.cwd] : [ctx.cwd, ...ctx.additionalDirectories];
	for (const directory of allowedDirectories) {
		if (directory.length > 0 && isWithin(canonical(resolveToolPath(directory, ctx.cwd)), target)) return undefined;
	}
	if (!changes && matchesReadOnlyPath(resolved, target, ctx)) return undefined;
	if (!changes && dirname(target) === canonical(tmpdir()) && PI_OUTPUT_FILE.test(basename(target))) return undefined;
	return { kind, path: target };
}

const DECLINED = {
	command: "command",
	fileChange: "file change",
	tool: "tool call",
	outsideRead: "access outside the project",
	outsideChange: "access outside the project",
} as const;

/** The `tool_call` handler of one session. */
export function createGateHandler(ctx: SessionContext) {
	return async (event: ToolCallEvent, extensionContext: ExtensionContext): Promise<GateResult> => {
		// A codemode script is only a container: it does nothing but call tools, and each of those calls
		// comes back through here with its own name and input. So the script itself takes no budget slot
		// and asks for no approval (a session-wide "tool" grant for it would cover every MCP tool).
		const isScript = event.toolName === CODEMODE_TOOL;
		if (ctx.hydra && (isScript ? ctx.hydra.check() : !ctx.hydra.admit())) return { block: true, reason: BUDGET_SPENT_REASON };
		const gate = ctx.gate;
		if (gate.finalReport) return { block: true, reason: "Final report: no tools" };
		if (ctx.coordinator) {
			if (!coordinatorAllowedTools(ctx).has(event.toolName)) {
				return { block: true, reason: "This tool is disabled in coordinator sessions." };
			}
			if (coordinatorWorkspaceToolNames(ctx).has(event.toolName)) return;
		}
		if (isScript) return;
		const changesFile = FILE_CHANGE_TOOLS.has(event.toolName);
		const toolInput = event.input as Record<string, unknown> | undefined;
		if (changesFile && isReadOnlyFile(toolInput, ctx)) return { block: true, reason: READ_ONLY_FILE_REASON };
		if (gate.interactionMode === "plan" && !readOnly.has(event.toolName)) return { block: true, reason: "Plan mode is read-only" };
		if (gate.runtimeMode === "fullAccess") return;
		// Neither "read-only tools pass" nor "edits pass" reaches past the project. Auto reads anywhere:
		// it passes the same reads as shell commands.
		const outside = outsideAccess(event.toolName, toolInput, ctx);
		const asksOutside = outside !== undefined && (outside.kind === "outsideChange" || gate.runtimeMode !== "auto");
		if (!asksOutside && readOnly.has(event.toolName)) return;
		const kind = asksOutside ? outside.kind : event.toolName === "bash" ? "command" : changesFile ? "fileChange" : "tool";
		if (kind === "fileChange" && (gate.runtimeMode === "autoAcceptEdits" || gate.runtimeMode === "auto")) return;
		if (kind === "command" && gate.runtimeMode === "auto") {
			const approved: { command?: string } = {};
			if (isReadOnlyCommand(toolInput && toolInput.command, approved)) {
				if (approved.command && toolInput) toolInput.command = approved.command;
				return;
			}
		}
		const input: Record<string, unknown> = {};
		for (const [key, value] of Object.entries(toolInput || {})) {
			input[key] = typeof value === "string" && value.length > 20000 ? value.slice(0, 20000) : value;
		}
		const payload = { kind, toolName: event.toolName, toolCallId: event.toolCallId, parentToolCallId: event.parentToolCallId, input, outsidePath: asksOutside ? outside.path : undefined };
		const answer = await extensionContext.ui.select("tivano-gate " + JSON.stringify(payload), ["Allow", "Allow for session", "Deny"]);
		if (answer === "Allow" || answer === "Allow for session") return undefined;
		return { block: true, reason: "The user declined this " + DECLINED[kind] };
	};
}
