// Overridden `read` and `edit` tools with Hashline (`LINE#HASH| content`) anchoring.
// `read` delegates image files untouched to Pi's built-in read tool and formats text lines with
// `LINE#HASH| ` prefixes while preserving Pi's 50 KB / 2000-line truncation and codemode
// `outputSchema`/`structuredContent`. `edit` executes Hashline ops atomically and retains
// backwards-compatible `{oldText, newText}` delegation to Pi's built-in edit tool.

import { constants } from "node:fs";
import { access as fsAccess, readFile as fsReadFile, writeFile as fsWriteFile } from "node:fs/promises";
import {
	createEditToolDefinition,
	createReadToolDefinition,
	DEFAULT_MAX_BYTES,
	DEFAULT_MAX_LINES,
	detectSupportedImageMimeTypeFromFile,
	type EditToolDetails,
	type EditToolInput,
	type ExtensionAPI,
	formatSize,
	generateDiffString,
	generateUnifiedPatch,
	type ReadToolDetails,
	truncateHead,
	withFileMutationQueue,
} from "@earendil-works/pi-coding-agent";
import { type Static, Type } from "typebox";
import { canonical, resolveReadPathSync, resolveToolPath } from "./gate.ts";
import {
	applyHashlineEdits,
	computeLineHash32,
	formatHashLine,
	type HashlineEditOp,
	ObservedHashStore,
} from "./hashline.ts";

const readSchema = Type.Object({
	path: Type.String({ description: "Path to the file to read (relative or absolute)" }),
	offset: Type.Optional(Type.Number({ description: "Line number to start reading from (1-indexed)" })),
	limit: Type.Optional(Type.Number({ description: "Maximum number of lines to read" })),
});

const readOutputSchema = Type.Union([
	Type.String(),
	Type.Object({
		type: Type.Literal("image"),
		data: Type.String(),
		mimeType: Type.String(),
		note: Type.String(),
	}),
]);

const linesSchema = Type.Union([
	Type.Array(Type.String(), { description: "Replacement or inserted lines as an array of strings" }),
	Type.String({ description: "Replacement or inserted lines as a single newline-delimited string" }),
]);

const hashlineReplaceSchema = Type.Object({
	op: Type.Literal("replace"),
	pos: Type.String({ description: 'Start anchor LINE#HASH from read or grep (e.g. "12#ZP")' }),
	end: Type.Optional(Type.String({ description: "Optional inclusive end anchor LINE#HASH for multi-line replacement" })),
	lines: linesSchema,
});

const hashlineInsertAfterSchema = Type.Object({
	op: Type.Literal("insert_after"),
	pos: Type.Optional(Type.String({ description: "Anchor LINE#HASH to insert after; omit to append at end of file" })),
	lines: linesSchema,
});

const hashlineInsertBeforeSchema = Type.Object({
	op: Type.Literal("insert_before"),
	pos: Type.Optional(Type.String({ description: "Anchor LINE#HASH to insert before; omit to prepend at start of file" })),
	lines: linesSchema,
});

const hashlineDeleteSchema = Type.Object({
	op: Type.Literal("delete"),
	pos: Type.String({ description: "Start anchor LINE#HASH to delete" }),
	end: Type.Optional(Type.String({ description: "Optional inclusive end anchor LINE#HASH for multi-line deletion" })),
});

const legacyReplaceSchema = Type.Object({
	oldText: Type.String({
		description: "Legacy exact-text replacement: exact text to match uniquely in the original file",
	}),
	newText: Type.String({ description: "Legacy replacement text" }),
});

const editSchema = Type.Object({
	path: Type.String({ description: "Path to the file to edit (relative or absolute)" }),
	edits: Type.Array(
		Type.Union([
			hashlineReplaceSchema,
			hashlineInsertAfterSchema,
			hashlineInsertBeforeSchema,
			hashlineDeleteSchema,
			legacyReplaceSchema,
		]),
		{
			description:
				"One or more edit operations: either Hashline ops (replace, insert_after, insert_before, delete) using LINE#HASH anchors from read/grep, or legacy {oldText, newText} replacements. Do not mix both styles in one call.",
		},
	),
});

type EditArgs = Static<typeof editSchema>;

