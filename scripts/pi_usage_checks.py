#!/usr/bin/env python3
"""Offline guard: Pi usage snapshots stay opt-in, bounded and read-only where required.

The Pi usage helper is embedded into Pi's gate extension (`PiUsageExtension` ->
`PiCLI.extensionSource`) and runs inside the user's `pi --mode rpc` process. These
checks extract that helper, parse the composed extension, and run the helper in a
Node ESM harness with real `node:fs`/`node:crypto`/`node:os`/`node:path` and a
stubbed `globalThis.fetch`. Every file path and Turna directory is a temp
directory; no real network, Keychain, `~/.pi` or Turna data is touched.
"""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROVIDERS = 'Tivano/Services/Providers/'

PROBLEM_STRINGS = (
    'Usage authentication failed. Re-sign in or run a turn to refresh credentials.',
    'Usage check is temporarily rate-limited.',
    'Usage is temporarily unavailable.',
    'No usage windows were reported for this account.',
)

HELPER_MARKERS = (
    'function registerTivanoUsage(pi)',
    'TIVANO_PI_USAGE_CACHE',
    'TIVANO_PI_USAGE_TURNA_DIR',
    'const MAX_RESPONSE_BYTES = 65536;',
    'const TURNA_MAX_AGE_MS = 10 * 60 * 1000;',
    'tivano-usage.v1',
    'tivano-usage-refresh',
    'splitBrainAutoPausedProviders',
    'providerAccountID',
    'partialError',
    'quarantined',
    'ChatGPT-Account-Id',
    'x-codex-primary-used-percent',
    'anthropic-ratelimit-unified-5h-utilization',
    'https://generativelanguage.googleapis.com/v1alpha:getUsagePerUserQuota',
    'https://chatgpt.com/backend-api/wham/usage',
    'https://api.anthropic.com/api/oauth/usage',
    'https://api.deepseek.com/user/balance',
    'https://openrouter.ai/api/v1/credits',
    '"/api/monitor/usage/quota/limit"',
    'title: "Monthly limit"',
    'planName: "AI Ultra"',
    '"Coding Plan "',
    *PROBLEM_STRINGS,
)

RUNTIME_USAGE_MARKERS = (
    'TIVANO_PI_USAGE',
    'registerTivanoUsage',
    'tivano-usage',
    'getUsagePerUserQuota',
    'wham/usage',
    'api/oauth/usage',
    'api/monitor/usage',
    'api.deepseek.com/user/balance',
    'openrouter.ai/api/v1/credits',
    'x-codex-primary-used-percent',
    'x-codex-plan-type',
    'anthropic-ratelimit-unified',
    'PiUsageExtension',
)


class Failure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Failure(message)


def read_source(relative):
    path = ROOT / relative
    require(path.is_file(), f'{relative}: file not found; update the check')
    return path.read_text(encoding='utf-8')


def extract_swift_raw_string(text, marker, relative):
    index = text.find(marker)
    require(index >= 0, f'{relative}: marker {marker!r} not found; update the check')
    require(text.find(marker, index + 1) < 0, f'{relative}: marker {marker!r} appears more than once; update the check')
    start = index + len(marker)
    require(start < len(text) and text[start] == '\n', f'{relative}: expected newline after {marker!r}')
    start += 1
    end = text.find('"""#', start)
    require(end >= 0, f'{relative}: closing """# for {marker!r} not found')
    raw = text[start:end]
    lines = raw.split('\n')
    require(len(lines) >= 2, f'{relative}: raw string {marker!r} is unexpectedly short')
    closing_indent = lines[-1]
    require(closing_indent.strip() == '', f'{relative}: closing delimiter for {marker!r} is not indented with whitespace')
    dedented = []
    for line in lines[:-1]:
        if line.startswith(closing_indent):
            dedented.append(line[len(closing_indent):])
        elif line.strip() == '':
            dedented.append('')
        else:
            raise Failure(f'{relative}: line indentation mismatch in {marker!r}: {line!r}')
    return '\n'.join(dedented) + '\n'


def swift_function_body(text, signature, relative):
    start = text.find(signature)
    require(start >= 0, f'{relative}: {signature!r} not found; update the check')
    brace = text.find('{', start)
    require(brace >= 0, f'{relative}: opening brace for {signature!r} not found')
    depth = 0
    in_string = False
    in_line_comment = False
    index = brace
    while index < len(text):
        char = text[index]
        if in_line_comment:
            if char == '\n':
                in_line_comment = False
            index += 1
            continue
        if in_string:
            if char == '\\':
                index += 2
                continue
            if char == '"':
                in_string = False
            index += 1
            continue
        if char == '/' and index + 1 < len(text) and text[index + 1] == '/':
            in_line_comment = True
            index += 2
            continue
        if char == '"':
            in_string = True
            index += 1
            continue
        if char == '{':
            depth += 1
        elif char == '}':
            depth -= 1
            if depth == 0:
                return text[brace:index + 1]
        index += 1
    raise Failure(f'{relative}: unbalanced braces for {signature!r}')


