// MCP tools served by Tivano's MCP hub: each call leaves the runtime as an `mcp_call` line and
// returns with the matching `mcp_result`. Pi's own MCP extension (which starts MCP server
// processes per session) is never loaded.

import { randomUUID } from "node:crypto";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import type { SessionContext } from "./extension.ts";
import { COORDINATOR_FORBIDDEN_TOOLS } from "./gate.ts";
import type { McpContentItem, McpTool } from "./protocol.ts";

/** Above this many tools only `mcp_search` and `mcp_call` register (progressive exposure). */
export const MCP_DIRECT_LIMIT = 8;
const SEARCH_LIMIT = 20;

type ToolContent = { type: "text"; text: string } | { type: "image"; data: string; mimeType: string };

interface PendingCall {
	resolve: (result: { content: McpContentItem[]; isError: boolean }) => void;
	reject: (error: Error) => void;
}

/** Pending `mcp_call` round trips of one session, keyed by call id. */
export class McpBridge {
	private readonly pending = new Map<string, PendingCall>();
	private readonly emit: (line: { type: "mcp_call"; id: string; name: string; arguments: unknown }) => void;

	constructor(emit: (line: { type: "mcp_call"; id: string; name: string; arguments: unknown }) => void) {
		this.emit = emit;
	}

	call(name: string, args: unknown, signal: AbortSignal | undefined): Promise<{ content: McpContentItem[]; isError: boolean }> {
		if (signal?.aborted) return Promise.reject(new Error("Aborted"));
		const id = randomUUID();
		return new Promise((resolve, reject) => {
			const onAbort = () => {
				if (this.pending.delete(id)) reject(new Error("Aborted"));
			};
			const cleanup = () => {
				signal?.removeEventListener("abort", onAbort);
				this.pending.delete(id);
			};
			this.pending.set(id, {
				resolve: (result) => {
					cleanup();
					resolve(result);
				},
				reject: (error) => {
					cleanup();
					reject(error);
				},
			});
			signal?.addEventListener("abort", onAbort, { once: true });
			this.emit({ type: "mcp_call", id, name, arguments: args ?? {} });
		});
	}

	/** Deliver an `mcp_result`. Unknown or dropped ids are ignored. */
	resolve(id: string, content: unknown, isError: unknown): void {
		const pending = this.pending.get(id);
		if (!pending) return;
		pending.resolve({ content: Array.isArray(content) ? (content as McpContentItem[]) : [], isError: isError === true });
	}

	/** Reject every pending call (session closed). */
	cancelAll(reason: string): void {
		const calls = [...this.pending.values()];
		this.pending.clear();
		for (const call of calls) call.reject(new Error(reason));
	}
}

function toToolResult(result: { content: McpContentItem[]; isError: boolean }) {
	const content: ToolContent[] = [];
	const texts: string[] = [];
	for (const item of result.content) {
		if (!item || typeof item !== "object") continue;
		if (item.type === "text" && typeof item.text === "string") {
			content.push({ type: "text", text: item.text });
			texts.push(item.text);
		} else if (item.type === "image" && typeof item.data === "string" && typeof item.mimeType === "string") {
			content.push({ type: "image", data: item.data, mimeType: item.mimeType });
		}
	}
	if (result.isError) {
		// Throwing makes Pi record the call as a failed tool result.
		throw new Error(texts.join("\n") || "The MCP tool reported an error.");
	}
	if (content.length === 0) content.push({ type: "text", text: "(no output)" });
	return { content, details: {} };
}

function objectSchema(schema: unknown): Record<string, unknown> {
	if (schema && typeof schema === "object" && !Array.isArray(schema)) {
		const object = schema as Record<string, unknown>;
		return object.type === undefined ? { type: "object", ...object } : object;
	}
	return { type: "object", properties: {} };
}

function toolLabel(name: string): string {
	const match = /^mcp__(.+?)__(.+)$/.exec(name);
	return match ? `${match[1]} · ${match[2]}` : name;
}

function serverOf(name: string): string | undefined {
	return /^mcp__(.+?)__/.exec(name)?.[1];
}

