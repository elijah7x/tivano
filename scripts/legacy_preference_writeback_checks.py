#!/usr/bin/env python3
"""Offline check for the one-time write-back of preferences older builds kept under legacy keys.

Sleep during tasks (`preventSleepDuringTasks`), the weather window (`weatherWindow`,
`showsSkylight`) and the backdrop style (`performanceMode`, `clearerBackdrop`) used to be read
as fallbacks on every launch. `AppSettings.writeBackLegacyPreferences` now copies them into the
current keys once and deletes them, and `init()` reads only the current keys.

Static: the write-back exists once; `init()` calls it once, before the sleep, weather and style
reads; outside it AppSettings.swift never touches the legacy keys.
Dynamic: compiles the production write-back, `resolveWeatherWindowMode` and the two `init()`
read expressions against the real `TaskSleepMode`, `WeatherWindowMode` and `ThemeStyle`. For
each seeded case, the reading after the write-back must equal the reading before it under the
pre-write-back semantics (a fixed copy of 8d0637987's reads), the legacy keys must be gone, a
current key may be written only where a legacy value decided it, and a second run must change
nothing. Defaults live in throwaway suites under a temporary directory; no real defaults,
network or Keychain are touched.
"""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
APP_SETTINGS = ROOT / 'Tivano/App/AppSettings.swift'
TASK_SLEEP = ROOT / 'Tivano/Core/Support/TaskSleepPrevention.swift'
THEME_STYLE = ROOT / 'Tivano/UI/Theme/ThemeStyle.swift'

WRITE_BACK_HEADER = '    static func writeBackLegacyPreferences(_ defaults: UserDefaults) {'
RESOLVE_HEADER = '    static func resolveWeatherWindowMode(_ defaults: UserDefaults) -> WeatherWindowMode {'
INIT_HEAD = '    init() {\n        let defaults = CaptureRun.defaults ?? .standard\n'
WRITE_BACK_CALL = '        Self.writeBackLegacyPreferences(defaults)\n'
SLEEP_READ = '        taskSleepMode = '
STYLE_READ = '        var initialThemeStyle = '
WEATHER_READ = '        weatherWindowMode = Self.resolveWeatherWindowMode(defaults)\n'

KEY_NAMES = ('taskSleepMode', 'preventSleepDuringTasks', 'weatherWindow', 'weatherWindowMode', 'themeStyle')

# Legacy-key uses that must not survive outside the write-back function.
FORBIDDEN_OUTSIDE = (
    (re.compile(r'Key\.preventSleepDuringTasks(?![A-Za-z])'), 'Key.preventSleepDuringTasks'),
    (re.compile(r'Key\.weatherWindow(?![A-Za-z])'), 'Key.weatherWindow'),
    (re.compile(r'"showsSkylight"'), '"showsSkylight"'),
    (re.compile(r'"performanceMode"'), '"performanceMode"'),
    (re.compile(r'"clearerBackdrop"'), '"clearerBackdrop"'),
)