def static_checks():
    usage_relative = PROVIDERS + 'PiUsageExtension.swift'
    cli_relative = PROVIDERS + 'PiCLI.swift'
    usage_source = read_source(usage_relative)
    helper_source = extract_swift_raw_string(
        usage_source,
        'static let extensionHelperSource: String = #"""',
        usage_relative,
    )
    for marker in HELPER_MARKERS:
        require(marker in helper_source, f'{usage_relative}: helper marker {marker!r} not found; update the check')
    require(re.search(r'\bsetInterval\b', helper_source) is None,
            f'{usage_relative}: extensionHelperSource must not call setInterval')
    for forbidden in ('Atomics.wait', 'SharedArrayBuffer', 'sleepSyncMs', 'withCacheWriteLock',
                      '.write.lock', 'setInterval'):
        require(forbidden not in helper_source,
                f'{usage_relative}: extensionHelperSource must not contain {forbidden!r}')
    require(re.search(r'\bLOCK_RECHECK_DELAYS_MS\s*=\s*\[\s*300\s*,\s*1000\s*,\s*2500\s*,\s*5000\s*\]', helper_source),
            f'{usage_relative}: LOCK_RECHECK_DELAYS_MS must be [300, 1000, 2500, 5000]')

    cli_source = read_source(cli_relative)
    extension_source = extract_swift_raw_string(
        cli_source,
        'static let extensionSource: String = #"""',
        cli_relative,
    )
    interpolation = '\\#(PiUsageExtension.extensionHelperSource)'
    require(extension_source.count(interpolation) == 1,
            f'{cli_relative}: extensionSource must interpolate PiUsageExtension.extensionHelperSource exactly once')
    composed = extension_source.replace(interpolation, helper_source)
    typebox_import = 'import { Type } from "typebox";'
    require(composed.count('from "typebox"') == 1,
            f'{cli_relative}: extensionSource must have a single typebox import to stub')
    require(composed.count(typebox_import) == 1,
            f'{cli_relative}: expected the typebox import {typebox_import!r} exactly once; update the check')
    require(composed.count('registerTivanoUsage(pi);') == 1,
            f'{cli_relative}: extensionSource must call registerTivanoUsage(pi) exactly once')
    composed_js = composed.replace(typebox_import, 'const Type = { Unsafe: (value) => value };')

    rpc_source = read_source(PROVIDERS + 'PiRPCSession.swift')
    extension_ui = swift_function_body(rpc_source, 'private func handleExtensionUI(', PROVIDERS + 'PiRPCSession.swift')
    set_status_index = extension_ui.find('if method == "setStatus"')
    guard_id_index = extension_ui.find('guard let id = message["id"]?.string ?? message["requestId"]?.string else { return }')
    require(set_status_index >= 0, 'PiRPCSession.handleExtensionUI no longer handles setStatus')
    require(guard_id_index >= 0, 'PiRPCSession.handleExtensionUI no longer requires an id after setStatus')
    require(set_status_index < guard_id_index,
            'PiRPCSession.handleExtensionUI must handle setStatus before requiring an id')

    external_relative = PROVIDERS + 'ExternalPiSession.swift'
    external_source = read_source(external_relative)
    require(re.search(r'\bclass\s+ExternalPiSession\s*:\s*PiSession\b', external_source),
            f'{external_relative}: ExternalPiSession must subclass PiSession')
    prepare_launch = swift_function_body(external_source, 'override func prepareLaunch()', external_relative)
    require(re.search(r'if\s+!CaptureRun\.isEnabled\s*&&\s*!configuration\.isEphemeral\s*\{[^}]*TIVANO_PI_USAGE_CACHE',
                      prepare_launch, re.S),
            f'{external_relative}: TIVANO_PI_USAGE_CACHE must be gated by !CaptureRun.isEnabled && !configuration.isEphemeral')
    unmatched = swift_function_body(external_source, 'override func handleUnmatchedResponse(', external_relative)
    require(re.search(r'if\s+id\.hasPrefix\("tivano-usage-refresh-"\)\s*\{\s*return\s*\}', unmatched),
            f'{external_relative}: handleUnmatchedResponse must ignore tivano-usage-refresh- responses')
    require(re.search(r'\.tokenSpend\(\s*TokenSpend\(\s*provider:\s*\.pi\b', external_source, re.S),
            f'{external_relative}: must emit .tokenSpend(provider: .pi)')
    require('.sessionCost(' in external_source, f'{external_relative}: must emit .sessionCost')
    require('.usageLimit(' in external_source, f'{external_relative}: must emit .usageLimit')
    require('PiUsageSnapshot.statusKey' in external_source, f'{external_relative}: must handle PiUsageSnapshot.statusKey')

    pi_session = read_source(PROVIDERS + 'PiSession.swift')
    require(re.search(r'\bclass\s+PiSession\s*:\s*PiRPCSession\b', pi_session),
            'PiSession.swift: PiSession must subclass PiRPCSession')
    require('TIVANO_PI_USAGE_CACHE' not in pi_session,
            'PiSession.swift: PiSession must not enable TIVANO_PI_USAGE_CACHE; ExternalPiSession gates it')

    provider_session = read_source(PROVIDERS + 'ProviderSession.swift')
    for marker in ('case tokenSpend(TokenSpend)', 'case piUsage(PiUsageSnapshot?)',
                   'case sessionCost(Double)', 'case usageLimit(resetsAt: Date?)'):
        require(marker in provider_session, f'ProviderSession.swift: missing {marker!r}')

    runtime_source = read_source('Tivano/App/Runtime/ThreadRuntime.swift')
    require(re.search(r'case\s+\.pi:\s*ExternalPiSession\(\s*configuration:\s*configuration\s*\)', runtime_source),
            'ThreadRuntime.swift: .pi must instantiate ExternalPiSession')
    refresh_pi = swift_function_body(runtime_source, 'func refreshPiUsage()', 'ThreadRuntime.swift')
    require(re.search(r'session\s+as\?\s+ExternalPiSession', refresh_pi),
            'ThreadRuntime.swift: refreshPiUsage() must route to ExternalPiSession')
    require('requestUsageRefresh()' in refresh_pi,
            'ThreadRuntime.swift: refreshPiUsage() must call requestUsageRefresh()')
    require(re.search(r'private\(set\)\s+var\s+piUsage:\s*PiUsageSnapshot\?', runtime_source),
            'ThreadRuntime.swift: missing piUsage snapshot property')

    ephemeral_source = read_source('Tivano/App/Control/EphemeralAgentRunner.swift')
    require('TIVANO_PI_USAGE_CACHE' not in ephemeral_source,
            'EphemeralAgentRunner.swift: ephemeral runs must not enable TIVANO_PI_USAGE_CACHE')
    require('ExternalPiSession' not in ephemeral_source,
            'EphemeralAgentRunner.swift: ephemeral runs must stay on plain PiSession')
    require(re.search(r'case\s+\.pi:\s*PiSession\(\s*configuration:\s*configuration\s*\)', ephemeral_source),
            'EphemeralAgentRunner.swift: .pi must instantiate PiSession')

    usage_panel = read_source('Tivano/App/Views/Usage/UsagePanel.swift')
    for marker in ('PiUsageSectionView(', 'SessionSpendRow(', 'piUsage', 'refreshPiUsage()'):
        require(marker in usage_panel, f'UsagePanel.swift: missing {marker!r}')
    usage_views = read_source('Tivano/App/Views/Usage/UsageViews.swift')
    for marker in ('struct PiUsageSectionView', 'struct SessionSpendRow',
                   'Chrome.localized("%@ tokens")', '"Session usage"'):
        require(marker in usage_views, f'UsageViews.swift: missing {marker!r}')
    composer = read_source('Tivano/App/Views/Composer/ComposerView.swift')
    for marker in ('runtime.piUsage', 'sessionTokenSpendTotal', '"Session usage"'):
        require(marker in composer, f'ComposerView.swift: missing {marker!r}')

    localization = json.loads(read_source('Tivano/Resources/Localizable.xcstrings'))
    strings = localization.get('strings', {})
    keys = ('Session usage', '%@ tokens', 'Monthly limit', *PROBLEM_STRINGS)
    for key in keys:
        entry = strings.get(key)
        require(isinstance(entry, dict), f'Localizable.xcstrings: missing key {key!r}')
        zh = entry.get('localizations', {}).get('zh-Hans')
        require(isinstance(zh, dict), f'Localizable.xcstrings: missing zh-Hans for {key!r}')
        value = zh.get('stringUnit', {}).get('value')
        require(isinstance(value, str) and value.strip(),
                f'Localizable.xcstrings: empty zh-Hans value for {key!r}')

    runtime_root = ROOT / 'runtime/tivano-code'
    require(runtime_root.is_dir(), 'runtime/tivano-code: directory not found')
    for path in sorted(runtime_root.rglob('*')):
        if not path.is_file() or 'node_modules' in path.parts:
            continue
        text = path.read_bytes().decode('utf-8', errors='ignore')
        for marker in RUNTIME_USAGE_MARKERS:
            require(marker not in text,
                    f'{path.relative_to(ROOT)}: runtime/tivano-code must not add vendor usage code ({marker!r})')

    return helper_source, composed_js


