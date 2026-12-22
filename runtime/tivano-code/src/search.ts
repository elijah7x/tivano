// `grep` and `find` without ripgrep and fd: Pi downloads those two on first use, and Tivano ships and
// fetches neither. Same names, schemas, and output as Pi's tools, on what every Mac has: files come
// from Git (so .gitignore holds) or a directory walk, and contents are searched by the system grep, in
// its own processes, so a slow pattern can be stopped and never holds up the other sessions.

import { type ChildProcess, spawn } from "node:child_process";
import { existsSync, statSync } from "node:fs";
import { readdir } from "node:fs/promises";
import { basename, dirname, join, relative } from "node:path";
import { createInterface } from "node:readline";
import {
	createFindToolDefinition,
	createGrepToolDefinition,
	DEFAULT_MAX_BYTES,
	type ExtensionAPI,
	formatSize,
	type GrepToolInput,
	truncateHead,
	truncateLine,
} from "@earendil-works/pi-coding-agent";
import { canonical, resolveToolPath } from "./gate.ts";
import { computeLineHash32, HASH_DICT, type ObservedHashStore } from "./hashline.ts";

/** Bun's glob matcher; this package has no Bun type definitions. */
declare const Bun: { Glob: new (pattern: string) => { match(path: string): boolean } };

const GREP = "/usr/bin/grep";
/** Directories a walk outside Git never enters; inside Git, .gitignore decides. */
const SKIPPED_DIRECTORIES = new Set([".git", "node_modules", ".build", "build"]);
const MAX_FILES = 100_000;
const FILES_PER_GREP = 200;
const PARALLEL_GREPS = 4;
const TIMEOUT_MS = 30_000;
const DEFAULT_MATCHES = 100;
const MAX_LINE_LENGTH = 500;

interface FileList {
	/** Relative to the listed directory, sorted. */
	files: string[];
	truncated: boolean;
}

function isInsideRepository(directory: string): boolean {
	for (let current = directory; ; current = dirname(current)) {
		if (existsSync(join(current, ".git"))) return true;
		if (dirname(current) === current) return false;
	}
}

/** Tracked and untracked files Git does not ignore, or undefined when Git cannot list them. */
function listWithGit(directory: string, signal: AbortSignal): Promise<string[] | undefined> {
	return new Promise((done) => {
		// A repository's own config may name a program as its file system monitor: never run it.
		const args = ["-c", "core.fsmonitor=false", "ls-files", "-z", "--cached", "--others", "--exclude-standard"];
		const child = spawn("git", args, { cwd: directory, stdio: ["ignore", "pipe", "ignore"], signal });
		const chunks: Buffer[] = [];
		child.stdout.on("data", (chunk: Buffer) => chunks.push(chunk));
		child.on("error", () => done(undefined));
		child.on("close", (code) => {
			if (code !== 0) return done(undefined);
			// A trailing slash is a nested repository: it has its own ignore rules, so it is searched
			// when a call names it.
			done(Buffer.concat(chunks).toString("utf-8").split("\0").filter((file) => file.length > 0 && !file.endsWith("/")));
		});
	});
}

/** Every regular file below `directory`, never through a symlink. */
async function walk(directory: string, signal: AbortSignal): Promise<string[]> {
	const files: string[] = [];
	const pending = [""];
	while (pending.length > 0 && files.length <= MAX_FILES) {
		signal.throwIfAborted();
		const parent = pending.pop()!;
		const entries = await readdir(join(directory, parent), { withFileTypes: true }).catch(() => []);
		for (const entry of entries) {
			const path = parent ? `${parent}/${entry.name}` : entry.name;
			if (entry.isFile()) files.push(path);
			else if (entry.isDirectory() && !SKIPPED_DIRECTORIES.has(entry.name)) pending.push(path);
		}
	}
	return files;
}

export async function listFiles(directory: string, signal: AbortSignal): Promise<FileList> {
	const listed = isInsideRepository(directory) ? await listWithGit(directory, signal) : undefined;
	signal.throwIfAborted();
	// Git lists nothing inside a directory it ignores; naming one asks for its contents.
	const files = [...new Set(listed?.length ? listed : await walk(directory, signal))].sort();
	return { files: files.slice(0, MAX_FILES), truncated: files.length > MAX_FILES };
}

/** A glob on paths relative to the search directory; without "/", on names at any depth. */
export function pathMatcher(pattern: string, ignoreCase = false): (path: string) => boolean {
	const normalized = pattern.replace(/^(?:\.\/)+/, "");
	const glob = new Bun.Glob(ignoreCase ? normalized.toLowerCase() : normalized);
	return (path) => {
		const subject = normalized.includes("/") ? path : basename(path);
		return glob.match(ignoreCase ? subject.toLowerCase() : subject);
	};
}