# name, seeded keys, current keys expected afterwards (None = absent).
CASES = (
    ('empty', {}, {}),
    ('sleep-legacy-false', {'preventSleepDuringTasks': False}, {'taskSleepMode': 'off'}),
    ('sleep-legacy-true', {'preventSleepDuringTasks': True}, {}),
    ('sleep-display-legacy-false', {'taskSleepMode': 'display', 'preventSleepDuringTasks': False}, {'taskSleepMode': 'display'}),
    ('sleep-bogus-legacy-false', {'taskSleepMode': 'bogus', 'preventSleepDuringTasks': False}, {'taskSleepMode': 'off'}),
    ('sleep-bogus-alone', {'taskSleepMode': 'bogus'}, {'taskSleepMode': 'bogus'}),
    ('weather-legacy-true', {'weatherWindow': True}, {'weatherWindowMode': 'full'}),
    ('weather-legacy-false', {'weatherWindow': False}, {'weatherWindowMode': 'off'}),
    ('skylight-true', {'showsSkylight': True}, {'weatherWindowMode': 'full'}),
    ('skylight-false', {'showsSkylight': False}, {'weatherWindowMode': 'off'}),
    ('weather-false-outranks-skylight', {'weatherWindow': False, 'showsSkylight': True}, {'weatherWindowMode': 'off'}),
    ('weather-mode-porthole-wins', {'weatherWindowMode': 'porthole', 'weatherWindow': False}, {'weatherWindowMode': 'porthole'}),
    ('weather-mode-bogus-legacy-false', {'weatherWindowMode': 'bogus', 'weatherWindow': False}, {'weatherWindowMode': 'off'}),
    ('weather-mode-bogus-alone', {'weatherWindowMode': 'bogus'}, {'weatherWindowMode': 'bogus'}),
    ('style-performance-on', {'performanceMode': True}, {'themeStyle': 'texture'}),
    ('style-clearer-off', {'clearerBackdrop': False}, {'themeStyle': 'texture'}),
    ('style-legacy-glass', {'performanceMode': False, 'clearerBackdrop': True}, {}),
    ('style-glass-wins', {'themeStyle': 'liquidGlass', 'performanceMode': True}, {'themeStyle': 'liquidGlass'}),
    ('style-bogus-stays', {'themeStyle': 'bogus', 'performanceMode': True}, {'themeStyle': 'bogus'}),
    ('style-create-wins', {'themeStyle': 'create', 'clearerBackdrop': False}, {'themeStyle': 'create'}),
    ('every-legacy-key', {'preventSleepDuringTasks': False, 'weatherWindow': True, 'showsSkylight': False,
                          'performanceMode': True, 'clearerBackdrop': True},
     {'taskSleepMode': 'off', 'weatherWindowMode': 'full', 'themeStyle': 'texture'}),
    ('current-keys-win', {'taskSleepMode': 'system', 'preventSleepDuringTasks': False, 'weatherWindowMode': 'off',
                          'weatherWindow': True, 'themeStyle': 'texture', 'performanceMode': False},
     {'taskSleepMode': 'system', 'weatherWindowMode': 'off', 'themeStyle': 'texture'}),
)

