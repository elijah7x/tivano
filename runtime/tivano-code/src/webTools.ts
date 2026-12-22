// Headless `web_fetch` (HTML-to-Markdown + pure-JS PDF extraction via unpdf + SSRF safety)
// and `web_search` (zero-key DuckDuckGo HTML/Lite + pluggable WebSearchProvider hook).

import {
	DEFAULT_MAX_BYTES,
	DEFAULT_MAX_LINES,
	type ExtensionAPI,
	formatSize,
	truncateHead,
} from "@earendil-works/pi-coding-agent";
import { NodeHtmlMarkdown } from "node-html-markdown";
import { parse as parseHtml } from "node-html-parser";
import { Type } from "typebox";
import { definePDFJSModule, getDocumentProxy } from "unpdf";
import {
	DEFAULT_FETCH_TIMEOUT_MS,
	DEFAULT_MAX_BYTES as DEFAULT_NON_PDF_FETCH_BYTES,
	DEFAULT_PDF_MAX_BYTES,
	safeFetch,
	startsWithPdfMagic,
} from "./webSafety.ts";

export interface WebSearchResult {
	title: string;
	url: string;
	snippet: string;
}

export interface WebSearchProvider {
	id: string;
	search(query: string, opts: { maxResults: number; signal?: AbortSignal }): Promise<WebSearchResult[]>;
}

const DEFAULT_DDG_HTML_URL = "https://html.duckduckgo.com/html/";
const DEFAULT_DDG_LITE_URL = "https://lite.duckduckgo.com/lite/";
const SEARCH_USER_AGENT =
	"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";

const BOT_BLOCK_STATUSES = new Set([202, 403, 429]);
const BOT_ANOMALY_PATTERNS = [
	/anomaly-modal/i,
	/anomaly\.js/i,
	/unfortunately,\s*bots use duckduckgo too/i,
	/please complete the following challenge/i,
	/verify you are human/i,
	/detected unusual traffic/i,
	/challenges\.cloudflare\.com/i,
	/\bg-recaptcha\b/i,
	/\bh-captcha\b/i,
	/\bcf-turnstile\b/i,
];

const MAX_PDF_PAGES = 100;
const MAX_PDF_EXTRACTED_CHARS = 512 * 1024;
const DEFAULT_PDF_EXTRACT_TIMEOUT_MS = 15_000;

let pdfjsConfigured = false;

function ensurePdfJsConfigured(): void {
	if (pdfjsConfigured) return;
	// Static import target so `bun build --compile` bundles `unpdf/pdfjs` into the single binary.
	definePDFJSModule(() => import("unpdf/pdfjs"));
	pdfjsConfigured = true;
}

function pdfAbortError(callerSignal: AbortSignal | undefined, timeoutSignal: AbortSignal): Error {
	if (callerSignal?.aborted) return new Error("Operation aborted");
	if (timeoutSignal.aborted) {
		return new Error(`PDF text extraction timed out after ${DEFAULT_PDF_EXTRACT_TIMEOUT_MS}ms`);
	}
	return new Error("PDF text extraction cancelled");
}

async function racePdfStep<T>(
	promise: Promise<T>,
	signal: AbortSignal,
	callerSignal: AbortSignal | undefined,
	timeoutSignal: AbortSignal,
): Promise<T> {
	if (signal.aborted) throw pdfAbortError(callerSignal, timeoutSignal);
	let onAbort: (() => void) | undefined;
	try {
		const abortPromise = new Promise<never>((_, reject) => {
			onAbort = () => reject(pdfAbortError(callerSignal, timeoutSignal));
			signal.addEventListener("abort", onAbort, { once: true });
		});
		return await Promise.race([promise, abortPromise]);
	} finally {
		if (onAbort) signal.removeEventListener("abort", onAbort);
	}
}

