// Strict SSRF-safe HTTP/HTTPS fetching for Tivano Code's web tools.
// Uses node:http / node:https directly with a custom `lookup` pinned to DNS-validated IPs
// so sockets connect strictly to checked addresses while preserving TLS SNI and Host headers.

import type { LookupAddress } from "node:dns";
import { lookup as dnsLookup } from "node:dns/promises";
import http from "node:http";
import https from "node:https";
import { isIP, type LookupFunction } from "node:net";
import { type Readable, Transform } from "node:stream";
import { createBrotliDecompress, createGunzip, createInflate } from "node:zlib";

export const DEFAULT_FETCH_TIMEOUT_MS = 20_000;
export const DEFAULT_MAX_BYTES = 2 * 1024 * 1024;
export const DEFAULT_PDF_MAX_BYTES = 10 * 1024 * 1024;
export const DEFAULT_MAX_REDIRECTS = 5;

const PDF_MAGIC = [0x25, 0x50, 0x44, 0x46, 0x2d] as const; // %PDF-
const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
const CROSS_ORIGIN_STRIPPED_HEADERS = new Set(["authorization", "proxy-authorization", "cookie"]);
const DEFAULT_USER_AGENT = "TivanoCode/1.0";

export interface SafeFetchOptions {
	method?: "GET" | "POST";
	headers?: Record<string, string>;
	body?: string | Uint8Array;
	timeoutMs?: number;
	maxBytes?: number;
	/** Optional lower byte cap applied to non-PDF responses once Content-Type / magic bytes are inspected. */
	nonPdfMaxBytes?: number;
	maxRedirects?: number;
	signal?: AbortSignal;
}

export interface SafeFetchResponse {
	url: string;
	status: number;
	contentType: string;
	headers: Record<string, string>;
	body: Uint8Array;
}

interface Ipv4Cidr {
	base: number;
	mask: number;
}

function ipv4ToUint32(a: number, b: number, c: number, d: number): number {
	return (((a << 24) | (b << 16) | (c << 8) | d) >>> 0);
}

function makeIpv4Cidr(a: number, b: number, c: number, d: number, prefix: number): Ipv4Cidr {
	const mask = prefix === 0 ? 0 : ((0xffffffff << (32 - prefix)) >>> 0);
	return { base: (ipv4ToUint32(a, b, c, d) & mask) >>> 0, mask };
}

const BLOCKED_IPV4_CIDRS: readonly Ipv4Cidr[] = [
	makeIpv4Cidr(0, 0, 0, 0, 8), // "This network"
	makeIpv4Cidr(10, 0, 0, 0, 8), // Private RFC 1918
	makeIpv4Cidr(100, 64, 0, 0, 10), // CGNAT / Tailscale
	makeIpv4Cidr(127, 0, 0, 0, 8), // Loopback
	makeIpv4Cidr(169, 254, 0, 0, 16), // Link-local / cloud metadata
	makeIpv4Cidr(172, 16, 0, 0, 12), // Private RFC 1918
	makeIpv4Cidr(192, 0, 0, 0, 24), // IETF protocol assignments
	makeIpv4Cidr(192, 0, 2, 0, 24), // TEST-NET-1
	makeIpv4Cidr(192, 168, 0, 0, 16), // Private RFC 1918
	makeIpv4Cidr(198, 18, 0, 0, 15), // Benchmarking
	makeIpv4Cidr(198, 51, 100, 0, 24), // TEST-NET-2
	makeIpv4Cidr(203, 0, 113, 0, 24), // TEST-NET-3
	makeIpv4Cidr(224, 0, 0, 0, 4), // Multicast
	makeIpv4Cidr(240, 0, 0, 0, 4), // Reserved & broadcast
];

function parseIpv4(ip: string): number | null {
	const parts = ip.split(".");
	if (parts.length !== 4) return null;
	const octets: number[] = [];
	for (const part of parts) {
		if (!/^(?:0|[1-9]\d{0,2})$/.test(part)) return null;
		const value = Number(part);
		if (value < 0 || value > 255) return null;
		octets.push(value);
	}
	return ipv4ToUint32(octets[0]!, octets[1]!, octets[2]!, octets[3]!);
}

function isBlockedIpv4Uint32(addr: number): boolean {
	for (const cidr of BLOCKED_IPV4_CIDRS) {
		if (((addr & cidr.mask) >>> 0) === cidr.base) return true;
	}
	return false;
}

