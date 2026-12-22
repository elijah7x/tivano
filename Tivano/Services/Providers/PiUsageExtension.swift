import Foundation

/// Parsing and view-model mapping for `PiUsageSnapshot` emitted over `ctx.ui.setStatus("tivano-usage.v1", ...)`.
extension PiUsageSnapshot {
    var limits: PlanLimits? {
        guard !windows.isEmpty || problem != nil else { return nil }
        let mappedKind: PlanLimits.ProblemKind? = switch problemKind {
        case .authentication: .authentication
        case .unavailable: .unavailable
        case .noWindows: .noWindows
        case nil: nil
        }
        return PlanLimits(
            planName: planName,
            windows: windows.map {
                PlanLimits.Window(
                    id: $0.id,
                    title: $0.title,
                    percent: $0.percent,
                    resetsAt: $0.resetsAt,
                    detail: $0.detail
                )
            },
            problem: problem,
            problemKind: problem != nil ? mappedKind : nil
        )
    }

    var credits: ProviderCredits? {
        guard let info = creditsInfo else { return nil }
        return ProviderCredits(
            total: info.total,
            currency: info.currency,
            toppedUp: info.toppedUp,
            granted: info.granted,
            monthly: info.monthly,
            isUsable: info.isUsable
        )
    }

    private static let maxPayloadBytes = 32_768
    private static let maxWindowCount = 12

    static func parse(_ rawText: String?) -> PiUsageSnapshot? {
        guard let rawText, !rawText.isEmpty, rawText.utf8.count <= maxPayloadBytes else {
            return nil
        }
        guard let root = JSONValue.parse(rawText), root.object != nil else {
            return nil
        }
        guard case .int(1) = root["v"] else {
            return nil
        }
        guard let providerID = sanitizeText(root["provider"]?.string, maxLength: 120) else {
            return nil
        }

        let providerName = sanitizeText(root["providerName"]?.string, maxLength: 120)
        let source = sanitizeText(root["source"]?.string, maxLength: 40)
        let planName = sanitizeText(root["planName"]?.string, maxLength: 120)

        var windows: [Window] = []
        if let rawWindows = root["windows"]?.array {
            windows.reserveCapacity(min(rawWindows.count, maxWindowCount))
            for entry in rawWindows {
                guard windows.count < maxWindowCount else { break }
                guard entry.object != nil,
                      let id = sanitizeText(entry["id"]?.string, maxLength: 80),
                      let title = sanitizeText(entry["title"]?.string, maxLength: 120),
                      let usedPercent = entry["usedPercent"]?.double,
                      usedPercent.isFinite else {
                    continue
                }
                let clampedPercent = min(max(usedPercent, 0), 100)
                let resetsAt = parseEpochMilliseconds(entry["resetsAtMs"]?.double)
                let detail: String?
                if let kind = entry["detailKind"]?.string,
                   let remaining = sanitizeText(entry["detailRemaining"]?.string, maxLength: 40),
                   let total = sanitizeText(entry["detailTotal"]?.string, maxLength: 40) {
                    switch kind {
                    case "credits":
                        detail = String(format: AppText.localized("%@ of %@ credits remaining"), remaining, total)
                    case "calls":
                        detail = String(format: AppText.localized("%@ of %@ calls remaining"), remaining, total)
                    default:
                        detail = sanitizeText(entry["detail"]?.string, maxLength: 160, maskSecrets: true)
                    }
                } else {
                    detail = sanitizeText(entry["detail"]?.string, maxLength: 160, maskSecrets: true)
                }
                windows.append(Window(
                    id: id,
                    title: title,
                    percent: clampedPercent,
                    resetsAt: resetsAt,
                    detail: detail
                ))
            }
        }

        let problem = sanitizeText(root["problem"]?.string, maxLength: 240, maskSecrets: true)
        let problemKind: ProblemKind? = switch root["problemKind"]?.string {
        case "authentication": .authentication
        case "unavailable": .unavailable
        case "noWindows": .noWindows
        default: nil
        }

        let creditsInfo = parseCredits(root["credits"])
        let fetchedAt = parseEpochMilliseconds(root["fetchedAtMs"]?.double)
        let refreshable = root["refreshable"]?.bool ?? false

        return PiUsageSnapshot(
            providerID: providerID,
            providerName: providerName,
            source: source,
            planName: planName,
            windows: windows,
            problem: problem,
            problemKind: problem != nil ? problemKind : nil,
            creditsInfo: creditsInfo,
            fetchedAt: fetchedAt,
            refreshable: refreshable
        )
    }

    private static func parseCredits(_ value: JSONValue?) -> Credits? {
        guard let value, value.object != nil,
              let total = value["total"]?.double, total.isFinite,
              let currencyRaw = value["currency"]?.string else {
            return nil
        }
        let currency = sanitizeText(currencyRaw, maxLength: 16) ?? ""
        let toppedUp = value["toppedUp"]?.double.flatMap { $0.isFinite ? $0 : nil }
        let granted = value["granted"]?.double.flatMap { $0.isFinite ? $0 : nil }
        let monthly = value["monthly"]?.double.flatMap { $0.isFinite ? $0 : nil }
        let isUsable = value["isUsable"]?.bool ?? true
        return Credits(
            total: total,
            currency: currency,
            toppedUp: toppedUp,
            granted: granted,
            monthly: monthly,
            isUsable: isUsable
        )
    }

    private static func parseEpochMilliseconds(_ ms: Double?) -> Date? {
        guard let ms, ms.isFinite, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1_000)
    }

    private static func sanitizeText(_ raw: String?, maxLength: Int, maskSecrets: Bool = false) -> String? {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength * 2))
        var previousWasSpace = true
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousWasSpace {
                    scalars.append(" ")
                    previousWasSpace = true
                }
            } else {
                scalars.append(scalar)
                previousWasSpace = false
            }
        }
        if previousWasSpace, !scalars.isEmpty {
            scalars.removeLast()
        }
        let cleaned = String(scalars)
        guard !cleaned.isEmpty else { return nil }
        let output = maskSecrets ? SecretMask.masked(cleaned) : cleaned
        if output.count > maxLength {
            return String(output.prefix(maxLength)).trimmed
        }
        return output
    }
}

