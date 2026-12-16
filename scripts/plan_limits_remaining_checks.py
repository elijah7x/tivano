#!/usr/bin/env python3
"""Offline checks for remaining-quota model logic, provider parsers, UI invariants, and localization.

Two offline check groups (no real network, Keychain, or user data):
1. Compiled Swift harness exercising extracted production code from:
   - Tivano/Services/Providers/PlanLimits.swift (PlanLimits.Window remaining helpers)
   - Tivano/Services/Providers/AntigravitySession.swift (formatBucketTitle, parseUsage, parseUsageText, parseCredits)
   - Tivano/Services/Providers/ZaiAPI.swift (limits(from:) + countFormatter / formatCount)
2. Source and localization invariants across UsageViews.swift, ProviderAccountsSection.swift,
   ProviderAccounts.swift, and Localizable.xcstrings.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
ISO8601 = ROOT / 'Tivano/Core/Support/ISO8601.swift'
PLAN_LIMITS = ROOT / 'Tivano/Services/Providers/PlanLimits.swift'
ANTIGRAVITY_SESSION = ROOT / 'Tivano/Services/Providers/AntigravitySession.swift'
ZAI_API = ROOT / 'Tivano/Services/Providers/ZaiAPI.swift'
PROVIDER_ACCOUNTS = ROOT / 'Tivano/Services/Providers/ProviderAccounts.swift'
USAGE_VIEWS = ROOT / 'Tivano/App/Views/Usage/UsageViews.swift'
ACCOUNTS_SECTION = ROOT / 'Tivano/App/Views/Settings/ProviderAccountsSection.swift'
CATALOG = ROOT / 'Tivano/Resources/Localizable.xcstrings'

REQUIRED_ZH_HANS_KEYS = (
    'Remaining plan limits',
    'Remaining plan limits · %@',
    '%@ remaining',
    '%lld remaining',
    'AI credits',
    '%@ of %@ credits remaining',
    '%@ of %@ calls remaining',
    'Idle',
    'Weekly',
    '5-hour limit',
    'Daily',
    'Monthly',
    'Usage limit',
)


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def mask_swift(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` blanks comments while preserving string literals and line breaks.
    `masked` also blanks string/regex literal interiors so delimiter matching ignores braces in literals.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[tuple[str, int]] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == '//':
                while i < n and source[i] != '\n':
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                code_chars.extend((' ', ' '))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        ch = '\n' if source[i] == '\n' else ' '
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#/':
                code_chars.extend(('#', '/'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        code_chars.extend(('/', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                in_string = '"""'
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                continue
            ch = source[i]
            if ch == '"':
                in_string = '"'
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                continue
            if interp_stack:
                if ch == '(':
                    outer, depth = interp_stack[-1]
                    interp_stack[-1] = (outer, depth + 1)
                elif ch == ')':
                    outer, depth = interp_stack[-1]
                    depth -= 1
                    if depth == 0:
                        interp_stack.pop()
                        in_string = outer
                    else:
                        interp_stack[-1] = (outer, depth)
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
            continue

        if source[i:i + 2] == r'\(':
            code_chars.extend(('\\', '('))
            mask_chars.extend((' ', ' '))
            interp_stack.append((in_string, 1))
            in_string = None
            i += 2
            continue
        if source[i] == '\\' and i + 1 < n:
            nxt = source[i + 1]
            code_chars.extend(('\\', nxt))
            mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
            i += 2
            continue
        if in_string == '"""' and source[i:i + 3] == '"""':
            code_chars.extend(('"', '"', '"'))
            mask_chars.extend((' ', ' ', ' '))
            in_string = None
            i += 3
            continue
        if in_string == '"' and source[i] == '"':
            code_chars.append('"')
            mask_chars.append(' ')
            in_string = None
            i += 1
            continue
        ch = source[i]
        code_chars.append(ch)
        mask_chars.append('\n' if ch == '\n' else ' ')
        i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def _extract_span(source: str, marker: str, label: str, trailing: str = '') -> tuple[str, int, int]:
    code, masked = mask_swift(source)
    start = code.find(marker)
    if start < 0:
        fail(f'{label}: missing marker {marker!r}')
    if code.find(marker, start + len(marker)) >= 0:
        fail(f'{label}: marker {marker!r} found multiple times, expected 1')
    search_from = start + len(marker) - (1 if marker.endswith('{') else 0)
    opening = masked.find('{', search_from)
    if opening < 0:
        fail(f'{label}: missing opening brace for {marker!r}')
    depth = 0
    end = -1
    for pos in range(opening, len(masked)):
        ch = masked[pos]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                end = pos + 1
                break
    if end < 0:
        fail(f'{label}: unbalanced braces for {marker!r}')
    if trailing:
        if source[end:end + len(trailing)] != trailing:
            fail(f'{label}: expected {trailing!r} after {marker!r}')
        end += len(trailing)
    return code, start, end