async function extractPdfText(bytes: Uint8Array, callerSignal?: AbortSignal): Promise<string> {
	ensurePdfJsConfigured();
	const timeoutSignal = AbortSignal.timeout(DEFAULT_PDF_EXTRACT_TIMEOUT_MS);
	const signal = callerSignal ? AbortSignal.any([callerSignal, timeoutSignal]) : timeoutSignal;
	if (signal.aborted) throw pdfAbortError(callerSignal, timeoutSignal);

	const pdfPromise = getDocumentProxy(new Uint8Array(bytes));
	let pdf: Awaited<ReturnType<typeof getDocumentProxy>>;
	try {
		pdf = await racePdfStep(pdfPromise, signal, callerSignal, timeoutSignal);
	} catch (error) {
		// If the load resolved after abort/timeout, clean up its loading task quietly.
		void pdfPromise.then((doc) => doc.loadingTask?.destroy?.()).catch(() => {});
		throw error;
	}

	try {
		const totalPages = pdf.numPages;
		if (!Number.isInteger(totalPages) || totalPages <= 0) {
			return "(PDF contains no extractable text)";
		}
		const maxPages = Math.min(totalPages, MAX_PDF_PAGES);
		const sections: string[] = [];
		let totalChars = 0;
		let stoppedEarlyReason: string | null = null;

		for (let pageNumber = 1; pageNumber <= maxPages; pageNumber++) {
			if (signal.aborted) throw pdfAbortError(callerSignal, timeoutSignal);
			const page = await racePdfStep(pdf.getPage(pageNumber), signal, callerSignal, timeoutSignal);
			const content = await racePdfStep(page.getTextContent(), signal, callerSignal, timeoutSignal);
			const pageText = content.items
				.filter((item): item is { str: string; hasEOL?: boolean } => "str" in item && typeof item.str === "string")
				.map((item) => item.str + (item.hasEOL ? "\n" : ""))
				.join("")
				.trim();
			const section = `--- Page ${pageNumber} ---\n${pageText}`;
			if (totalChars + section.length > MAX_PDF_EXTRACTED_CHARS) {
				const remaining = Math.max(0, MAX_PDF_EXTRACTED_CHARS - totalChars);
				if (remaining > 0) sections.push(section.slice(0, remaining));
				stoppedEarlyReason = `Stopped at page ${pageNumber} of ${totalPages}; PDF extraction size limit reached.`;
				break;
			}
			sections.push(section);
			totalChars += section.length + 2;
		}

		if (!stoppedEarlyReason && totalPages > maxPages) {
			stoppedEarlyReason = `Stopped after ${maxPages} of ${totalPages} pages; PDF page limit reached.`;
		}
		if (sections.length === 0) {
			return "(PDF contains no extractable text)";
		}
		const joined = sections.join("\n\n").trim();
		return stoppedEarlyReason ? `${joined}\n\n[${stoppedEarlyReason}]` : joined;
	} finally {
		await pdf.loadingTask?.destroy?.().catch(() => {});
	}
}

function htmlToMarkdown(html: string): string {
	const root = parseHtml(html, { comment: false });
	const rawTitle = root.querySelector("title")?.text.replace(/\s+/g, " ").trim() ?? "";

	root.querySelector("head")?.remove();
	for (const element of root.querySelectorAll("script, style, noscript, svg, iframe, nav, footer")) {
		element.remove();
	}

	const main = root.querySelector("main");
	const article = root.querySelector("article");
	const body = root.querySelector("body");
	let target = root;
	if (main && main.text.replace(/\s+/g, " ").trim().length > 200) {
		target = main;
	} else if (article && article.text.replace(/\s+/g, " ").trim().length > 200) {
		target = article;
	} else if (body) {
		target = body;
	}

	const markdown = NodeHtmlMarkdown.translate(target.innerHTML).trim();
	if (rawTitle.length > 0) {
		const firstLine = markdown.split("\n", 1)[0]?.trim() ?? "";
		if (firstLine === `# ${rawTitle}`) {
			return markdown;
		}
		return markdown.length > 0 ? `# ${rawTitle}\n\n${markdown}` : `# ${rawTitle}`;
	}
	return markdown;
}

