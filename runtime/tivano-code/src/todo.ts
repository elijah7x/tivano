// Persistent session checklist (`todo`): replaces the thread's structured todo list,
// stores each update as a `tivano-todo` custom entry in the session file, and returns
// normalized items in `details` for Tivano's timeline checklist card.

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import type { SessionContext } from "./extension.ts";
import type { TodoItem, TodoStatus } from "./protocol.ts";

function normalizeStatus(value: unknown): TodoStatus {
	if (value === "in_progress" || value === "active") return "in_progress";
	if (value === "done" || value === "completed") return "done";
	return "pending";
}

function normalizeTodoItems(rawItems: unknown): TodoItem[] {
	if (!Array.isArray(rawItems)) return [];
	const items: TodoItem[] = [];
	for (const entry of rawItems) {
		if (!entry || typeof entry !== "object") continue;
		const record = entry as Record<string, unknown>;
		const text = typeof record.text === "string" ? record.text.trim() : "";
		if (text.length === 0) continue;
		items.push({ text, status: normalizeStatus(record.status) });
	}
	return items;
}

function formatTodoSummary(items: TodoItem[]): string {
	if (items.length === 0) return "Cleared todo list.";
	let done = 0;
	let inProgress = 0;
	let pending = 0;
	const lines = items.map((item) => {
		if (item.status === "done") {
			done++;
			return `[x] ${item.text}`;
		}
		if (item.status === "in_progress") {
			inProgress++;
			return `[~] ${item.text}`;
		}
		pending++;
		return `[ ] ${item.text}`;
	});
	return `Todo list (${done}/${items.length} done, ${inProgress} in progress, ${pending} pending):\n${lines.join("\n")}`;
}

export function registerTodoTool(pi: ExtensionAPI, ctx: SessionContext): void {
	pi.registerTool({
		name: "todo",
		label: "Todo",
		description:
			"Replace the session's structured checklist to track multi-step work. Pass the full current list of steps with their statuses (`pending`, `in_progress`, or `done`), or an empty array to clear it.",
		parameters: Type.Object({
			items: Type.Array(
				Type.Object({
					text: Type.String({ description: "Short step description" }),
					status: Type.Union([
						Type.Literal("pending"),
						Type.Literal("in_progress"),
						Type.Literal("active"),
						Type.Literal("done"),
						Type.Literal("completed"),
					]),
				}),
			),
		}),
		async execute(_toolCallId, params) {
			const normalized = normalizeTodoItems((params as { items?: unknown } | undefined)?.items);
			ctx.persistTodos(normalized);
			return {
				content: [{ type: "text" as const, text: formatTodoSummary(normalized) }],
				details: { items: normalized },
			};
		},
	});
}
