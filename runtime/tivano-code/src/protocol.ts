// Wire protocol v1 between Tivano and tivano-code-runtime.
// Binding contract: docs/architecture/tivano-code-runtime.md.

export const PROTOCOL_VERSION = 1;
export const PI_VERSION = "1.10.0";

// ---------------------------------------------------------------------------
// Shared types
// ---------------------------------------------------------------------------

export type ThinkingLevelName = "off" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max";

export type ModelApi = "openai-completions" | "openai-responses" | "anthropic-messages" | "google-generative-ai";

/** Request adjustments already selected by the host for this model. */
export interface WireOptions {
	/** Keep the endpoint's own headers but suppress SDK API-key auth. */
	bearerOnly?: boolean;
	/** Suppress generated beta features and thinking display on Messages gateways. */
	stripMessageExtras?: boolean;
	/** Reserve one output token and omit budgets below the API minimum. */
	thinkingBudgets?: Partial<Record<ThinkingLevelName, number>>;
	/** Replace the provider's default off representation. Adaptive modes use low effort. */
	reasoningOff?: "omit" | "none" | "nestedNone" | "disabled" | "adaptive" | "between_tools";
	/** Only applies to requests with tools. */
	parallelToolCalls?: false;
}

export interface ModelConfig {
	wire?: WireOptions | null;
	/** `"tivano-" + endpoint.id`. */
	provider: string;
	api: ModelApi;
	baseUrl: string;
	headers?: Record<string, string> | null;
	authHeader?: boolean | null;
	/** Pi's per-API compat object. */
	compat?: Record<string, unknown> | null;
	/**
	 * Strip the output cap from Chat Completions requests (Tivano's `maxTokensField: omit`):
	 * Pi always sends `max_tokens` or `max_completion_tokens` there.
	 */
	omitMaxTokens?: boolean | null;
	model: {
		id: string;
		name: string;
		reasoning: boolean;
		input: ("text" | "image")[];
		contextWindow: number;
		maxTokens: number;
		/** Pi level -> endpoint effort string; `null` hides a level. */
		thinkingLevelMap?: Partial<Record<ThinkingLevelName, string | null>> | null;
	};
}

export type RuntimeMode = "supervised" | "autoAcceptEdits" | "auto" | "fullAccess";
export type InteractionMode = "build" | "plan";

export interface Gate {
	runtimeMode: RuntimeMode;
	interactionMode: InteractionMode;
	finalReport: boolean;
	systemPrompt: string;
}

export interface McpTool {
	/** `mcp__<server>__<tool>` */
	name: string;
	description: string;
	inputSchema: Record<string, unknown>;
}

export interface HydraBudget {
	maxTools: number;
	maxSeconds: number;
	wrapUpTools: number;
	wrapUpSeconds: number;
	pacingTools: number;
	finalNote: string;
	wrapUpNote: string;
	pacingNote: string;
	reportTrailer: string;
}

export interface SeedMessage {
	role: "user" | "assistant";
	text: string;
}

export interface WireImage {
	type: "image";
	data: string;
	mimeType: string;
}

export interface WireVideo {
	mimeType: string;
	fileUri: string;
}

export interface State {
	sessionId: string;
	sessionFile: string | null;
	model: { provider: string; id: string; contextWindow: number } | null;
	thinkingLevel: string;
	isStreaming: boolean;
	messageCount: number;
}

export interface BranchMessage {
	entryId: string;
	text: string;
}

export type TodoStatus = "pending" | "in_progress" | "done";

export interface TodoItem {
	text: string;
	status: TodoStatus;
}

export interface AskUserChoice {
	label: string;
	detail?: string;
}

export interface AskUserQuestion {
	id: string;
	header: string;
	prompt: string;
	choices: AskUserChoice[];
	allowsMultiple: boolean;
	allowsOther: boolean;
	isSecret: boolean;
}

export type AskUserResponse =
	| { cancelled: true }
	| { cancelled: false; answers: Record<string, string[]>; written: Record<string, string> };

export type McpContentItem =
	| { type: "text"; text: string }
	| { type: "image"; data: string; mimeType: string };

// ---------------------------------------------------------------------------
// Commands (Tivano -> runtime)
// ---------------------------------------------------------------------------

interface CommandBase {
	/** Unique per host connection; echoed in the response. */
	id?: string | number;
}

export interface HelloCommand extends CommandBase {
	type: "hello";
}