DRIVER = r'''
import fs from "node:fs";
import crypto from "node:crypto";
import path from "node:path";
import { registerTivanoUsage } from "./usage.mjs";

const root = process.argv[2];
if (!root) throw new Error("missing work root");
fs.mkdirSync(root, { recursive: true });
const fsCalls = globalThis.__tivanoFsCalls;
if (!Array.isArray(fsCalls)) throw new Error("fs call probe missing");

const ENV_KEYS = [
  "TIVANO_PI_USAGE_CACHE", "TIVANO_PI_USAGE_TURNA_DIR", "PI_CODING_AGENT_DIR",
  "DEEPSEEK_API_KEY", "OPENROUTER_API_KEY", "ZAI_API_KEY", "ZHIPU_API_KEY",
  "BIGMODEL_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY",
];

function resetEnv() {
  for (const key of ENV_KEYS) delete process.env[key];
}

function assert(condition, message) {
  if (!condition) throw new Error("ASSERT: " + message);
}

function assertEqual(actual, expected, message) {
  if (actual !== expected) {
    throw new Error("ASSERT: " + message + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
  }
}

function assertClose(actual, expected, message) {
  if (typeof actual !== "number" || !Number.isFinite(actual) || Math.abs(actual - expected) > 1e-6) {
    throw new Error("ASSERT: " + message + ": expected ~" + expected + ", got " + JSON.stringify(actual));
  }
}

function sha256Hex16(text) {
  return crypto.createHash("sha256").update(String(text)).digest("hex").slice(0, 16);
}

function jsonResponse(body, init = {}) {
  const headers = { "content-type": "application/json", ...(init.headers || {}) };
  const payload = typeof body === "string" ? body : JSON.stringify(body);
  return new Response(payload, { status: init.status ?? 200, headers });
}

function freshCase(name) {
  resetEnv();
  const dir = fs.mkdtempSync(path.join(root, name + "-"));
  const agentDir = path.join(dir, "agent");
  const turnaDir = path.join(dir, "turna");
  const cacheDir = path.join(dir, "cache");
  fs.mkdirSync(agentDir, { recursive: true });
  fs.mkdirSync(turnaDir, { recursive: true });
  fs.mkdirSync(cacheDir, { recursive: true });
  return { dir, agentDir, turnaDir, cacheDir, cachePath: path.join(cacheDir, "usage-cache.json") };
}

function cacheDirectory(c) {
  return c.cachePath.replace(/\.json$/, "");
}

function perKeyCachePath(c, cacheKey) {
  return path.join(cacheDirectory(c), sha256Hex16(cacheKey) + ".json");
}

function perKeyLockPath(c, cacheKey) {
  return path.join(cacheDirectory(c), sha256Hex16(cacheKey) + ".lock");
}

function listCacheFiles(c, suffix) {
  const dir = cacheDirectory(c);
  if (!fs.existsSync(dir)) return [];
  return fs.readdirSync(dir).filter((name) => name.endsWith(suffix)).sort();
}

async function waitFor(predicate, message, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert(predicate(), message);
}

function writeAuth(agentDir, auth) {
  const authPath = path.join(agentDir, "auth.json");
  fs.writeFileSync(authPath, JSON.stringify(auth, null, 2) + "\n");
  return authPath;
}

function makePi() {
  const handlers = new Map();
  const commands = new Map();
  const pi = {
    on(event, handler) {
      if (!handlers.has(event)) handlers.set(event, []);
      handlers.get(event).push(handler);
    },
    registerCommand(name, spec) {
      commands.set(name, spec);
    },
  };
  return { pi, handlers, commands };
}

function makeCtx(model) {
  const statuses = [];
  return {
    model,
    statuses,
    ui: {
      setStatus(key, text) {
        statuses.push({ key, text });
      },
    },
  };
}

function parseStatuses(ctx) {
  return ctx.statuses.map((entry) => {
    assertEqual(entry.key, "tivano-usage.v1", "status key");
    return JSON.parse(entry.text);
  });
}

function lastStatus(ctx) {
  const parsed = parseStatuses(ctx);
  assert(parsed.length > 0, "expected at least one tivano-usage.v1 status");
  return parsed[parsed.length - 1];
}

async function settle() {
  for (let i = 0; i < 8; i++) await new Promise((resolve) => setImmediate(resolve));
  await new Promise((resolve) => setTimeout(resolve, 5));
  for (let i = 0; i < 4; i++) await new Promise((resolve) => setImmediate(resolve));
}

function setup(c, options = {}) {
  resetEnv();
  process.env.PI_CODING_AGENT_DIR = c.agentDir;
  process.env.TIVANO_PI_USAGE_TURNA_DIR = c.turnaDir;
  if (options.cache !== false) process.env.TIVANO_PI_USAGE_CACHE = c.cachePath;
  if (options.auth) writeAuth(c.agentDir, options.auth);
  const fetchState = { calls: [] };
  const impl = options.fetchImpl || (() => jsonResponse({}, { status: 500 }));
  globalThis.fetch = async (url, init = {}) => {
    const call = { url: String(url), init, headers: init.headers || {} };
    fetchState.calls.push(call);
    return impl(call);
  };
  const { pi, handlers, commands } = makePi();
  registerTivanoUsage(pi);
  return { fetchState, handlers, commands, pi };
}

async function fire(h, eventName, args) {
  const list = h.handlers.get(eventName) || [];
  assert(list.length > 0, "no handler registered for " + eventName);
  for (const handler of list) handler(...args);
  await settle();
}

async function fireSessionStart(h, ctx) {
  await fire(h, "session_start", [{}, ctx]);
}

async function fireAgentEnd(h, ctx) {
  await fire(h, "agent_end", [{}, ctx]);
}

async function fireAfterProviderResponse(h, event, ctx) {
  await fire(h, "after_provider_response", [event, ctx]);
}

async function fireSessionShutdown(h, ctx) {
  await fire(h, "session_shutdown", [{}, ctx]);
}

async function fireCommand(h, name, ctx) {
  const spec = h.commands.get(name);
  assert(spec && typeof spec.handler === "function", "command not registered: " + name);
  await spec.handler("", ctx);
  await settle();
}

function turnaFixture() {
  const now = Date.now();
  const fetchedAt = new Date(now - 60_000).toISOString();
  const resets = new Date(now + 3_600_000).toISOString();
  const state = {
    schemaVersion: 1,
    activeAccountIDs: { codex: "acct-codex", claude: "acct-claude", antigravity: "acct-ag" },
    splitBrainAutoPausedProviders: [],
    snapshots: {
      "acct-codex": {
        provider: "codex",
        accountID: "acct-codex",
        fetchedAt,
        tier: "unknown",
        primaryWindow: { utilization: 0.35, windowSeconds: 18000, resetsAt: resets },
        secondaryWindow: { utilization: 0.12, windowSeconds: 604800, resetsAt: resets },
        extraUsage: { isEnabled: true, usedPercent: 7, resetsAt: resets },
      },
      "acct-claude": {
        provider: "claude",
        accountID: "acct-claude",
        fetchedAt,
        tier: "max_20x",
        primaryWindow: { utilization: 0.5, windowSeconds: 18000, resetsAt: resets },
        secondaryWindow: { utilization: 0.2, windowSeconds: 604800, resetsAt: resets },
        extraUsage: { isEnabled: true, usedPercent: 9, resetsAt: resets },
      },
      "acct-ag": {
        provider: "antigravity",
        accountID: "acct-ag",
        fetchedAt,
        tier: "unknown",
        poolQuotas: [
          { kind: "gemini", displayName: "Gemini pool", primaryWindow: { utilization: 0.25, windowSeconds: 18000, resetsAt: resets } },
          { kind: "claude", displayName: "Claude pool", primaryWindow: { utilization: 0.6, windowSeconds: 604800, resetsAt: resets } },
        ],
        extraUsage: { isEnabled: true, usedPercent: 5, resetsAt: resets },
      },
    },
  };
  const accounts = {
    accounts: [
      { id: "acct-codex", provider: "codex", providerAccountID: "acct-codex", isEnabled: true, health: "healthy" },
      { id: "acct-claude", provider: "claude", providerAccountID: "acct-claude", isEnabled: true, health: "healthy" },
      { id: "acct-ag", provider: "antigravity", email: "ag@example.com", isEnabled: true, health: "healthy" },
    ],
  };
  return { state, accounts };
}

function writeTurna(c, fixture) {
  fs.writeFileSync(path.join(c.turnaDir, "state.json"), JSON.stringify(fixture.state));
  fs.writeFileSync(path.join(c.turnaDir, "accounts.json"), JSON.stringify(fixture.accounts));
}

const future = () => Date.now() + 3_600_000;

const zaiBody = (level) => ({
  code: 200,
  success: true,
  data: {
    level,
    limits: [
      { type: "TOKENS_LIMIT", unit: 3, number: 5, usage: 1000, currentValue: 250, percentage: 25, nextResetTime: "2026-12-23T05:00:00Z" },
      { type: "TIME_LIMIT", usage: 200, currentValue: 50, percentage: 25, nextResetTime: "2026-12-30T00:00:00Z" },
    ],
  },
});

async function main() {
  // (a) Dormancy: no cache env means no handlers, commands, fetches or file calls.
  {
    const c = freshCase("dormancy");
    resetEnv();
    process.env.PI_CODING_AGENT_DIR = c.agentDir;
    process.env.TIVANO_PI_USAGE_TURNA_DIR = c.turnaDir;
    delete process.env.TIVANO_PI_USAGE_CACHE;
    let fetchCalls = 0;
    globalThis.fetch = async () => { fetchCalls += 1; throw new Error("dormant helper must not fetch"); };
    const fsBefore = fsCalls.length;
    const { pi, handlers, commands } = makePi();
    registerTivanoUsage(pi);
    assertEqual(handlers.size, 0, "dormancy registers 0 event handlers");
    assertEqual(commands.size, 0, "dormancy registers 0 commands");
    assertEqual(fetchCalls, 0, "dormancy makes 0 fetch calls");
    assertEqual(fsCalls.length, fsBefore, "dormancy makes 0 file calls");
    console.log("ok: dormancy");
  }

  // (b) Expired OAuth never refreshes credentials or touches auth.json.
  {
    const c = freshCase("expired-oauth");
    const authPath = writeAuth(c.agentDir, {
      anthropic: {
        type: "oauth",
        access: "sk-ant-oat-EXPIRED-SECRET-TOKEN",
        refresh: "refresh-EXPIRED-SECRET",
        expires: Date.now() - 10_000,
        accountId: "acct-expired",
      },
    });
    const before = fs.readFileSync(authPath);
    const h = setup(c);
    const ctx = makeCtx({ provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" });
    await fireSessionStart(h, ctx);
    await fireAgentEnd(h, ctx);
    assertEqual(h.fetchState.calls.length, 0, "expired oauth makes 0 fetch calls");
    const after = fs.readFileSync(authPath);
    assert(Buffer.compare(before, after) === 0, "auth.json bytes stay identical after expired oauth events");
    const statuses = parseStatuses(ctx);
    assert(statuses.length > 0, "expired oauth still emits a status");
    assert(statuses.every((status) => status.refreshable === false), "expired oauth is not refreshable");
    console.log("ok: zero oauth refresh");
  }

  // (c) Turna read-only cache reuse for codex, claude and antigravity.
  const turnaCases = [
    {
      name: "codex",
      rawProvider: "openai-codex",
      auth: (now) => ({ "openai-codex": { type: "oauth", access: "codex-turna-access-SECRET", accountId: "acct-codex", expires: now + 3_600_000 } }),
      model: { provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" },
      expectedPlan: null,
      expectedWindows: [
        { id: "primary", title: "5-hour limit", usedPercent: 35 },
        { id: "secondary", title: "Weekly", usedPercent: 12 },
        { id: "extra-usage", title: "Extra usage", usedPercent: 7 },
      ],
    },
    {
      name: "claude",
      rawProvider: "anthropic",
      auth: (now) => ({ anthropic: { type: "oauth", access: "sk-ant-oat-turna-SECRET", accountId: "acct-claude", expires: now + 3_600_000 } }),
      model: { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
      expectedPlan: "Max (20x)",
      expectedWindows: [
        { id: "primary", title: "5-hour limit", usedPercent: 50 },
        { id: "secondary", title: "Weekly", usedPercent: 20 },
        { id: "extra-usage", title: "Extra usage", usedPercent: 9 },
      ],
    },
    {
      name: "antigravity",
      rawProvider: "google-antigravity",
      auth: (now) => ({ "google-antigravity": { type: "oauth", access: "ag-turna-access-SECRET", email: "ag@example.com", expires: now + 3_600_000 } }),
      model: { provider: "google-antigravity", id: "gemini-2.5-pro", api: "google-gemini-cli" },
      expectedPlan: null,
      expectedWindows: [
        { id: "gemini", title: "Gemini pool", usedPercent: 25 },
        { id: "claude", title: "Claude pool", usedPercent: 60 },
        { id: "extra-usage", title: "Extra usage", usedPercent: 5 },
      ],
    },
  ];
  for (const spec of turnaCases) {
    const c = freshCase("turna-" + spec.name);
    const fixture = turnaFixture();
    writeTurna(c, fixture);
    const stateBefore = fs.readFileSync(path.join(c.turnaDir, "state.json"));
    const accountsBefore = fs.readFileSync(path.join(c.turnaDir, "accounts.json"));
    const h = setup(c, { auth: spec.auth(Date.now()) });
    const ctx = makeCtx(spec.model);
    await fireSessionStart(h, ctx);
    await fireAgentEnd(h, ctx);
    assertEqual(h.fetchState.calls.length, 0, "turna " + spec.name + ": 0 fetch calls");
    const status = lastStatus(ctx);
    assertEqual(status.source, "turna", "turna " + spec.name + ": source");
    assertEqual(status.provider, spec.rawProvider, "turna " + spec.name + ": provider");
    assertEqual(status.refreshable, false, "turna " + spec.name + ": refreshable false");
    assert(Array.isArray(status.windows) && status.windows.length === spec.expectedWindows.length, "turna " + spec.name + ": window count");
    spec.expectedWindows.forEach((expected, index) => {
      const actual = status.windows[index];
      assertEqual(actual.id, expected.id, "turna " + spec.name + ": window " + index + " id");
      assertEqual(actual.title, expected.title, "turna " + spec.name + ": window " + index + " title");
      assertClose(actual.usedPercent, expected.usedPercent, "turna " + spec.name + ": window " + index + " usedPercent");
    });
    if (spec.expectedPlan === null) {
      assert(!Object.prototype.hasOwnProperty.call(status, "planName"), "turna " + spec.name + ": unknown planName omitted");
      assert(!/unknown/i.test(JSON.stringify(status)), "turna " + spec.name + ": no Unknown text");
    } else {
      assertEqual(status.planName, spec.expectedPlan, "turna " + spec.name + ": planName");
    }
    assert(Buffer.compare(stateBefore, fs.readFileSync(path.join(c.turnaDir, "state.json"))) === 0, "turna " + spec.name + ": state.json unchanged");
    assert(Buffer.compare(accountsBefore, fs.readFileSync(path.join(c.turnaDir, "accounts.json"))) === 0, "turna " + spec.name + ": accounts.json unchanged");
    console.log("ok: turna reuse " + spec.name);
  }

  // (d) Turna negative controls.
  const codexNegativeAuth = (now) => ({ "openai-codex": { type: "oauth", access: "codex-negative-SECRET", accountId: "acct-codex", expires: now + 3_600_000 } });
  async function runTurnaNegative(name, options) {
    const c = freshCase("turna-negative-" + name);
    const fixture = turnaFixture();
    if (options.mutate) options.mutate(fixture);
    writeTurna(c, fixture);
    const h = setup(c, { auth: options.auth(Date.now()) });
    const ctx = makeCtx(options.model);
    await fireSessionStart(h, ctx);
    await fireAgentEnd(h, ctx);
    const statuses = parseStatuses(ctx);
    assert(statuses.length > 0, "turna negative " + name + ": statuses emitted");
    for (const status of statuses) {
      assert(status.source !== "turna", "turna negative " + name + ": must not emit source turna");
    }
    if (fs.existsSync(cacheDirectory(c))) {
      for (const file of listCacheFiles(c, ".json")) {
        const raw = fs.readFileSync(path.join(cacheDirectory(c), file), "utf8");
        assert(!raw.includes('"source":"turna"'), "turna negative " + name + ": cache must not store turna snapshot");
      }
    }
    console.log("ok: turna negative " + name);
  }
  const codexNegativeModel = { provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" };
  await runTurnaNegative("paused-provider", {
    auth: codexNegativeAuth,
    model: codexNegativeModel,
    mutate: (fixture) => { fixture.state.splitBrainAutoPausedProviders = ["codex"]; },
  });
  await runTurnaNegative("codex-account-mismatch", {
    auth: codexNegativeAuth,
    model: codexNegativeModel,
    mutate: (fixture) => {
      const account = fixture.accounts.accounts.find((entry) => entry.id === "acct-codex");
      account.providerAccountID = "acct-other";
    },
  });
  await runTurnaNegative("stale-fetched-at", {
    auth: codexNegativeAuth,
    model: codexNegativeModel,
    mutate: (fixture) => {
      fixture.state.snapshots["acct-codex"].fetchedAt = new Date(Date.now() - 11 * 60 * 1000).toISOString();
    },
  });
  await runTurnaNegative("quarantined-account", {
    auth: codexNegativeAuth,
    model: codexNegativeModel,
    mutate: (fixture) => {
      const account = fixture.accounts.accounts.find((entry) => entry.id === "acct-codex");
      account.health = "quarantined";
    },
  });
  await runTurnaNegative("disabled-account", {
    auth: codexNegativeAuth,
    model: codexNegativeModel,
    mutate: (fixture) => {
      const account = fixture.accounts.accounts.find((entry) => entry.id === "acct-codex");
      account.isEnabled = false;
    },
  });
  await runTurnaNegative("partial-error", {
    auth: codexNegativeAuth,
    model: codexNegativeModel,
    mutate: (fixture) => {
      fixture.state.snapshots["acct-codex"].partialError = "upstream timeout";
    },
  });
  await runTurnaNegative("anthropic-api-key", {
    auth: () => ({ anthropic: { type: "api_key", key: "sk-ant-api03-SECRET" } }),
    model: { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
  });
  await runTurnaNegative("anthropic-unverified-oauth", {
    auth: (now) => ({ anthropic: { type: "oauth", access: "sk-ant-oat-opaque-no-id-SECRET", expires: now + 3_600_000 } }),
    model: { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
  });
  await runTurnaNegative("anthropic-account-mismatch", {
    auth: (now) => ({ anthropic: { type: "oauth", access: "sk-ant-oat-other-SECRET", accountId: "acct-other", expires: now + 3_600_000 } }),
    model: { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
  });
  await runTurnaNegative("antigravity-email-mismatch", {
    auth: (now) => ({ "google-antigravity": { type: "oauth", access: "ag-other-SECRET", email: "other@example.com", expires: now + 3_600_000 } }),
    model: { provider: "google-antigravity", id: "gemini-2.5-pro", api: "google-gemini-cli" },
  });

  // (e) Clean-room HTTPS adapters via stubbed fetch.
  async function runAdapter(name, options) {
    const c = freshCase("adapter-" + name);
    const h = setup(c, { auth: options.auth(Date.now()), fetchImpl: options.fetchImpl });
    const ctx = makeCtx(options.model);
    await fireSessionStart(h, ctx);
    return { c, h, ctx, status: lastStatus(ctx) };
  }

  {
    const result = await runAdapter("google-ai-ultra", {
      auth: (now) => ({ "google-ai-ultra": { type: "oauth", access: "ultra-access-SECRET", expires: now + 3_600_000 } }),
      model: { provider: "google-ai-ultra", id: "gemini-2.5-pro", api: "google-generative-ai" },
      fetchImpl: () => jsonResponse({ remainingPercentage: 75, resetTime: "2026-12-23T00:00:00Z" }),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "google-ai-ultra fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://generativelanguage.googleapis.com/v1alpha:getUsagePerUserQuota", "google-ai-ultra url");
    assertEqual(call.headers.Authorization, "Bearer ultra-access-SECRET", "google-ai-ultra auth header");
    const status = result.status;
    assertEqual(status.source, "api", "google-ai-ultra source");
    assertEqual(status.planName, "AI Ultra", "google-ai-ultra planName");
    assertEqual(status.windows.length, 1, "google-ai-ultra window count");
    assertEqual(status.windows[0].id, "monthly", "google-ai-ultra window id");
    assertEqual(status.windows[0].title, "Monthly limit", "google-ai-ultra window title");
    assertClose(status.windows[0].usedPercent, 25, "google-ai-ultra usedPercent");
    console.log("ok: adapter google-ai-ultra");
  }
  {
    const result = await runAdapter("google-ai-ultra-aiza", {
      auth: () => ({ "google-ai-ultra": { type: "api_key", key: "AIzaSyFAKEKEYFORTESTS" } }),
      model: { provider: "google-ai-ultra", id: "gemini-2.5-pro", api: "google-generative-ai" },
      fetchImpl: () => jsonResponse({ remainingPercentage: 75 }),
    });
    assertEqual(result.h.fetchState.calls.length, 0, "AIza API key makes 0 fetch calls");
    const statuses = parseStatuses(result.ctx);
    assert(statuses.length > 0, "AIza API key still emits status");
    assert(statuses.every((status) => status.source !== "api"), "AIza API key emits no api snapshot");
    assert(statuses.every((status) => status.planName !== "AI Ultra"), "AIza API key emits no AI Ultra plan");
    console.log("ok: adapter google-ai-ultra AIza skip");
  }
  {
    const result = await runAdapter("openai-codex", {
      auth: (now) => ({ "openai-codex": { type: "oauth", access: "codex-access-SECRET", accountId: "acct-codex-1", expires: now + 3_600_000 } }),
      model: { provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" },
      fetchImpl: () => jsonResponse({
        plan_type: "pro",
        rate_limit: {
          primary_window: { used_percent: 35, limit_window_seconds: 18000, reset_at: "2026-12-23T01:00:00Z" },
          secondary_window: { used_percent: 12, limit_window_seconds: 604800, reset_after_seconds: 3600 },
        },
      }),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "codex fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://chatgpt.com/backend-api/wham/usage", "codex url");
    assertEqual(call.headers.Authorization, "Bearer codex-access-SECRET", "codex auth header");
    assertEqual(call.headers["ChatGPT-Account-Id"], "acct-codex-1", "codex account header");
    const status = result.status;
    assertEqual(status.source, "api", "codex source");
    assertEqual(status.planName, "Pro 20x", "codex planName");
    assertEqual(status.windows.length, 2, "codex window count");
    assertEqual(status.windows[0].title, "5-hour limit", "codex primary title");
    assertClose(status.windows[0].usedPercent, 35, "codex primary usedPercent");
    assertEqual(status.windows[1].title, "Weekly", "codex secondary title");
    assertClose(status.windows[1].usedPercent, 12, "codex secondary usedPercent");
    assert(status.windows[1].resetsAtMs > Date.now(), "codex secondary reset computed from reset_after_seconds");
    console.log("ok: adapter openai-codex");
  }
  {
    const c = freshCase("codex-passive-headers");
    const h = setup(c, { auth: { "openai-codex": { type: "oauth", access: "codex-passive-SECRET", accountId: "acct-codex-passive", expires: future() } } });
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    await fireAfterProviderResponse(h, {
      headers: {
        "X-Codex-Primary-Used-Percent": "44",
        "X-Codex-Primary-Window-Minutes": "300",
        "X-Codex-Primary-Reset-At": "2026-12-23T04:00:00Z",
        "X-Codex-Secondary-Used-Percent": "9",
        "X-Codex-Secondary-Window-Minutes": "10080",
        "X-Codex-Secondary-Reset-At": "2026-12-29T00:00:00Z",
        "X-Codex-Plan-Type": "prolite",
      },
    }, ctx);
    assertEqual(h.fetchState.calls.length, 0, "codex passive headers make 0 fetch calls");
    const status = lastStatus(ctx);
    assertEqual(status.source, "headers", "codex passive source");
    assertEqual(status.planName, "Pro 5x", "codex passive planName");
    assertEqual(status.windows.length, 2, "codex passive window count");
    assertEqual(status.windows[0].title, "5-hour limit", "codex passive primary title");
    assertClose(status.windows[0].usedPercent, 44, "codex passive primary usedPercent");
    assertEqual(status.windows[1].title, "Weekly", "codex passive secondary title");
    assertClose(status.windows[1].usedPercent, 9, "codex passive secondary usedPercent");
    console.log("ok: adapter openai-codex passive headers");
  }
  {
    const result = await runAdapter("anthropic", {
      auth: (now) => ({ anthropic: { type: "oauth", access: "sk-ant-oat-SECRET-anthropic", expires: now + 3_600_000 } }),
      model: { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
      fetchImpl: () => jsonResponse({
        five_hour: { utilization: 42.5, resets_at: "2026-12-23T02:00:00Z" },
        seven_day: { utilization: 18, resets_at: "2026-12-29T00:00:00Z" },
        extra_usage: { is_enabled: true, utilization: 7 },
      }),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "anthropic fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://api.anthropic.com/api/oauth/usage", "anthropic url");
    assertEqual(call.headers.Authorization, "Bearer sk-ant-oat-SECRET-anthropic", "anthropic auth header");
    assertEqual(call.headers["anthropic-beta"], "oauth-2025-04-20", "anthropic beta header");
    const status = result.status;
    assertEqual(status.source, "api", "anthropic source");
    assertEqual(status.windows.length, 3, "anthropic window count");
    assertEqual(status.windows[0].title, "5-hour limit", "anthropic 5h title");
    assertClose(status.windows[0].usedPercent, 42.5, "anthropic 5h usedPercent");
    assertEqual(status.windows[1].title, "Weekly · all models", "anthropic weekly title");
    assertClose(status.windows[1].usedPercent, 18, "anthropic weekly usedPercent");
    assertEqual(status.windows[2].id, "extra-usage", "anthropic extra id");
    assertClose(status.windows[2].usedPercent, 7, "anthropic extra usedPercent");
    console.log("ok: adapter anthropic");
  }
  {
    const c = freshCase("anthropic-passive-headers");
    const h = setup(c, { auth: { anthropic: { type: "oauth", access: "sk-ant-oat-passive-SECRET", expires: future() } } });
    const ctx = makeCtx({ provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" });
    await fireAfterProviderResponse(h, {
      headers: {
        "anthropic-ratelimit-unified-5h-utilization": "0.33",
        "anthropic-ratelimit-unified-5h-reset": "2026-12-23T03:00:00Z",
        "anthropic-ratelimit-unified-7d-utilization": "0.12",
        "anthropic-ratelimit-unified-7d-reset": "2026-12-29T00:00:00Z",
      },
    }, ctx);
    assertEqual(h.fetchState.calls.length, 0, "anthropic passive headers make 0 fetch calls");
    const status = lastStatus(ctx);
    assertEqual(status.source, "headers", "anthropic passive source");
    assertEqual(status.windows.length, 2, "anthropic passive window count");
    assertEqual(status.windows[0].title, "5-hour limit", "anthropic passive 5h title");
    assertClose(status.windows[0].usedPercent, 33, "anthropic passive 5h usedPercent");
    assertEqual(status.windows[1].title, "Weekly", "anthropic passive weekly title");
    assertClose(status.windows[1].usedPercent, 12, "anthropic passive weekly usedPercent");
    console.log("ok: adapter anthropic passive headers");
  }
  {
    const result = await runAdapter("zai", {
      auth: () => ({ zai: { key: "secret-zai-token" } }),
      model: { provider: "zai", id: "glm-4.6", api: "openai-completions" },
      fetchImpl: () => jsonResponse(zaiBody("pro")),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "zai fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://api.z.ai/api/monitor/usage/quota/limit", "zai url");
    assertEqual(call.headers.Authorization, "Bearer secret-zai-token", "zai auth header");
    const status = result.status;
    assertEqual(status.source, "api", "zai source");
    assertEqual(status.planName, "Coding Plan Pro", "zai planName");
    assertEqual(status.windows.length, 2, "zai window count");
    assertEqual(status.windows[0].title, "5-hour limit", "zai primary title");
    assertClose(status.windows[0].usedPercent, 25, "zai primary usedPercent");
    assertEqual(status.windows[0].detailKind, "credits", "zai primary detailKind");
    assertEqual(status.windows[0].detailRemaining, "750", "zai primary detailRemaining");
    assertEqual(status.windows[0].detailTotal, "1,000", "zai primary detailTotal");
    assertEqual(status.windows[1].title, "Monthly · MCP tools", "zai tools title");
    assertEqual(status.windows[1].detailKind, "calls", "zai tools detailKind");
    assertEqual(status.windows[1].detailRemaining, "150", "zai tools detailRemaining");
    assertEqual(status.windows[1].detailTotal, "200", "zai tools detailTotal");
    console.log("ok: adapter zai");
  }
  {
    const result = await runAdapter("zai-coding-cn", {
      auth: () => ({ "zai-coding-cn": { key: "secret-zai-cn-token" } }),
      model: { provider: "zai-coding-cn", id: "glm-4.6", api: "openai-completions" },
      fetchImpl: () => jsonResponse(zaiBody("lite")),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "zai-coding-cn fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://open.bigmodel.cn/api/monitor/usage/quota/limit", "zai-coding-cn url");
    assertEqual(call.headers.Authorization, "Bearer secret-zai-cn-token", "zai-coding-cn auth header");
    assertEqual(result.status.planName, "Coding Plan Lite", "zai-coding-cn planName");
    console.log("ok: adapter zai-coding-cn");
  }
  {
    const result = await runAdapter("zai-evil-base-url", {
      auth: () => ({ zai: { key: "secret-zai-evil-token" } }),
      model: { provider: "zai", id: "glm-4.6", api: "openai-completions", baseUrl: "https://evil.example/v1" },
      fetchImpl: () => jsonResponse(zaiBody("pro")),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "zai evil baseUrl fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://api.z.ai/api/monitor/usage/quota/limit", "zai evil baseUrl still hits allowlisted host");
    assertEqual(call.headers.Authorization, "Bearer secret-zai-evil-token", "zai evil token only sent to allowlisted host");
    assert(result.h.fetchState.calls.every((entry) => !entry.url.includes("evil.example")), "evil baseUrl never contacted");
    assert(result.h.fetchState.calls.every((entry) => entry.url.startsWith("https://api.z.ai/") || entry.url.startsWith("https://open.bigmodel.cn/")), "zai requests stay on allowlisted hosts");
    console.log("ok: adapter zai evil baseUrl allowlist");
  }
  {
    const result = await runAdapter("deepseek", {
      auth: () => ({ deepseek: { key: "secret-deepseek-token" } }),
      model: { provider: "deepseek", id: "deepseek-chat", api: "openai-completions" },
      fetchImpl: () => jsonResponse({
        is_available: true,
        balance_infos: [{ currency: "CNY", total_balance: "123.45", topped_up_balance: "100.00", granted_balance: "23.45" }],
      }),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "deepseek fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://api.deepseek.com/user/balance", "deepseek url");
    assertEqual(call.headers.Authorization, "Bearer secret-deepseek-token", "deepseek auth header");
    const status = result.status;
    assertEqual(status.source, "api", "deepseek source");
    assert(status.credits && typeof status.credits === "object", "deepseek credits present");
    assertClose(status.credits.total, 123.45, "deepseek total");
    assertEqual(status.credits.currency, "CNY", "deepseek currency");
    assertClose(status.credits.toppedUp, 100, "deepseek toppedUp");
    assertClose(status.credits.granted, 23.45, "deepseek granted");
    assertEqual(status.credits.isUsable, true, "deepseek isUsable");
    console.log("ok: adapter deepseek");
  }
  {
    const result = await runAdapter("openrouter", {
      auth: () => ({ openrouter: { key: "secret-openrouter-token" } }),
      model: { provider: "openrouter", id: "openrouter/auto", api: "openai-completions" },
      fetchImpl: () => jsonResponse({ data: { total_credits: 50, total_usage: 12.5 } }),
    });
    assertEqual(result.h.fetchState.calls.length, 1, "openrouter fetch count");
    const call = result.h.fetchState.calls[0];
    assertEqual(call.url, "https://openrouter.ai/api/v1/credits", "openrouter url");
    assertEqual(call.headers.Authorization, "Bearer secret-openrouter-token", "openrouter auth header");
    const status = result.status;
    assertEqual(status.source, "api", "openrouter source");
    assert(status.credits && typeof status.credits === "object", "openrouter credits present");
    assertClose(status.credits.total, 37.5, "openrouter remaining credits");
    assertEqual(status.credits.currency, "USD", "openrouter currency");
    assertEqual(status.credits.isUsable, true, "openrouter isUsable");
    console.log("ok: adapter openrouter");
  }

  // (f) Concurrency, backoff, security and size bounds.
  {
    const c = freshCase("fresh-lock");
    const auth = { "openai-codex": { type: "oauth", access: "codex-lock-SECRET", accountId: "acct-lock", expires: future() } };
    const h = setup(c, { auth, fetchImpl: () => jsonResponse({ plan_type: "pro", rate_limit: { primary_window: { used_percent: 1, limit_window_seconds: 18000 } } }) });
    const cacheKey = "openai-codex:" + sha256Hex16("openai-codex:acct-lock");
    const lockPath = perKeyLockPath(c, cacheKey);
    fs.mkdirSync(cacheDirectory(c), { recursive: true });
    fs.writeFileSync(lockPath, String(process.pid) + ":" + "0123456789abcdef0123456789abcdef" + "\n");
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    await fireSessionStart(h, ctx);
    assertEqual(h.fetchState.calls.length, 0, "fresh lockfile prevents fetch");
    assert(parseStatuses(ctx).every((status) => status.source !== "api"), "fresh lockfile emits no api snapshot");
    // Simulate the winning session writing its per-key cache file and releasing the lock:
    const winnerSnapshot = {
      v: 1,
      provider: "openai-codex",
      providerName: "OpenAI Codex",
      source: "api",
      planName: "Pro 20x",
      windows: [{ id: "primary", title: "5-hour limit", usedPercent: 22 }],
      fetchedAtMs: Date.now(),
      refreshable: true,
    };
    const winnerNow = Date.now();
    fs.writeFileSync(perKeyCachePath(c, cacheKey), JSON.stringify({
      v: 1,
      key: cacheKey,
      entry: { snapshot: winnerSnapshot, fetchedAtMs: winnerNow, updatedAtMs: winnerNow, backoffUntilMs: 0 },
    }));
    fs.unlinkSync(lockPath);
    await new Promise((r) => setTimeout(r, 450));
    assertEqual(h.fetchState.calls.length, 0, "lock recheck emits shared cache with 0 fetch calls");
    const recovered = lastStatus(ctx);
    assertEqual(recovered.source, "cache", "lock recheck picks up shared cache snapshot");
    assertClose(recovered.windows[0].usedPercent, 22, "lock recheck snapshot carries winning percent");
    console.log("ok: fresh lockfile prevents fetch and bounded recheck picks up winner cache");
  }
  {
    const c = freshCase("account-switch-mid-fetch");
    const authA = { "openai-codex": { type: "oauth", access: "codex-acct-A-SECRET", accountId: "acct-A", expires: future() } };
    const authB = { "openai-codex": { type: "oauth", access: "codex-acct-B-SECRET", accountId: "acct-B", expires: future() } };
    let resolveSlowA;
    const h = setup(c, {
      auth: authA,
      fetchImpl: () => new Promise((resolve) => {
        resolveSlowA = () => resolve(jsonResponse({
          plan_type: "pro",
          rate_limit: { primary_window: { used_percent: 91, limit_window_seconds: 18000 } },
        }));
      }),
    });
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    const startPromise = fireSessionStart(h, ctx);
    await new Promise((r) => setTimeout(r, 20));
    // Switch account in auth.json while account A's fetch is still in flight:
    fs.writeFileSync(path.join(c.agentDir, "auth.json"), JSON.stringify(authB));
    resolveSlowA();
    await startPromise;
    await new Promise((r) => setTimeout(r, 20));
    const statuses = parseStatuses(ctx);
    assert(statuses.every((status) => !status.windows || status.windows[0].usedPercent !== 91), "mid-flight old account result must not emit after account switch");
    console.log("ok: mid-flight fetch dropped on account/cache-key change");
  }
  {
    const c = freshCase("fresh-cache");
    const auth = { "openai-codex": { type: "oauth", access: "codex-cache-SECRET", accountId: "acct-cache", expires: future() } };
    const cacheKey = "openai-codex:" + sha256Hex16("openai-codex:acct-cache");
    const now = Date.now();
    const snapshot = {
      v: 1,
      provider: "openai-codex",
      providerName: "OpenAI Codex",
      source: "api",
      planName: "Pro 20x",
      windows: [{ id: "primary", title: "5-hour limit", usedPercent: 11 }],
      fetchedAtMs: now - 1000,
      refreshable: true,
    };
    fs.mkdirSync(cacheDirectory(c), { recursive: true });
    fs.writeFileSync(perKeyCachePath(c, cacheKey), JSON.stringify({
      v: 1,
      key: cacheKey,
      entry: { snapshot, fetchedAtMs: now - 1000, updatedAtMs: now - 1000, backoffUntilMs: 0 },
    }));
    const h = setup(c, { auth, fetchImpl: () => jsonResponse({ plan_type: "pro", rate_limit: { primary_window: { used_percent: 99, limit_window_seconds: 18000 } } }) });
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    await fireSessionStart(h, ctx);
    assertEqual(h.fetchState.calls.length, 0, "fresh cache entry prevents duplicate fetch");
    const status = lastStatus(ctx);
    assertEqual(status.source, "cache", "fresh cache entry emits cache source");
    assertClose(status.windows[0].usedPercent, 11, "fresh cache entry keeps cached value");
    console.log("ok: fresh cache entry prevents duplicate fetch");
  }
  {
    const c = freshCase("backoff-429");
    const auth = { deepseek: { key: "secret-backoff-token" } };
    const h = setup(c, { auth, fetchImpl: () => jsonResponse({ error: "rate limited" }, { status: 429, headers: { "retry-after": "60" } }) });
    const ctx = makeCtx({ provider: "deepseek", id: "deepseek-chat", api: "openai-completions" });
    await fireSessionStart(h, ctx);
    assertEqual(h.fetchState.calls.length, 1, "429 fetch called once");
    const cacheKey = "deepseek:" + sha256Hex16("deepseek:secret-backoff-token");
    const perKeyPath = perKeyCachePath(c, cacheKey);
    assert(fs.existsSync(perKeyPath), "429 writes a per-key cache file");
    assertEqual(listCacheFiles(c, ".json").length, 1, "429 writes one per-key cache file");
    const cache = JSON.parse(fs.readFileSync(perKeyPath, "utf8"));
    assertEqual(cache.v, 1, "429 per-key cache file version");
    assertEqual(cache.key, cacheKey, "429 per-key cache file key");
    const entry = cache.entry;
    assert(entry && typeof entry === "object", "429 writes one cache entry");
    assert(typeof entry.backoffUntilMs === "number" && entry.backoffUntilMs > Date.now(), "429 sets backoffUntilMs in the future");
    assert(entry.backoffUntilMs >= Date.now() + 200000, "429 backoff is at least five minutes");
    await fireSessionStart(h, ctx);
    assertEqual(h.fetchState.calls.length, 1, "backoff blocks subsequent session_start fetch");
    await fireAgentEnd(h, ctx);
    assertEqual(h.fetchState.calls.length, 1, "backoff blocks agent_end fetch");
    assert(h.commands.has("tivano-usage-refresh"), "manual refresh command is registered");
    await fireCommand(h, "tivano-usage-refresh", ctx);
    assertEqual(h.fetchState.calls.length, 1, "backoff blocks manual /tivano-usage-refresh");
    console.log("ok: 429 backoff and manual refresh block");
  }
  {
    const c = freshCase("stale-fetch-vs-newer-headers");
    const auth = { "openai-codex": { type: "oauth", access: "codex-race-SECRET", accountId: "acct-race", expires: future() } };
    let resolveSlowFetch;
    const h = setup(c, {
      auth,
      fetchImpl: () => new Promise((resolve) => {
        resolveSlowFetch = () => resolve(jsonResponse({
          plan_type: "pro",
          rate_limit: { primary_window: { used_percent: 10, limit_window_seconds: 18000 } },
        }));
      }),
    });
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    const startPromise = fireSessionStart(h, ctx);
    await new Promise((r) => setTimeout(r, 20));
    await fireAfterProviderResponse(h, {
      headers: {
        "x-codex-primary-used-percent": "77",
        "x-codex-primary-window-minutes": "300",
        "x-codex-plan-type": "pro",
      },
    }, ctx);
    resolveSlowFetch();
    await startPromise;
    await new Promise((r) => setTimeout(r, 20));
    const finalStatus = lastStatus(ctx);
    assertEqual(finalStatus.source, "headers", "newer passive header snapshot survives slower in-flight fetch");
    assertClose(finalStatus.windows[0].usedPercent, 77, "newer passive header percent not clobbered by stale fetch");
    console.log("ok: newer headers not overwritten by slower fetch");
  }
  {
    const c = freshCase("cache-secrets");
    const secrets = [
      "SECRET_DEEPSEEK_9f3a",
      "SECRET_OPENROUTER_7b2c",
      "SECRET_ZAI_5d1e",
      "SECRET_CODEX_4a6f",
      "SECRET_ANTHROPIC_2c8d",
    ];
    const auth = {
      deepseek: { key: secrets[0] },
      openrouter: { key: secrets[1] },
      zai: { key: secrets[2] },
      "openai-codex": { type: "oauth", access: secrets[3], accountId: "acct-secret-codex", expires: future() },
      anthropic: { type: "oauth", access: secrets[4], accountId: "acct-secret-anthropic", expires: future() },
    };
    const h = setup(c, {
      auth,
      fetchImpl: (call) => {
        if (call.url.includes("api.deepseek.com")) return jsonResponse({ is_available: true, balance_infos: [{ currency: "USD", total_balance: "5", topped_up_balance: "5", granted_balance: "0" }] });
        if (call.url.includes("openrouter.ai")) return jsonResponse({ data: { total_credits: 10, total_usage: 2 } });
        if (call.url.includes("api.z.ai")) return jsonResponse(zaiBody("pro"));
        if (call.url.includes("chatgpt.com")) return jsonResponse({ plan_type: "pro", rate_limit: { primary_window: { used_percent: 10, limit_window_seconds: 18000 } } });
        if (call.url.includes("api.anthropic.com")) return jsonResponse({ five_hour: { utilization: 0.1 } });
        throw new Error("unexpected fetch url: " + call.url);
      },
    });
    const models = [
      { provider: "deepseek", id: "deepseek-chat", api: "openai-completions" },
      { provider: "openrouter", id: "openrouter/auto", api: "openai-completions" },
      { provider: "zai", id: "glm-4.6", api: "openai-completions" },
      { provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" },
      { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
    ];
    for (const model of models) {
      const ctx = makeCtx(model);
      await fireSessionStart(h, ctx);
    }
    assertEqual(h.fetchState.calls.length, 5, "secret cache test fetched each provider once");
    const files = listCacheFiles(c, ".json");
    assertEqual(files.length, 5, "all 5 provider entries preserved in separate per-key cache files");
    const keys = new Set();
    let combined = "";
    for (const file of files) {
      const raw = fs.readFileSync(path.join(cacheDirectory(c), file), "utf8");
      combined += raw;
      const parsed = JSON.parse(raw);
      assertEqual(parsed.v, 1, "per-key cache file version");
      assert(typeof parsed.key === "string" && parsed.key.length > 0, "per-key cache file carries its key");
      assertEqual(file, sha256Hex16(parsed.key) + ".json", "per-key cache filename matches sha256Hex16(key)");
      assert(parsed.entry && parsed.entry.snapshot, "per-key cache file carries an entry snapshot");
      keys.add(parsed.key);
    }
    assertEqual(keys.size, 5, "per-key cache files have an entry per provider");
    for (const secret of secrets) {
      assert(!combined.includes(secret), "per-key cache files must not contain secret token " + secret);
    }
    console.log("ok: cache omits secret tokens");
  }
  {
    const c = freshCase("oversized-response");
    const auth = { deepseek: { key: "secret-oversize-token" } };
    const huge = JSON.stringify({
      is_available: true,
      balance_infos: [{ currency: "USD", total_balance: "1", padding: "A".repeat(70000) }],
    });
    assert(Buffer.byteLength(huge, "utf8") > 65536, "oversized fixture exceeds 65536 bytes");
    const h = setup(c, { auth, fetchImpl: () => new Response(huge, { status: 200, headers: { "content-type": "application/json" } }) });
    const ctx = makeCtx({ provider: "deepseek", id: "deepseek-chat", api: "openai-completions" });
    await fireSessionStart(h, ctx);
    assertEqual(h.fetchState.calls.length, 1, "oversized response fetch attempted once");
    const status = lastStatus(ctx);
    assert(status.problem && typeof status.problem === "string", "oversized response becomes a problem snapshot");
    assertEqual(status.problemKind, "unavailable", "oversized response problemKind");
    assert(!status.credits, "oversized response must not yield credits");
    const cacheKey = "deepseek:" + sha256Hex16("deepseek:secret-oversize-token");
    const perKeyPath = perKeyCachePath(c, cacheKey);
    assert(fs.existsSync(perKeyPath), "oversized response writes a per-key cache file");
    const raw = fs.readFileSync(perKeyPath, "utf8");
    assert(raw.length < 65536, "per-key cache file stays bounded after oversized response");
    assert(!raw.includes("A".repeat(1000)), "oversized payload not persisted");
    console.log("ok: oversized response rejected");
  }

  // (g) Per-key atomic cache layout, lock ownership, passive-header guard/throttle and shutdown isolation.
  {
    const c = freshCase("lock-owner-release");
    const auth = { "openai-codex": { type: "oauth", access: "codex-lock-owner-SECRET", accountId: "acct-lock-owner", expires: future() } };
    let resolveSlow;
    const h = setup(c, {
      auth,
      fetchImpl: () => new Promise((resolve) => {
        resolveSlow = () => resolve(jsonResponse({
          plan_type: "pro",
          rate_limit: { primary_window: { used_percent: 42, limit_window_seconds: 18000 } },
        }));
      }),
    });
    const cacheKey = "openai-codex:" + sha256Hex16("openai-codex:acct-lock-owner");
    const lockPath = perKeyLockPath(c, cacheKey);
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    const startPromise = fireSessionStart(h, ctx);
    await waitFor(() => h.fetchState.calls.length === 1 && fs.existsSync(lockPath), "slow fetch acquires per-key lockfile");
    const originalLock = fs.readFileSync(lockPath, "utf8").trim();
    const originalMatch = /^(\d+):([0-9a-fA-F]+)$/.exec(originalLock);
    assert(originalMatch && Number(originalMatch[1]) === process.pid, "per-key lockfile contains <pid>:<hex-token>");
    // Simulate another process taking over the lock while our fetch is still in flight:
    const replacementLock = String(process.pid + 1) + ":" + "f".repeat(32);
    fs.writeFileSync(lockPath, replacementLock + "\n");
    resolveSlow();
    await startPromise;
    await settle();
    await new Promise((r) => setTimeout(r, 20));
    assert(fs.existsSync(lockPath), "slow fetch must not delete the replacement holder's lockfile");
    assertEqual(fs.readFileSync(lockPath, "utf8").trim(), replacementLock, "replacement holder's lockfile contents stay intact");
    console.log("ok: lock release verifies owner token");
  }
  {
    const c = freshCase("passive-inactive-provider");
    const h = setup(c, {
      auth: {
        anthropic: { type: "oauth", access: "sk-ant-oat-inactive-SECRET", accountId: "acct-inactive-anthropic", expires: Date.now() - 10_000 },
        "openai-codex": { type: "oauth", access: "codex-inactive-SECRET", accountId: "acct-inactive-codex", expires: future() },
      },
    });
    const activeCtx = makeCtx({ provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" });
    await fireSessionStart(h, activeCtx);
    assertEqual(listCacheFiles(c, ".json").length, 0, "inactive-provider setup writes 0 cache files");
    activeCtx.statuses.length = 0;
    const inactiveCtx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    await fireAfterProviderResponse(h, {
      headers: {
        "x-codex-primary-used-percent": "55",
        "x-codex-primary-window-minutes": "300",
        "x-codex-plan-type": "pro",
      },
    }, inactiveCtx);
    assertEqual(parseStatuses(inactiveCtx).length, 0, "inactive provider passive headers emit 0 statuses");
    assertEqual(activeCtx.statuses.length, 0, "inactive provider passive headers emit 0 statuses on active ctx");
    assertEqual(listCacheFiles(c, ".json").length, 0, "inactive provider passive headers write 0 cache files");
    console.log("ok: after_provider_response ignores inactive provider");
  }
  {
    const c = freshCase("passive-header-throttle");
    writeTurna(c, turnaFixture());
    const h = setup(c, {
      auth: { "openai-codex": { type: "oauth", access: "codex-throttle-SECRET", accountId: "acct-codex", expires: future() } },
    });
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    await fireSessionStart(h, ctx);
    assertEqual(h.fetchState.calls.length, 0, "turna-backed session start for throttle test makes 0 fetch calls");
    assertEqual(listCacheFiles(c, ".json").length, 0, "turna-backed session start writes 0 cache files");
    ctx.statuses.length = 0;
    const headerEvent = {
      headers: {
        "X-Codex-Primary-Used-Percent": "44",
        "X-Codex-Primary-Window-Minutes": "300",
        "X-Codex-Secondary-Used-Percent": "9",
        "X-Codex-Secondary-Window-Minutes": "10080",
        "X-Codex-Plan-Type": "pro",
      },
    };
    await fireAfterProviderResponse(h, headerEvent, ctx);
    assertEqual(parseStatuses(ctx).length, 1, "first passive header event emits exactly one status");
    const cacheKey = "openai-codex:" + sha256Hex16("openai-codex:acct-codex");
    const perKeyPath = perKeyCachePath(c, cacheKey);
    assert(fs.existsSync(perKeyPath), "first passive header event writes its per-key cache file");
    const firstRaw = fs.readFileSync(perKeyPath, "utf8");
    const firstCache = JSON.parse(firstRaw);
    assertEqual(firstCache.v, 1, "passive header cache file version");
    assertEqual(firstCache.key, cacheKey, "passive header cache file key");
    assertEqual(firstCache.entry && firstCache.entry.snapshot && firstCache.entry.snapshot.source, "headers", "passive header cache snapshot source");
    const firstStat = fs.statSync(perKeyPath);
    await new Promise((r) => setTimeout(r, 25));
    await fireAfterProviderResponse(h, headerEvent, ctx);
    assertEqual(parseStatuses(ctx).length, 1, "identical passive header event within 15s emits no second status");
    const secondStat = fs.statSync(perKeyPath);
    assertEqual(secondStat.mtimeMs, firstStat.mtimeMs, "identical passive header event within 15s does not rewrite cache file");
    assertEqual(fs.readFileSync(perKeyPath, "utf8"), firstRaw, "identical passive header event leaves cache file bytes unchanged");
    console.log("ok: identical passive headers throttled within 15s");
  }
  {
    const c = freshCase("shutdown-isolation");
    const auth = { "openai-codex": { type: "oauth", access: "codex-shutdown-SECRET", accountId: "acct-shutdown", expires: future() } };
    let resolveSlow;
    const h = setup(c, {
      auth,
      fetchImpl: () => new Promise((resolve) => {
        resolveSlow = () => resolve(jsonResponse({
          plan_type: "pro",
          rate_limit: { primary_window: { used_percent: 88, limit_window_seconds: 18000 } },
        }));
      }),
    });
    const ctx = makeCtx({ provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" });
    const startPromise = fireSessionStart(h, ctx);
    await waitFor(() => h.fetchState.calls.length === 1, "slow fetch started before session_shutdown");
    ctx.statuses.length = 0;
    await fireSessionShutdown(h, ctx);
    assertEqual(ctx.statuses.length, 0, "session_shutdown emits no statuses itself");
    resolveSlow();
    await startPromise;
    await settle();
    await new Promise((r) => setTimeout(r, 20));
    assertEqual(ctx.statuses.length, 0, "in-flight fetch after session_shutdown emits 0 new statuses");
    assertEqual(listCacheFiles(c, ".json").length, 0, "in-flight fetch after session_shutdown writes 0 cache files");
    console.log("ok: session_shutdown isolates older in-flight fetches");
  }
  {
    const c = freshCase("multi-provider-parallel");
    const secrets = [
      "SECRET_PAR_DEEPSEEK_1a2b",
      "SECRET_PAR_OPENROUTER_3c4d",
      "SECRET_PAR_ZAI_5e6f",
      "SECRET_PAR_CODEX_7a8b",
      "SECRET_PAR_ANTHROPIC_9c0d",
    ];
    const auth = {
      deepseek: { key: secrets[0] },
      openrouter: { key: secrets[1] },
      zai: { key: secrets[2] },
      "openai-codex": { type: "oauth", access: secrets[3], accountId: "acct-par-codex", expires: future() },
      anthropic: { type: "oauth", access: secrets[4], accountId: "acct-par-anthropic", expires: future() },
    };
    const h = setup(c, {
      auth,
      fetchImpl: (call) => new Promise((resolve) => {
        setTimeout(() => {
          if (call.url.includes("api.deepseek.com")) resolve(jsonResponse({ is_available: true, balance_infos: [{ currency: "USD", total_balance: "5", topped_up_balance: "5", granted_balance: "0" }] }));
          else if (call.url.includes("openrouter.ai")) resolve(jsonResponse({ data: { total_credits: 10, total_usage: 2 } }));
          else if (call.url.includes("api.z.ai")) resolve(jsonResponse(zaiBody("pro")));
          else if (call.url.includes("chatgpt.com")) resolve(jsonResponse({ plan_type: "pro", rate_limit: { primary_window: { used_percent: 10, limit_window_seconds: 18000 } } }));
          else if (call.url.includes("api.anthropic.com")) resolve(jsonResponse({ five_hour: { utilization: 0.1 } }));
          else resolve(jsonResponse({}, { status: 500 }));
        }, 20);
      }),
    });
    const models = [
      { provider: "deepseek", id: "deepseek-chat", api: "openai-completions" },
      { provider: "openrouter", id: "openrouter/auto", api: "openai-completions" },
      { provider: "zai", id: "glm-4.6", api: "openai-completions" },
      { provider: "openai-codex", id: "gpt-5-codex", api: "openai-responses" },
      { provider: "anthropic", id: "claude-sonnet-4-5", api: "anthropic-messages" },
    ];
    await Promise.all(models.map((model) => fireSessionStart(h, makeCtx(model))));
    await waitFor(() => listCacheFiles(c, ".json").length === 5, "parallel provider fetches write 5 per-key cache files");
    await settle();
    assertEqual(h.fetchState.calls.length, 5, "parallel provider fetches call each provider once");
    const files = listCacheFiles(c, ".json");
    assertEqual(files.length, 5, "parallel provider fetches produce 5 separate cache files");
    const keys = new Set();
    let combined = "";
    for (const file of files) {
      const raw = fs.readFileSync(path.join(cacheDirectory(c), file), "utf8");
      combined += raw;
      const parsed = JSON.parse(raw);
      assertEqual(parsed.v, 1, "parallel cache file version");
      assert(typeof parsed.key === "string" && parsed.key.length > 0, "parallel cache file carries its key");
      assertEqual(file, sha256Hex16(parsed.key) + ".json", "parallel cache filename matches sha256Hex16(key)");
      assert(parsed.entry && parsed.entry.snapshot, "parallel cache file carries an entry snapshot");
      keys.add(parsed.key);
    }
    assertEqual(keys.size, 5, "parallel cache files carry 5 distinct keys");
    for (const secret of secrets) {
      assert(!combined.includes(secret), "parallel cache files must not contain secret token " + secret);
    }
    const writeLocks = [];
    const scanForWriteLocks = (dir) => {
      if (!fs.existsSync(dir)) return;
      for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) scanForWriteLocks(full);
        else if (entry.name.includes(".write.lock")) writeLocks.push(full);
      }
    };
    scanForWriteLocks(c.dir);
    assertEqual(writeLocks.length, 0, "parallel cache writes leave zero .write.lock files");
    console.log("ok: parallel per-key cache writes");
  }
}

main().then(() => {
  console.log("PASS: pi usage node harness");
}).catch((error) => {
  console.error("FAIL: " + (error && error.stack ? error.stack : String(error)));
  process.exit(1);
});
'''