def extract_declaration(source: str, marker: str, label: str, trailing: str = '') -> str:
    _, start, end = _extract_span(source, marker, label, trailing=trailing)
    return source[start:end] + '\n'


def extract_code_block(source: str, marker: str, label: str) -> str:
    code, start, end = _extract_span(source, marker, label)
    return code[start:end]


HARNESS_CHECKS = r'''
func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func expectClose(_ actual: Double, _ expected: Double, _ message: String, tolerance: Double = 1e-9) {
    expect(!actual.isNaN && abs(actual - expected) <= tolerance,
           "\(message): expected \(expected), got \(actual)")
}

@main struct Checks {
    static func main() {
        let resetDate = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. PlanLimits.Window remaining helpers
        let zeroNil = PlanLimits.Window(id: "w-0-nil", title: "5-hour limit", percent: 0, resetsAt: nil)
        expectClose(zeroNil.remainingFraction, 1.0, "0% used remainingFraction")
        expectClose(zeroNil.remainingPercent, 100.0, "0% used remainingPercent")
        expect(zeroNil.remainingPercentText == "100%", "0% used text, got \(zeroNil.remainingPercentText)")
        expect(zeroNil.isIdle == true, "0% used with resetsAt == nil must be idle")

        let zeroReset = PlanLimits.Window(id: "w-0-reset", title: "5-hour limit", percent: 0, resetsAt: resetDate)
        expectClose(zeroReset.remainingFraction, 1.0, "0% used (with reset) remainingFraction")
        expectClose(zeroReset.remainingPercent, 100.0, "0% used (with reset) remainingPercent")
        expect(zeroReset.remainingPercentText == "100%", "0% used (with reset) text, got \(zeroReset.remainingPercentText)")
        expect(zeroReset.isIdle == false, "0% used with resetsAt != nil must not be idle")

        let used34 = PlanLimits.Window(id: "w-34", title: "Weekly", percent: 34, resetsAt: resetDate)
        expectClose(used34.remainingFraction, 0.66, "34% used remainingFraction")
        expectClose(used34.remainingPercent, 66.0, "34% used remainingPercent")
        expect(used34.remainingPercentText == "66%", "34% used text, got \(used34.remainingPercentText)")
        expect(used34.isIdle == false, "34% used must not be idle")

        let used995 = PlanLimits.Window(id: "w-995", title: "Weekly", percent: 99.5, resetsAt: resetDate)
        expectClose(used995.remainingFraction, 0.005, "99.5% used remainingFraction")
        expectClose(used995.remainingPercent, 0.5, "99.5% used remainingPercent")
        expect(used995.remainingPercentText == "<1%", "99.5% used text must be <1%, got \(used995.remainingPercentText)")
        expect(used995.isIdle == false, "99.5% used must not be idle")

        let used99995 = PlanLimits.Window(id: "w-99995", title: "Weekly", percent: 99.995, resetsAt: resetDate)
        expectClose(used99995.remainingFraction, 0.00005, "99.995% used remainingFraction")
        expectClose(used99995.remainingPercent, 0.005, "99.995% used remainingPercent")
        expect(used99995.remainingPercentText == "<1%", "99.995% used text must be <1%, got \(used99995.remainingPercentText)")
        expect(used99995.isIdle == false, "99.995% used must not be idle")

        let used100 = PlanLimits.Window(id: "w-100", title: "Weekly", percent: 100, resetsAt: resetDate)
        expectClose(used100.remainingFraction, 0.0, "100% used remainingFraction")
        expectClose(used100.remainingPercent, 0.0, "100% used remainingPercent")
        expect(used100.remainingPercentText == "0%", "100% used text, got \(used100.remainingPercentText)")
        expect(used100.isIdle == false, "100% used must not be idle")

        let usedNaN = PlanLimits.Window(id: "w-nan", title: "Weekly", percent: .nan, resetsAt: nil)
        expectClose(usedNaN.remainingFraction, 0.0, "NaN remainingFraction")
        expectClose(usedNaN.remainingPercent, 0.0, "NaN remainingPercent")
        expect(usedNaN.remainingPercentText == "0%", "NaN text, got \(usedNaN.remainingPercentText)")
        expect(usedNaN.isIdle == false, "NaN must not be idle")

        let clampedLow = PlanLimits.Window(id: "w-neg", title: "Weekly", percent: -10, resetsAt: nil)
        expectClose(clampedLow.remainingFraction, 1.0, "-10% used remainingFraction")
        expectClose(clampedLow.remainingPercent, 100.0, "-10% used remainingPercent")
        expect(clampedLow.remainingPercentText == "100%", "-10% used text, got \(clampedLow.remainingPercentText)")
        expect(clampedLow.isIdle == true, "-10% used with resetsAt == nil should be idle")

        let clampedHigh = PlanLimits.Window(id: "w-over", title: "Weekly", percent: 120, resetsAt: nil)
        expectClose(clampedHigh.remainingFraction, 0.0, "120% used remainingFraction")
        expectClose(clampedHigh.remainingPercent, 0.0, "120% used remainingPercent")
        expect(clampedHigh.remainingPercentText == "0%", "120% used text, got \(clampedHigh.remainingPercentText)")
        expect(clampedHigh.isIdle == false, "120% used must not be idle")

        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: 1.0) == "100%", "compact(1.0)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: 0.66) == "66%", "compact(0.66)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: 0.005) == "<1%", "compact(0.005)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: 0.00005) == "<1%", "compact(0.00005)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: 0.0) == "0%", "compact(0.0)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: .nan) == "0%", "compact(.nan)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: -0.2) == "0%", "compact(-0.2)")
        expect(PlanLimits.Window.compactRemainingPercentText(remainingFraction: 1.2) == "100%", "compact(1.2)")

        let creditsZero = PlanLimits.Window(id: "c-0", title: "AI credits", percent: 100, resetsAt: nil, kind: .credits(remaining: 0))
        expect(creditsZero.isIdle == false, ".credits(remaining: 0) must not be idle")
        let creditsZeroIdlePct = PlanLimits.Window(id: "c-0-idle", title: "AI credits", percent: 0, resetsAt: nil, kind: .credits(remaining: 0))
        expect(creditsZeroIdlePct.isIdle == false, ".credits(remaining: 0) with 0% used must not be idle")
        let credits250 = PlanLimits.Window(id: "c-250", title: "AI credits", percent: 0, resetsAt: nil, kind: .credits(remaining: 250))
        expect(credits250.isIdle == false, ".credits(remaining: 250) must not be idle")

        let tinyUsed = PlanLimits.Window(id: "w-tiny", title: "5-hour limit", percent: 0.4, resetsAt: nil)
        expect(tinyUsed.isIdle == false, "0.4% used must not be marked idle")
        let extraZero = PlanLimits.Window(id: "extra-usage", title: "Extra usage", percent: 0, resetsAt: nil)
        expect(extraZero.isIdle == false, "extra-usage with resetsAt == nil must not be marked idle")
        let extraTiny = PlanLimits.Window(id: "extra-usage", title: "Extra usage", percent: 0.4, resetsAt: nil)
        expect(extraTiny.isIdle == false, "extra-usage with 0.4% used must not be marked idle")

        // 2. AntigravitySession.formatBucketTitle
        expect(
            AntigravitySession.formatBucketTitle(group: "Gemini Models", bucket: "Weekly Limit Remaining") == "Gemini · Weekly",
            "Gemini Models + Weekly Limit Remaining"
        )
        expect(
            AntigravitySession.formatBucketTitle(group: "Claude and GPT models", bucket: "Five Hour Limit Remaining") == "Claude and GPT · 5-hour limit",
            "Claude and GPT models + Five Hour Limit Remaining"
        )
        expect(
            AntigravitySession.formatBucketTitle(group: "Custom", bucket: "Quota Limit Remaining") == "Custom · Quota",
            "Custom + Quota Limit Remaining"
        )
        expect(
            AntigravitySession.formatBucketTitle(group: "Custom", bucket: "Burst Remaining") == "Custom · Burst",
            "Custom + Burst Remaining"
        )
        expect(
            AntigravitySession.formatBucketTitle(group: "", bucket: "") == "Models · Usage limit",
            "empty group and bucket"
        )
        expect(
            AntigravitySession.formatBucketTitle(group: nil, bucket: nil) == "Models · Usage limit",
            "nil group and bucket"
        )

        // 3. AntigravitySession.parseUsage (JSON and tab-text fallback)
        guard let agyUsageJSON = JSONValue.parse("""
        {
          "groups": [
            {
              "name": "Gemini Models",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "name": "Weekly Limit Remaining",
                  "remaining_fraction": 0.66,
                  "reset_time": "2026-12-20T00:00:00Z"
                },
                {
                  "id": "gemini-5h",
                  "name": "Five Hour Limit Remaining",
                  "remaining_fraction": 0.005,
                  "reset_time": "2026-12-16T18:00:00Z"
                }
              ]
            }
          ]
        }
        """) else {
            expect(false, "agyUsageJSON failed to parse")
            return
        }
        let jsonWindows = AntigravitySession.parseUsage(agyUsageJSON, fallback: nil)
        expect(jsonWindows.count == 2, "expected 2 JSON usage windows, got \(jsonWindows.count)")
        expect(jsonWindows[0].title == "Gemini · Weekly", "JSON window[0] title: \(jsonWindows[0].title)")
        expect(!jsonWindows[0].title.localizedCaseInsensitiveContains("Remaining"), "JSON window[0] title must omit Remaining")
        expectClose(jsonWindows[0].percent, 34.0, "JSON window[0] consumed percent")
        expect(jsonWindows[0].remainingPercentText == "66%", "JSON window[0] remainingPercentText: \(jsonWindows[0].remainingPercentText)")
        expect(jsonWindows[0].resetsAt != nil, "JSON window[0] resetsAt")
        expect(jsonWindows[0].kind == .quota, "JSON window[0] kind")

        expect(jsonWindows[1].title == "Gemini · 5-hour limit", "JSON window[1] title: \(jsonWindows[1].title)")
        expect(!jsonWindows[1].title.localizedCaseInsensitiveContains("Remaining"), "JSON window[1] title must omit Remaining")
        expectClose(jsonWindows[1].percent, 99.5, "JSON window[1] consumed percent")
        expect(jsonWindows[1].remainingPercentText == "<1%", "JSON window[1] remainingPercentText: \(jsonWindows[1].remainingPercentText)")
        expect(jsonWindows[1].resetsAt != nil, "JSON window[1] resetsAt")

        let usageText = "Claude and GPT models\tFive Hour Limit Remaining\t80%\t2026-12-16T20:00:00Z\nCustom\tQuota Limit Remaining\t100%\n"
        let fallbackWindows = AntigravitySession.parseUsage(nil, fallback: usageText)
        let directTextWindows = AntigravitySession.parseUsageText(usageText)
        expect(fallbackWindows == directTextWindows, "parseUsage(nil, fallback:) must match parseUsageText")
        expect(fallbackWindows.count == 2, "expected 2 fallback usage windows, got \(fallbackWindows.count)")
        expect(fallbackWindows[0].title == "Claude and GPT · 5-hour limit", "text window[0] title: \(fallbackWindows[0].title)")
        expect(!fallbackWindows[0].title.localizedCaseInsensitiveContains("Remaining"), "text window[0] title must omit Remaining")
        expectClose(fallbackWindows[0].percent, 20.0, "text window[0] consumed percent")
        expect(fallbackWindows[0].remainingPercentText == "80%", "text window[0] remainingPercentText: \(fallbackWindows[0].remainingPercentText)")
        expect(fallbackWindows[0].resetsAt != nil, "text window[0] resetsAt")

        expect(fallbackWindows[1].title == "Custom · Quota", "text window[1] title: \(fallbackWindows[1].title)")
        expect(!fallbackWindows[1].title.localizedCaseInsensitiveContains("Remaining"), "text window[1] title must omit Remaining")
        expectClose(fallbackWindows[1].percent, 0.0, "text window[1] consumed percent")
        expect(fallbackWindows[1].remainingPercentText == "100%", "text window[1] remainingPercentText: \(fallbackWindows[1].remainingPercentText)")
        expect(fallbackWindows[1].resetsAt == nil && fallbackWindows[1].isIdle, "text window[1] idle state")

        // 4. AntigravitySession.parseCredits (JSON and text fallback)
        guard let creditsJSON0 = AntigravitySession.parseCredits(JSONValue.parse(#"{"remaining_credits": 0}"#), fallback: nil) else {
            expect(false, "JSON credits(0) returned nil")
            return
        }
        expect(creditsJSON0.title == "AI credits", "JSON credits(0) title: \(creditsJSON0.title)")
        expect(creditsJSON0.kind == .credits(remaining: 0), "JSON credits(0) kind")
        expect(creditsJSON0.isIdle == false, "JSON credits(0) isIdle")

        guard let creditsJSON250 = AntigravitySession.parseCredits(JSONValue.parse(#"{"remaining_credits": 250}"#), fallback: nil) else {
            expect(false, "JSON credits(250) returned nil")
            return
        }
        expect(creditsJSON250.title == "AI credits", "JSON credits(250) title: \(creditsJSON250.title)")
        expect(creditsJSON250.kind == .credits(remaining: 250), "JSON credits(250) kind")
        expect(creditsJSON250.isIdle == false, "JSON credits(250) isIdle")

        guard let creditsText0 = AntigravitySession.parseCredits(nil, fallback: "AI Credits\t0\n") else {
            expect(false, "text credits(0) returned nil")
            return
        }
        expect(creditsText0.title == "AI credits", "text credits(0) title: \(creditsText0.title)")
        expect(creditsText0.kind == .credits(remaining: 0), "text credits(0) kind")
        expect(creditsText0.isIdle == false, "text credits(0) isIdle")

        guard let creditsText250 = AntigravitySession.parseCredits(nil, fallback: "Remaining credits\t250\n") else {
            expect(false, "text credits(250) returned nil")
            return
        }
        expect(creditsText250.title == "AI credits", "text credits(250) title: \(creditsText250.title)")
        expect(creditsText250.kind == .credits(remaining: 250), "text credits(250) kind")
        expect(creditsText250.isIdle == false, "text credits(250) isIdle")

        // 5. ZaiAPI.limits(from:)
        guard let zaiWithCurrentJSON = JSONValue.parse("""
        {
          "data": {
            "level": "pro",
            "limits": [
              {
                "type": "CREDIT_LIMIT",
                "unit": 3,
                "number": 5,
                "usage": 1000,
                "currentValue": 340,
                "percentage": 34,
                "nextResetTime": 1800000000000
              },
              {
                "type": "TIME_LIMIT",
                "usage": 2000,
                "currentValue": 500,
                "percentage": 25
              }
            ]
          }
        }
        """), let zaiWithCurrent = ZaiAPI.limits(from: zaiWithCurrentJSON) else {
            expect(false, "zaiWithCurrent must parse")
            return
        }
        expect(zaiWithCurrent.planName == "Coding Plan Pro", "zaiWithCurrent planName")
        expect(zaiWithCurrent.windows.count == 2, "zaiWithCurrent windows count")
        expect(zaiWithCurrent.windows[0].title == "5-hour limit", "zaiWithCurrent[0] title")
        expectClose(zaiWithCurrent.windows[0].percent, 34.0, "zaiWithCurrent[0] percent")
        expect(zaiWithCurrent.windows[0].remainingPercentText == "66%", "zaiWithCurrent[0] remainingPercentText")
        expect(zaiWithCurrent.windows[0].detail == "660 of 1,000 credits remaining",
               "zaiWithCurrent[0] detail: \(zaiWithCurrent.windows[0].detail ?? "nil")")
        expect(zaiWithCurrent.windows[1].title == "Monthly · MCP tools", "zaiWithCurrent[1] title")
        expectClose(zaiWithCurrent.windows[1].percent, 25.0, "zaiWithCurrent[1] percent")
        expect(zaiWithCurrent.windows[1].remainingPercentText == "75%", "zaiWithCurrent[1] remainingPercentText")
        expect(zaiWithCurrent.windows[1].detail == "1,500 of 2,000 calls remaining",
               "zaiWithCurrent[1] detail: \(zaiWithCurrent.windows[1].detail ?? "nil")")

        guard let zaiMissingCurrentJSON = JSONValue.parse("""
        {
          "data": {
            "level": "max",
            "limits": [
              {
                "type": "TOKENS_LIMIT",
                "unit": 6,
                "number": 1,
                "usage": 1000,
                "percentage": 40
              },
              {
                "type": "TIME_LIMIT",
                "usage": 500,
                "percentage": 50
              }
            ]
          }
        }
        """), let zaiMissingCurrent = ZaiAPI.limits(from: zaiMissingCurrentJSON) else {
            expect(false, "zaiMissingCurrent must parse")
            return
        }
        expect(zaiMissingCurrent.windows.count == 2, "zaiMissingCurrent windows count")
        expect(zaiMissingCurrent.windows[0].title == "Weekly", "zaiMissingCurrent[0] title")
        expectClose(zaiMissingCurrent.windows[0].percent, 40.0, "zaiMissingCurrent[0] percent")
        expect(zaiMissingCurrent.windows[0].detail == nil,
               "zaiMissingCurrent[0] detail must be nil when currentValue is missing")
        expect(zaiMissingCurrent.windows[1].detail == nil,
               "zaiMissingCurrent[1] detail must be nil when currentValue is missing")

        guard let zaiNonPositiveJSON = JSONValue.parse("""
        {
          "data": {
            "limits": [
              {
                "type": "CREDIT_LIMIT",
                "usage": 0,
                "currentValue": 0,
                "percentage": 0
              },
              {
                "type": "TIME_LIMIT",
                "usage": -10,
                "currentValue": 0,
                "percentage": 10
              }
            ]
          }
        }
        """), let zaiNonPositive = ZaiAPI.limits(from: zaiNonPositiveJSON) else {
            expect(false, "zaiNonPositive must parse")
            return
        }
        expect(zaiNonPositive.windows.count == 2, "zaiNonPositive windows count")
        expect(zaiNonPositive.windows[0].detail == nil,
               "zaiNonPositive[0] detail must be nil when usage == 0")
        expect(zaiNonPositive.windows[1].detail == nil,
               "zaiNonPositive[1] detail must be nil when usage < 0")

        guard let zaiUnknownJSON = JSONValue.parse("""
        {
          "data": {
            "limits": [
              {
                "type": "CREDIT_LIMIT",
                "usage": 1000
              },
              {
                "type": "TIME_LIMIT"
              }
            ]
          }
        }
        """) else {
            expect(false, "zaiUnknownJSON must parse")
            return
        }
        expect(ZaiAPI.limits(from: zaiUnknownJSON) == nil,
               "ZaiAPI.limits must omit windows missing both percentage and currentValue")

        guard let zaiMixedUnknownJSON = JSONValue.parse("""
        {
          "data": {
            "limits": [
              {
                "type": "CREDIT_LIMIT",
                "usage": 1000
              },
              {
                "type": "TOKENS_LIMIT",
                "unit": 3,
                "number": 5,
                "usage": 100,
                "currentValue": 20
              }
            ]
          }
        }
        """), let zaiMixed = ZaiAPI.limits(from: zaiMixedUnknownJSON) else {
            expect(false, "zaiMixed must parse valid window while omitting unknown one")
            return
        }
        expect(zaiMixed.windows.count == 1, "zaiMixed must omit unknown window, got \(zaiMixed.windows.count)")
        expectClose(zaiMixed.windows[0].percent, 20.0, "zaiMixed valid window percent")
        expect(zaiMixed.windows[0].remainingPercentText == "80%", "zaiMixed valid window remainingPercentText")

        print("PASS_SWIFT_HARNESS")
    }
}
'''