function parseIpv6(raw: string): number[] | null {
	let text = raw.trim();
	if (text.startsWith("[") && text.endsWith("]")) {
		text = text.slice(1, -1);
	}
	const zoneIndex = text.indexOf("%");
	if (zoneIndex >= 0) {
		text = text.slice(0, zoneIndex);
	}
	if (text.length === 0 || !text.includes(":")) return null;

	// Normalize embedded IPv4 tail (e.g. ::ffff:127.0.0.1 -> ::ffff:7f00:1)
	if (text.includes(".")) {
		const lastColon = text.lastIndexOf(":");
		if (lastColon < 0) return null;
		const ipv4Part = text.slice(lastColon + 1);
		const ipv4 = parseIpv4(ipv4Part);
		if (ipv4 === null) return null;
		const hi = (ipv4 >>> 16) & 0xffff;
		const lo = ipv4 & 0xffff;
		text = `${text.slice(0, lastColon + 1)}${hi.toString(16)}:${lo.toString(16)}`;
	}

	const doubleColonParts = text.split("::");
	if (doubleColonParts.length > 2) return null;

	const parseGroups = (section: string): number[] | null => {
		if (section.length === 0) return [];
		const parts = section.split(":");
		const groups: number[] = [];
		for (const part of parts) {
			if (!/^[0-9a-fA-F]{1,4}$/.test(part)) return null;
			groups.push(Number.parseInt(part, 16));
		}
		return groups;
	};

	if (doubleColonParts.length === 1) {
		const groups = parseGroups(doubleColonParts[0]!);
		return groups && groups.length === 8 ? groups : null;
	}

	const left = parseGroups(doubleColonParts[0]!);
	const right = parseGroups(doubleColonParts[1]!);
	if (!left || !right) return null;
	const missing = 8 - left.length - right.length;
	if (missing < 1) return null;
	return [...left, ...new Array<number>(missing).fill(0), ...right];
}

/**
 * Returns true if `ip` is a private, loopback, link-local, metadata, multicast, reserved,
 * special-purpose, or unparseable IPv4/IPv6 address (fail-closed).
 */
export function isBlockedIp(ip: string): boolean {
	const cleaned = ip.trim();
	if (cleaned.length === 0) return true;

	const ipv4 = parseIpv4(cleaned);
	if (ipv4 !== null) {
		return isBlockedIpv4Uint32(ipv4);
	}

	const g = parseIpv6(cleaned);
	if (g === null) return true; // Fail closed on unparseable addresses

	const isZero = g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0 && g[6] === 0;
	if (isZero && (g[7] === 0 || g[7] === 1)) return true; // ::/128 and ::1/128
	if ((g[0]! & 0xfe00) === 0xfc00) return true; // fc00::/7 (ULA)
	if ((g[0]! & 0xffc0) === 0xfe80) return true; // fe80::/10 (link-local)
	if ((g[0]! & 0xff00) === 0xff00) return true; // ff00::/8 (multicast)
	if (g[0] === 0x2001 && g[1] === 0x0db8) return true; // 2001:db8::/32 (documentation)
	if (g[0] === 0x0064 && g[1] === 0xff9b && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0) {
		return true; // 64:ff9b::/96 (NAT64)
	}
	if (g[0] === 0x2002) return true; // 2002::/16 (6to4)
	if (g[0] === 0x2001 && g[1] === 0x0000) return true; // 2001:0000::/32 (Teredo)

	// Unwrap IPv4-mapped IPv6 (::ffff:0:0/96) and re-check against IPv4 blocklist
	if (g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0xffff) {
		const mappedIpv4 = (((g[6]! << 16) | g[7]!) >>> 0);
		return isBlockedIpv4Uint32(mappedIpv4);
	}

	return false;
}

function getAllowedLoopbackPort(): number | null {
	const raw = process.env.TIVANO_WEB_ALLOW_LOOPBACK_PORT;
	if (!raw) return null;
	const trimmed = raw.trim();
	if (!/^\d+$/.test(trimmed)) return null;
	const port = Number(trimmed);
	if (!Number.isInteger(port) || port < 1 || port > 65535) return null;
	return port;
}

function isAllowedLoopback(rawHostname: string, ip: string, port: number): boolean {
	const allowedPort = getAllowedLoopbackPort();
	return allowedPort !== null && rawHostname === "127.0.0.1" && ip === "127.0.0.1" && port === allowedPort;
}

