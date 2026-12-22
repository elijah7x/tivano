// Content-hash line anchoring (Hashline) for `read`, `grep`, and `edit`.
// Each line is tagged with a 1-indexed line number and a 2-letter content hash from a 16-letter
// nibble alphabet so edits verify live file state before mutating disk.

/** Bun's built-in xxHash32; this package has no Bun type definitions. */
declare const Bun: {
	hash: {
		xxHash32(input: string, seed?: number): number;
	};
};

export const NIBBLE_STR = "ZPMQVRWSNKTXJBYH";

export const HASH_DICT: readonly string[] = Array.from(
	{ length: 256 },
	(_, i) => NIBBLE_STR[i >>> 4]! + NIBBLE_STR[i & 0xf]!,
);

const ANCHOR_RE = /^(\d+)#([ZPMQVRWSNKTXJBYH]{2})(?:\|.*)?$/i;
const HASHLINE_PREFIX_RE = /^\d+#[ZPMQVRWSNKTXJBYH]{2}\| /;

export type HashlineEditOp =
	| { op: "replace"; pos: string; end?: string; lines: string[] | string }
	| { op: "insert_after"; pos?: string; lines: string[] | string }
	| { op: "insert_before"; pos?: string; lines: string[] | string }
	| { op: "delete"; pos: string; end?: string };

export interface ParsedAnchor {
	line: number;
	hash: string;
}

export type ApplyHashlineResult =
	| { ok: true; nextText: string; appliedCount: number }
	| { ok: false; error: string; revealedLines?: Array<[number, number]>; totalLines?: number };

const MAX_OBSERVED_FILES = 200;

/** Per-session record of 32-bit line hashes observed via `read`, `grep`, or mismatch context. */
export class ObservedHashStore {
	private readonly files = new Map<string, Map<number, number>>();

	recordLines(canonicalPath: string, entries: Iterable<[number, number]>, totalLines?: number): void {
		let lineMap = this.files.get(canonicalPath);
		if (lineMap) {
			this.files.delete(canonicalPath);
		} else {
			if (this.files.size >= MAX_OBSERVED_FILES) {
				const oldest = this.files.keys().next().value;
				if (oldest !== undefined) this.files.delete(oldest);
			}
			lineMap = new Map<number, number>();
		}
		this.files.set(canonicalPath, lineMap);
		if (totalLines !== undefined) {
			for (const key of lineMap.keys()) {
				if (key > totalLines) lineMap.delete(key);
			}
		}
		for (const [lineNumber, hash32] of entries) {
			lineMap.set(lineNumber, hash32);
		}
	}

	get(canonicalPath: string): ReadonlyMap<number, number> | undefined {
		return this.files.get(canonicalPath);
	}

	invalidate(canonicalPath: string): void {
		this.files.delete(canonicalPath);
	}
}

/** Compute the full 32-bit content hash for a 1-indexed line (including indentation and whitespace). */
export function computeLineHash32(lineNumber: number, line: string): number {
	const stripped = line.replace(/\r$/, "");
	const seed = /[\p{L}\p{N}]/u.test(stripped) ? 0 : lineNumber;
	return Bun.hash.xxHash32(stripped, seed) >>> 0;
}

/** Compute the 2-letter content hash for a 1-indexed line (including indentation and whitespace). */
export function computeLineHash(lineNumber: number, line: string): string {
	return HASH_DICT[computeLineHash32(lineNumber, line) & 0xff]!;
}

/** Format a 1-indexed line as `<line>#<HASH>| <content>`. */
export function formatHashLine(lineNumber: number, line: string): string {
	const stripped = line.replace(/\r$/, "");
	return `${lineNumber}#${computeLineHash(lineNumber, stripped)}| ${stripped}`;
}

/** Parse and validate a `<line>#<HASH>` anchor (optionally followed by `|...`). */
export function parseAnchor(raw: string): ParsedAnchor {
	if (typeof raw !== "string") {
		throw new Error(`Invalid hashline anchor: expected string, got ${typeof raw}.`);
	}
	const trimmed = raw.trim();
	const match = ANCHOR_RE.exec(trimmed);
	if (!match) {
		throw new Error(`Invalid hashline anchor "${raw}". Expected "<line>#<HASH>" (for example "12#ZP").`);
	}
	const line = Number.parseInt(match[1]!, 10);
	if (!Number.isSafeInteger(line) || line < 1) {
		throw new Error(`Invalid hashline anchor "${raw}": line number must be >= 1.`);
	}
	return { line, hash: match[2]!.toUpperCase() };
}