/// Zero-dependency clean-room usage helper embedded into `tivano-gate.ts`.
enum PiUsageExtension {
    static let extensionHelperSource: String = #"""
    function registerTivanoUsage(pi) {
      const cachePath = process.env.TIVANO_PI_USAGE_CACHE || "";
      if (!cachePath) return;
      const cacheDir = cachePath.endsWith(".json") ? cachePath.slice(0, -5) : cachePath;

      const STATUS_KEY = "tivano-usage.v1";
      const MAX_CACHE_ENTRIES = 32;
      const MAX_RESPONSE_BYTES = 65536;
      const REQUEST_TIMEOUT_MS = 8000;
      const STALE_LOCK_MS = 20000;
      const TURNA_MAX_AGE_MS = 10 * 60 * 1000;
      const OAUTH_EXPIRY_BUFFER_MS = 30000;
      const REFRESH_COOLDOWN_MS = 10000;
      const FORCE_MIN_AGE_MS = 15000;
      const HEADER_THROTTLE_MS = 15000;

      const PROVIDER_NAMES = {
        "google-ai-ultra": "Google AI Ultra",
        "google-antigravity": "Google Antigravity",
        "openai-codex": "OpenAI Codex",
        "anthropic": "Anthropic",
        "zai": "Z.ai",
        "zai-coding-cn": "Z.ai CN",
        "zhipu": "Zhipu",
        "deepseek": "DeepSeek",
        "openrouter": "OpenRouter",
      };

      const TURNA_PROVIDERS = {
        "anthropic": "claude",
        "openai-codex": "codex",
        "google-antigravity": "antigravity",
      };

      let activeModel = null;
      let tracedModel = null;
      let lastCtx = null;
      let lastRefreshCommandAt = 0;
      let lockRecheckTimer = null;
      let sessionGen = 0;
      const inFlight = new Set();
      const lastFetchByKey = new Map();
      const lastHeaderEmitByKey = new Map();

      function clearLockRecheck() {
        if (lockRecheckTimer) {
          clearTimeout(lockRecheckTimer);
          lockRecheckTimer = null;
        }
      }

      function matchesProvider(id, base) {
        return id === base || id.startsWith(base + "-");
      }

      function resolveFamily(rawProvider) {
        if (typeof rawProvider !== "string") return null;
        const p = rawProvider.trim().toLowerCase();
        if (!p) return null;
        if (matchesProvider(p, "google-ai-ultra")) return "google-ai-ultra";
        if (matchesProvider(p, "google-antigravity")) return "google-antigravity";
        if (matchesProvider(p, "openai-codex")) return "openai-codex";
        if (matchesProvider(p, "anthropic")) return "anthropic";
        if (matchesProvider(p, "zai-coding-cn")) return "zai-coding-cn";
        if (matchesProvider(p, "zhipu") || matchesProvider(p, "bigmodel")) return "zhipu";
        if (matchesProvider(p, "zai")) return "zai";
        if (matchesProvider(p, "deepseek")) return "deepseek";
        if (matchesProvider(p, "openrouter")) return "openrouter";
        return null;
      }

      function providerDisplayName(family) {
        return family && Object.hasOwn(PROVIDER_NAMES, family) ? PROVIDER_NAMES[family] : null;
      }

      function ttlForFamily(family) {
        return family === "anthropic" ? 300000 : 120000;
      }

      function agentEndIntervalForFamily(family) {
        return family === "anthropic" ? 180000 : 60000;
      }

      function cleanText(value, maxLen = 160) {
        if (typeof value !== "string") return null;
        const text = value.replace(/[\x00-\x1f\x7f]+/g, " ").replace(/\s+/g, " ").trim();
        if (!text) return null;
        return text.length > maxLen ? text.slice(0, maxLen).trim() : text;
      }

      function cleanSecret(value) {
        if (typeof value !== "string") return null;
        const text = value.trim();
        if (!text || text.startsWith("!")) return null;
        return text;
      }

      function parseFinite(value) {
        if (typeof value === "number") return Number.isFinite(value) ? value : null;
        if (typeof value === "string" && value.trim().length > 0) {
          const n = Number(value.trim());
          return Number.isFinite(n) ? n : null;
        }
        return null;
      }

      function clampPercent(value) {
        if (!Number.isFinite(value)) return 0;
        return Math.min(100, Math.max(0, value));
      }

      function parseTimestampMs(raw) {
        if (raw == null) return null;
        const num = parseFinite(raw);
        if (num !== null) {
          if (num <= 0) return null;
          return num < 1e12 ? Math.round(num * 1000) : Math.round(num);
        }
        if (typeof raw === "string") {
          const parsed = Date.parse(raw);
          return Number.isFinite(parsed) && parsed > 0 ? parsed : null;
        }
        return null;
      }

      function sha256Hex16(text) {
        return crypto.createHash("sha256").update(String(text)).digest("hex").slice(0, 16);
      }

      function capitalizeWord(raw) {
        const s = cleanText(raw, 80);
        if (!s) return null;
        return s.charAt(0).toUpperCase() + s.slice(1);
      }

      function codexPlanName(raw) {
        const s = cleanText(raw, 80);
        if (!s || s.toLowerCase() === "unknown") return null;
        switch (s.toLowerCase()) {
          case "pro": return "Pro 20x";
          case "prolite":
          case "pro lite": return "Pro 5x";
          case "ent26":
          case "hc": return "Enterprise";
          case "self_serve_business_prolite": return "Business Premium";
          case "self_serve_business_usage_based": return "Business";
          case "enterprise_cbp_automation": return "Enterprise (Automation)";
          case "enterprise_cbp_usage_based": return "Enterprise";
          case "education": return "Edu";
          case "edu_plus": return "Edu Plus";
          case "edu_pro": return "Edu Pro";
          default: return capitalizeWord(s);
        }
      }

      function formatPlanName(family, raw) {
        const s = cleanText(raw, 80);
        if (!s || s.toLowerCase() === "unknown") return null;
        if (family === "openai-codex") return codexPlanName(s);
        if (family === "anthropic") {
          const lower = s.toLowerCase();
          const mult = lower.match(/\b(\d+x)\b/) || lower.match(/_(\d+x)\b/);
          const base = lower.includes("max") ? "Max"
            : lower.includes("pro") ? "Pro"
            : lower.includes("team") ? "Team"
            : lower.includes("enterprise") ? "Enterprise"
            : capitalizeWord(s);
          return mult && base && !base.includes(mult[1]) ? base + " (" + mult[1] + ")" : base;
        }
        return capitalizeWord(s);
      }

      function windowTitleFromMinutes(minutes, fallback = "Usage limit") {
        const m = parseFinite(minutes);
        if (m === null || m <= 0) return fallback;
        const rounded = Math.round(m);
        if (rounded === 300) return "5-hour limit";
        if (rounded === 1440) return "Daily";
        if (rounded === 10080) return "Weekly";
        if (rounded >= 40320 && rounded <= 44640) return "Monthly limit";
        if (rounded % 1440 === 0) return (rounded / 1440) + "-day limit";
        return Math.max(1, Math.round(rounded / 60)) + "-hour limit";
      }

      function windowTitleFromSeconds(seconds, fallback = "Usage limit") {
        const s = parseFinite(seconds);
        if (s === null || s <= 0) return fallback;
        return windowTitleFromMinutes(s / 60, fallback);
      }

      function formatCount(value) {
        if (!Number.isFinite(value)) return "0";
        return Math.round(value).toLocaleString("en-US");
      }

      function resolveZaiHost(rawProvider, family, model) {
        if (model && typeof model.baseUrl === "string" && model.baseUrl.trim()) {
          try {
            const u = new URL(model.baseUrl.trim());
            if (u.protocol === "https:" && (u.hostname === "open.bigmodel.cn" || u.hostname === "api.z.ai")) {
              return u.hostname;
            }
          } catch {}
        }
        const lower = typeof rawProvider === "string" ? rawProvider.trim().toLowerCase() : "";
        if (family === "zai-coding-cn" || family === "zhipu" || lower.endsWith("-cn") || lower.includes("bigmodel") || lower.includes("zhipu")) {
          return "open.bigmodel.cn";
        }
        return "api.z.ai";
      }

      function readAuthJson() {
        try {
          const agentDir = process.env.PI_CODING_AGENT_DIR || path.join(os.homedir(), ".pi", "agent");
          const raw = fs.readFileSync(path.join(agentDir, "auth.json"), "utf8");
          const parsed = JSON.parse(raw);
          return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
        } catch {
          return {};
        }
      }

      function readAuthCredential(rawProvider, family) {
        const auth = readAuthJson();
        const candidates = [];
        if (typeof rawProvider === "string" && rawProvider.trim()) candidates.push(rawProvider.trim());
        if (family && !candidates.includes(family)) candidates.push(family);
        if (family === "zai-coding-cn" || family === "zhipu") {
          for (const alt of ["zai-coding-cn", "zhipu", "bigmodel", "zai"]) {
            if (!candidates.includes(alt)) candidates.push(alt);
          }
        }

        let entry = null;
        for (const key of candidates) {
          if (Object.hasOwn(auth, key) && auth[key] != null) {
            entry = auth[key];
            break;
          }
        }

        if (entry && typeof entry === "object" && !Array.isArray(entry)) {
          if (entry.type === "oauth") {
            const token = cleanSecret(entry.access);
            const expires = typeof entry.expires === "number" && Number.isFinite(entry.expires) ? entry.expires : null;
            const expired = expires !== null && Date.now() >= expires - OAUTH_EXPIRY_BUFFER_MS;
            return {
              type: "oauth",
              token: family === "google-ai-ultra" && token && token.startsWith("AIza") ? null : token,
              expires,
              expired,
              accountId: cleanSecret(entry.accountId) || cleanSecret(entry.account_id),
              email: cleanSecret(entry.email),
              organizationId: cleanSecret(entry.organizationId) || cleanSecret(entry.organization_id),
              idToken: cleanSecret(entry.id_token) || cleanSecret(entry.idToken),
              identityMaterial: cleanSecret(entry.accountId) || cleanSecret(entry.account_id) || cleanSecret(entry.email) || cleanSecret(entry.refresh) || token,
            };
          }
          const rawToken = cleanSecret(entry.key) || cleanSecret(entry.apiKey) || cleanSecret(entry.access);
          if (rawToken) {
            if (family === "google-ai-ultra" && rawToken.startsWith("AIza")) {
              return { type: "api_key", token: null, expires: null, expired: false, accountId: null, email: null, organizationId: null, idToken: null, identityMaterial: null };
            }
            const isOAuth = family === "anthropic" && rawToken.startsWith("sk-ant-oat");
            return {
              type: isOAuth ? "oauth" : "api_key",
              token: rawToken,
              expires: null,
              expired: false,
              accountId: cleanSecret(entry.accountId) || cleanSecret(entry.account_id),
              email: cleanSecret(entry.email),
              organizationId: cleanSecret(entry.organizationId) || cleanSecret(entry.organization_id),
              idToken: null,
              identityMaterial: cleanSecret(entry.accountId) || cleanSecret(entry.email) || rawToken,
            };
          }
        } else if (typeof entry === "string") {
          const rawToken = cleanSecret(entry);
          if (rawToken) {
            if (family === "google-ai-ultra" && rawToken.startsWith("AIza")) {
              return { type: "api_key", token: null, expires: null, expired: false, accountId: null, idToken: null, identityMaterial: null };
            }
            const isOAuth = family === "anthropic" && rawToken.startsWith("sk-ant-oat");
            return {
              type: isOAuth ? "oauth" : "api_key",
              token: rawToken,
              expires: null,
              expired: false,
              accountId: null,
              idToken: null,
              identityMaterial: rawToken,
            };
          }
        }

        const envMap = {
          "deepseek": ["DEEPSEEK_API_KEY"],
          "openrouter": ["OPENROUTER_API_KEY"],
          "zai": ["ZAI_API_KEY", "ZHIPU_API_KEY", "BIGMODEL_API_KEY"],
          "zai-coding-cn": ["ZHIPU_API_KEY", "BIGMODEL_API_KEY", "ZAI_API_KEY"],
          "zhipu": ["ZHIPU_API_KEY", "BIGMODEL_API_KEY", "ZAI_API_KEY"],
        };
        const envVars = envMap[family] || [];
        for (const envName of envVars) {
          const rawToken = cleanSecret(process.env[envName]);
          if (rawToken) {
            return {
              type: "api_key",
              token: rawToken,
              expires: null,
              expired: false,
              accountId: null,
              idToken: null,
              identityMaterial: rawToken,
            };
          }
        }
        return null;
      }

      function isAnthropicOAuth(cred) {
        if (!cred) return false;
        return cred.type === "oauth" || (typeof cred.token === "string" && cred.token.startsWith("sk-ant-oat"));
      }

      function decodeJwtPayload(token) {
        if (typeof token !== "string") return null;
        const parts = token.split(".");
        if (parts.length < 2 || !parts[1]) return null;
        try {
          const b64 = parts[1].replace(/-/g, "+").replace(/_/g, "/");
          const padded = b64 + "=".repeat((4 - (b64.length % 4)) % 4);
          const decoded = Buffer.from(padded, "base64").toString("utf8");
          const obj = JSON.parse(decoded);
          return obj && typeof obj === "object" ? obj : null;
        } catch {
          return null;
        }
      }

      function extractCodexAccountId(cred) {
        if (!cred) return null;
        if (cred.accountId) return cred.accountId;
        for (const candidate of [cred.token, cred.idToken]) {
          const payload = decodeJwtPayload(candidate);
          const authClaim = payload && payload["https://api.openai.com/auth"];
          if (authClaim && typeof authClaim.chatgpt_account_id === "string" && authClaim.chatgpt_account_id.trim()) {
            return authClaim.chatgpt_account_id.trim();
          }
        }
        return null;
      }

      function makeCacheKey(family, model, cred) {
        let material = "default";
        if (family === "openai-codex") {
          material = extractCodexAccountId(cred) || (cred && cred.identityMaterial) || "default";
        } else if (family === "zai" || family === "zai-coding-cn" || family === "zhipu") {
          const host = resolveZaiHost(model && model.provider, family, model);
          material = host + ":" + ((cred && cred.identityMaterial) || "default");
        } else if (cred && cred.identityMaterial) {
          material = cred.identityMaterial;
        }
        return family + ":" + sha256Hex16(family + ":" + material);
      }

      function entryPathForKey(cacheKey) {
        return path.join(cacheDir, sha256Hex16(cacheKey) + ".json");
      }

      function readCacheEntry(cacheKey) {
        try {
          const raw = fs.readFileSync(entryPathForKey(cacheKey), "utf8");
          const parsed = JSON.parse(raw);
          if (parsed && parsed.v === 1 && parsed.key === cacheKey && parsed.entry && typeof parsed.entry === "object" && !Array.isArray(parsed.entry)) {
            return parsed.entry;
          }
        } catch {}
        return null;
      }

      function extractCredentialIdentity(cred) {
        const ids = new Set();
        const emails = new Set();
        const orgs = new Set();
        if (!cred) return { ids, emails, orgs };
        if (cred.accountId) ids.add(cred.accountId);
        if (cred.email) emails.add(cred.email.toLowerCase());
        if (cred.organizationId) orgs.add(cred.organizationId);
        for (const candidate of [cred.token, cred.idToken]) {
          const payload = decodeJwtPayload(candidate);
          if (!payload) continue;
          const authClaim = payload["https://api.openai.com/auth"];
          if (authClaim && typeof authClaim.chatgpt_account_id === "string" && authClaim.chatgpt_account_id.trim()) {
            ids.add(authClaim.chatgpt_account_id.trim());
          }
          if (typeof payload.sub === "string" && payload.sub.trim()) ids.add(payload.sub.trim());
          if (typeof payload.email === "string" && payload.email.trim()) emails.add(payload.email.trim().toLowerCase());
          if (typeof payload.org_id === "string" && payload.org_id.trim()) orgs.add(payload.org_id.trim());
        }
        return { ids, emails, orgs };
      }

      function turnaAccountMatchesCredential(family, account, cred) {
        if (!cred) return false;
        if (family === "openai-codex") {
          const expectedID = typeof account.providerAccountID === "string" ? account.providerAccountID.trim() : "";
          const piAccountID = extractCodexAccountId(cred);
          return Boolean(expectedID && piAccountID && piAccountID === expectedID);
        }
        const ident = extractCredentialIdentity(cred);
        const turnaIDs = new Set();
        for (const field of [account.providerAccountID, account.providerUserID]) {
          if (typeof field === "string" && field.trim()) turnaIDs.add(field.trim());
        }
        const turnaEmail = typeof account.email === "string" && account.email.trim() ? account.email.trim().toLowerCase() : null;
        const turnaOrg = typeof account.organizationID === "string" && account.organizationID.trim() ? account.organizationID.trim() : null;

        let matched = false;
        if (ident.ids.size > 0 && turnaIDs.size > 0) {
          let overlap = false;
          for (const id of ident.ids) { if (turnaIDs.has(id)) { overlap = true; break; } }
          if (!overlap) return false;
          matched = true;
        }
        if (ident.emails.size > 0 && turnaEmail) {
          if (!ident.emails.has(turnaEmail)) return false;
          matched = true;
        }
        if (ident.orgs.size > 0 && turnaOrg) {
          if (!ident.orgs.has(turnaOrg)) return false;
          matched = true;
        }
        return matched;
      }

      function pruneCacheDir(keepPath) {
        try {
          const names = fs.readdirSync(cacheDir).filter((name) => name.endsWith(".json"));
          if (names.length <= MAX_CACHE_ENTRIES) return;
          const entries = [];
          for (const name of names) {
            const fullPath = path.join(cacheDir, name);
            try {
              const st = fs.statSync(fullPath);
              entries.push({ fullPath, mtimeMs: fullPath === keepPath ? Infinity : st.mtimeMs });
            } catch {}
          }
          if (entries.length <= MAX_CACHE_ENTRIES) return;
          entries.sort((a, b) => b.mtimeMs - a.mtimeMs);
          for (const item of entries.slice(MAX_CACHE_ENTRIES)) {
            try { fs.unlinkSync(item.fullPath); } catch {}
          }
        } catch {}
      }

      function writeCacheEntry(cacheKey, entry) {
        const entryPath = entryPathForKey(cacheKey);
        const tmpPath = entryPath + "." + process.pid + "." + crypto.randomBytes(4).toString("hex") + ".tmp";
        try {
          fs.mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
          const existed = fs.existsSync(entryPath);
          fs.writeFileSync(tmpPath, JSON.stringify({ v: 1, key: cacheKey, entry }), { mode: 0o600 });
          if (!entry.backoffUntilMs) {
            const existing = readCacheEntry(cacheKey);
            if (existing && existing.snapshot && (existing.fetchedAtMs || 0) > (entry.fetchedAtMs || 0)) {
              try { fs.unlinkSync(tmpPath); } catch {}
              return;
            }
          }
          fs.renameSync(tmpPath, entryPath);
          if (!existed) {
            pruneCacheDir(entryPath);
          }
        } catch {
          try { fs.unlinkSync(tmpPath); } catch {}
        }
      }

      function acquireLock(cacheKey) {
        const lockPath = path.join(cacheDir, sha256Hex16(cacheKey) + ".lock");
        try {
          fs.mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
        } catch {
          return null;
        }
        const tryOpen = () => {
          const token = process.pid + ":" + crypto.randomBytes(8).toString("hex");
          const fd = fs.openSync(lockPath, "wx", 0o600);
          try {
            fs.writeSync(fd, token + "\n");
          } finally {
            fs.closeSync(fd);
          }
          return { lockPath, token };
        };
        try {
          return tryOpen();
        } catch (err) {
          if (!err || err.code !== "EEXIST") return null;
          try {
            const st = fs.statSync(lockPath);
            if (Date.now() - st.mtimeMs > STALE_LOCK_MS) {
              try { fs.unlinkSync(lockPath); } catch {}
              try {
                return tryOpen();
              } catch {
                return null;
              }
            }
          } catch {}
          return null;
        }
      }

      function releaseLock(lock) {
        if (!lock || !lock.lockPath || !lock.token) return;
        try {
          const current = fs.readFileSync(lock.lockPath, "utf8").trim();
          if (current === lock.token) {
            fs.unlinkSync(lock.lockPath);
          }
        } catch {}
      }

      function readTurnaSnapshot(family, rawProvider, cred) {
        const turnaProvider = TURNA_PROVIDERS[family];
        if (!turnaProvider) return null;
        if (family === "anthropic" && !isAnthropicOAuth(cred)) return null;
        try {
          const turnaDir = process.env.TIVANO_PI_USAGE_TURNA_DIR || path.join(os.homedir(), "Library", "Application Support", "Turna");
          const state = JSON.parse(fs.readFileSync(path.join(turnaDir, "state.json"), "utf8"));
          if (!state || typeof state !== "object" || state.schemaVersion !== 1) return null;
          const paused = state.splitBrainAutoPausedProviders;
          if (Array.isArray(paused) && paused.includes(turnaProvider)) return null;
          if (paused && typeof paused === "object" && !Array.isArray(paused) && paused[turnaProvider]) return null;

          const activeAccountID = state.activeAccountIDs && typeof state.activeAccountIDs[turnaProvider] === "string"
            ? state.activeAccountIDs[turnaProvider].trim()
            : "";
          if (!activeAccountID) return null;

          const accountsData = JSON.parse(fs.readFileSync(path.join(turnaDir, "accounts.json"), "utf8"));
          let account = null;
          if (Array.isArray(accountsData)) {
            account = accountsData.find((a) => a && a.id === activeAccountID) || null;
          } else if (accountsData && typeof accountsData === "object") {
            if (Array.isArray(accountsData.accounts)) {
              account = accountsData.accounts.find((a) => a && a.id === activeAccountID) || null;
            } else if (accountsData.accounts && typeof accountsData.accounts === "object") {
              account = accountsData.accounts[activeAccountID] || null;
            } else if (accountsData[activeAccountID] && typeof accountsData[activeAccountID] === "object") {
              account = accountsData[activeAccountID];
            }
          }
          if (!account || typeof account !== "object") return null;
          if (account.provider && account.provider !== turnaProvider) return null;
          if (account.isEnabled === false) return null;
          if (account.health === "disabled" || account.health === "quarantined") return null;
          if (account.quarantine != null) return null;

          const now = Date.now();
          if (account.quarantinedUntil != null) {
            const qUntil = parseTimestampMs(account.quarantinedUntil);
            if (qUntil !== null && qUntil > now) return null;
          }

          if (!turnaAccountMatchesCredential(family, account, cred)) return null;

          const snapshot = state.snapshots && state.snapshots[activeAccountID];
          if (!snapshot || typeof snapshot !== "object") return null;
          if (snapshot.provider !== turnaProvider || snapshot.accountID !== activeAccountID) return null;
          if (snapshot.partialError != null && snapshot.partialError !== "") return null;

          const fetchedAtMs = parseTimestampMs(snapshot.fetchedAt);
          if (fetchedAtMs === null || now - fetchedAtMs > TURNA_MAX_AGE_MS) return null;

          const windows = [];
          const pushTurnaWindow = (id, w, fallbackTitle) => {
            if (!w || typeof w !== "object" || windows.length >= 12) return;
            const util = parseFinite(w.utilization);
            if (util === null) return;
            const title = windowTitleFromSeconds(w.windowSeconds, fallbackTitle || "Usage limit");
            const item = { id, title, usedPercent: clampPercent(util * 100) };
            const resetsAtMs = parseTimestampMs(w.resetsAt);
            if (resetsAtMs !== null) item.resetsAtMs = resetsAtMs;
            windows.push(item);
          };

          if (turnaProvider === "antigravity" && Array.isArray(snapshot.poolQuotas) && snapshot.poolQuotas.length > 0) {
            for (let i = 0; i < snapshot.poolQuotas.length && windows.length < 12; i++) {
              const pool = snapshot.poolQuotas[i];
              if (!pool || typeof pool !== "object") continue;
              const pw = pool.primaryWindow;
              const util = parseFinite(pw && pw.utilization);
              if (util === null) continue;
              const title = cleanText(pool.displayName, 100) || windowTitleFromSeconds(pw.windowSeconds, "Usage limit");
              const item = {
                id: cleanText(pool.kind, 64) || ("pool-" + i),
                title,
                usedPercent: clampPercent(util * 100),
              };
              const resetsAtMs = parseTimestampMs(pw.resetsAt);
              if (resetsAtMs !== null) item.resetsAtMs = resetsAtMs;
              windows.push(item);
            }
          } else {
            pushTurnaWindow("primary", snapshot.primaryWindow, "5-hour limit");
            pushTurnaWindow("secondary", snapshot.secondaryWindow, "Weekly");
          }

          if (windows.length === 0 && Array.isArray(snapshot.windows)) {
            for (let i = 0; i < snapshot.windows.length && windows.length < 12; i++) {
              const w = snapshot.windows[i];
              if (!w || typeof w !== "object") continue;
              const util = parseFinite(w.utilization);
              if (util === null) continue;
              const title = windowTitleFromSeconds(w.windowSeconds, cleanText(w.label || w.title, 100) || "Usage limit");
              const item = {
                id: cleanText(w.id || w.key, 64) || ("turna-" + i),
                title,
                usedPercent: clampPercent(util * 100),
              };
              const resetsAtMs = parseTimestampMs(w.resetsAt);
              if (resetsAtMs !== null) item.resetsAtMs = resetsAtMs;
              windows.push(item);
            }
          }

          if (snapshot.extraUsage && snapshot.extraUsage.isEnabled === true && windows.length < 12) {
            const extraPct = parseFinite(snapshot.extraUsage.usedPercent);
            if (extraPct !== null) {
              const item = { id: "extra-usage", title: "Extra usage", usedPercent: clampPercent(extraPct) };
              const resetsAtMs = parseTimestampMs(snapshot.extraUsage.resetsAt);
              if (resetsAtMs !== null) item.resetsAtMs = resetsAtMs;
              windows.push(item);
            }
          }
          if (windows.length === 0) return null;

          let planName = null;
          for (const rawTier of [snapshot.tier, snapshot.rawTier, account.subscriptionTier, account.rawTier, account.plan]) {
            planName = formatPlanName(family, rawTier);
            if (planName) break;
          }
          const payload = {
            v: 1,
            provider: rawProvider,
            providerName: providerDisplayName(family),
            source: "turna",
            windows,
            fetchedAtMs,
            refreshable: false,
          };
          if (planName) payload.planName = planName;
          return payload;
        } catch {
          return null;
        }
      }

      function getHeader(headers, name) {
        if (!headers) return null;
        if (typeof headers.get === "function") {
          const v = headers.get(name);
          return typeof v === "string" && v.length > 0 ? v : null;
        }
        if (typeof headers === "object") {
          const target = name.toLowerCase();
          for (const [k, v] of Object.entries(headers)) {
            if (k.toLowerCase() === target) {
              if (typeof v === "string" && v.length > 0) return v;
              if (Array.isArray(v) && typeof v[0] === "string" && v[0].length > 0) return v[0];
            }
          }
        }
        return null;
      }

      function parseRetryAfterMs(headers) {
        const raw = getHeader(headers, "retry-after");
        if (!raw) return 0;
        const sec = parseFinite(raw);
        if (sec !== null && sec > 0) return Math.round(sec * 1000);
        const target = Date.parse(raw);
        if (Number.isFinite(target)) return Math.max(0, target - Date.now());
        return 0;
      }

      function parseCodexHeaders(headers, rawProvider) {
        const windows = [];
        const primaryPct = parseFinite(getHeader(headers, "x-codex-primary-used-percent"));
        if (primaryPct !== null) {
          const item = {
            id: "primary",
            title: windowTitleFromMinutes(getHeader(headers, "x-codex-primary-window-minutes"), "5-hour limit"),
            usedPercent: clampPercent(primaryPct),
          };
          const resetMs = parseTimestampMs(getHeader(headers, "x-codex-primary-reset-at"));
          if (resetMs !== null) item.resetsAtMs = resetMs;
          windows.push(item);
        }
        const secondaryPct = parseFinite(getHeader(headers, "x-codex-secondary-used-percent"));
        if (secondaryPct !== null) {
          const item = {
            id: "secondary",
            title: windowTitleFromMinutes(getHeader(headers, "x-codex-secondary-window-minutes"), "Weekly"),
            usedPercent: clampPercent(secondaryPct),
          };
          const resetMs = parseTimestampMs(getHeader(headers, "x-codex-secondary-reset-at"));
          if (resetMs !== null) item.resetsAtMs = resetMs;
          windows.push(item);
        }
        if (windows.length === 0) return null;
        const payload = {
          v: 1,
          provider: rawProvider,
          providerName: providerDisplayName("openai-codex"),
          source: "headers",
          windows,
          fetchedAtMs: Date.now(),
          refreshable: true,
        };
        const planName = codexPlanName(getHeader(headers, "x-codex-plan-type"));
        if (planName) payload.planName = planName;
        return payload;
      }

      function parseAnthropicHeaders(headers, rawProvider, cachedPlanName) {
        const windows = [];
        const u5 = parseFinite(getHeader(headers, "anthropic-ratelimit-unified-5h-utilization"));
        if (u5 !== null) {
          const item = { id: "five_hour", title: "5-hour limit", usedPercent: clampPercent(u5 * 100) };
          const resetMs = parseTimestampMs(getHeader(headers, "anthropic-ratelimit-unified-5h-reset"));
          if (resetMs !== null) item.resetsAtMs = resetMs;
          windows.push(item);
        }
        const u7 = parseFinite(getHeader(headers, "anthropic-ratelimit-unified-7d-utilization"));
        if (u7 !== null) {
          const item = { id: "seven_day", title: "Weekly", usedPercent: clampPercent(u7 * 100) };
          const resetMs = parseTimestampMs(getHeader(headers, "anthropic-ratelimit-unified-7d-reset"));
          if (resetMs !== null) item.resetsAtMs = resetMs;
          windows.push(item);
        }
        if (windows.length === 0) return null;
        const payload = {
          v: 1,
          provider: rawProvider,
          providerName: providerDisplayName("anthropic"),
          source: "headers",
          windows,
          fetchedAtMs: Date.now(),
          refreshable: true,
        };
        if (cachedPlanName) payload.planName = cachedPlanName;
        return payload;
      }

      async function readBoundedText(response) {
        if (!response.body || typeof response.body.getReader !== "function") {
          const text = await response.text();
          if (Buffer.byteLength(text, "utf8") > MAX_RESPONSE_BYTES) throw new Error("Response too large");
          return text;
        }
        const reader = response.body.getReader();
        const chunks = [];
        let total = 0;
        try {
          while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            if (!value) continue;
            total += value.byteLength;
            if (total > MAX_RESPONSE_BYTES) {
              try { await reader.cancel(); } catch {}
              throw new Error("Response too large");
            }
            chunks.push(Buffer.from(value.buffer, value.byteOffset, value.byteLength));
          }
        } finally {
          try { reader.releaseLock(); } catch {}
        }
        return Buffer.concat(chunks).toString("utf8");
      }