function effectivePort(url: URL): number {
	if (url.port.length > 0) return Number(url.port);
	return url.protocol === "https:" ? 443 : 80;
}

function stripBrackets(hostname: string): string {
	return hostname.startsWith("[") && hostname.endsWith("]") ? hostname.slice(1, -1) : hostname;
}

function isBlockedHostname(hostname: string): boolean {
	const normalized = stripBrackets(hostname).toLowerCase().replace(/\.+$/, "");
	if (normalized.length === 0) return true;
	if (
		normalized === "localhost" ||
		normalized.endsWith(".localhost") ||
		normalized.endsWith(".local") ||
		normalized.endsWith(".internal") ||
		normalized === "metadata.google.internal"
	) {
		return true;
	}
	return false;
}

/**
 * Validates that `rawUrl` uses http:/https:, carries no embedded credentials, does not target a
 * blocked local/internal hostname, and (when an IP literal) is not a blocked IP address.
 */
export function validateUrl(rawUrl: string): URL {
	let parsed: URL;
	try {
		parsed = new URL(rawUrl);
	} catch {
		throw new Error(`Invalid URL: ${rawUrl}`);
	}

	if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
		throw new Error(`Blocked URL scheme "${parsed.protocol}": only http: and https: are allowed.`);
	}

	if (parsed.username.length > 0 || parsed.password.length > 0) {
		throw new Error("Blocked URL: embedded username or password credentials are not allowed.");
	}

	const bareHostname = stripBrackets(parsed.hostname).replace(/\.+$/, "");
	if (bareHostname.length === 0 || isBlockedHostname(parsed.hostname)) {
		throw new Error(`Blocked host "${parsed.hostname}": local and internal hostnames are not allowed.`);
	}

	const port = effectivePort(parsed);
	if (isIP(bareHostname) !== 0) {
		if (isBlockedIp(bareHostname) && !isAllowedLoopback(parsed.hostname, bareHostname, port)) {
			throw new Error(`Blocked IP address "${bareHostname}": private and restricted addresses are not allowed.`);
		}
	}

	return parsed;
}

async function lookupWithSignal(hostname: string, signal: AbortSignal): Promise<LookupAddress[]> {
	signal.throwIfAborted();
	let onAbort: (() => void) | undefined;
	try {
		const abortPromise = new Promise<never>((_, reject) => {
			onAbort = () => reject(signal.reason ?? new Error("Request aborted"));
			signal.addEventListener("abort", onAbort, { once: true });
		});
		return await Promise.race([dnsLookup(hostname, { all: true, verbatim: true }), abortPromise]);
	} finally {
		if (onAbort) signal.removeEventListener("abort", onAbort);
	}
}

async function resolveAndValidateAddresses(url: URL, signal: AbortSignal): Promise<LookupAddress[]> {
	const bareHostname = stripBrackets(url.hostname).replace(/\.+$/, "");
	const port = effectivePort(url);
	const ipFamily = isIP(bareHostname);

	if (ipFamily !== 0) {
		if (isBlockedIp(bareHostname) && !isAllowedLoopback(url.hostname, bareHostname, port)) {
			throw new Error(`Blocked IP address "${bareHostname}": private and restricted addresses are not allowed.`);
		}
		return [{ address: bareHostname, family: ipFamily }];
	}

	const resolved = await lookupWithSignal(bareHostname, signal);
	if (resolved.length === 0) {
		throw new Error(`DNS lookup returned no addresses for "${bareHostname}".`);
	}

	for (const entry of resolved) {
		if (isBlockedIp(entry.address) && !isAllowedLoopback(url.hostname, entry.address, port)) {
			throw new Error(
				`Blocked request to "${bareHostname}": resolved to restricted IP address ${entry.address}.`,
			);
		}
	}

	return resolved;
}

export function startsWithPdfMagic(bytes: Uint8Array): boolean {
	if (bytes.byteLength < PDF_MAGIC.length) return false;
	for (let i = 0; i < PDF_MAGIC.length; i++) {
		if (bytes[i] !== PDF_MAGIC[i]) return false;
	}
	return true;
}