function isSingleEditEntry(value: unknown): boolean {
	if (!value || typeof value !== "object" || Array.isArray(value)) return false;
	const record = value as Record<string, unknown>;
	return typeof record.op === "string" || (typeof record.oldText === "string" && typeof record.newText === "string");
}

function normalizeHashlineEntry(entry: unknown): unknown {
	if (!entry || typeof entry !== "object" || Array.isArray(entry)) return entry;
	const record = entry as Record<string, unknown>;
	if (typeof record.op !== "string") return entry;
	const next: Record<string, unknown> = { ...record };
	// Accept compact range syntax `pos: "3#AB..5#CD"` in addition to separate `pos` + `end`.
	if (typeof next.pos === "string" && next.end === undefined) {
		const sep = next.pos.indexOf("..");
		if (sep > 0) {
			const start = next.pos.slice(0, sep).trim();
			const end = next.pos.slice(sep + 2).trim();
			if (start.length > 0 && end.length > 0) {
				next.pos = start;
				next.end = end;
			}
		}
	}
	if (next.op === "delete" && Array.isArray(next.lines) && next.lines.length === 0) {
		delete next.lines;
	}
	return next;
}

function prepareEditArguments(input: unknown): EditArgs {
	if (!input || typeof input !== "object" || Array.isArray(input)) {
		return input as EditArgs;
	}
	const args: Record<string, unknown> = { ...(input as Record<string, unknown>) };
	if (typeof args.edits === "string") {
		try {
			const parsed: unknown = JSON.parse(args.edits);
			if (Array.isArray(parsed)) {
				args.edits = parsed;
			} else if (isSingleEditEntry(parsed)) {
				args.edits = [parsed];
			}
		} catch {
			// Leave invalid JSON string for schema validation to report.
		}
	} else if (isSingleEditEntry(args.edits)) {
		args.edits = [args.edits];
	}
	if (typeof args.oldText === "string" && typeof args.newText === "string") {
		const edits = Array.isArray(args.edits) ? [...args.edits] : [];
		edits.push({ oldText: args.oldText, newText: args.newText });
		const { oldText: _oldText, newText: _newText, ...rest } = args;
		return { ...rest, edits } as EditArgs;
	}
	if (Array.isArray(args.edits)) {
		args.edits = args.edits.map(normalizeHashlineEntry);
	}
	return args as EditArgs;
}

function normalizeForDiff(text: string): string {
	const noBom = text.startsWith("\uFEFF") ? text.slice(1) : text;
	return noBom.replace(/\r\n/g, "\n").replace(/\r/g, "\n");
}

const EMPTY_OBSERVED = new Map<number, number>();

