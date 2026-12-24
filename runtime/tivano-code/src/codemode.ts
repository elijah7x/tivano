// Pi's codemode tool, on by default: the model writes a JavaScript script that calls the session's
// tools (docs/architecture/tivano-code-runtime.md, "Codemode"). Every nested call passes the Tivano
// gate like a direct call; the script itself reaches nothing but those tools.

import { createCodemodeExtension, type ExtensionFactory } from "@earendil-works/pi-coding-agent";
// Bun embeds a .wasm import in the compiled executable; it evaluates to a readable path.
import quickjsWasmPath from "quickjs-wasi/quickjs.wasm";
// Not exported by the package: only Pi's own Bun entry calls it. It has to be the same module instance
// the codemode tool reads the path from (`codemode_nested_calls` fails if a Pi upgrade moves it).
import { setEmbeddedQuickJSWasmPath } from "../node_modules/@earendil-works/pi-coding-agent/dist/config.js";

export const CODEMODE_TOOL = "codemode";

/** Points the model at Pi's docs folder, which the app does not ship. */
const DOCS_REFERENCE = /\nWhen a script does not work as described: [^\n]*$/;

setEmbeddedQuickJSWasmPath(quickjsWasmPath);

/**
 * The codemode extension without its `models` globals: those call providers directly, past the gate
 * and the Hydra budget.
 */
export function createTivanoCodemodeExtension(): ExtensionFactory {
	const codemode = createCodemodeExtension({ models: false });
	return (pi) => {
		const registerTool = ((tool: Parameters<typeof pi.registerTool>[0]) =>
			pi.registerTool({ ...tool, description: tool.description.replace(DOCS_REFERENCE, "") })) as typeof pi.registerTool;
		return codemode(Object.create(pi, { registerTool: { value: registerTool } }) as typeof pi);
	};
}