function hasNullBytes(bytes: Uint8Array): boolean {
	const sampleLength = Math.min(bytes.byteLength, 1024);
	for (let i = 0; i < sampleLength; i++) {
		if (bytes[i] === 0) return true;
	}
	return false;
}

function sliceUtf8Bytes(text: string, maxBytes: number): string {
	const buf = Buffer.from(text, "utf-8");
	if (buf.byteLength <= maxBytes) return text;
	let end = maxBytes;
	// Back up over UTF-8 continuation bytes (10xxxxxx) so we do not split a multi-byte scalar.
	while (end > 0 && (buf[end]! & 0xc0) === 0x80) {
		end--;
	}
	return buf.subarray(0, end).toString("utf-8");
}

function clampMaxResults(value: number | undefined): number {
	if (typeof value !== "number" || !Number.isFinite(value)) return 5;
	return Math.max(1, Math.min(10, Math.floor(value)));
}

function unwrapDuckDuckGoUrl(rawHref: string): string | null {
	const trimmed = rawHref.trim();
	if (trimmed.length === 0) return null;
	let parsed: URL;
	try {
		parsed = new URL(trimmed, "https://duckduckgo.com");
	} catch {
		return null;
	}
	const uddg = parsed.searchParams.get("uddg");
	if (uddg) {
		try {
			const unwrapped = new URL(uddg);
			if (unwrapped.protocol === "http:" || unwrapped.protocol === "https:") {
				return unwrapped.toString();
			}
		} catch {
			return null;
		}
		return null;
	}
	if ((trimmed.startsWith("http://") || trimmed.startsWith("https://")) && (parsed.protocol === "http:" || parsed.protocol === "https:")) {
		return parsed.toString();
	}
	return null;
}

function assertNotBotChallenge(status: number, html: string): void {
	if (BOT_BLOCK_STATUSES.has(status)) {
		throw new Error(
			`Web search was blocked or rate-limited by the search provider (HTTP ${status}). Automatic CAPTCHA/bot bypass is not supported.`,
		);
	}
	for (const pattern of BOT_ANOMALY_PATTERNS) {
		if (pattern.test(html)) {
			throw new Error(
				"Web search returned a bot-detection or CAPTCHA challenge page. Automatic bypass is not supported.",
			);
		}
	}
}

function parseDuckDuckGoHtmlResults(html: string, maxResults: number): WebSearchResult[] {
	const root = parseHtml(html, { comment: false });
	const results: WebSearchResult[] = [];
	const seenUrls = new Set<string>();

	for (const item of root.querySelectorAll(".result")) {
		if (results.length >= maxResults) break;
		if (item.classList.contains("result--ad")) continue;

		const anchor = item.querySelector(".result__a");
		if (!anchor) continue;
		const url = unwrapDuckDuckGoUrl(anchor.getAttribute("href") ?? "");
		if (!url || seenUrls.has(url)) continue;
		const title = anchor.text.replace(/\s+/g, " ").trim();
		if (title.length === 0) continue;

		const snippet = item.querySelector(".result__snippet")?.text.replace(/\s+/g, " ").trim() ?? "";
		seenUrls.add(url);
		results.push({ title, url, snippet });
	}

	return results;
}

function parseDuckDuckGoLiteResults(html: string, maxResults: number): WebSearchResult[] {
	const root = parseHtml(html, { comment: false });
	const results: WebSearchResult[] = [];
	const seenUrls = new Set<string>();

	const links = root.querySelectorAll("a.result-link");
	const snippets = root.querySelectorAll(".result-snippet");

	for (let i = 0; i < links.length && results.length < maxResults; i++) {
		const anchor = links[i]!;
		if (anchor.closest(".result-sponsored")) continue;
		const url = unwrapDuckDuckGoUrl(anchor.getAttribute("href") ?? "");
		if (!url || seenUrls.has(url)) continue;
		const title = anchor.text.replace(/\s+/g, " ").trim();
		if (title.length === 0) continue;

		const snippet = snippets[i]?.text.replace(/\s+/g, " ").trim() ?? "";
		seenUrls.add(url);
		results.push({ title, url, snippet });
	}

	return results;
}