      async function fetchJsonSafe(urlString, headers) {
        const parsedUrl = new URL(urlString);
        if (parsedUrl.protocol !== "https:") throw new Error("HTTPS required");
        const response = await fetch(parsedUrl.toString(), {
          method: "GET",
          headers,
          redirect: "error",
          signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
        });
        const retryAfterMs = parseRetryAfterMs(response.headers);
        let json = null;
        try {
          const text = await readBoundedText(response);
          if (text.trim()) json = JSON.parse(text);
        } catch {}
        return { ok: response.ok, status: response.status, retryAfterMs, json };
      }

      async function fetchProviderUsage(family, model, cred) {
        const rawProvider = model.provider;
        const now = Date.now();
        if (family === "google-ai-ultra") {
          if (!cred || !cred.token || cred.token.startsWith("AIza")) return { skip: true };
          const res = await fetchJsonSafe("https://generativelanguage.googleapis.com/v1alpha:getUsagePerUserQuota", {
            Authorization: "Bearer " + cred.token,
            Accept: "application/json",
          });
          if (!res.ok) return { error: true, status: res.status, retryAfterMs: res.retryAfterMs };
          const root = res.json && typeof res.json === "object" ? res.json : null;
          const remaining = parseFinite(root && (root.remainingPercentage ?? (root.quota && root.quota.remainingPercentage)));
          if (remaining === null) return { error: true, status: 502, retryAfterMs: 0 };
          const item = { id: "monthly", title: "Monthly limit", usedPercent: clampPercent(100 - remaining) };
          const resetMs = parseTimestampMs(root.resetTime ?? (root.quota && root.quota.resetTime));
          if (resetMs !== null) item.resetsAtMs = resetMs;
          return {
            snapshot: {
              v: 1,
              provider: rawProvider,
              providerName: providerDisplayName(family),
              source: "api",
              planName: "AI Ultra",
              windows: [item],
              fetchedAtMs: now,
              refreshable: true,
            },
          };
        }

        if (family === "openai-codex") {
          if (!cred || !cred.token) return { skip: true };
          const headers = { Authorization: "Bearer " + cred.token, Accept: "application/json" };
          const accountId = extractCodexAccountId(cred);
          if (accountId) headers["ChatGPT-Account-Id"] = accountId;
          const res = await fetchJsonSafe("https://chatgpt.com/backend-api/wham/usage", headers);
          if (!res.ok) return { error: true, status: res.status, retryAfterMs: res.retryAfterMs };
          const root = res.json && typeof res.json === "object" ? res.json : null;
          const rl = root && root.rate_limit && typeof root.rate_limit === "object" ? root.rate_limit : null;
          const windows = [];
          const specs = [
            ["primary", rl && rl.primary_window, "5-hour limit"],
            ["secondary", rl && rl.secondary_window, "Weekly"],
          ];
          for (const [id, win, fallbackTitle] of specs) {
            if (!win || typeof win !== "object") continue;
            const pct = parseFinite(win.used_percent);
            if (pct === null) continue;
            const item = {
              id,
              title: windowTitleFromSeconds(win.limit_window_seconds, fallbackTitle),
              usedPercent: clampPercent(pct),
            };
            let resetMs = parseTimestampMs(win.reset_at);
            if (resetMs === null) {
              const afterSec = parseFinite(win.reset_after_seconds);
              if (afterSec !== null && afterSec > 0) resetMs = now + Math.round(afterSec * 1000);
            }
            if (resetMs !== null) item.resetsAtMs = resetMs;
            windows.push(item);
          }
          if (windows.length === 0) {
            return {
              snapshot: {
                v: 1,
                provider: rawProvider,
                providerName: providerDisplayName(family),
                source: "api",
                problem: "No usage windows were reported for this account.",
                problemKind: "noWindows",
                fetchedAtMs: now,
                refreshable: true,
              },
            };
          }
          const payload = {
            v: 1,
            provider: rawProvider,
            providerName: providerDisplayName(family),
            source: "api",
            windows,
            fetchedAtMs: now,
            refreshable: true,
          };
          const planName = codexPlanName(root && root.plan_type);
          if (planName) payload.planName = planName;
          return { snapshot: payload };
        }

        if (family === "anthropic") {
          if (!cred || !cred.token || !isAnthropicOAuth(cred)) return { skip: true };
          const res = await fetchJsonSafe("https://api.anthropic.com/api/oauth/usage", {
            Authorization: "Bearer " + cred.token,
            "anthropic-beta": "oauth-2025-04-20",
            Accept: "application/json",
          });
          if (!res.ok) return { error: true, status: res.status, retryAfterMs: res.retryAfterMs };
          const root = res.json && typeof res.json === "object" ? res.json : null;
          if (!root) return { error: true, status: 502, retryAfterMs: 0 };
          const windows = [];
          if (Array.isArray(root.limits)) {
            for (let i = 0; i < root.limits.length && windows.length < 12; i++) {
              const lim = root.limits[i];
              if (!lim || typeof lim !== "object") continue;
              const pct = parseFinite(lim.percent ?? lim.utilization);
              if (pct === null) continue;
              const kind = typeof lim.kind === "string" ? lim.kind : "";
              const group = capitalizeWord(lim.group) || "Usage";
              const scope = lim.scope && lim.scope.model && typeof lim.scope.model.display_name === "string"
                ? lim.scope.model.display_name.trim()
                : null;
              const title = kind === "session" ? "5-hour limit"
                : kind === "weekly_all" ? "Weekly · all models"
                : (scope ? group + " · " + scope : group);
              const item = { id: (kind || "limit") + "-" + i, title, usedPercent: clampPercent(pct) };
              const resetMs = parseTimestampMs(lim.resets_at);
              if (resetMs !== null) item.resetsAtMs = resetMs;
              windows.push(item);
            }
          }
          if (windows.length === 0) {
            for (const [key, title] of [["five_hour", "5-hour limit"], ["seven_day", "Weekly · all models"]]) {
              const win = root[key];
              if (!win || typeof win !== "object") continue;
              const pct = parseFinite(win.utilization);
              if (pct === null) continue;
              const item = { id: key, title, usedPercent: clampPercent(pct) };
              const resetMs = parseTimestampMs(win.resets_at);
              if (resetMs !== null) item.resetsAtMs = resetMs;
              windows.push(item);
            }
          }
          if (root.extra_usage && root.extra_usage.is_enabled === true) {
            const extraPct = parseFinite(root.extra_usage.utilization);
            if (extraPct !== null && windows.length < 12) {
              windows.push({ id: "extra-usage", title: "Extra usage", usedPercent: clampPercent(extraPct) });
            }
          }
          if (windows.length === 0) {
            return {
              snapshot: {
                v: 1,
                provider: rawProvider,
                providerName: providerDisplayName(family),
                source: "api",
                problem: "No usage windows were reported for this account.",
                problemKind: "noWindows",
                fetchedAtMs: now,
                refreshable: true,
              },
            };
          }
          return {
            snapshot: {
              v: 1,
              provider: rawProvider,
              providerName: providerDisplayName(family),
              source: "api",
              windows,
              fetchedAtMs: now,
              refreshable: true,
            },
          };
        }

        if (family === "zai" || family === "zai-coding-cn" || family === "zhipu") {
          if (!cred || !cred.token) return { skip: true };
          const host = resolveZaiHost(rawProvider, family, model);
          const url = "https://" + host + "/api/monitor/usage/quota/limit";
          const res = await fetchJsonSafe(url, {
            Authorization: "Bearer " + cred.token,
            Accept: "application/json",
          });
          if (!res.ok) return { error: true, status: res.status, retryAfterMs: res.retryAfterMs };
          const root = res.json && typeof res.json === "object" ? res.json : null;
          if (!root || (root.code !== 200 && root.success !== true)) {
            return { error: true, status: 502, retryAfterMs: 0 };
          }
          const data = root.data && typeof root.data === "object" ? root.data : {};
          const entries = Array.isArray(data.limits) ? data.limits : [];
          const windows = [];
          let creditIndex = 0;
          let toolsIndex = 0;
          for (const entry of entries) {
            if (windows.length >= 12 || !entry || typeof entry !== "object") continue;
            const type = typeof entry.type === "string" ? entry.type : "";
            const usage = parseFinite(entry.usage) ?? 0;
            const current = parseFinite(entry.currentValue);
            const reported = parseFinite(entry.percentage);
            let pct = null;
            if (reported !== null) pct = reported;
            else if (current !== null && usage > 0) pct = (current / usage) * 100;
            else continue;
            pct = clampPercent(pct);
            const resetMs = parseTimestampMs(entry.nextResetTime);

            if (type === "CREDIT_LIMIT" || type === "TOKENS_LIMIT") {
              const unit = parseFinite(entry.unit);
              const num = parseFinite(entry.number) ?? 0;
              let minutes = null;
              if (num > 0) {
                if (unit === 3) minutes = num * 60;
                else if (unit === 4) minutes = num * 1440;
                else if (unit === 6) minutes = num * 10080;
                else if (unit === 5) minutes = num * 43200;
              }
              const title = minutes !== null
                ? windowTitleFromMinutes(minutes)
                : (creditIndex === 0 ? "5-hour limit" : "Weekly");
              const item = { id: "credit-" + creditIndex, title, usedPercent: pct };
              if (resetMs !== null) item.resetsAtMs = resetMs;
              if (usage > 0 && current !== null) {
                const remaining = Math.max(0, usage - current);
                item.detailKind = "credits";
                item.detailRemaining = formatCount(remaining);
                item.detailTotal = formatCount(usage);
              }
              windows.push(item);
              creditIndex += 1;
            } else if (type === "TIME_LIMIT") {
              const item = { id: "tools-" + toolsIndex, title: "Monthly · MCP tools", usedPercent: pct };
              if (resetMs !== null) item.resetsAtMs = resetMs;
              if (usage > 0 && current !== null) {
                const remaining = Math.max(0, usage - current);
                item.detailKind = "calls";
                item.detailRemaining = formatCount(remaining);
                item.detailTotal = formatCount(usage);
              }
              windows.push(item);
              toolsIndex += 1;
            }
          }
          if (windows.length === 0) return { error: true, status: 502, retryAfterMs: 0 };
          const level = capitalizeWord(data.level);
          const payload = {
            v: 1,
            provider: rawProvider,
            providerName: providerDisplayName(family),
            source: "api",
            windows,
            fetchedAtMs: now,
            refreshable: true,
          };
          if (level) payload.planName = "Coding Plan " + level;
          return { snapshot: payload };
        }

        if (family === "deepseek") {
          if (!cred || !cred.token) return { skip: true };
          const res = await fetchJsonSafe("https://api.deepseek.com/user/balance", {
            Authorization: "Bearer " + cred.token,
            Accept: "application/json",
          });
          if (!res.ok) return { error: true, status: res.status, retryAfterMs: res.retryAfterMs };
          const root = res.json && typeof res.json === "object" ? res.json : null;
          const info = root && Array.isArray(root.balance_infos) ? root.balance_infos[0] : null;
          const total = parseFinite(info && info.total_balance);
          if (!info || total === null) return { error: true, status: 502, retryAfterMs: 0 };
          const credits = {
            total,
            currency: typeof info.currency === "string" ? info.currency.trim() : "",
            isUsable: typeof root.is_available === "boolean" ? root.is_available : true,
          };
          const toppedUp = parseFinite(info.topped_up_balance);
          const granted = parseFinite(info.granted_balance);
          if (toppedUp !== null) credits.toppedUp = toppedUp;
          if (granted !== null) credits.granted = granted;
          return {
            snapshot: {
              v: 1,
              provider: rawProvider,
              providerName: providerDisplayName(family),
              source: "api",
              credits,
              fetchedAtMs: now,
              refreshable: true,
            },
          };
        }

        if (family === "openrouter") {
          if (!cred || !cred.token) return { skip: true };
          const res = await fetchJsonSafe("https://openrouter.ai/api/v1/credits", {
            Authorization: "Bearer " + cred.token,
            Accept: "application/json",
          });
          if (!res.ok) return { error: true, status: res.status, retryAfterMs: res.retryAfterMs };
          const data = res.json && res.json.data && typeof res.json.data === "object" ? res.json.data : null;
          const totalCredits = parseFinite(data && data.total_credits);
          const totalUsage = parseFinite(data && data.total_usage);
          if (totalCredits === null || totalUsage === null) return { error: true, status: 502, retryAfterMs: 0 };
          const remaining = Math.max(0, totalCredits - totalUsage);
          return {
            snapshot: {
              v: 1,
              provider: rawProvider,
              providerName: providerDisplayName(family),
              source: "api",
              credits: { total: remaining, currency: "USD", isUsable: true },
              fetchedAtMs: now,
              refreshable: true,
            },
          };
        }

        return { skip: true };
      }