/** The tool call's signal plus the time limit, and what to tell the model when either ends it. */
function searchDeadline(signal: AbortSignal | undefined) {
	const timeout = AbortSignal.timeout(TIMEOUT_MS);
	return {
		signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
		error: (cause: unknown): unknown => {
			if (signal?.aborted) return new Error("Operation aborted");
			return timeout.aborted
				? new Error(`Search stopped after ${TIMEOUT_MS / 1000} seconds. Narrow the pattern or the path.`)
				: cause;
		},
	};
}

interface GrepLine {
	file: string;
	line: number;
	hash: string;
	text: string;
	isMatch: boolean;
}

interface RawGrepLine {
	file: string;
	line: number;
	text: string;
	isMatch: boolean;
}

/** One grep process over `files`; resolves when it ends, rejects on a pattern it refuses. */
function runGrep(
	args: string[],
	files: string[],
	cwd: string,
	signal: AbortSignal,
	children: Set<ChildProcess>,
	onLine: (line: RawGrepLine) => void,
): Promise<void> {
	return new Promise((done, reject) => {
		const child = spawn(GREP, [...args, "--", ...files], {
			cwd,
			stdio: ["ignore", "pipe", "pipe"],
			env: { ...process.env, GREP_OPTIONS: "", LC_ALL: "en_US.UTF-8" },
			signal,
		});
		children.add(child);
		let stderr = "";
		child.stderr.on("data", (chunk: Buffer) => (stderr += chunk.toString()));
		const lines = createInterface({ input: child.stdout });
		lines.on("line", (raw) => {
			// `--null` ends the file name, then "12:" starts a match and "12-" a context line.
			const end = raw.indexOf("\0");
			const parsed = end < 0 ? null : /^(\d+)([:-])/.exec(raw.slice(end + 1, end + 24));
			if (!parsed) return;
			onLine({
				file: raw.slice(0, end),
				line: Number(parsed[1]),
				text: raw.slice(end + 1 + parsed[0].length),
				isMatch: parsed[2] === ":",
			});
		});
		child.on("error", (error) => {
			children.delete(child);
			reject(error);
		});
		child.on("close", (code) => {
			children.delete(child);
			// 1 is no match; a stopped child has no code; -s keeps unreadable files quiet, so what is
			// left on stderr is about the pattern.
			if (code !== null && code > 1 && stderr.trim()) reject(new Error(stderr.trim().replace(/^grep: /, "Invalid search: ")));
			else done();
		});
	});
}