function detectDominantEol(body: string): "\r\n" | "\n" {
	let crlf = 0;
	let lf = 0;
	for (let i = 0; i < body.length; i++) {
		if (body[i] === "\n") {
			if (i > 0 && body[i - 1] === "\r") crlf++;
			else lf++;
		}
	}
	return crlf > lf ? "\r\n" : "\n";
}

function normalizeOpLines(rawLines: unknown, opIndex: number): { ok: true; lines: string[] } | { ok: false; error: string } {
	if (typeof rawLines === "string") {
		return { ok: true, lines: rawLines.split(/\r?\n/) };
	}
	if (Array.isArray(rawLines)) {
		const out: string[] = [];
		for (let i = 0; i < rawLines.length; i++) {
			const item = rawLines[i];
			if (typeof item !== "string") {
				return { ok: false, error: `edits[${opIndex}].lines[${i}] must be a string.` };
			}
			out.push(item.replace(/\r$/, ""));
		}
		return { ok: true, lines: out };
	}
	return { ok: false, error: `edits[${opIndex}].lines must be a string or string[].` };
}

function maybeStripEchoedPrefixes(opLines: string[], targetSlice: readonly string[]): string[] {
	const nonEmpty = opLines.filter((line) => line.length > 0);
	if (nonEmpty.length === 0) return opLines;
	if (!nonEmpty.every((line) => HASHLINE_PREFIX_RE.test(line))) return opLines;
	if (targetSlice.some((line) => HASHLINE_PREFIX_RE.test(line))) return opLines;
	return opLines.map((line) => (line.length > 0 ? line.replace(HASHLINE_PREFIX_RE, "") : line));
}

function formatMismatchError(
	lines: readonly string[],
	mismatches: Map<number, { expected: string; actual: string }>,
): { error: string; revealedLines: Array<[number, number]> } {
	const sortedLines = [...mismatches.keys()].sort((a, b) => a - b);
	const details = sortedLines
		.map((lineNum) => {
			const info = mismatches.get(lineNum)!;
			return `line ${lineNum} (expected ${info.expected}, actual ${info.actual})`;
		})
		.join(", ");

	// Merge overlapping or adjacent ±2 context windows around every mismatched line.
	const windows: Array<{ start: number; end: number }> = [];
	for (const lineNum of sortedLines) {
		const start = Math.max(1, lineNum - 2);
		const end = Math.min(lines.length, lineNum + 2);
		const prev = windows[windows.length - 1];
		if (prev && start <= prev.end + 1) {
			prev.end = Math.max(prev.end, end);
		} else {
			windows.push({ start, end });
		}
	}

	const sections: string[] = [];
	const revealedLines: Array<[number, number]> = [];
	for (const window of windows) {
		const chunk: string[] = [];
		for (let lineNum = window.start; lineNum <= window.end; lineNum++) {
			const prefix = mismatches.has(lineNum) ? ">>> " : "  ";
			const rawLine = lines[lineNum - 1]!;
			revealedLines.push([lineNum, computeLineHash32(lineNum, rawLine)]);
			chunk.push(`${prefix}${formatHashLine(lineNum, rawLine)}`);
		}
		sections.push(chunk.join("\n"));
	}

	return {
		error:
			`Hash mismatch on ${sortedLines.length} line(s): ${details}. ` +
			`File changed since last read (or range covers unread interior lines); retry using the updated LINE#HASH anchors marked with >>> below:\n\n` +
			sections.join("\n...\n"),
		revealedLines,
	};
}

type ValidatedOp =
	| { op: "replace"; opIndex: number; pos: ParsedAnchor; end: ParsedAnchor; lines: string[] }
	| { op: "delete"; opIndex: number; pos: ParsedAnchor; end: ParsedAnchor }
	| { op: "insert_after"; opIndex: number; pos?: ParsedAnchor; lines: string[] }
	| { op: "insert_before"; opIndex: number; pos?: ParsedAnchor; lines: string[] };

interface LineEntry {
	text: string;
	eol: "\r\n" | "\n" | "";
}

function splitLinesPreservingEol(body: string): LineEntry[] {
	if (body.length === 0) return [];
	const entries: LineEntry[] = [];
	let start = 0;
	for (let i = 0; i < body.length; i++) {
		if (body[i] === "\n") {
			const isCrlf = i > start && body[i - 1] === "\r";
			entries.push({
				text: body.slice(start, isCrlf ? i - 1 : i),
				eol: isCrlf ? "\r\n" : "\n",
			});
			start = i + 1;
		}
	}
	if (start < body.length) {
		entries.push({ text: body.slice(start), eol: "" });
	}
	return entries;
}