      function resolveEffectiveModel(ctx, overrideModel) {
        const candidate = overrideModel || (ctx && ctx.model) || activeModel;
        if (!candidate || typeof candidate.provider !== "string" || !candidate.provider.trim()) return null;
        if (candidate.api === "pi-virtual" && tracedModel && tracedModel.provider) return tracedModel;
        return candidate;
      }

      function emitStatus(ctx, payload) {
        try {
          if (!ctx || !ctx.ui || typeof ctx.ui.setStatus !== "function") return;
          ctx.ui.setStatus(STATUS_KEY, JSON.stringify(payload));
        } catch {}
      }

      function buildReadyPayload(rawProvider, family, refreshable) {
        const payload = {
          v: 1,
          provider: rawProvider,
          source: "ready",
          refreshable: Boolean(refreshable),
        };
        const name = providerDisplayName(family);
        if (name) payload.providerName = name;
        return payload;
      }

      function canFetchFamily(family, cred) {
        if (!family || family === "google-antigravity") return false;
        if (!cred || !cred.token) return false;
        if (cred.type === "oauth" && cred.expired) return false;
        if (family === "anthropic" && !isAnthropicOAuth(cred)) return false;
        if (family === "google-ai-ultra" && cred.token.startsWith("AIza")) return false;
        return true;
      }