def run_swift_harness() -> None:
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    for path in (JSON_VALUE, ISO8601, PLAN_LIMITS, ANTIGRAVITY_SESSION, ZAI_API):
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')

    plan_limits_src = read_source(PLAN_LIMITS)
    antigravity_src = read_source(ANTIGRAVITY_SESSION)
    zai_src = read_source(ZAI_API)

    plan_limits_struct = extract_declaration(plan_limits_src, 'struct PlanLimits:', 'PlanLimits.swift')
    window_title_fn = extract_declaration(plan_limits_src, '    nonisolated static func windowTitle(', 'PlanLimits.swift')
    plan_name_fn = extract_declaration(plan_limits_src, '    nonisolated static func planName(', 'PlanLimits.swift')

    format_bucket_fn = extract_declaration(
        antigravity_src, '    nonisolated static func formatBucketTitle(', 'AntigravitySession.swift'
    )
    parse_usage_fn = extract_declaration(
        antigravity_src, '    nonisolated static func parseUsage(', 'AntigravitySession.swift'
    )
    parse_usage_text_fn = extract_declaration(
        antigravity_src, '    nonisolated static func parseUsageText(', 'AntigravitySession.swift'
    )
    parse_credits_fn = extract_declaration(
        antigravity_src, '    nonisolated static func parseCredits(', 'AntigravitySession.swift'
    )

    zai_limits_fn = extract_declaration(
        zai_src, '    static func limits(from json: JSONValue) -> PlanLimits?', 'ZaiAPI.swift'
    )
    zai_formatter = extract_declaration(
        zai_src, '    private static let countFormatter: NumberFormatter = {', 'ZaiAPI.swift', trailing='()'
    )
    zai_format_count_fn = extract_declaration(
        zai_src, '    private static func formatCount(', 'ZaiAPI.swift'
    )

    harness_source = (
        'import Darwin\n'
        'import Foundation\n\n'
        'enum AppText {\n'
        '    static func localized(_ text: String) -> String { text }\n'
        '}\n\n'
        + plan_limits_struct
        + '\n@MainActor enum PlanLimitsReader {\n'
        + window_title_fn
        + plan_name_fn
        + '}\n\n@MainActor enum AntigravitySession {\n'
        + format_bucket_fn
        + parse_usage_fn
        + parse_usage_text_fn
        + parse_credits_fn
        + '}\n\nenum ZaiAPI {\n'
        + zai_limits_fn
        + zai_formatter
        + zai_format_count_fn
        + '}\n'
        + HARNESS_CHECKS
    )

    with tempfile.TemporaryDirectory(prefix='tivano-plan-limits-remaining-') as temp:
        directory = Path(temp)
        swift = directory / 'Checks.swift'
        binary = directory / 'checks'
        swift.write_text(harness_source, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(directory / 'cache'),
        }
        for key in ('DEVELOPER_DIR', 'SDKROOT'):
            if key in os.environ:
                compile_env[key] = os.environ[key]

        compile_cmd = [
            '/usr/bin/xcrun', 'swiftc',
            '-swift-version', '5',
            '-parse-as-library',
            '-module-cache-path', str(directory / 'cache'),
            str(JSON_VALUE),
            str(ISO8601),
            str(swift),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        run_env = {
            'PATH': '/usr/bin:/bin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'LC_ALL': 'en_US.UTF-8',
        }
        ran = subprocess.run([str(binary)], cwd=directory, env=run_env, capture_output=True, text=True, timeout=30)
        if ran.returncode != 0 or 'PASS_SWIFT_HARNESS' not in ran.stdout:
            detail = (ran.stderr or ran.stdout).strip()
            fail(f'swift harness failed (exit {ran.returncode}):\n{detail[-4000:]}')

    print('PASS: Swift harness verified PlanLimits.Window, AntigravitySession, and ZaiAPI remaining-quota behavior.')


def check_thresholds(block: str, var_pattern: str, label: str, failures: list[str]) -> None:
    danger_re = re.compile(var_pattern + r'\s*<=\s*0\.05\b[\s\S]{0,80}?Chrome\.danger')
    warning_re = re.compile(var_pattern + r'\s*<=\s*0\.20\b[\s\S]{0,80}?Chrome\.warning')
    danger_match = danger_re.search(block)
    warning_match = warning_re.search(block)
    if not danger_match:
        failures.append(f'{label}: missing `<= 0.05` Chrome.danger threshold')
    if not warning_match:
        failures.append(f'{label}: missing `<= 0.20` Chrome.warning threshold')
    if danger_match and warning_match and danger_match.start() >= warning_match.start():
        failures.append(f'{label}: `<= 0.05` danger threshold must precede `<= 0.20` warning threshold')


def check_usage_views(failures: list[str]) -> None:
    source = read_source(USAGE_VIEWS)
    plan_limits_view = extract_code_block(source, 'struct PlanLimitsView: View', 'UsageViews.swift')
    for marker in ('"Remaining plan limits"', '"Remaining plan limits · %@"'):
        if marker not in plan_limits_view:
            failures.append(f'UsageViews.swift: PlanLimitsView missing {marker}')

    limit_row = extract_code_block(source, 'private struct LimitRow: View', 'UsageViews.swift')
    for marker in (
        'window.remainingFraction',
        'window.remainingPercentText',
        'window.isIdle',
        '"%@ remaining"',
        '"%lld remaining"',
        '"Idle"',
    ):
        if marker not in limit_row:
            failures.append(f'UsageViews.swift: LimitRow missing {marker}')

    kind_switch = extract_code_block(limit_row, 'switch window.kind', 'UsageViews.swift (LimitRow)')
    credits_match = re.search(r'\bcase\s+\.credits\b', kind_switch)
    quota_match = re.search(r'\bcase\s+\.quota\b', kind_switch)
    if not credits_match or not quota_match:
        failures.append('UsageViews.swift: LimitRow switch window.kind must handle both `.credits` and `.quota`')
    else:
        case_positions = sorted(m.start() for m in re.finditer(r'\b(?:case\s+\.|default\s*:)', kind_switch))

        def branch_slice(start: int) -> str:
            following = [pos for pos in case_positions if pos > start]
            end = following[0] if following else len(kind_switch)
            return kind_switch[start:end]

        credits_branch = branch_slice(credits_match.start())
        quota_branch = branch_slice(quota_match.start())
        if 'UsageBar(' in credits_branch:
            failures.append('UsageViews.swift: LimitRow must omit UsageBar for `.credits`')
        if '"%lld remaining"' not in credits_branch:
            failures.append('UsageViews.swift: LimitRow `.credits` branch must format with `"%lld remaining"`')
        if 'UsageBar(' not in quota_branch:
            failures.append('UsageViews.swift: LimitRow `.quota` branch must render UsageBar')
        if 'window.isIdle' not in quota_branch or '"Idle"' not in quota_branch:
            failures.append('UsageViews.swift: LimitRow `.quota` branch must handle `window.isIdle` with `"Idle"`')

    bar_tint = extract_code_block(limit_row, 'private static func barTint(', 'UsageViews.swift (LimitRow)')
    check_thresholds(bar_tint, r'remainingFraction', 'UsageViews.swift (LimitRow.barTint)', failures)

    value_tint = extract_code_block(limit_row, 'private static func valueTint(', 'UsageViews.swift (LimitRow)')
    check_thresholds(value_tint, r'remainingFraction', 'UsageViews.swift (LimitRow.valueTint)', failures)

    usage_bar = extract_code_block(source, 'struct UsageBar: View', 'UsageViews.swift')
    if not re.search(r'let\s+fillWidth\b[\s\S]{0,120}?clamped\s*<=\s*0[\s\S]{0,120}?\?\s*0\b', usage_bar):
        failures.append('UsageViews.swift: UsageBar must clamp fillWidth to 0 when clamped <= 0')


def check_provider_accounts_section(failures: list[str]) -> None:
    source = read_source(ACCOUNTS_SECTION)
    full_code, _ = mask_swift(source)
    if '"%@ · %lld%%"' in full_code:
        failures.append('ProviderAccountsSection.swift: must not use bare `"%@ · %lld%%"` quota format')

    support = extract_code_block(source, 'private enum AccountSupport', 'ProviderAccountsSection.swift')
    windows_fn = extract_code_block(support, 'static func windows(', 'ProviderAccountsSection.swift (AccountSupport)')
    if '$0.kind == .quota' not in windows_fn:
        failures.append('ProviderAccountsSection.swift: AccountSupport.windows must filter `$0.kind == .quota`')

    summary_fn = extract_code_block(support, 'static func windowSummary(', 'ProviderAccountsSection.swift (AccountSupport)')
    if 'remainingPercentText' not in summary_fn:
        failures.append('ProviderAccountsSection.swift: AccountSupport.windowSummary must use `remainingPercentText`')
    if '"%@ remaining"' not in summary_fn:
        failures.append('ProviderAccountsSection.swift: AccountSupport.windowSummary must format with `"%@ remaining"`')
    if '"%@ · %lld%%"' in summary_fn:
        failures.append('ProviderAccountsSection.swift: AccountSupport.windowSummary must not use bare `"%@ · %lld%%"`')

    tint_fn = extract_code_block(support, 'static func summaryTint(', 'ProviderAccountsSection.swift (AccountSupport)')
    check_thresholds(tint_fn, r'window\.remainingFraction', 'ProviderAccountsSection.swift (AccountSupport.summaryTint)', failures)


def check_provider_accounts(failures: list[str]) -> None:
    source = read_source(PROVIDER_ACCOUNTS)
    receive_fn = extract_code_block(source, 'func receiveLimits(', 'ProviderAccounts.swift')
    if '$0.kind == .quota' not in receive_fn:
        failures.append('ProviderAccounts.swift: receiveLimits must filter `$0.kind == .quota`')

    usable_peak_fn = extract_code_block(source, 'private func usablePeak(', 'ProviderAccounts.swift')
    if '$0.kind == .quota' not in usable_peak_fn:
        failures.append('ProviderAccounts.swift: usablePeak must filter `$0.kind == .quota`')


def check_localization(failures: list[str]) -> None:
    raw = read_source(CATALOG)
    try:
        catalog = json.loads(raw)
    except json.JSONDecodeError as error:
        failures.append(f'Localizable.xcstrings: invalid JSON ({error})')
        return
    strings = catalog.get('strings')
    if not isinstance(strings, dict):
        failures.append('Localizable.xcstrings: missing top-level `strings` object')
        return
    for key in REQUIRED_ZH_HANS_KEYS:
        entry = strings.get(key)
        zh = ''
        if isinstance(entry, dict):
            zh = (
                entry.get('localizations', {})
                .get('zh-Hans', {})
                .get('stringUnit', {})
                .get('value', '')
            )
        if not isinstance(zh, str) or not zh.strip():
            failures.append(f'Localizable.xcstrings: missing zh-Hans translation for {key!r}')


def run_source_and_localization_invariants() -> None:
    failures: list[str] = []
    check_usage_views(failures)
    check_provider_accounts_section(failures)
    check_provider_accounts(failures)
    check_localization(failures)
    if failures:
        for message in failures:
            print(f'FAIL: {message}', file=sys.stderr)
        raise SystemExit(1)
    print(
        f'PASS: Source invariants and {len(REQUIRED_ZH_HANS_KEYS)} zh-Hans localizations verified '
        'for remaining-quota UI and account filtering.'
    )


def main() -> None:
    if sys.flags.optimize:
        raise SystemExit('run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled')
    run_swift_harness()
    run_source_and_localization_invariants()


if __name__ == '__main__':
    main()