function chunksStartWithPdfMagic(chunks: readonly Uint8Array[]): boolean {
	const head = new Uint8Array(PDF_MAGIC.length);
	let offset = 0;
	for (const chunk of chunks) {
		const needed = PDF_MAGIC.length - offset;
		const take = Math.min(needed, chunk.byteLength);
		head.set(chunk.subarray(0, take), offset);
		offset += take;
		if (offset >= PDF_MAGIC.length) break;
	}
	return offset >= PDF_MAGIC.length && startsWithPdfMagic(head);
}

function flattenHeaders(raw: http.IncomingHttpHeaders): Record<string, string> {
	const result: Record<string, string> = {};
	for (const [key, value] of Object.entries(raw)) {
		if (value === undefined) continue;
		result[key.toLowerCase()] = Array.isArray(value) ? value.join(", ") : value;
	}
	return result;
}

function normalizeOutgoingHeaders(input: Record<string, string> | undefined): Record<string, string> {
	const headers: Record<string, string> = {};
	if (input) {
		for (const [key, value] of Object.entries(input)) {
			headers[key.toLowerCase()] = value;
		}
	}
	if (!("user-agent" in headers)) {
		headers["user-agent"] = DEFAULT_USER_AGENT;
	}
	if (!("accept-encoding" in headers)) {
		headers["accept-encoding"] = "gzip, deflate, br";
	}
	return headers;
}

function createDecompressors(contentEncoding: string | undefined): Transform[] {
	if (!contentEncoding) return [];
	const parts = contentEncoding
		.split(",")
		.map((part) => part.trim().toLowerCase())
		.filter((part) => part.length > 0 && part !== "identity");
	const transforms: Transform[] = [];
	for (let i = parts.length - 1; i >= 0; i--) {
		const enc = parts[i]!;
		if (enc === "gzip" || enc === "x-gzip") {
			transforms.push(createGunzip());
		} else if (enc === "deflate") {
			transforms.push(createInflate());
		} else if (enc === "br") {
			transforms.push(createBrotliDecompress());
		} else {
			throw new Error(`Unsupported Content-Encoding "${enc}".`);
		}
	}
	return transforms;
}

function mapAbortError(
	cause: unknown,
	callerSignal: AbortSignal | undefined,
	timeoutSignal: AbortSignal,
	timeoutMs: number,
): Error {
	if (callerSignal?.aborted) return new Error("Request aborted");
	if (timeoutSignal.aborted) return new Error(`Request timed out after ${timeoutMs}ms`);
	return cause instanceof Error ? cause : new Error(String(cause));
}

interface HopResult {
	status: number;
	headers: Record<string, string>;
	contentType: string;
	body?: Uint8Array;
	redirectLocation?: string;
}

