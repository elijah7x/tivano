import type { AgentSession } from "@earendil-works/pi-coding-agent";

type Failure = { stopReason?: string; errorMessage?: string };

// WireTransport.swift:243–266,482–499 — business failures can arrive with a transient HTTP status.
const permanent = /insufficient_quota|credit_balance_exhausted|billing_not_configured|(?:^|\D)(?:1113|130[89]|131[016789]|132[01])(?!\d)/i;

export function installRetryPolicy(session: AgentSession): void {
	// Pi 1.10 calls this instance method for both willRetry and the actual retry.
	const target = session as unknown as { _isRetryableError(message: Failure): boolean };
	// Internal to Pi: an upgrade that renames it must fail loudly, not retry billing errors again.
	if (typeof target._isRetryableError !== "function") throw new Error("Pi's _isRetryableError is gone; update retry.ts");
	const original = target._isRetryableError.bind(target);
	target._isRetryableError = (message) => {
		if (message.stopReason === "error") {
			const text = message.errorMessage ?? "";
			if (permanent.test(text)) return false;
			if (/\b529\b|overloaded/i.test(text)) return true;
		}
		return original(message);
	};
}
