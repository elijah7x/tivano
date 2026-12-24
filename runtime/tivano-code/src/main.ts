// tivano-code-runtime entry point: JSONL commands on stdin, JSONL responses and events on stdout,
// free-form diagnostics on stderr.
//
// The stdout guard, the ordered raw writer, and the LF-only JSONL reader are ported from Pi
// (earendil-works/pi, packages/coding-agent/src/core/output-guard.ts and
// src/modes/rpc/jsonl.ts), MIT License, Copyright (c) Mario Zechner.

import { StringDecoder } from "node:string_decoder";
import { format } from "node:util";
import type { OutboundLine } from "./protocol.ts";

// ---------------------------------------------------------------------------------------------
// stdout carries protocol lines only
// ---------------------------------------------------------------------------------------------

type WriteCallback = (error?: Error | null) => void;
type RawWrite = (chunk: string, callback?: WriteCallback) => boolean;

const rawStdoutWrite: RawWrite = process.stdout.write.bind(process.stdout) as RawWrite;
const rawStderrWrite: RawWrite = process.stderr.write.bind(process.stderr) as RawWrite;

// Anything else that writes to stdout (Pi internals, dependencies) goes to stderr instead.
process.stdout.write = ((chunk: unknown, encodingOrCallback?: unknown, callback?: unknown) => {
	const done = (typeof encodingOrCallback === "function" ? encodingOrCallback : callback) as WriteCallback | undefined;
	return rawStderrWrite(typeof chunk === "string" ? chunk : String(chunk), done);
}) as typeof process.stdout.write;

for (const method of ["log", "info", "debug", "warn", "error", "trace"] as const) {
	(console as unknown as Record<string, unknown>)[method] = (...args: unknown[]) => {
		rawStderrWrite(format(...args) + "\n");
	};
}

// The runtime never reaches the network on its own and never checks for Pi updates.
process.env.PI_OFFLINE ??= "1";
process.env.PI_SKIP_VERSION_CHECK ??= "1";
// Codemode scripts running at once in this process. Pi's default of 2 fits one session; here every
// thread and sub-agent shares the pool, and a script holds its worker while a call it made waits for
// the user's approval.
process.env.PI_CODEMODE_MAX_WORKERS ??= "32";

const RETRY_DELAY_MS = 10;
let writeTail: Promise<void> = Promise.resolve();
let outputBroken = false;

async function writeChunk(text: string): Promise<void> {
	while (true) {
		try {
			await new Promise<void>((resolve, reject) => {
				try {
					rawStdoutWrite(text, (error) => (error ? reject(error) : resolve()));
				} catch (error) {
					reject(error instanceof Error ? error : new Error(String(error)));
				}
			});
			return;
		} catch (error) {
			const code = (error as { code?: string }).code;
			if (code !== "ENOBUFS" && code !== "EAGAIN" && code !== "EWOULDBLOCK") throw error;
			await new Promise((resolve) => setTimeout(resolve, RETRY_DELAY_MS));
		}
	}
}

function serialize(line: OutboundLine): string {
	try {
		return `${JSON.stringify(line)}\n`;
	} catch (error) {
		const session = typeof (line as { session?: unknown }).session === "string" ? (line as { session: string }).session : undefined;
		return `${JSON.stringify({
			type: "runtime_error",
			session,
			message: `Could not serialize a ${String((line as { type?: unknown }).type)} line: ${error instanceof Error ? error.message : String(error)}`,
		})}\n`;
	}
}

/** The single, ordered stdout writer. */
function output(line: OutboundLine): void {
	if (outputBroken) return;
	const text = serialize(line);
	writeTail = writeTail.then(() => writeChunk(text));
	writeTail.catch((error: unknown) => {
		if (outputBroken) return;
		outputBroken = true;
		rawStderrWrite(`tivano-code-runtime: stdout failed: ${error instanceof Error ? error.message : String(error)}\n`);
		void shutdown(1);
	});
}

/**
 * Backpressure for one session's agent: resolves once the lines written so far reached stdout.
 * Waits for a snapshot of the queue, so busy sessions cannot starve each other.
 */
