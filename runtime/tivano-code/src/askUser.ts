// Structured user question tool (`ask_user`): asks the user 1-4 concise structured questions
// through Tivano's `ask_user` extension UI dialog. Never registered for Hydra sub-agents.

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import type { SessionContext } from "./extension.ts";
import type { AskUserChoice, AskUserQuestion } from "./protocol.ts";

const DISMISSED_TEXT =
	"The user dismissed the question without answering, or interactive questions are unavailable in this session. Do not take unconfirmed or irreversible actions that depend on this answer; either finish only work that does not depend on it, or stop and explain what decision is needed.";

function normalizeChoices(raw: unknown): AskUserChoice[] {
	if (!Array.isArray(raw)) return [];
	const choices: AskUserChoice[] = [];
	for (const entry of raw) {
		if (typeof entry === "string") {
			const label = entry.trim();
			if (label.length > 0) choices.push({ label });
			continue;
		}
		if (!entry || typeof entry !== "object") continue;
		const record = entry as Record<string, unknown>;
		const label = typeof record.label === "string" ? record.label.trim() : "";
		if (label.length === 0) continue;
		const detail = typeof record.detail === "string" ? record.detail.trim() : "";
		choices.push(detail.length > 0 ? { label, detail } : { label });
	}
	return choices;
}

function normalizeQuestions(raw: unknown): AskUserQuestion[] {
	if (!Array.isArray(raw)) return [];
	const questions: AskUserQuestion[] = [];
	const seenIds = new Set<string>();
	for (const entry of raw.slice(0, 4)) {
		if (!entry || typeof entry !== "object") continue;
		const record = entry as Record<string, unknown>;
		const prompt = typeof record.prompt === "string" ? record.prompt.trim() : "";
		if (prompt.length === 0) continue;
		const position = questions.length + 1;
		const baseId = typeof record.id === "string" && record.id.trim().length > 0 ? record.id.trim() : `q${position}`;
		let id = baseId;
		let suffix = 2;
		while (seenIds.has(id)) {
			id = `${baseId}_${suffix++}`;
		}
		seenIds.add(id);
		const header =
			typeof record.header === "string" && record.header.trim().length > 0 ? record.header.trim() : `Question ${position}`;
		const choices = normalizeChoices(record.choices);
		const allowsMultiple = record.allowsMultiple === true;
		const allowsOther = typeof record.allowsOther === "boolean" ? record.allowsOther : choices.length === 0;
		const isSecret = record.isSecret === true;
		questions.push({ id, header, prompt, choices, allowsMultiple, allowsOther, isSecret });
	}
	return questions;
}

function formatAnswers(
	questions: AskUserQuestion[],
	answers: Record<string, string[]>,
	written: Record<string, string>,
): string {
	const lines = questions.map((question) => {
		const selected = (answers[question.id] ?? []).map((value) => value.trim()).filter((value) => value.length > 0);
		const writtenText = (written[question.id] ?? "").trim();
		const parts = [...selected];
		if (writtenText.length > 0 && !parts.includes(writtenText)) {
			parts.push(writtenText);
		}
		return `${question.header} (${question.id}): ${parts.length > 0 ? parts.join(", ") : "(no answer)"}`;
	});
	return lines.join("\n");
}

export function registerAskUserTool(pi: ExtensionAPI, ctx: SessionContext): void {
	pi.registerTool({
		name: "ask_user",
		label: "Ask user",
		description:
			"Ask the user 1 to 4 concise structured questions when requirements, preferences, or choices are genuinely ambiguous and cannot be safely inferred from the codebase.",
		parameters: Type.Object({
			questions: Type.Array(
				Type.Object({
					id: Type.Optional(Type.String()),
					header: Type.Optional(Type.String()),
					prompt: Type.String(),
					choices: Type.Optional(
						Type.Array(
							Type.Union([
								Type.String(),
								Type.Object({
									label: Type.String(),
									detail: Type.Optional(Type.String()),
								}),
							]),
						),
					),
					allowsMultiple: Type.Optional(Type.Boolean()),
					allowsOther: Type.Optional(Type.Boolean()),
					isSecret: Type.Optional(Type.Boolean()),
				}),
				{ minItems: 1, maxItems: 4 },
			),
		}),
		async execute(_toolCallId, params, signal) {
			const questions = normalizeQuestions((params as { questions?: unknown } | undefined)?.questions);
			if (questions.length === 0) {
				throw new Error("ask_user requires at least one question with a non-empty prompt.");
			}
			if (signal?.aborted) {
				throw new Error("Operation aborted");
			}
			const res = await ctx.askUser(questions, { signal });
			if (signal?.aborted) {
				throw new Error("Operation aborted");
			}
			if (res.cancelled) {
				return {
					content: [{ type: "text" as const, text: DISMISSED_TEXT }],
					details: { cancelled: true },
				};
			}
			return {
				content: [{ type: "text" as const, text: formatAnswers(questions, res.answers, res.written) }],
				details: { cancelled: false, answers: res.answers, written: res.written },
			};
		},
	});
}