HARNESS = r'''import Foundation

__TASK_SLEEP_MODE__

__THEME_STYLE__

__WEATHER_WINDOW_MODE__

enum Key {
__KEYS__
}

/// Verbatim production code from AppSettings.swift.
enum Production {
__RESOLVE__

__WRITE_BACK__

    static func sleepRead(_ defaults: UserDefaults) -> TaskSleepMode {
        __SLEEP_EXPR__
    }

    static func styleRead(_ defaults: UserDefaults) -> ThemeStyle {
        __STYLE_EXPR__
    }
}

/// The reads before the write-back existed (8d0637987), with legacy fallbacks on every launch.
enum Reference {
    static func sleep(_ defaults: UserDefaults) -> TaskSleepMode {
        TaskSleepMode(rawValue: defaults.string(forKey: "taskSleepMode") ?? "")
            ?? (defaults.object(forKey: "preventSleepDuringTasks") as? Bool == false ? .off : .system)
    }

    static func weather(_ defaults: UserDefaults) -> WeatherWindowMode {
        if let raw = defaults.string(forKey: "weatherWindowMode"),
           let stored = WeatherWindowMode(rawValue: raw) {
            return stored
        }
        if let legacy = (defaults.object(forKey: "weatherWindow") as? Bool)
            ?? (defaults.object(forKey: "showsSkylight") as? Bool) {
            return legacy ? .full : .off
        }
        return .porthole
    }

    static func style(_ defaults: UserDefaults) -> ThemeStyle {
        if let raw = defaults.string(forKey: "themeStyle"),
           let stored = ThemeStyle(rawValue: raw) {
            return stored
        } else if defaults.object(forKey: "themeStyle") != nil {
            return .liquidGlass
        } else if defaults.object(forKey: "performanceMode") as? Bool == true
            || defaults.object(forKey: "clearerBackdrop") as? Bool == false {
            return .texture
        }
        return .liquidGlass
    }
}

let legacyKeys = ["preventSleepDuringTasks", "weatherWindow", "showsSkylight", "performanceMode", "clearerBackdrop"]
let currentKeys = ["taskSleepMode", "weatherWindowMode", "themeStyle"]
var failures = 0

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        failures += 1
    }
}

func snapshot(_ defaults: UserDefaults) -> [String: String] {
    var values: [String: String] = [:]
    for key in legacyKeys + currentKeys {
        guard let value = defaults.object(forKey: key) else { continue }
        values[key] = String(describing: value)
    }
    return values
}

func run(_ index: Int, _ name: String, seed: [String: Any], expected: [String: String]) {
    let base = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory()
    let domain = URL(fileURLWithPath: base, isDirectory: true)
        .appendingPathComponent("writeback-\(index)-\(UUID().uuidString)").path
    guard let defaults = UserDefaults(suiteName: domain) else {
        fputs("FAIL: could not create an isolated UserDefaults suite\n", stderr)
        exit(1)
    }
    defaults.removePersistentDomain(forName: domain)
    defer { defaults.removePersistentDomain(forName: domain) }
    for (key, value) in seed { defaults.set(value, forKey: key) }

    let before = (Reference.sleep(defaults), Reference.weather(defaults), Reference.style(defaults))
    Production.writeBackLegacyPreferences(defaults)
    let after = (Production.sleepRead(defaults), Production.resolveWeatherWindowMode(defaults), Production.styleRead(defaults))
    expect(after.0 == before.0, "\(name): sleep reads \(after.0) after the write-back, \(before.0) before")
    expect(after.1 == before.1, "\(name): weather window reads \(after.1) after the write-back, \(before.1) before")
    expect(after.2 == before.2, "\(name): backdrop style reads \(after.2) after the write-back, \(before.2) before")
    for key in legacyKeys {
        expect(defaults.object(forKey: key) == nil, "\(name): legacy key \(key) survives the write-back")
    }
    for key in currentKeys {
        let actual = defaults.object(forKey: key).map { String(describing: $0) }
        expect(actual == expected[key], "\(name): \(key) is \(actual ?? "absent"), expected \(expected[key] ?? "absent")")
    }

    let settled = snapshot(defaults)
    Production.writeBackLegacyPreferences(defaults)
    expect(snapshot(defaults) == settled, "\(name): a second write-back changed \(settled) to \(snapshot(defaults))")
}

__CASES__

if failures > 0 { exit(1) }
print("cases=__CASE_COUNT__")
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def single_index(source: str, needle: str, label: str) -> int:
    first = source.find(needle)
    if first < 0:
        fail(f'missing marker {needle!r} in {label}')
    if source.find(needle, first + len(needle)) >= 0:
        fail(f'ambiguous marker {needle!r} in {label}')
    return first


def braced_block(source: str, header: str, label: str) -> str:
    start = single_index(source, header, label)
    depth = 0
    for pos in range(source.index('{', start + len(header) - 1), len(source)):
        if source[pos] == '{':
            depth += 1
        elif source[pos] == '}':
            depth -= 1
            if depth == 0:
                return source[start:pos + 1]
    fail(f'unbalanced braces after {header!r} in {label}')
    return ''


def read_expression(init_body: str, prefix: str, label: str) -> str:
    lines = [line for line in init_body.splitlines() if line.startswith(prefix)]
    if len(lines) != 1:
        fail(f'expected exactly one line starting {prefix.strip()!r} in AppSettings.init(), found {len(lines)}')
    expression = lines[0][len(prefix):].strip()
    if not expression:
        fail(f'empty read expression for {label}')
    return expression


def swift_literal(value) -> str:
    if isinstance(value, bool):
        return 'true' if value else 'false'
    return '"' + value + '"'


def swift_dictionary(values: dict, value_type: str) -> str:
    if not values:
        return f'[String: {value_type}]()'
    return '[' + ', '.join(f'"{key}": {swift_literal(value)}' for key, value in values.items()) + ']'


def main() -> None:
    settings = APP_SETTINGS.read_text(encoding='utf-8')
    label = 'AppSettings.swift'

    # Static: one write-back, called first in init(), and no legacy key outside it.
    write_back = braced_block(settings, WRITE_BACK_HEADER, label)
    resolve = braced_block(settings, RESOLVE_HEADER, label)
    init_start = single_index(settings, INIT_HEAD, label)
    init_block = braced_block(settings[init_start:], '    init() {', f'{label} init()')
    if not init_block.startswith(INIT_HEAD + WRITE_BACK_CALL):
        fail('AppSettings.init() must call Self.writeBackLegacyPreferences(defaults) right after creating `defaults`')
    if init_block.count('writeBackLegacyPreferences(') != 1 or settings.count('writeBackLegacyPreferences(') != 2:
        fail('writeBackLegacyPreferences must be declared once and called once, from AppSettings.init()')
    call_at = init_block.index(WRITE_BACK_CALL)
    for marker in (SLEEP_READ, STYLE_READ, WEATHER_READ):
        at = init_block.find(marker)
        if at < 0:
            fail(f'missing {marker.strip()!r} in AppSettings.init()')
        if at < call_at:
            fail(f'{marker.strip()!r} reads before the write-back runs')
    outside = settings.replace(write_back, '', 1)
    for pattern, shown in FORBIDDEN_OUTSIDE:
        if pattern.search(outside):
            fail(f'{shown} is still used outside writeBackLegacyPreferences in {label}')

    keys = []
    for name in KEY_NAMES:
        line = f'        static let {name} = "{name}"'
        single_index(settings, line + '\n', label)
        keys.append(line.replace('        ', '    ', 1))

    sleep_expr = read_expression(init_block, SLEEP_READ, 'taskSleepMode')
    style_expr = read_expression(init_block, STYLE_READ, 'initialThemeStyle')

    cases = '\n'.join(
        f'run({index}, "{name}", seed: {swift_dictionary(seed, "Any")}, expected: {swift_dictionary(expected, "String")})'
        for index, (name, seed, expected) in enumerate(CASES)
    )
    harness = (HARNESS
               .replace('__TASK_SLEEP_MODE__', braced_block(TASK_SLEEP.read_text(encoding='utf-8'),
                                                            'enum TaskSleepMode: String', 'TaskSleepPrevention.swift'))
               .replace('__THEME_STYLE__', braced_block(THEME_STYLE.read_text(encoding='utf-8'),
                                                        'enum ThemeStyle: String', 'ThemeStyle.swift'))
               .replace('__WEATHER_WINDOW_MODE__', braced_block(settings, 'enum WeatherWindowMode: String', label))
               .replace('__KEYS__', '\n'.join(keys))
               .replace('__RESOLVE__', resolve)
               .replace('__WRITE_BACK__', write_back)
               .replace('__SLEEP_EXPR__', sleep_expr)
               .replace('__STYLE_EXPR__', style_expr)
               .replace('__CASES__', cases)
               .replace('__CASE_COUNT__', str(len(CASES))))
    leftover = re.search(r'__[A-Z_]+__', harness)
    if leftover:
        fail(f'unfilled harness placeholder {leftover.group(0)}')

    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    if not sdk:
        fail('xcrun returned an empty macosx SDK path')
    with tempfile.TemporaryDirectory(prefix='tivano-legacy-writeback-') as temp:
        temp_dir = Path(temp)
        source = temp_dir / 'main.swift'
        binary = temp_dir / 'legacy-writeback-checks'
        source.write_text(harness, encoding='utf-8')
        compiled = subprocess.run(['xcrun', 'swiftc', '-sdk', sdk, str(source), '-o', str(binary)],
                                  capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            fail(f'swiftc failed:\n{compiled.stdout}\n{compiled.stderr}')
        executed = subprocess.run([str(binary), str(temp_dir)], capture_output=True, text=True, timeout=60)
        if executed.returncode != 0:
            fail(f'write-back cases failed:\n{executed.stdout}\n{executed.stderr}')
        if f'cases={len(CASES)}' not in executed.stdout:
            fail(f'harness did not run every case:\n{executed.stdout}')

    print(f'PASS: legacy_preference_writeback_checks ({len(CASES)} cases: reads unchanged by the write-back, '
          'legacy keys removed, current keys written only from legacy values, idempotent)')


if __name__ == '__main__':
    main()