async function grep(
	input: GrepToolInput,
	cwd: string,
	signal: AbortSignal | undefined,
	observedHashes?: ObservedHashStore,
) {
	const target = resolveToolPath(input.path || ".", cwd);
	if (!existsSync(target)) throw new Error(`Path not found: ${target}`);
	const isDirectory = statSync(target).isDirectory();
	const limit = Math.max(1, Math.floor(input.limit ?? DEFAULT_MATCHES));
	const context = input.context && input.context > 0 ? Math.min(Math.floor(input.context), 1000) : 0;
	const deadline = searchDeadline(signal);

	try {
		let list: FileList = { files: [target], truncated: false };
		if (isDirectory) {
			list = await listFiles(target, deadline.signal);
			if (input.glob) {
				const negated = input.glob.startsWith("!");
				const matches = pathMatcher(negated ? input.glob.slice(1) : input.glob);
				list.files = list.files.filter((file) => matches(file) !== negated);
			}
		}

		// -r skips symlinks among the listed files, which could lead out of the project. A single
		// file was named by the call itself, so its link is followed.
		const args = ["-nHIs", "--null", "--color=never", input.literal ? "-F" : "-E"];
		if (isDirectory) args.push("-r");
		if (input.ignoreCase) args.push("-i");
		if (context > 0) args.push("-C", String(context));
		args.push("-m", String(limit + 1), "-e", input.pattern);

		// A few processes at a time; each batch keeps its own lines, so the order stays the files'.
		const batches: GrepLine[][] = [];
		for (let start = 0; start < list.files.length; start += FILES_PER_GREP) batches.push([]);
		const children = new Set<ChildProcess>();
		let next = 0;
		const worker = async () => {
			while (next < batches.length) {
				const index = next++;
				const lines = batches[index]!;
				let matches = 0;
				const files = list.files.slice(index * FILES_PER_GREP, (index + 1) * FILES_PER_GREP);
				// Leading "./" keeps a file named like an option a file.
				await runGrep(args, isDirectory ? files.map((file) => `./${file}`) : files, isDirectory ? target : cwd, deadline.signal, children, (line) => {
					// One match past the limit proves there are more; the rest is never shown.
					if (matches > limit) return;
					if (line.isMatch) matches++;
					const rawLine = line.text.replace(/\r$/, "");
					const hash32 = computeLineHash32(line.line, rawLine);
					const hash = HASH_DICT[hash32 & 0xff]!;
					if (observedHashes) {
						const fullPath = isDirectory ? join(target, line.file.replace(/^\.\//, "")) : target;
						observedHashes.recordLines(canonical(fullPath), [[line.line, hash32]]);
					}
					const storedText = rawLine.length > MAX_LINE_LENGTH * 4 ? rawLine.slice(0, MAX_LINE_LENGTH * 4) : rawLine;
					lines.push({ ...line, hash, text: storedText });
				});
				// Enough matches in the batches already started: later ones could only follow them.
				if (matches > limit) next = batches.length;
			}
		};
		try {
			await Promise.all(Array.from({ length: PARALLEL_GREPS }, worker));
		} catch (error) {
			for (const child of children) child.kill();
			throw error;
		}

		return grepResult(batches.flat(), limit, context, list.truncated, (file) => (isDirectory ? file.replace(/^\.\//, "") : basename(target)));
	} catch (error) {
		throw deadline.error(error);
	}
}

/** Hashline `grep` output: `file:line#HASH| text`, context as `file-line#HASH| text`, then what was cut off. */
function grepResult(lines: GrepLine[], limit: number, context: number, filesTruncated: boolean, display: (file: string) => string) {
	const output: string[] = [];
	let matches = 0;
	let limitReached = false;
	let linesTruncated = false;
	let last: GrepLine | undefined;
	for (const line of lines) {
		if (matches === limit) {
			// Past the last match only its own trailing context is shown.
			if (line.isMatch) limitReached = true;
			if (!last || line.file !== last.file || line.line > last.line + context) {
				if (limitReached) break;
				continue;
			}
		} else if (line.isMatch) {
			matches++;
			last = line;
		}
		const { text, wasTruncated } = truncateLine(line.text.replace(/\r$/, ""), MAX_LINE_LENGTH);
		linesTruncated ||= wasTruncated;
		const file = display(line.file);
		output.push(line.isMatch ? `${file}:${line.line}#${line.hash}| ${text}` : `${file}-${line.line}#${line.hash}| ${text}`);
	}
	const notices: string[] = [];
	if (limitReached) notices.push(`${limit} matches limit reached. Use limit=${limit * 2} for more, or refine pattern`);
	const truncation = truncateHead(output.join("\n"), { maxLines: Number.MAX_SAFE_INTEGER });
	if (truncation.truncated) notices.push(`${formatSize(DEFAULT_MAX_BYTES)} limit reached`);
	if (linesTruncated) notices.push(`Some lines truncated to ${MAX_LINE_LENGTH} chars. Use read tool to see full lines`);
	if (filesTruncated) notices.push(`Only the first ${MAX_FILES} files were searched. Search a subdirectory`);
	const text = (matches === 0 ? "No matches found" : truncation.content) + (notices.length > 0 ? `\n\n[${notices.join(". ")}]` : "");
	return { content: [{ type: "text" as const, text }], details: undefined };
}

/** Files and directories matching `pattern`, as absolute paths (directories end in "/"). */
async function findPaths(pattern: string, directory: string, limit: number, signal: AbortSignal): Promise<string[]> {
	const { files } = await listFiles(directory, signal);
	const paths = new Set<string>();
	for (const file of files) {
		for (let parent = dirname(file); parent !== "." && !paths.has(`${parent}/`); parent = dirname(parent)) paths.add(`${parent}/`);
		paths.add(file);
	}
	const pathPattern = pattern.startsWith(directory + "/") ? relative(directory, pattern) : pattern;
	// Smart case, as fd has it: an all-lowercase pattern ignores case.
	const matches = pathMatcher(pathPattern, pathPattern === pathPattern.toLowerCase());
	const found: string[] = [];
	for (const path of [...paths].sort()) {
		if (found.length >= limit) break;
		// Git also lists tracked files that were deleted.
		if (matches(path.replace(/\/$/, "")) && existsSync(join(directory, path))) found.push(join(directory, path));
	}
	return found;
}

/** Registers `grep` and `find` in place of Pi's built-ins of the same names. */
export function registerSearchTools(pi: ExtensionAPI, cwd: string, observedHashes?: ObservedHashStore): void {
	pi.registerTool({
		...createGrepToolDefinition(cwd),
		execute: async (_id, input, signal) => grep(input, cwd, signal, observedHashes),
	});

	const definition = createFindToolDefinition(cwd);
	pi.registerTool({
		...definition,
		execute: async (id, input, signal, onUpdate, context) => {
			const deadline = searchDeadline(signal);
			const operations = {
				exists: (path: string) => existsSync(path),
				glob: (pattern: string, directory: string, options: { limit: number }) =>
					findPaths(pattern, directory, options.limit, deadline.signal),
			};
			try {
				return await createFindToolDefinition(cwd, { operations }).execute(id, input, deadline.signal, onUpdate, context);
			} catch (error) {
				throw deadline.error(error);
			}
		},
	});
}