      function emitImmediateStatus(ctx, overrideModel) {
        const eff = resolveEffectiveModel(ctx, overrideModel);
        if (!eff) return null;
        const family = resolveFamily(eff.provider);
        if (!family) {
          emitStatus(ctx, buildReadyPayload(eff.provider, null, false));
          return { eff, family: null, cred: null, turna: null, cacheKey: null, entry: null };
        }
        const cred = readAuthCredential(eff.provider, family);
        const turna = readTurnaSnapshot(family, eff.provider, cred);
        if (turna) {
          emitStatus(ctx, turna);
          return { eff, family, cred, turna, cacheKey: null, entry: null };
        }
        const cacheKey = makeCacheKey(family, eff, cred);
        const entry = readCacheEntry(cacheKey);
        if (entry && entry.snapshot) {
          emitStatus(ctx, { ...entry.snapshot, provider: eff.provider, source: "cache" });
        } else {
          const refreshable = family === "google-antigravity" ? false : canFetchFamily(family, cred);
          emitStatus(ctx, buildReadyPayload(eff.provider, family, refreshable));
        }
        return { eff, family, cred, turna: null, cacheKey, entry };
      }

      function isStillActive(ctx, eff, expectedFamily, expectedCacheKey, prefetchedCred) {
        const currentEff = resolveEffectiveModel(ctx, activeModel);
        if (!currentEff || currentEff.provider !== eff.provider) return false;
        const currentFamily = resolveFamily(currentEff.provider);
        if (currentFamily !== expectedFamily) return false;
        const currentCred = prefetchedCred !== undefined ? prefetchedCred : readAuthCredential(currentEff.provider, currentFamily);
        return makeCacheKey(currentFamily, currentEff, currentCred) === expectedCacheKey;
      }

