import { KEYLESS_PLACEHOLDER } from "./models.ts";
import type { ModelConfig, ThinkingLevelName } from "./protocol.ts";

type Body = Record<string, unknown>;

export function patchHeaders(headers: Record<string, string | null>, config: ModelConfig, keyless: boolean): void {
	const suppress = (name: string) => {
		// A null override suppresses the SDK default. Keep explicit endpoint headers.
		for (const key of Object.keys(headers)) {
			if (key.toLowerCase() !== name) continue;
			const value = headers[key];
			if (typeof value === "string" && (!keyless || !value.includes(KEYLESS_PLACEHOLDER))) return;
			delete headers[key];
		}
		headers[name] = null;
	};
	if (keyless) suppress("authorization");
	if (keyless || config.wire?.bearerOnly) suppress("x-api-key");
	// Disabling eager tool input otherwise selects the fine-grained streaming beta.
	if (config.wire?.stripMessageExtras) suppress("anthropic-beta");
}

export function patchRequest(body: Body, config: ModelConfig, level: ThinkingLevelName): boolean {
	if (config.omitMaxTokens) {
		delete body.max_tokens;
		delete body.max_completion_tokens;
	}
	const wire = config.wire;
	if (!wire) return !!config.omitMaxTokens;
	if (wire.parallelToolCalls === false && Array.isArray(body.tools) && body.tools.length) {
		body.parallel_tool_calls = false;
	}
	if (wire.stripMessageExtras && body.thinking && typeof body.thinking === "object") {
		delete (body.thinking as Body).display;
	}
	const budget = wire.thinkingBudgets?.[level];
	if (budget && typeof body.max_tokens === "number") {
		if (body.max_tokens <= 1024) delete body.thinking;
		else body.thinking = { type: "enabled", budget_tokens: Math.min(budget, body.max_tokens - 1) };
	}
	if (level === "off" && wire.reasoningOff) {
		delete body.reasoning_effort;
		delete body.reasoning;
		delete body.thinking;
		delete body.output_config;
		const mode = wire.reasoningOff;
		if (config.api === "openai-responses") {
			body.reasoning = mode === "none" ? { summary: "auto", effort: "none" } : { summary: "auto" };
		} else if (mode === "none") body.reasoning_effort = "none";
		else if (mode === "nestedNone") body.reasoning = { effort: "none" };
		else if (mode === "disabled") body.thinking = { type: "disabled" };
		else if (mode === "adaptive" || mode === "between_tools") {
			body.thinking = { type: mode };
			body.output_config = { effort: "low" };
		}
	}
	return true;
}
