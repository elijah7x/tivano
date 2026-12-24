// Project rule files Pi found (one AGENTS.md or CLAUDE.md per folder, from the filesystem root
// down to the working directory), held to a prompt budget: a local model's small context cannot
// take an unbounded rules block. The nearest file is budgeted first. A file that does not fit is
// named with an instruction to read it, so no rules are silently dropped.

export interface ContextFile {
	path: string;
	content: string;
}

/** The most UTF-8 bytes of any one file that go into the prompt. */
export const PER_FILE_LIMIT = 16_000;
/** The most UTF-8 bytes all the files together contribute. */
export const TOTAL_LIMIT = 32_000;

export function budgetContextFiles(files: ContextFile[]): ContextFile[] {
	let remaining = TOTAL_LIMIT;
	const result = files.slice();
	// Pi lists the farthest folder first and the working directory last.
	for (let index = result.length - 1; index >= 0; index -= 1) {
		const file = result[index];
		const size = Buffer.byteLength(file.content, "utf8");
		if (size <= PER_FILE_LIMIT && size <= remaining) {
			remaining -= size;
			continue;
		}
		result[index] = {
			path: file.path,
			content:
				`This file is too large to include here (${size} bytes). ` +
				"Read it with the read tool before changing the project; it may contain rules the project expects you to follow.",
		};
	}
	return result;
}