async function queryDuckDuckGoEndpoint(
	endpointUrl: string,
	query: string,
	signal?: AbortSignal,
): Promise<{ status: number; html: string }> {
	const body = new URLSearchParams({ q: query }).toString();
	const res = await safeFetch(endpointUrl, {
		method: "POST",
		headers: {
			"content-type": "application/x-www-form-urlencoded",
			accept: "text/html,application/xhtml+xml",
			"accept-language": "en-US,en;q=0.9",
			"user-agent": SEARCH_USER_AGENT,
		},
		body,
		maxBytes: DEFAULT_NON_PDF_FETCH_BYTES,
		timeoutMs: DEFAULT_FETCH_TIMEOUT_MS,
		signal,
	});
	const html = new TextDecoder("utf-8").decode(res.body);
	assertNotBotChallenge(res.status, html);
	return { status: res.status, html };
}

export const duckDuckGoProvider: WebSearchProvider = {
	id: "duckduckgo",
	async search(query, opts) {
		const maxResults = clampMaxResults(opts.maxResults);
		const customUrl = process.env.TIVANO_WEB_SEARCH_URL?.trim();
		const primaryUrl = customUrl && customUrl.length > 0 ? customUrl : DEFAULT_DDG_HTML_URL;

		const primary = await queryDuckDuckGoEndpoint(primaryUrl, query, opts.signal);
		if (primary.status === 200) {
			const parsed = parseDuckDuckGoHtmlResults(primary.html, maxResults);
			if (parsed.length > 0 || customUrl) {
				return parsed;
			}
		} else if (customUrl) {
			throw new Error(`Web search endpoint returned HTTP ${primary.status}.`);
		}

		// Fallback to DuckDuckGo Lite only when TIVANO_WEB_SEARCH_URL is unset and primary returned non-200 or empty.
		const fallback = await queryDuckDuckGoEndpoint(DEFAULT_DDG_LITE_URL, query, opts.signal);
		if (fallback.status !== 200) {
			throw new Error(`Web search failed (HTTP ${fallback.status}).`);
		}
		const liteResults = parseDuckDuckGoLiteResults(fallback.html, maxResults);
		return liteResults.length > 0 ? liteResults : parseDuckDuckGoHtmlResults(fallback.html, maxResults);
	},
};

const webFetchSchema = Type.Object({
	url: Type.String({ description: "HTTP or HTTPS URL to fetch" }),
	maxLength: Type.Optional(Type.Number({ description: "Optional maximum character count to return" })),
});

const webSearchSchema = Type.Object({
	query: Type.String({ description: "Search query" }),
	maxResults: Type.Optional(Type.Number({ description: "Maximum results to return (1-10, default 5)" })),
});