async function waitForOutput(): Promise<void> {
	await writeTail.catch(() => undefined);
}

/** Resolves once stdout is idle (shutdown). */
async function flushOutput(): Promise<void> {
	while (true) {
		const tail = writeTail;
		await tail.catch(() => undefined);
		if (tail === writeTail) return;
	}
}

function withTimeout(promise: Promise<unknown>, ms: number): Promise<void> {
	return new Promise((resolve) => {
		const timer = setTimeout(resolve, ms);
		promise.then(
			() => {
				clearTimeout(timer);
				resolve();
			},
			() => {
				clearTimeout(timer);
				resolve();
			},
		);
	});
}

// ---------------------------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------------------------

type HostModule = typeof import("./host.ts");
let host: InstanceType<HostModule["Host"]> | undefined;
let shuttingDown = false;
let detachInput: () => void = () => {};
let signalCount = 0;

async function shutdown(code: number): Promise<void> {
	if (shuttingDown) return;
	shuttingDown = true;
	detachInput();
	if (host) await withTimeout(host.shutdown(), 5000);
	await withTimeout(flushOutput(), 2000);
	process.exit(code);
}

function reportUncaught(kind: string, error: unknown): void {
	const message = error instanceof Error ? `${error.message}${error.stack ? `\n${error.stack}` : ""}` : String(error);
	rawStderrWrite(`tivano-code-runtime: ${kind}: ${message}\n`);
	output({ type: "runtime_error", message: `${kind}: ${error instanceof Error ? error.message : String(error)}` });
}

process.on("uncaughtException", (error) => reportUncaught("uncaught exception", error));
process.on("unhandledRejection", (reason) => reportUncaught("unhandled rejection", reason));

for (const signal of ["SIGTERM", "SIGINT", "SIGHUP"] as const) {
	process.on(signal, () => {
		signalCount += 1;
		if (signalCount > 1) process.exit(0);
		void shutdown(0);
	});
}

/** LF-only JSONL framing: JSON strings may contain U+2028/U+2029, so readline is not used. */
function attachJsonlLineReader(stream: NodeJS.ReadableStream, onLine: (line: string) => void): () => void {
	const decoder = new StringDecoder("utf8");
	let buffer = "";
	const emitLine = (line: string) => onLine(line.endsWith("\r") ? line.slice(0, -1) : line);
	const onData = (chunk: Buffer | string) => {
		const text = typeof chunk === "string" ? chunk : decoder.write(chunk);
		let start = 0;
		for (let newline = text.indexOf("\n"); newline !== -1; newline = text.indexOf("\n", start)) {
			const line = buffer + text.slice(start, newline);
			buffer = "";
			start = newline + 1;
			emitLine(line);
		}
		buffer += text.slice(start);
	};
	const onEnd = () => {
		const line = buffer + decoder.end();
		buffer = "";
		if (line.length > 0) emitLine(line);
	};
	stream.on("data", onData);
	stream.on("end", onEnd);
	return () => {
		stream.off("data", onData);
		stream.off("end", onEnd);
	};
}

async function main(): Promise<void> {
	// Loaded after the guards above so Pi's import-time code already sees them.
	const { Host, StartupError } = await import("./host.ts");
	host = new Host({ output, waitForOutput });
	try {
		await host.start();
	} catch (error) {
		const message = error instanceof StartupError || error instanceof Error ? error.message : String(error);
		output({ type: "runtime_error", message: `Startup failed: ${message}` });
		await withTimeout(flushOutput(), 2000);
		process.exit(1);
	}

	const onInputEnd = () => {
		void shutdown(0);
	};
	const detachJsonl = attachJsonlLineReader(process.stdin, (line) => {
		if (shuttingDown) return;
		try {
			host?.handleLine(line);
		} catch (error) {
			reportUncaught("command handler", error);
		}
	});
	process.stdin.on("end", onInputEnd);
	detachInput = () => {
		detachJsonl();
		process.stdin.off("end", onInputEnd);
		process.stdin.pause();
	};
	process.stdin.resume();
}

void main().catch((error: unknown) => {
	reportUncaught("startup", error);
	void withTimeout(flushOutput(), 2000).then(() => process.exit(1));
});