      const LOCK_RECHECK_DELAYS_MS = [300, 1000, 2500, 5000];

      function scheduleLockRecheck(ctx, eff, family, cacheKey, baselineFetchedAtMs, attempt) {
        clearLockRecheck();
        if (attempt >= LOCK_RECHECK_DELAYS_MS.length) return;
        const myGen = sessionGen;
        const delay = LOCK_RECHECK_DELAYS_MS[attempt];
        lockRecheckTimer = setTimeout(() => {
          lockRecheckTimer = null;
          try {
            if (myGen !== sessionGen) return;
            const targetCtx = lastCtx || ctx;
            if (!targetCtx || !isStillActive(targetCtx, eff, family, cacheKey)) return;
            const cached = readCacheEntry(cacheKey);
            if (cached && cached.snapshot && (cached.fetchedAtMs || 0) > baselineFetchedAtMs) {
              emitStatus(targetCtx, { ...cached.snapshot, provider: eff.provider, source: "cache" });
              return;
            }
            scheduleLockRecheck(targetCtx, eff, family, cacheKey, baselineFetchedAtMs, attempt + 1);
          } catch {}
        }, delay);
        if (lockRecheckTimer && typeof lockRecheckTimer.unref === "function") {
          lockRecheckTimer.unref();
        }
      }