/** Registers headless `web_fetch` and `web_search` tools on the Tivano Code extension. */
export function registerWebTools(pi: ExtensionAPI, options?: { searchProvider?: WebSearchProvider }): void {
	const provider = options?.searchProvider ?? duckDuckGoProvider;

	pi.registerTool({
		name: "web_fetch",
		label: "Web fetch",
		description:
			"Fetch a public HTTP or HTTPS URL headlessly and return clean text. Converts HTML pages to Markdown, extracts page-delimited text from PDFs, and returns plain text, Markdown, JSON, or XML directly.",
		promptSnippet: "Fetch an HTTP/HTTPS URL as Markdown, extracted PDF text, or plain text",
		parameters: webFetchSchema,
		async execute(_toolCallId, params, signal) {
			const res = await safeFetch(params.url, {
				maxBytes: DEFAULT_PDF_MAX_BYTES,
				nonPdfMaxBytes: DEFAULT_NON_PDF_FETCH_BYTES,
				timeoutMs: DEFAULT_FETCH_TIMEOUT_MS,
				signal,
			});

			if (res.status < 200 || res.status >= 300) {
				throw new Error(`HTTP ${res.status} fetching ${res.url}`);
			}

			const mime = res.contentType.split(";")[0]?.trim().toLowerCase() ?? "";
			let kind: "html" | "pdf" | "text";
			let extracted: string;

			if (mime === "application/pdf" || res.contentType.toLowerCase().includes("application/pdf") || startsWithPdfMagic(res.body)) {
				kind = "pdf";
				extracted = await extractPdfText(res.body, signal);
			} else if (mime === "text/html" || mime === "application/xhtml+xml") {
				kind = "html";
				const html = new TextDecoder("utf-8").decode(res.body);
				extracted = htmlToMarkdown(html);
			} else if (
				mime.startsWith("text/") ||
				mime === "application/json" ||
				mime === "application/xml" ||
				mime.endsWith("+json") ||
				mime.endsWith("+xml") ||
				(mime === "" && !hasNullBytes(res.body))
			) {
				kind = "text";
				let decoded = new TextDecoder("utf-8").decode(res.body);
				if ((mime === "application/json" || mime.endsWith("+json")) && decoded.length <= 200_000) {
					try {
						decoded = JSON.stringify(JSON.parse(decoded), null, 2);
					} catch {
						// Keep raw text when body is not valid JSON.
					}
				}
				extracted = decoded;
			} else {
				throw new Error(`Unsupported content type for web_fetch: ${mime || "application/octet-stream"}`);
			}

			let text = extracted;
			if (typeof params.maxLength === "number" && Number.isFinite(params.maxLength) && params.maxLength > 0) {
				const maxLength = Math.floor(params.maxLength);
				if (text.length > maxLength) {
					text = text.slice(0, maxLength);
				}
			}

			const truncation = truncateHead(text, {
				maxLines: DEFAULT_MAX_LINES,
				maxBytes: DEFAULT_MAX_BYTES,
			});
			if (truncation.firstLineExceedsLimit) {
				text = `${sliceUtf8Bytes(text, DEFAULT_MAX_BYTES)}\n\n[Truncated to ${formatSize(DEFAULT_MAX_BYTES)} limit.]`;
			} else if (truncation.truncated) {
				const reason =
					truncation.truncatedBy === "lines"
						? `${DEFAULT_MAX_LINES} lines`
						: `${formatSize(DEFAULT_MAX_BYTES)} limit`;
				text = `${truncation.content}\n\n[Content truncated at ${reason}.]`;
			} else {
				text = truncation.content;
			}

			return {
				content: [{ type: "text" as const, text }],
				details: {
					url: res.url,
					status: res.status,
					contentType: res.contentType,
					kind,
				},
			};
		},
	});

	pi.registerTool({
		name: "web_search",
		label: "Web search",
		description:
			"Search the web for up-to-date information and return numbered Markdown results with titles, URLs, and snippets.",
		promptSnippet: "Search the web and return titles, URLs, and snippets",
		parameters: webSearchSchema,
		async execute(_toolCallId, params, signal) {
			const query = params.query.trim();
			if (query.length === 0) {
				throw new Error("web_search requires a non-empty query.");
			}
			const maxResults = clampMaxResults(params.maxResults);
			const results = await provider.search(query, { maxResults, signal });

			const text =
				results.length === 0
					? `No search results found for "${query}".`
					: results
							.map((result, index) => {
								const lines = [`${index + 1}. **${result.title}**`, `   ${result.url}`];
								if (result.snippet.length > 0) {
									lines.push(`   ${result.snippet}`);
								}
								return lines.join("\n");
							})
							.join("\n\n");

			return {
				content: [{ type: "text" as const, text }],
				details: {
					provider: provider.id,
					query,
					results,
				},
			};
		},
	});
}