def node_checks(helper_source, composed_js, node):
    usage_module = (
        'import nodeFs from "node:fs";\n'
        'import crypto from "node:crypto";\n'
        'import os from "node:os";\n'
        'import path from "node:path";\n\n'
        'const __fsCalls = [];\n'
        'const fs = new Proxy(nodeFs, {\n'
        '  get(target, property, receiver) {\n'
        '    const value = Reflect.get(target, property, receiver);\n'
        '    if (typeof value === "function") {\n'
        '      return function (...args) {\n'
        '        __fsCalls.push(String(property));\n'
        '        return value.apply(target, args);\n'
        '      };\n'
        '    }\n'
        '    return value;\n'
        '  },\n'
        '});\n'
        'globalThis.__tivanoFsCalls = __fsCalls;\n\n'
        + helper_source +
        '\nexport { registerTivanoUsage };\n'
    )
    with tempfile.TemporaryDirectory(prefix='pi-usage-checks-') as tmp:
        tmp_path = Path(tmp)
        work = tmp_path / 'work'
        home = tmp_path / 'home'
        work.mkdir()
        home.mkdir()
        composed_path = tmp_path / 'tivano-gate-composed.mjs'
        helper_path = tmp_path / 'usage-helper.mjs'
        usage_path = tmp_path / 'usage.mjs'
        driver_path = tmp_path / 'driver.mjs'
        composed_path.write_text(composed_js, encoding='utf-8')
        helper_path.write_text(helper_source + '\nexport { registerTivanoUsage };\n', encoding='utf-8')
        usage_path.write_text(usage_module, encoding='utf-8')
        driver_path.write_text(DRIVER, encoding='utf-8')
        env = {
            'PATH': str(Path(node).parent),
            'HOME': str(home),
            'TMPDIR': str(tmp_path),
            'LANG': 'en_US.UTF-8',
        }
        for path, label in ((composed_path, 'composed PiCLI.extensionSource'),
                            (helper_path, 'PiUsageExtension.extensionHelperSource')):
            result = subprocess.run([node, '--check', str(path)], cwd=tmp_path, env=env,
                                    capture_output=True, text=True, timeout=30)
            require(result.returncode == 0,
                    f'node --check failed for {label}:\n{(result.stderr or result.stdout).strip()}')
        result = subprocess.run([node, str(driver_path), str(work)], cwd=tmp_path, env=env,
                                capture_output=True, text=True, timeout=90)
        output = (result.stdout + '\n' + result.stderr).strip()
        require(result.returncode == 0 and 'PASS: pi usage node harness' in result.stdout,
                f'node Pi usage harness failed:\n{output}')


def main():
    try:
        node = shutil.which('node')
        require(node is not None, 'node is required to check the Pi usage extension')
        helper_source, composed_js = static_checks()
        node_checks(helper_source, composed_js, node)
    except Failure as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1
    print('PASS: Pi usage extension stays opt-in, read-only for Turna, bounded and offline-safe.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