export interface OpenSessionCommand extends CommandBase {
	type: "open_session";
	session: string;
	cwd: string;
	sessionFile: string | null;
	model: ModelConfig;
	apiKey: string | null;
	thinkingLevel: ThinkingLevelName | null;
	gate: Gate;
	mcpTools: McpTool[];
	hydra: HydraBudget | null;
	additionalDirectories: string[];
	readOnlyFiles: string[];
	deniesShell: boolean;
	coordinator?: boolean;
	seedMessages: SeedMessage[];
}

export interface CloseSessionCommand extends CommandBase {
	type: "close_session";
	session: string;
}

export interface PromptCommand extends CommandBase {
	type: "prompt";
	session: string;
	message: string;
	images?: WireImage[];
	videos?: WireVideo[];
}

export interface SteerCommand extends CommandBase {
	type: "steer";
	session: string;
	message: string;
}

export interface FollowUpCommand extends CommandBase {
	type: "follow_up";
	session: string;
	message: string;
}

export interface AbortCommand extends CommandBase {
	type: "abort";
	session: string;
}

export interface CompactCommand extends CommandBase {
	type: "compact";
	session: string;
}

export interface SetModelCommand extends CommandBase {
	type: "set_model";
	session: string;
	model: ModelConfig;
	apiKey: string | null;
	thinkingLevel?: ThinkingLevelName | null;
}

export interface SetThinkingLevelCommand extends CommandBase {
	type: "set_thinking_level";
	session: string;
	level: ThinkingLevelName;
}

export interface SetGateCommand extends CommandBase {
	type: "set_gate";
	session: string;
	gate: Gate;
}

export interface GetStateCommand extends CommandBase {
	type: "get_state";
	session: string;
}

export interface GetBranchMessagesCommand extends CommandBase {
	type: "get_branch_messages";
	session: string;
}

export interface BranchCommand extends CommandBase {
	type: "branch";
	session: string;
	entryId: string;
}

export interface ExtensionUIResponseCommand extends CommandBase {
	type: "extension_ui_response";
	session: string;
	id: string;
	value?: string;
	confirmed?: boolean;
	cancelled?: boolean;
	answers?: Record<string, string[]>;
	written?: Record<string, string>;
}

export interface McpResultCommand extends CommandBase {
	type: "mcp_result";
	session: string;
	id: string;
	content: McpContentItem[];
	isError?: boolean;
}

export type Command =
	| HelloCommand
	| OpenSessionCommand
	| CloseSessionCommand
	| PromptCommand
	| SteerCommand
	| FollowUpCommand
	| AbortCommand
	| CompactCommand
	| SetModelCommand
	| SetThinkingLevelCommand
	| SetGateCommand
	| GetStateCommand
	| GetBranchMessagesCommand
	| BranchCommand
	| ExtensionUIResponseCommand
	| McpResultCommand;

export type CommandType = Command["type"];

/** Session-scoped commands (everything except `hello`). */
export type SessionCommand = Exclude<Command, HelloCommand>;

// ---------------------------------------------------------------------------
// Outbound lines (runtime -> Tivano)
// ---------------------------------------------------------------------------

export interface SuccessResponse {
	type: "response";
	session?: string;
	id?: string | number;
	command: string;
	success: true;
	data: unknown;
}

export interface ErrorResponse {
	type: "response";
	session?: string;
	id?: string | number;
	command: string;
	success: false;
	error: string;
}

export type Response = SuccessResponse | ErrorResponse;

export interface ExtensionUIRequestLine {
	type: "extension_ui_request";
	session: string;
	id: string;
	method: "select" | "confirm" | "input" | "editor" | "ask_user" | "notify" | "cancel" | "setStatus" | "setWidget" | "setTitle" | "set_editor_text";
	title?: string;
	options?: string[];
	questions?: AskUserQuestion[];
	message?: string;
	placeholder?: string;
	prefill?: string;
	notifyType?: "info" | "warning" | "error";
	targetId?: string;
	timeout?: number;
	[key: string]: unknown;
}

export interface McpCallLine {
	type: "mcp_call";
	session: string;
	id: string;
	name: string;
	arguments: unknown;
}

export interface ExtensionErrorLine {
	type: "extension_error";
	session: string;
	error: string;
	[key: string]: unknown;
}

export interface RuntimeErrorLine {
	type: "runtime_error";
	session?: string;
	message: string;
}

/** Any Pi session event (serialized with toJsonEvent) plus the session field. */
export interface SessionEventLine {
	type: string;
	session: string;
	[key: string]: unknown;
}

export type OutboundLine =
	| Response
	| ExtensionUIRequestLine
	| McpCallLine
	| ExtensionErrorLine
	| RuntimeErrorLine
	| SessionEventLine;

/** Single ordered writer for stdout protocol lines. */
export type Output = (line: OutboundLine) => void;
