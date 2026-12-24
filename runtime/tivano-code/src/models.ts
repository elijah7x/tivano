// BYOK models: one Pi provider per Tivano endpoint (`tivano-<endpoint.id>`), registered on the
// shared in-memory ModelRuntime. API keys stay in the runtime's memory only.

import type { ModelRuntime } from "@earendil-works/pi-coding-agent";
import type { ModelConfig } from "./protocol.ts";

type ProviderConfigInput = Parameters<ModelRuntime["registerProvider"]>[1];
type ProviderModel = NonNullable<ProviderConfigInput["models"]>[number];
export type PiModel = NonNullable<ReturnType<ModelRuntime["getModel"]>>;


/**
 * Every model registered per provider. Sessions on the same endpoint can run different models
 * (Hydra heads, a mid-thread model switch); each session holds its own model object, and the
 * registry keeps listing all of them so lookups by provider and id stay valid.
 */
const providerModels = new Map<string, Map<string, ProviderModel>>();

/**
 * Pi resolves provider header values like `apiKey` config values: `$NAME` interpolates the
 * environment and a leading `!` runs a shell command. Header values from Tivano are literal, so
 * escape them (`$$` is a literal `$`, `$!` a literal `!`).
 */
export function literalConfigValue(value: string): string {
	const escaped = value.replace(/\$/g, () => "$$");
	return escaped.startsWith("!") ? "$" + escaped : escaped;
}

function literalHeaders(headers: ModelConfig["headers"]): Record<string, string> {
	const result: Record<string, string> = {};
	if (!headers || typeof headers !== "object") return result;
	for (const [name, value] of Object.entries(headers)) {
		if (typeof value !== "string") continue;
		result[name] = literalConfigValue(value);
	}
	return result;
}

function validate(config: ModelConfig): void {
	if (!config || typeof config !== "object") throw new Error("model is required");
	if (typeof config.provider !== "string" || config.provider.length === 0) throw new Error("model.provider is required");
	if (typeof config.api !== "string" || config.api.length === 0) throw new Error("model.api is required");
	if (typeof config.baseUrl !== "string" || config.baseUrl.length === 0) throw new Error("model.baseUrl is required");
	if (!config.model || typeof config.model.id !== "string" || config.model.id.length === 0) {
		throw new Error("model.model.id is required");
	}
}

function providerModel(config: ModelConfig): ProviderModel {
	const model = config.model;
	const entry: Record<string, unknown> = {
		id: model.id,
		name: model.name || model.id,
		reasoning: model.reasoning === true,
		input: Array.isArray(model.input) && model.input.length > 0 ? model.input : ["text"],
		contextWindow: model.contextWindow,
		maxTokens: model.maxTokens,
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
	};
	if (model.thinkingLevelMap && typeof model.thinkingLevelMap === "object") entry.thinkingLevelMap = model.thinkingLevelMap;
	if (config.compat && typeof config.compat === "object") entry.compat = config.compat;
	// Per-model api and baseUrl: models of one endpoint may use different wire protocols.
	entry.api = config.api;
	entry.baseUrl = config.baseUrl;
	return entry as unknown as ProviderModel;
}

/**
 * Register the endpoint's provider with this model added to (or replacing the same id in) the
 * models already registered for it, set or clear its runtime API key, and return Pi's model.
 */
export async function registerModel(runtime: ModelRuntime, config: ModelConfig, apiKey: string | null | undefined): Promise<PiModel> {
	validate(config);
	const providerId = config.provider;
	const providerConfig = {
		name: providerId,
		baseUrl: config.baseUrl,
		api: config.api,
		headers: literalHeaders(config.headers),
		// A keyless endpoint gets no auth header built from the placeholder key, so one it sets
		// in its own headers is what goes out.
		authHeader: config.authHeader === true && !isKeyless(apiKey),
		models: [] as ProviderModel[],
	} as ProviderConfigInput;
	const models = providerModels.get(providerId) ?? new Map<string, ProviderModel>();
	models.set(config.model.id, providerModel(config));
	providerModels.set(providerId, models);
	(providerConfig as { models: ProviderModel[] }).models = [...models.values()];

	// registerProvider merges over an earlier registration; start clean so this one replaces it.
	if (runtime.getRegisteredProviderConfig(providerId)) runtime.unregisterProvider(providerId);
	runtime.registerProvider(providerId, providerConfig);

	// In memory only: RuntimeCredentials keeps runtime keys in a Map and never writes them.
	// An endpoint without a key (a local Ollama or LM Studio) gets a placeholder, as Pi refuses
	// to send without one; the extension strips the auth headers it would produce (isKeyless).
	await runtime.setRuntimeApiKey(providerId, isKeyless(apiKey) ? KEYLESS_PLACEHOLDER : (apiKey as string));

	const model = runtime.getModel(providerId, config.model.id);
	if (!model) throw new Error(`Model not registered: ${providerId}/${config.model.id}`);
	return model;
}

/** The runtime key of an endpoint that takes none; never sent (see isKeyless). */
export const KEYLESS_PLACEHOLDER = "tivano-keyless";

/** True when the endpoint takes no API key: its requests carry no auth header, as in the classic engine. */
export function isKeyless(apiKey: string | null | undefined): boolean {
	return typeof apiKey !== "string" || apiKey.length === 0;
}
