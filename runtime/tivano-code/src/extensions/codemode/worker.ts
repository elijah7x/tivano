// The worker that runs one codemode script (QuickJS in WebAssembly). In a compiled Bun binary Pi
// starts it by this exact path (`resolveCodemodeWorkerSpecifier` in pi-coding-agent's config.js),
// so the file must stay here and be an entrypoint of the build.
import "@earendil-works/pi-codemode/worker";
