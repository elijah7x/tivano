// Ported from Pi (earendil-works/pi, packages/coding-agent/src/modes/json-event.ts), MIT License,
// Copyright (c) Mario Zechner. Serializes AgentSessionEvents exactly as `pi --mode rpc` does.

import type { AgentSessionEvent } from "@earendil-works/pi-coding-agent";

type AnyRecord = Record<string, unknown>;

function toJsonAssistantMessageEvent(event: AnyRecord): AnyRecord {
	if (event.type === "toolcall_start") {
		const partial = event.partial as { content?: AnyRecord[] } | undefined;
		const toolCall = partial?.content?.[event.contentIndex as number];
		if (toolCall?.type !== "toolCall") {
			throw new Error(`toolcall_start content at index ${String(event.contentIndex)} is not a tool call`);
		}
		const { partial: _partial, ...deltaEvent } = event;
		return { ...deltaEvent, id: toolCall.id, toolName: toolCall.name };
	}
	if (!("partial" in event)) {
		return event;
	}
	const { partial: _partial, ...deltaEvent } = event;
	return deltaEvent;
}

/**
 * Remove cumulative assistant snapshots from streaming wire events. `message_start` provides the
 * initial message, deltas build it, and `message_end` provides the final authoritative message.
 */
export function toJsonEvent(event: AgentSessionEvent): AnyRecord {
	if (event.type !== "message_update") {
		return event as unknown as AnyRecord;
	}
	const message = event.message as unknown as AnyRecord;
	if (message.role !== "assistant") {
		throw new Error("message_update message is not an assistant message");
	}
	return {
		type: "message_update",
		usage: message.usage,
		assistantMessageEvent: toJsonAssistantMessageEvent(event.assistantMessageEvent as unknown as AnyRecord),
	};
}