function executeHop(
	url: URL,
	validatedAddresses: LookupAddress[],
	method: "GET" | "POST",
	headers: Record<string, string>,
	bodyBuffer: Buffer | undefined,
	nonPdfLimit: number,
	pdfLimit: number,
	signal: AbortSignal,
): Promise<HopResult> {
	return new Promise((resolve, reject) => {
		if (signal.aborted) {
			reject(signal.reason ?? new Error("Request aborted"));
			return;
		}

		const bareHostname = stripBrackets(url.hostname).replace(/\.+$/, "");
		const port = effectivePort(url);
		const isHttps = url.protocol === "https:";
		const outgoing: Record<string, string> = { ...headers, host: url.host };
		if (bodyBuffer !== undefined && !("content-length" in outgoing)) {
			outgoing["content-length"] = String(bodyBuffer.byteLength);
		}

		const pinnedLookup: LookupFunction = (_hostname, lookupOptions, callback) => {
			if (typeof lookupOptions === "object" && lookupOptions !== null && lookupOptions.all) {
				callback(
					null,
					validatedAddresses.map((entry) => ({ address: entry.address, family: entry.family })),
				);
				return;
			}
			const primary = validatedAddresses[0]!;
			callback(null, primary.address, primary.family);
		};

		const baseOptions: http.RequestOptions = {
			protocol: url.protocol,
			hostname: bareHostname,
			port,
			path: `${url.pathname}${url.search}`,
			method,
			headers: outgoing,
			lookup: pinnedLookup,
			agent: false,
		};

		let settled = false;
		const activeStreams: Array<{ destroy: (err?: Error) => void }> = [];

		const cleanup = () => {
			signal.removeEventListener("abort", onAbort);
		};

		const fail = (error: unknown) => {
			if (settled) return;
			settled = true;
			cleanup();
			for (const stream of activeStreams) {
				try {
					stream.destroy();
				} catch {
					// Ignore teardown errors
				}
			}
			reject(error instanceof Error ? error : new Error(String(error)));
		};

		const succeed = (result: HopResult) => {
			if (settled) return;
			settled = true;
			cleanup();
			resolve(result);
		};

		const req = isHttps
			? https.request({
					...baseOptions,
					servername: isIP(bareHostname) === 0 ? bareHostname : undefined,
				})
			: http.request(baseOptions);
		activeStreams.push(req);

		const onAbort = () => {
			fail(signal.reason ?? new Error("Request aborted"));
		};
		signal.addEventListener("abort", onAbort, { once: true });

		req.on("error", (err) => fail(err));

		req.on("response", (res) => {
			activeStreams.push(res);
			res.on("error", (err) => fail(err));

			const status = res.statusCode ?? 0;
			const resHeaders = flattenHeaders(res.headers);
			const contentType = (resHeaders["content-type"] ?? "").trim();

			if (REDIRECT_STATUSES.has(status) && typeof resHeaders.location === "string" && resHeaders.location.length > 0) {
				res.resume();
				res.destroy();
				succeed({
					status,
					headers: resHeaders,
					contentType,
					redirectLocation: resHeaders.location,
				});
				return;
			}

			const mime = contentType.split(";")[0]?.trim().toLowerCase() ?? "";
			const headerSaysPdf = mime === "application/pdf";
			const headerAllowsPdfMagic = headerSaysPdf || mime === "" || mime === "application/octet-stream";
			const contentEncoding = resHeaders["content-encoding"];
			const hasEncoding =
				typeof contentEncoding === "string" &&
				contentEncoding
					.split(",")
					.map((part) => part.trim().toLowerCase())
					.some((part) => part.length > 0 && part !== "identity");

			const contentLengthHeader = resHeaders["content-length"];
			if (contentLengthHeader && /^\d+$/.test(contentLengthHeader.trim())) {
				const declaredLength = Number(contentLengthHeader.trim());
				const upfrontLimit = !hasEncoding && !headerAllowsPdfMagic ? nonPdfLimit : pdfLimit;
				if (declaredLength > upfrontLimit) {
					fail(new Error(`Response body size (${declaredLength} bytes) exceeds maximum allowed limit of ${upfrontLimit} bytes.`));
					return;
				}
			}

			let decompressors: Transform[];
			try {
				decompressors = createDecompressors(contentEncoding);
			} catch (err) {
				fail(err);
				return;
			}

			let outputStream: Readable = res;
			if (decompressors.length > 0) {
				let wireBytes = 0;
				const wireCounter = new Transform({
					transform(chunk: Buffer | Uint8Array | string, _encoding, callback) {
						const size = typeof chunk === "string" ? Buffer.byteLength(chunk, "utf-8") : chunk.byteLength;
						wireBytes += size;
						if (wireBytes > pdfLimit) {
							callback(new Error(`Response exceeded maximum allowed size of ${pdfLimit} bytes.`));
							return;
						}
						callback(null, chunk);
					},
				});
				activeStreams.push(wireCounter);
				wireCounter.on("error", (err) => fail(err));
				outputStream = outputStream.pipe(wireCounter);
				for (const transform of decompressors) {
					activeStreams.push(transform);
					transform.on("error", (err) => fail(err));
					outputStream = outputStream.pipe(transform);
				}
			}

			const chunks: Uint8Array[] = [];
			let totalBytes = 0;
			let detectedPdf = headerSaysPdf;
			let checkedMagic = headerSaysPdf || !headerAllowsPdfMagic;

			outputStream.on("data", (chunk: Buffer | Uint8Array | string) => {
				if (settled) return;
				const bytes =
					typeof chunk === "string"
						? Buffer.from(chunk, "utf-8")
						: new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
				totalBytes += bytes.byteLength;
				chunks.push(bytes);

				if (!checkedMagic && totalBytes >= PDF_MAGIC.length) {
					detectedPdf = chunksStartWithPdfMagic(chunks);
					checkedMagic = true;
				}

				const activeLimit = detectedPdf || !checkedMagic ? pdfLimit : nonPdfLimit;
				if (totalBytes > activeLimit) {
					fail(new Error(`Response body exceeded maximum allowed size of ${activeLimit} bytes.`));
				}
			});

			outputStream.on("end", () => {
				if (settled) return;
				const merged = Buffer.concat(chunks);
				const body = new Uint8Array(merged.buffer, merged.byteOffset, merged.byteLength);
				if (!checkedMagic) {
					detectedPdf = startsWithPdfMagic(body);
				}
				const finalLimit = detectedPdf ? pdfLimit : nonPdfLimit;
				if (body.byteLength > finalLimit) {
					fail(new Error(`Response body exceeded maximum allowed size of ${finalLimit} bytes.`));
					return;
				}
				succeed({
					status,
					headers: resHeaders,
					contentType,
					body,
				});
			});
		});

		if (bodyBuffer !== undefined) {
			req.end(bodyBuffer);
		} else {
			req.end();
		}
	});
}