function makeLineEntries(newLines: readonly string[], lineEol: "\r\n" | "\n", lastEol: "\r\n" | "\n" | ""): LineEntry[] {
	return newLines.map((text, index) => ({
		text,
		eol: index === newLines.length - 1 ? lastEol : lineEol,
	}));
}

/**
 * Validate and apply a batch of Hashline edit operations atomically against `rawText`.
 * Preserves UTF-8 BOM, per-line endings on untouched lines (using dominant EOL for new lines),
 * and trailing-newline semantics.
 */
export function applyHashlineEdits(
	rawText: string,
	ops: HashlineEditOp[],
	observedLines?: ReadonlyMap<number, number>,
): ApplyHashlineResult {
	if (!Array.isArray(ops) || ops.length === 0) {
		return { ok: false, error: "Edit requires at least one hashline operation." };
	}

	const hasBom = rawText.startsWith("\uFEFF");
	const body = hasBom ? rawText.slice(1) : rawText;
	const dominantEol = detectDominantEol(body);
	const initialEntries = splitLinesPreservingEol(body);
	const wasEmpty = initialEntries.length === 0;
	const hadTrailingNewline = !wasEmpty && initialEntries[initialEntries.length - 1]!.eol !== "";
	const lines: string[] = initialEntries.map((entry) => entry.text);

	const validated: ValidatedOp[] = [];
	const anchorsToCheck: ParsedAnchor[] = [];
	const ranges: Array<{ start: number; end: number; opIndex: number }> = [];

	for (let opIndex = 0; opIndex < ops.length; opIndex++) {
		const op = ops[opIndex];
		if (!op || typeof op !== "object") {
			return { ok: false, error: `edits[${opIndex}] must be an object.` };
		}

		try {
			switch (op.op) {
				case "replace": {
					const pos = parseAnchor(op.pos);
					const end = op.end !== undefined ? parseAnchor(op.end) : pos;
					if (pos.line < 1 || pos.line > lines.length) {
						return {
							ok: false,
							error: `edits[${opIndex}].pos line ${pos.line} is out of bounds (file has ${lines.length} line(s)).`,
						};
					}
					if (end.line < 1 || end.line > lines.length) {
						return {
							ok: false,
							error: `edits[${opIndex}].end line ${end.line} is out of bounds (file has ${lines.length} line(s)).`,
						};
					}
					if (end.line < pos.line) {
						return {
							ok: false,
							error: `edits[${opIndex}]: end line ${end.line} precedes pos line ${pos.line}.`,
						};
					}
					const normLines = normalizeOpLines(op.lines, opIndex);
					if (!normLines.ok) return normLines;
					anchorsToCheck.push(pos);
					if (op.end !== undefined) anchorsToCheck.push(end);
					ranges.push({ start: pos.line, end: end.line, opIndex });
					validated.push({ op: "replace", opIndex, pos, end, lines: normLines.lines });
					break;
				}
				case "delete": {
					const pos = parseAnchor(op.pos);
					const end = op.end !== undefined ? parseAnchor(op.end) : pos;
					if (pos.line < 1 || pos.line > lines.length) {
						return {
							ok: false,
							error: `edits[${opIndex}].pos line ${pos.line} is out of bounds (file has ${lines.length} line(s)).`,
						};
					}
					if (end.line < 1 || end.line > lines.length) {
						return {
							ok: false,
							error: `edits[${opIndex}].end line ${end.line} is out of bounds (file has ${lines.length} line(s)).`,
						};
					}
					if (end.line < pos.line) {
						return {
							ok: false,
							error: `edits[${opIndex}]: end line ${end.line} precedes pos line ${pos.line}.`,
						};
					}
					anchorsToCheck.push(pos);
					if (op.end !== undefined) anchorsToCheck.push(end);
					ranges.push({ start: pos.line, end: end.line, opIndex });
					validated.push({ op: "delete", opIndex, pos, end });
					break;
				}
				case "insert_after": {
					let pos: ParsedAnchor | undefined;
					if (op.pos !== undefined) {
						pos = parseAnchor(op.pos);
						if (pos.line < 1 || pos.line > lines.length) {
							return {
								ok: false,
								error: `edits[${opIndex}].pos line ${pos.line} is out of bounds (file has ${lines.length} line(s)).`,
							};
						}
						anchorsToCheck.push(pos);
					}
					const normLines = normalizeOpLines(op.lines, opIndex);
					if (!normLines.ok) return normLines;
					validated.push({ op: "insert_after", opIndex, pos, lines: normLines.lines });
					break;
				}
				case "insert_before": {
					let pos: ParsedAnchor | undefined;
					if (op.pos !== undefined) {
						pos = parseAnchor(op.pos);
						if (pos.line < 1 || pos.line > lines.length) {
							return {
								ok: false,
								error: `edits[${opIndex}].pos line ${pos.line} is out of bounds (file has ${lines.length} line(s)).`,
							};
						}
						anchorsToCheck.push(pos);
					}
					const normLines = normalizeOpLines(op.lines, opIndex);
					if (!normLines.ok) return normLines;
					validated.push({ op: "insert_before", opIndex, pos, lines: normLines.lines });
					break;
				}
				default: {
					const badOp = (op as { op?: unknown }).op;
					return {
						ok: false,
						error: `edits[${opIndex}]: unsupported op "${String(badOp)}". Expected replace, insert_after, insert_before, or delete.`,
					};
				}
			}
		} catch (error) {
			return { ok: false, error: `edits[${opIndex}]: ${error instanceof Error ? error.message : String(error)}` };
		}
	}

	// Reject overlapping replace/delete ranges.
	ranges.sort((a, b) => a.start - b.start || a.end - b.end);
	for (let i = 1; i < ranges.length; i++) {
		const prev = ranges[i - 1]!;
		const curr = ranges[i]!;
		if (curr.start <= prev.end) {
			return {
				ok: false,
				error: `Overlapping edit ranges: edits[${prev.opIndex}] (lines ${prev.start}-${prev.end}) and edits[${curr.opIndex}] (lines ${curr.start}-${curr.end}).`,
			};
		}
	}

	// Reject inserts anchored strictly inside a multi-line replace/delete range.
	for (const op of validated) {
		if (op.op === "insert_after" && op.pos) {
			const conflict = ranges.find((r) => op.pos!.line >= r.start && op.pos!.line < r.end);
			if (conflict) {
				return {
					ok: false,
					error: `edits[${op.opIndex}] (insert_after line ${op.pos.line}) conflicts with edits[${conflict.opIndex}] (lines ${conflict.start}-${conflict.end}).`,
				};
			}
		} else if (op.op === "insert_before" && op.pos) {
			const conflict = ranges.find((r) => op.pos!.line > r.start && op.pos!.line <= r.end);
			if (conflict) {
				return {
					ok: false,
					error: `edits[${op.opIndex}] (insert_before line ${op.pos.line}) conflicts with edits[${conflict.opIndex}] (lines ${conflict.start}-${conflict.end}).`,
				};
			}
		}
	}

	// Verify ALL explicit anchor hashes (displayed 8-bit tag plus full observed 32-bit hash when available)
	// plus interior lines of multiline replace/delete ranges.
	const mismatches = new Map<number, { expected: string; actual: string }>();
	for (const anchor of anchorsToCheck) {
		const actual32 = computeLineHash32(anchor.line, lines[anchor.line - 1]!);
		const actual = HASH_DICT[actual32 & 0xff]!;
		if (actual !== anchor.hash) {
			if (!mismatches.has(anchor.line)) {
				mismatches.set(anchor.line, { expected: anchor.hash, actual });
			}
			continue;
		}
		const expected32 = observedLines?.get(anchor.line);
		if (expected32 !== undefined && expected32 !== actual32 && !mismatches.has(anchor.line)) {
			mismatches.set(anchor.line, {
				expected: `${HASH_DICT[expected32 & 0xff]!} (observed content)`,
				actual: `${actual} (modified)`,
			});
		}
	}
	if (observedLines !== undefined) {
		for (const op of validated) {
			if ((op.op !== "replace" && op.op !== "delete") || op.end.line <= op.pos.line + 1) continue;
			for (let lineNum = op.pos.line + 1; lineNum < op.end.line; lineNum++) {
				if (mismatches.has(lineNum)) continue;
				const expected32 = observedLines.get(lineNum);
				const actual32 = computeLineHash32(lineNum, lines[lineNum - 1]!);
				if (expected32 === undefined) {
					mismatches.set(lineNum, { expected: "unread", actual: HASH_DICT[actual32 & 0xff]! });
				} else if (expected32 !== actual32) {
					mismatches.set(lineNum, {
						expected: HASH_DICT[expected32 & 0xff]!,
						actual: HASH_DICT[actual32 & 0xff]!,
					});
				}
			}
		}
	}
	if (mismatches.size > 0) {
		const formatted = formatMismatchError(lines, mismatches);
		return { ok: false, error: formatted.error, revealedLines: formatted.revealedLines, totalLines: lines.length };
	}

	// Defensively strip echoed `<line>#<HASH>| ` prefixes against each op's original target slice.
	const prepared = validated.map((op) => {
		if (op.op === "replace") {
			const targetSlice = lines.slice(op.pos.line - 1, op.end.line);
			return { ...op, lines: maybeStripEchoedPrefixes(op.lines, targetSlice) };
		}
		if (op.op === "insert_after" || op.op === "insert_before") {
			const targetSlice = op.pos ? [lines[op.pos.line - 1]!] : lines;
			return { ...op, lines: maybeStripEchoedPrefixes(op.lines, targetSlice) };
		}
		return op;
	});

	// Sort bottom-up: descending anchor line; at the same line apply insert_after (0), then
	// replace/delete (1), then insert_before (2); ties by descending opIndex preserve input order.
	const sortKey = (op: ValidatedOp): { line: number; priority: number } => {
		switch (op.op) {
			case "insert_after":
				return { line: op.pos ? op.pos.line : lines.length + 1, priority: 0 };
			case "replace":
			case "delete":
				return { line: op.pos.line, priority: 1 };
			case "insert_before":
				return { line: op.pos ? op.pos.line : 0, priority: 2 };
		}
	};

	prepared.sort((a, b) => {
		const ka = sortKey(a);
		const kb = sortKey(b);
		if (kb.line !== ka.line) return kb.line - ka.line;
		if (ka.priority !== kb.priority) return ka.priority - kb.priority;
		return b.opIndex - a.opIndex;
	});

	const origLen = initialEntries.length;
	const working: LineEntry[] = initialEntries.map((entry) => ({ ...entry }));
	for (const op of prepared) {
		switch (op.op) {
			case "insert_after": {
				if (op.lines.length === 0) break;
				if (op.pos) {
					const prev = working[op.pos.line - 1]!;
					const lineEol: "\r\n" | "\n" = prev.eol !== "" ? prev.eol : dominantEol;
					const lastEol: "\r\n" | "\n" | "" = prev.eol === "" ? "" : lineEol;
					if (prev.eol === "") prev.eol = lineEol;
					working.splice(op.pos.line, 0, ...makeLineEntries(op.lines, lineEol, lastEol));
				} else if (origLen === 0) {
					working.splice(0, 0, ...makeLineEntries(op.lines, dominantEol, dominantEol));
				} else {
					const prev = working[origLen - 1]!;
					const lineEol: "\r\n" | "\n" = prev.eol !== "" ? prev.eol : dominantEol;
					const atTail = working.length === origLen;
					const lastEol: "\r\n" | "\n" | "" = !hadTrailingNewline && atTail ? "" : lineEol;
					if (prev.eol === "") prev.eol = lineEol;
					working.splice(origLen, 0, ...makeLineEntries(op.lines, lineEol, lastEol));
				}
				break;
			}
			case "replace": {
				const startIdx = op.pos.line - 1;
				const count = op.end.line - op.pos.line + 1;
				const firstReplaced = working[startIdx]!;
				const lastReplaced = working[startIdx + count - 1]!;
				const lineEol: "\r\n" | "\n" =
					firstReplaced.eol !== "" ? firstReplaced.eol : lastReplaced.eol !== "" ? lastReplaced.eol : dominantEol;
				const lastEol = lastReplaced.eol;
				const replacements = makeLineEntries(op.lines, lineEol, lastEol);
				working.splice(startIdx, count, ...replacements);
				if (replacements.length === 0 && !hadTrailingNewline && lastEol === "" && startIdx === working.length && working.length > 0) {
					working[working.length - 1]!.eol = "";
				}
				break;
			}
			case "delete": {
				const startIdx = op.pos.line - 1;
				const count = op.end.line - op.pos.line + 1;
				const removedLastEol = working[startIdx + count - 1]!.eol;
				working.splice(startIdx, count);
				if (!hadTrailingNewline && removedLastEol === "" && startIdx === working.length && working.length > 0) {
					working[working.length - 1]!.eol = "";
				}
				break;
			}
			case "insert_before": {
				if (op.lines.length === 0) break;
				const idx = op.pos ? op.pos.line - 1 : 0;
				const target = working[idx];
				const lineEol: "\r\n" | "\n" = target && target.eol !== "" ? target.eol : dominantEol;
				working.splice(idx, 0, ...makeLineEntries(op.lines, lineEol, lineEol));
				break;
			}
		}
	}

	const nextBody = working.map((entry) => entry.text + entry.eol).join("");
	const nextText = (hasBom ? "\uFEFF" : "") + nextBody;

	return { ok: true, nextText, appliedCount: ops.length };
}