/** Case-insensitive keyword match on name and description, best matches first. */
export function searchMcpTools(tools: McpTool[], query: string): McpTool[] {
	const keywords = String(query ?? "")
		.toLowerCase()
		.split(/[\s,]+/)
		.filter((word) => word.length > 0);
	if (keywords.length === 0) return tools.slice(0, SEARCH_LIMIT);
	const scored: { tool: McpTool; score: number; index: number }[] = [];
	tools.forEach((tool, index) => {
		const haystack = `${tool.name} ${tool.description ?? ""}`.toLowerCase();
		const score = keywords.reduce((sum, word) => (haystack.includes(word) ? sum + 1 : sum), 0);
		if (score > 0) scored.push({ tool, score, index });
	});
	scored.sort((a, b) => b.score - a.score || a.index - b.index);
	return scored.slice(0, SEARCH_LIMIT).map((entry) => entry.tool);
}

function parseArguments(value: unknown): unknown {
	if (typeof value !== "string") return value ?? {};
	try {
		return JSON.parse(value);
	} catch {
		return value;
	}
}

/** Register the session's MCP tools on the Tivano extension. */
export function registerMcpTools(pi: ExtensionAPI, ctx: SessionContext): void {
	const rawTools = ctx.mcpTools.filter((tool) => tool && typeof tool.name === "string" && tool.name.length > 0);
	const tools = ctx.coordinator ? rawTools.filter((tool) => !COORDINATOR_FORBIDDEN_TOOLS.has(tool.name)) : rawTools;
	if (tools.length === 0) return;

	if (ctx.coordinator || tools.length <= MCP_DIRECT_LIMIT) {
		for (const tool of tools) {
			pi.registerTool({
				name: tool.name,
				label: toolLabel(tool.name),
				description: tool.description || tool.name,
				parameters: Type.Unsafe<Record<string, unknown>>(objectSchema(tool.inputSchema)),
				async execute(_toolCallId, params, signal) {
					return toToolResult(await ctx.mcp.call(tool.name, params, signal));
				},
			});
		}
		return;
	}

	const byName = new Map(tools.map((tool) => [tool.name, tool]));
	const servers = [...new Set(tools.map((tool) => serverOf(tool.name)).filter((name): name is string => !!name))];
	const serverNote = servers.length > 0 ? ` Servers: ${servers.join(", ")}.` : "";

	pi.registerTool({
		name: "mcp_search",
		label: "MCP · search",
		description:
			`Search the ${tools.length} available MCP tools by keyword (case-insensitive match on tool name and description).` +
			serverNote +
			` Returns up to ${SEARCH_LIMIT} matches as JSON with each tool's name, description and inputSchema. Call a tool with mcp_call.`,
		parameters: Type.Object({
			query: Type.String({ description: "Keywords to look for in MCP tool names and descriptions." }),
		}),
		async execute(_toolCallId, params) {
			const matches = searchMcpTools(tools, (params as { query?: string }).query ?? "");
			const entries = matches.map((tool) => ({
				name: tool.name,
				description: tool.description ?? "",
				inputSchema: objectSchema(tool.inputSchema),
			}));
			return { content: [{ type: "text" as const, text: JSON.stringify(entries) }], details: {} };
		},
	});

	pi.registerTool({
		name: "mcp_call",
		label: "MCP · call",
		description: "Call an MCP tool found with mcp_search. Pass its exact name and the arguments its inputSchema describes.",
		parameters: Type.Object({
			name: Type.String({ description: "Exact MCP tool name, as returned by mcp_search (mcp__<server>__<tool>)." }),
			arguments: Type.Optional(
				Type.Unsafe<Record<string, unknown>>({
					type: "object",
					description: "Arguments for the tool, matching its inputSchema.",
					additionalProperties: true,
				}),
			),
		}),
		prepareArguments(args: unknown) {
			if (args && typeof args === "object" && "arguments" in (args as Record<string, unknown>)) {
				const record = args as Record<string, unknown>;
				return { ...record, arguments: parseArguments(record.arguments) } as { name: string; arguments?: Record<string, unknown> };
			}
			return args as { name: string; arguments?: Record<string, unknown> };
		},
		async execute(_toolCallId, params, signal) {
			const { name, arguments: args } = params as { name: string; arguments?: unknown };
			if (!byName.has(name)) {
				throw new Error(`Unknown MCP tool: ${name}. Use mcp_search to find the exact tool name.`);
			}
			return toToolResult(await ctx.mcp.call(name, args ?? {}, signal));
		},
	});
}