/**
 * Performs an SSRF-safe HTTP/HTTPS request with DNS validation and IP pinning on every hop,
 * manual redirect handling, timeout + AbortSignal cancellation, gzip/deflate/br decompression,
 * and strict upfront + streaming byte limits (elevated for PDF responses by default).
 */
export async function safeFetch(rawUrl: string, options: SafeFetchOptions = {}): Promise<SafeFetchResponse> {
	const timeoutMs = options.timeoutMs ?? DEFAULT_FETCH_TIMEOUT_MS;
	const maxRedirects = options.maxRedirects ?? DEFAULT_MAX_REDIRECTS;
	const pdfLimit = options.maxBytes ?? DEFAULT_PDF_MAX_BYTES;
	const nonPdfLimit =
		options.nonPdfMaxBytes !== undefined
			? Math.min(pdfLimit, options.nonPdfMaxBytes)
			: options.maxBytes !== undefined
				? options.maxBytes
				: DEFAULT_MAX_BYTES;

	const timeoutSignal = AbortSignal.timeout(timeoutMs);
	const combinedSignal = options.signal ? AbortSignal.any([options.signal, timeoutSignal]) : timeoutSignal;

	let currentUrl = validateUrl(rawUrl);
	let currentMethod: "GET" | "POST" = options.method ?? "GET";
	let currentHeaders = normalizeOutgoingHeaders(options.headers);
	let currentBody: Buffer | undefined =
		options.body === undefined
			? undefined
			: typeof options.body === "string"
				? Buffer.from(options.body, "utf-8")
				: Buffer.from(options.body.buffer, options.body.byteOffset, options.body.byteLength);

	try {
		for (let redirectCount = 0; ; redirectCount++) {
			combinedSignal.throwIfAborted();
			currentUrl = validateUrl(currentUrl.toString());
			const validatedAddresses = await resolveAndValidateAddresses(currentUrl, combinedSignal);
			combinedSignal.throwIfAborted();

			const hop = await executeHop(
				currentUrl,
				validatedAddresses,
				currentMethod,
				currentHeaders,
				currentBody,
				nonPdfLimit,
				pdfLimit,
				combinedSignal,
			);

			if (hop.redirectLocation !== undefined) {
				if (redirectCount >= maxRedirects) {
					throw new Error(`Too many redirects (exceeded maximum of ${maxRedirects}).`);
				}
				let nextUrl: URL;
				try {
					nextUrl = new URL(hop.redirectLocation, currentUrl);
				} catch {
					throw new Error(`Invalid redirect Location header: ${hop.redirectLocation}`);
				}
				nextUrl = validateUrl(nextUrl.toString());

				if (nextUrl.origin !== currentUrl.origin) {
					const nextHeaders: Record<string, string> = {};
					for (const [key, value] of Object.entries(currentHeaders)) {
						if (!CROSS_ORIGIN_STRIPPED_HEADERS.has(key.toLowerCase())) {
							nextHeaders[key] = value;
						}
					}
					currentHeaders = nextHeaders;
				}

				if (hop.status === 303 || ((hop.status === 301 || hop.status === 302) && currentMethod === "POST")) {
					currentMethod = "GET";
					currentBody = undefined;
					delete currentHeaders["content-length"];
					delete currentHeaders["content-type"];
				}

				currentUrl = nextUrl;
				continue;
			}

			return {
				url: currentUrl.toString(),
				status: hop.status,
				contentType: hop.contentType,
				headers: hop.headers,
				body: hop.body ?? new Uint8Array(0),
			};
		}
	} catch (error) {
		if (options.signal?.aborted || timeoutSignal.aborted) {
			throw mapAbortError(error, options.signal, timeoutSignal, timeoutMs);
		}
		throw error;
	}
}