/** Registers Hashline-anchored `read` and `edit` tools in place of Pi's built-ins. */
export function registerHashlineTools(
	pi: ExtensionAPI,
	cwd: string,
	observedHashes: ObservedHashStore = new ObservedHashStore(),
): void {
	const baseRead = createReadToolDefinition(cwd, { autoResizeImages: false });
	const baseEdit = createEditToolDefinition(cwd);

	pi.registerTool({
		name: "read",
		label: "read",
		description: `Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, each line is prefixed with a content-hash anchor in \`LINE#HASH| content\` format for use with the \`edit\` tool, and output is truncated to ${DEFAULT_MAX_LINES} lines or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). Use offset/limit for large files.`,
		promptSnippet: "Read file contents with LINE#HASH anchors",
		promptGuidelines: [
			"Use read to examine files instead of cat or sed. Each text line is prefixed with `LINE#HASH| ` for anchored editing.",
		],
		parameters: readSchema,
		outputSchema: readOutputSchema,
		constrainedSampling: baseRead.constrainedSampling,
		async execute(toolCallId, params, signal, onUpdate, ctx) {
			const throwIfAborted = () => {
				if (signal?.aborted) throw new Error("Operation aborted");
			};
			throwIfAborted();

			const { path, offset, limit } = params;
			const absolutePath = resolveReadPathSync(path, ctx?.cwd || cwd);
			throwIfAborted();

			await fsAccess(absolutePath, constants.R_OK);
			throwIfAborted();

			const mimeType = await detectSupportedImageMimeTypeFromFile(absolutePath);
			throwIfAborted();
			if (mimeType) {
				return await baseRead.execute(toolCallId, { ...params, path: absolutePath }, signal, onUpdate, ctx);
			}

			const buffer = await fsReadFile(absolutePath);
			throwIfAborted();

			let raw = buffer.toString("utf-8");
			if (raw.startsWith("\uFEFF")) raw = raw.slice(1);
			const allLines =
				raw.length === 0 ? [] : (raw.endsWith("\n") ? raw.slice(0, -1) : raw).split("\n");
			const totalFileLines = allLines.length;
			const startLine = offset ? Math.max(0, Math.floor(offset) - 1) : 0;
			const startLineDisplay = startLine + 1;

			if (totalFileLines === 0) {
				if (startLine > 0) {
					throw new Error(`Offset ${offset} is beyond end of file (0 lines total)`);
				}
				return {
					content: [{ type: "text" as const, text: "" }],
					details: undefined,
					structuredContent: "",
				};
			}
			if (startLine >= totalFileLines) {
				throw new Error(`Offset ${offset} is beyond end of file (${totalFileLines} lines total)`);
			}

			const endLine =
				limit === undefined ? totalFileLines : Math.min(startLine + Math.max(0, Math.floor(limit)), totalFileLines);
			const selectedCount = endLine - startLine;
			const userLimitedLines = limit === undefined ? undefined : selectedCount;
			const formatCount = Math.min(selectedCount, DEFAULT_MAX_LINES + 1);
			const formattedLines: string[] = [];
			const lineHashes: Array<[number, number]> = [];
			for (let i = 0; i < formatCount; i++) {
				const lineNum = startLine + i + 1;
				const lineContent = allLines[startLine + i]!;
				formattedLines.push(formatHashLine(lineNum, lineContent));
				lineHashes.push([lineNum, computeLineHash32(lineNum, lineContent)]);
			}

			const truncation = truncateHead(formattedLines.join("\n"), {
				maxLines: DEFAULT_MAX_LINES,
				maxBytes: DEFAULT_MAX_BYTES,
			});
			if (!truncation.firstLineExceedsLimit && truncation.outputLines > 0) {
				observedHashes.recordLines(canonical(absolutePath), lineHashes.slice(0, truncation.outputLines), totalFileLines);
			}
			if (selectedCount > formatCount) {
				truncation.totalLines = selectedCount;
			}
			const firstLineBytes = truncation.firstLineExceedsLimit
				? Buffer.byteLength(formattedLines[0] ?? "", "utf-8")
				: 0;

			let outputText: string;
			let details: ReadToolDetails | undefined;
			if (truncation.firstLineExceedsLimit) {
				const firstLineSize = formatSize(firstLineBytes);
				outputText = `[Line ${startLineDisplay} is ${firstLineSize}, exceeds ${formatSize(DEFAULT_MAX_BYTES)} limit. Use bash: sed -n '${startLineDisplay}p' ${path} | head -c ${DEFAULT_MAX_BYTES}]`;
				details = { truncation };
			} else if (truncation.truncated) {
				const endLineDisplay = startLineDisplay + truncation.outputLines - 1;
				const nextOffset = endLineDisplay + 1;
				outputText = truncation.content;
				if (truncation.truncatedBy === "lines") {
					outputText += `\n\n[Showing lines ${startLineDisplay}-${endLineDisplay} of ${totalFileLines}. Use offset=${nextOffset} to continue.]`;
				} else {
					outputText += `\n\n[Showing lines ${startLineDisplay}-${endLineDisplay} of ${totalFileLines} (${formatSize(DEFAULT_MAX_BYTES)} limit). Use offset=${nextOffset} to continue.]`;
				}
				details = { truncation };
			} else if (userLimitedLines !== undefined && startLine + userLimitedLines < totalFileLines) {
				const remaining = totalFileLines - (startLine + userLimitedLines);
				const nextOffset = startLine + userLimitedLines + 1;
				outputText = `${truncation.content}\n\n[${remaining} more lines in file. Use offset=${nextOffset} to continue.]`;
			} else {
				outputText = truncation.content;
			}

			return {
				content: [{ type: "text" as const, text: outputText }],
				details,
				structuredContent: outputText,
			};
		},
	});

	pi.registerTool({
		name: "edit",
		label: "edit",
		description:
			"Edit a single file using Hashline content-hash anchors from `read` or `grep`, or legacy exact-text replacement. " +
			"Hashline edits take `edits: [{ op, pos?, end?, lines? }]` where `op` is `replace`, `insert_after`, `insert_before`, or `delete`, " +
			"and `pos`/`end` are `LINE#HASH` anchors (omit `pos` on `insert_after` to append at EOF or `insert_before` to prepend at BOF). " +
			"All anchors are validated atomically before writing; mismatches return live ±2 context lines with updated anchors. " +
			"Legacy `{ oldText, newText }` replacements are still accepted for backwards compatibility, but cannot be mixed with Hashline ops in one call.",
		promptSnippet:
			"Make precise file edits with Hashline LINE#HASH anchors from read/grep (or legacy oldText/newText replacement)",
		promptGuidelines: [
			"Use edit for targeted changes. Batch changes to one file in a single call.",
			"Prefer Hashline ops (replace, insert_after, insert_before, delete) using LINE#HASH anchors from read or grep; pass clean replacement lines without echoing the `LINE#HASH| ` prefix.",
		],
		parameters: editSchema,
		constrainedSampling: baseEdit.constrainedSampling,
		prepareArguments: prepareEditArguments,
		async execute(toolCallId, input, signal, onUpdate, ctx) {
			const { path, edits } = input;
			if (!Array.isArray(edits) || edits.length === 0) {
				throw new Error("Edit tool input is invalid. edits must contain at least one operation.");
			}

			const hasHashline = edits.some((entry) => entry && typeof entry === "object" && "op" in entry);
			const hasLegacy = edits.some(
				(entry) => entry && typeof entry === "object" && ("oldText" in entry || "newText" in entry),
			);
			if (hasHashline && hasLegacy) {
				throw new Error(
					"Cannot mix Hashline operations (`op`) and legacy `oldText`/`newText` replacements in one edit call. Use one style per call.",
				);
			}
			const absolutePath = resolveToolPath(path, ctx?.cwd || cwd);
			const canonPath = canonical(absolutePath);
			if (hasLegacy) {
				const result = await baseEdit.execute(
					toolCallId,
					{ path, edits: edits as EditToolInput["edits"] },
					signal,
					onUpdate,
					ctx,
				);
				observedHashes.invalidate(canonPath);
				return result;
			}

			return withFileMutationQueue(absolutePath, async () => {
				const throwIfAborted = () => {
					if (signal?.aborted) throw new Error("Operation aborted");
				};
				throwIfAborted();

				try {
					await fsAccess(absolutePath, constants.R_OK | constants.W_OK);
				} catch (error) {
					throwIfAborted();
					const detail =
						error instanceof Error && "code" in error ? `Error code: ${String(error.code)}` : String(error);
					throw new Error(`Could not edit file: ${path}. ${detail}.`);
				}
				throwIfAborted();

				const buffer = await fsReadFile(absolutePath);
				const rawText = buffer.toString("utf-8");
				throwIfAborted();

				const observed = observedHashes.get(canonPath) ?? EMPTY_OBSERVED;
				const res = applyHashlineEdits(rawText, edits as HashlineEditOp[], observed);
				if (!res.ok) {
					if (res.revealedLines && res.revealedLines.length > 0) {
						observedHashes.recordLines(canonPath, res.revealedLines, res.totalLines);
					}
					throw new Error(res.error);
				}

				const oldLF = normalizeForDiff(rawText);
				const newLF = normalizeForDiff(res.nextText);
				const { diff, firstChangedLine } = generateDiffString(oldLF, newLF);
				const patch = generateUnifiedPatch(path, oldLF, newLF);
				throwIfAborted();

				await fsWriteFile(absolutePath, res.nextText, "utf-8");
				observedHashes.invalidate(canonPath);
				throwIfAborted();

				const details: EditToolDetails = { diff, patch, firstChangedLine };
				return {
					content: [
						{
							type: "text" as const,
							text: `Successfully applied ${res.appliedCount} edit(s) to ${path}.`,
						},
					],
					details,
				};
			});
		},
	});
}