      async function refreshUsage(ctx, options) {
        const myGen = sessionGen;
        const force = Boolean(options && options.force);
        const trigger = (options && options.trigger) || "auto";
        const hasPrefetched = Boolean(options && Object.hasOwn(options, "prefetched"));
        const prefetched = hasPrefetched ? options.prefetched : null;
        if (hasPrefetched && !prefetched) return;

        const eff = prefetched ? prefetched.eff : resolveEffectiveModel(ctx, options && options.model);
        if (!eff) return;
        const family = prefetched ? prefetched.family : resolveFamily(eff.provider);
        if (!family) return;

        const cred = prefetched ? prefetched.cred : readAuthCredential(eff.provider, family);
        const turna = prefetched ? prefetched.turna : readTurnaSnapshot(family, eff.provider, cred);
        if (turna) {
          if (!prefetched) emitStatus(ctx, turna);
          return;
        }
        if (family === "google-antigravity") {
          if (!prefetched) emitStatus(ctx, buildReadyPayload(eff.provider, family, false));
          return;
        }

        const cacheKey = (prefetched && prefetched.cacheKey) || makeCacheKey(family, eff, cred);
        const now = Date.now();
        const entry = prefetched ? prefetched.entry : readCacheEntry(cacheKey);
        if (entry && entry.backoffUntilMs && entry.backoffUntilMs > now) {
          if (!prefetched && entry.snapshot) emitStatus(ctx, { ...entry.snapshot, provider: eff.provider, source: "cache" });
          return;
        }

        const lastFetched = Math.max(
          (entry && entry.fetchedAtMs) || 0,
          lastFetchByKey.get(cacheKey) || 0
        );
        const age = lastFetched > 0 ? now - lastFetched : Infinity;
        if (force) {
          if (age < FORCE_MIN_AGE_MS) {
            if (!prefetched && entry && entry.snapshot) emitStatus(ctx, { ...entry.snapshot, provider: eff.provider, source: "cache" });
            return;
          }
        } else if (trigger === "agent_end") {
          if (age < agentEndIntervalForFamily(family)) return;
        } else {
          if (entry && entry.snapshot && age < ttlForFamily(family)) {
            if (!prefetched) emitStatus(ctx, { ...entry.snapshot, provider: eff.provider, source: "cache" });
            return;
          }
        }

        if (!canFetchFamily(family, cred)) {
          if (!prefetched && entry && entry.snapshot) emitStatus(ctx, { ...entry.snapshot, provider: eff.provider, source: "cache" });
          return;
        }

        if (inFlight.has(cacheKey)) return;
        const lock = acquireLock(cacheKey);
        if (!lock) {
          scheduleLockRecheck(ctx, eff, family, cacheKey, (entry && entry.fetchedAtMs) || 0, 0);
          return;
        }
        clearLockRecheck();

        inFlight.add(cacheKey);
        try {
          const freshEntry = readCacheEntry(cacheKey);
          const recheckNow = Date.now();
          if (freshEntry && freshEntry.backoffUntilMs && freshEntry.backoffUntilMs > recheckNow) {
            if (freshEntry.snapshot) emitStatus(ctx, { ...freshEntry.snapshot, provider: eff.provider, source: "cache" });
            return;
          }
          const freshAge = freshEntry && freshEntry.fetchedAtMs ? recheckNow - freshEntry.fetchedAtMs : Infinity;
          const minAge = force
            ? FORCE_MIN_AGE_MS
            : (trigger === "agent_end" ? agentEndIntervalForFamily(family) : ttlForFamily(family));
          if (freshEntry && freshEntry.snapshot && freshAge < minAge) {
            emitStatus(ctx, { ...freshEntry.snapshot, provider: eff.provider, source: "cache" });
            return;
          }

          const requestStartedAt = Date.now();
          let result;
          try {
            result = await fetchProviderUsage(family, eff, cred);
          } catch {
            result = { error: true, status: 0, retryAfterMs: 0 };
          }
          if (myGen !== sessionGen) return;
          if (!result || result.skip) return;

          const doneAt = Date.now();
          const postEntry = readCacheEntry(cacheKey);
          if (postEntry && postEntry.snapshot && (postEntry.fetchedAtMs || 0) > requestStartedAt) {
            return;
          }
          lastFetchByKey.set(cacheKey, doneAt);

          if (result.snapshot) {
            writeCacheEntry(cacheKey, {
              snapshot: result.snapshot,
              fetchedAtMs: doneAt,
              updatedAtMs: doneAt,
              backoffUntilMs: 0,
            });
            const targetCtx = lastCtx || ctx;
            if (isStillActive(targetCtx, eff, family, cacheKey)) {
              emitStatus(targetCtx, result.snapshot);
            }
            return;
          }

          const status = result.status || 0;
          let backoffMs = 60000;
          if (status === 429) {
            backoffMs = Math.min(86400000, Math.max(300000, result.retryAfterMs || 0));
          } else if (status === 401 || status === 403) {
            backoffMs = 300000;
          }
          const isAuth = status === 401 || status === 403;
          const problemSnapshot = {
            v: 1,
            provider: eff.provider,
            providerName: providerDisplayName(family),
            source: "api",
            problem: isAuth
              ? "Usage authentication failed. Re-sign in or run a turn to refresh credentials."
              : (status === 429 ? "Usage check is temporarily rate-limited." : "Usage is temporarily unavailable."),
            problemKind: isAuth ? "authentication" : "unavailable",
            fetchedAtMs: doneAt,
            refreshable: true,
          };
          const cachedSnapshot = (!isAuth && freshEntry && freshEntry.snapshot) ? freshEntry.snapshot : problemSnapshot;
          writeCacheEntry(cacheKey, {
            snapshot: cachedSnapshot,
            fetchedAtMs: (freshEntry && freshEntry.fetchedAtMs) || doneAt,
            updatedAtMs: doneAt,
            backoffUntilMs: doneAt + backoffMs,
          });
          const targetCtx = lastCtx || ctx;
          if (isStillActive(targetCtx, eff, family, cacheKey) && (isAuth || !freshEntry || !freshEntry.snapshot)) {
            emitStatus(targetCtx, problemSnapshot);
          }
        } finally {
          if (myGen === sessionGen) inFlight.delete(cacheKey);
          releaseLock(lock);
        }
      }

      pi.on("session_start", (_event, ctx) => {
        try {
          lastCtx = ctx;
          if (ctx && ctx.model) activeModel = ctx.model;
          const prefetched = emitImmediateStatus(ctx, activeModel);
          void refreshUsage(ctx, { force: false, trigger: "session_start", prefetched }).catch(() => {});
        } catch {}
      });

      pi.on("model_select", (event, ctx) => {
        try {
          lastCtx = ctx;
          clearLockRecheck();
          const nextModel = (event && event.model) || (ctx && ctx.model) || null;
          if (!nextModel || nextModel.api !== "pi-virtual" || (activeModel && activeModel.id !== nextModel.id)) {
            tracedModel = null;
          }
          activeModel = nextModel;
          const prefetched = emitImmediateStatus(ctx, activeModel);
          void refreshUsage(ctx, { force: false, trigger: "model_select", model: activeModel, prefetched }).catch(() => {});
        } catch {}
      });

      pi.on("message_end", (event, ctx) => {
        try {
          if (ctx) lastCtx = ctx;
          const msg = event && event.message;
          if (!msg || msg.role !== "assistant") return;
          if (msg.stopReason === "error" || msg.errorMessage) return;
          if (typeof msg.provider !== "string" || !msg.provider.trim()) return;
          if (msg.api === "pi-virtual") return;
          const prevProvider = tracedModel ? tracedModel.provider : null;
          tracedModel = {
            provider: msg.provider.trim(),
            id: typeof msg.model === "string" ? msg.model : "",
            api: typeof msg.api === "string" ? msg.api : "",
            baseUrl: typeof msg.baseUrl === "string" ? msg.baseUrl : undefined,
          };
          const current = (ctx && ctx.model) || activeModel;
          if (current && current.api === "pi-virtual" && prevProvider !== tracedModel.provider) {
            const prefetched = emitImmediateStatus(ctx, current);
            void refreshUsage(ctx, { force: false, trigger: "message_end", prefetched }).catch(() => {});
          }
        } catch {}
      });

      pi.on("after_provider_response", (event, ctx) => {
        try {
          if (ctx) lastCtx = ctx;
          const hintModel = event && event.model && typeof event.model.provider === "string" ? event.model : null;
          const eff = resolveEffectiveModel(ctx, hintModel);
          if (!eff) return;
          const family = resolveFamily(eff.provider);
          if (family !== "openai-codex" && family !== "anthropic") return;
          const headers = (event && event.headers) || (event && event.response && event.response.headers);
          if (!headers) return;
          const cred = readAuthCredential(eff.provider, family);
          if (family === "anthropic" && !isAnthropicOAuth(cred)) return;
          const cacheKey = makeCacheKey(family, eff, cred);
          if (!isStillActive(ctx, eff, family, cacheKey, cred)) return;
          let parsed;
          if (family === "openai-codex") {
            parsed = parseCodexHeaders(headers, eff.provider);
          } else {
            const existing = readCacheEntry(cacheKey);
            parsed = parseAnthropicHeaders(headers, eff.provider, existing && existing.snapshot ? existing.snapshot.planName : null);
          }
          if (!parsed) return;
          const now = Date.now();
          const sig = JSON.stringify([parsed.planName || null, parsed.windows]);
          const prev = lastHeaderEmitByKey.get(cacheKey);
          if (prev && prev.sig === sig && now - prev.atMs < HEADER_THROTTLE_MS) return;
          lastHeaderEmitByKey.set(cacheKey, { sig, atMs: now });
          writeCacheEntry(cacheKey, {
            snapshot: parsed,
            fetchedAtMs: now,
            updatedAtMs: now,
            backoffUntilMs: 0,
          });
          lastFetchByKey.set(cacheKey, now);
          emitStatus(ctx, parsed);
        } catch {}
      });

      pi.on("agent_end", (_event, ctx) => {
        try {
          if (ctx) lastCtx = ctx;
          void refreshUsage(ctx, { force: false, trigger: "agent_end" }).catch(() => {});
        } catch {}
      });

      pi.on("session_shutdown", () => {
        try {
          sessionGen += 1;
          clearLockRecheck();
          activeModel = null;
          tracedModel = null;
          lastCtx = null;
          lastRefreshCommandAt = 0;
          inFlight.clear();
          lastFetchByKey.clear();
          lastHeaderEmitByKey.clear();
        } catch {}
      });

      if (typeof pi.registerCommand === "function") {
        pi.registerCommand("tivano-usage-refresh", {
          description: "Refresh active provider usage",
          handler: async (_args, ctx) => {
            try {
              const activeCtx = ctx || lastCtx;
              if (!activeCtx) return;
              const now = Date.now();
              if (now - lastRefreshCommandAt < REFRESH_COOLDOWN_MS) {
                emitImmediateStatus(activeCtx, activeModel);
                return;
              }
              lastRefreshCommandAt = now;
              void refreshUsage(activeCtx, { force: true, trigger: "command" }).catch(() => {});
            } catch {}
          },
        });
      }
    }
    """#
}
