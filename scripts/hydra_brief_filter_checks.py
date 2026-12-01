#!/usr/bin/env python3
"""Offline guard for Hydra brief verification-step filtering."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'Tivano/Core/Models/Hydra.swift'
PROMPTS_V2 = ROOT / 'Tivano/Core/Models/HydraPrompts+V2.swift'

START_MARKER = '// MARK: - Verification step filter'
END_MARKER = 'static func landingLine('
REQUIRED_SIGNATURES = (
    'static func withoutVerificationSteps(_ prompt: String) -> String',
    'static func isStandaloneVerificationStep(_ rawLine: Substring) -> Bool',
)


def function_body(text, marker):
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find('{', start + len(marker))
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def extract_filter_slice(models_text, failures):
    start = models_text.find(START_MARKER)
    if start < 0:
        failures.append(
            f'could not find start marker {START_MARKER!r} in Tivano/Core/Models/Hydra.swift'
        )
        return None
    end = models_text.find(END_MARKER, start)
    if end < 0:
        failures.append(
            f'could not find end marker {END_MARKER!r} after {START_MARKER!r} in Tivano/Core/Models/Hydra.swift'
        )
        return None

    start_line = models_text.rfind('\n', 0, start)
    slice_start = 0 if start_line < 0 else start_line + 1
    end_line = models_text.rfind('\n', 0, end)
    slice_end = end if end_line < slice_start else end_line

    lines = models_text[slice_start:slice_end].splitlines()
    while lines and (not lines[-1].strip() or lines[-1].lstrip().startswith('///')):
        lines.pop()

    extracted = '\n'.join(lines)
    if not extracted.strip():
        failures.append(
            f'extracted verification step filter slice between {START_MARKER!r} and {END_MARKER!r} is empty'
        )
        return None
    return extracted


def resolve_swiftc_command():
    try:
        probe = subprocess.run(
            ['xcrun', '--find', 'swiftc'],
            capture_output=True,
            text=True,
            timeout=30,
        )
    except FileNotFoundError:
        probe = None
    except subprocess.TimeoutExpired:
        return None, 'timed out locating swiftc via xcrun'
    if probe is not None and probe.returncode == 0 and probe.stdout.strip():
        return ['xcrun', 'swiftc'], None
    fallback = shutil.which('swiftc')
    if fallback:
        return [fallback], None
    detail = f' ({probe.stderr.strip()})' if probe is not None and probe.stderr.strip() else ''
    return None, f'swiftc is required for behavioural brief-filter checks but was not found{detail}'


HARNESS_TEMPLATE = r'''import Foundation

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum HydraPrompts {
__FILTER_SLICE__
}

private let validationNotice = "Make the assigned edits and report; the lead handles all validation."

private func expectUnchanged(_ prompt: String, _ label: String) {
    let actual = HydraPrompts.withoutVerificationSteps(prompt)
    precondition(
        actual == prompt,
        "\(label): expected prompt to be kept unchanged.\nExpected:\n\(prompt)\nActual:\n\(actual)"
    )
}

private func expectKeptLine(_ line: String, _ label: String) {
    precondition(
        !HydraPrompts.isStandaloneVerificationStep(Substring(line)),
        "\(label): expected isStandaloneVerificationStep == false for line: \(line)"
    )
}

private func expectStrippedLine(_ line: String, _ label: String) {
    precondition(
        HydraPrompts.isStandaloneVerificationStep(Substring(line)),
        "\(label): expected isStandaloneVerificationStep == true for line: \(line)"
    )
}

private func expectStripped(
    keptLines: [String],
    strippedLine: String,
    _ label: String
) {
    expectStrippedLine(strippedLine, "\(label) [predicate]")
    for kept in keptLines where !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        expectKeptLine(kept, "\(label) [kept line]")
    }
    let prompt = (keptLines + [strippedLine]).joined(separator: "\n")
    let expected = keptLines.joined(separator: "\n") + "\n" + validationNotice
    let actual = HydraPrompts.withoutVerificationSteps(prompt)
    precondition(
        actual == expected,
        "\(label): stripped prompt mismatch.\nExpected:\n\(expected)\nActual:\n\(actual)"
    )
}

@main
enum HydraBriefFilterChecks {
    static func main() {
        // (a) Regression cases that must be kept verbatim

        // Single-line task briefs (Remy & Odin 2 scenarios, plus bare single-line commands)
        expectUnchanged(
            "Update Tivano/Core/Models/Hydra.swift so xcodebuild, swift test, and pytest mentions in briefs are not stripped.",
            "single-line Remy brief with build/test tools"
        )
        expectUnchanged(
            "Inspect Oort/beread/beread/AGENTS.md and replace outdated npm run build and eslint notes with the current workflow.",
            "single-line Odin 2 brief with build/test tools"
        )
        expectUnchanged(
            "Run swift test",
            "single-line imperative verification command"
        )
        expectUnchanged(
            "`python3 scripts/verify.py`",
            "single-line bare backticked verification command"
        )
        expectUnchanged(
            "检查 scripts/verify.py 中 xcodebuild 与 swift test 的触发条件并汇总。",
            "single-line Chinese brief with build/test tools"
        )
        expectUnchanged(
            "\nRun xcodebuild -scheme Tivano build\n",
            "single-line verification command with surrounding blank lines"
        )

        // Multi-line briefs where every non-empty line matches a verification step (must not empty the brief)
        expectUnchanged(
            """
            1. Run `swift build`
            2. Run `swift test`
            """,
            "all-verification numbered multi-line brief"
        )
        expectUnchanged(
            """
            - Run `xcodebuild -scheme Tivano build`

            - Run `python3 scripts/verify.py`
            Finally, make sure it builds.
            """,
            "all-verification bulleted multi-line brief with blank line"
        )

        // English and Chinese negation lines reminding heads not to run builds/tests
        let englishNegationLines = [
            "1. Update Tivano/Core/Models/Hydra.swift with the tightened filter.",
            "2. Do not run xcodebuild or swift test; the lead handles verification.",
            "3. Never run pytest or npm test in your worktree.",
            "4. Don't run swiftlint or cargo build.",
        ]
        for line in englishNegationLines {
            expectKeptLine(line, "English negation line")
        }
        expectUnchanged(englishNegationLines.joined(separator: "\n"), "multi-line brief with English negations")

        let chineseNegationLines = [
            "1. 修改 scripts/hydra_brief_filter_checks.py 并补充用例。",
            "2. 切勿运行 xcodebuild 或 swift test。",
            "3. 不要跑 pytest 或 python3 scripts/verify.py，由主代理统一验证。",
            "4. 请勿执行 npm run build 或运行测试。",
        ]
        for line in chineseNegationLines {
            expectKeptLine(line, "Chinese negation line")
        }
        expectUnchanged(chineseNegationLines.joined(separator: "\n"), "multi-line brief with Chinese negations")

        // Editing docs, configs, or static array literals that mention build/test commands
        let docEditLines = [
            "7. Update README.md links for the new layout.",
            "8. Oort/beread/beread/AGENTS.md: update the build section to document `xcodebuild` and `swift test` instead of `npm run build`.",
        ]
        for line in docEditLines {
            expectKeptLine(line, "doc edit with path prefix")
        }
        expectUnchanged(docEditLines.joined(separator: "\n"), "doc edit brief with path prefix")

        let replaceLines = [
            "1. Open docs/packaging.md.",
            "2. Replace `npm test` with `pnpm test` and `swift build` with `xcodebuild -scheme Tivano build`.",
        ]
        for line in replaceLines {
            expectKeptLine(line, "Replace ... with ... step")
        }
        expectUnchanged(replaceLines.joined(separator: "\n"), "brief with Replace ... with ...")

        let arrayLiteralLines = [
            "1. Open Tivano/Core/Models/Hydra.swift.",
            "2. Update the static array literal [\"xcodebuild\", \"swift build\", \"swift test\", \"pytest\", \"gradle\", \"eslint\"] to keep only real build commands.",
            "3. Add \"python3 scripts/verify.py\" to the static verification commands array.",
        ]
        for line in arrayLiteralLines {
            expectKeptLine(line, "static array literal edit")
        }
        expectUnchanged(arrayLiteralLines.joined(separator: "\n"), "brief editing static array literal")

        // Read-only investigation steps: Search/Inspect/Read, git log, and code-behavior verification
        let readOnlyLines = [
            "1. Search the codebase for `xcodebuild` and `swift test` invocations.",
            "2. Inspect scripts/verify.py to see how `pytest` and `swift build` are triggered.",
            "3. Read docs/operations/build-host-ci.md for `npm run build` references.",
            "4. Run git log -n 5",
            "5. Verify that Hydra.swift handles empty arrays.",
            "6. Run tests/generate_fixtures.py --dry-run",
            "7. Run python3 tests/generate_fixtures.py --dry-run",
            "8. 运行测试数据生成脚本查看输出字段。",
            "9. Summarize your findings concisely.",
        ]
        for line in readOnlyLines {
            expectKeptLine(line, "read-only investigation line")
        }
        expectUnchanged(readOnlyLines.joined(separator: "\n"), "read-only investigation brief")

        // Steps chaining an edit or investigation action, or running inspection-only flags
        let chainedEditLines = [
            "1. Edit Foo.swift to fix the nil guard and make sure it builds.",
            "2. Edit Bar.swift to handle empty prompts, then run swift test.",
            "3. Run `swift test` and update Fixtures/expected.json with the new keys.",
            "4. Run `xcodebuild -list` and update docs/schemes.md with the scheme names.",
            "5. Run `xcodebuild -list` and report available schemes.",
            "6. Run `pytest --collect-only` and list discovered suites.",
            "7. Run `python3 scripts/verify.py --list`.",
            "8. Report any remaining discrepancies.",
        ]
        for line in chainedEditLines {
            expectKeptLine(line, "chained edit/investigation or inspection-flag line")
        }
        expectUnchanged(chainedEditLines.joined(separator: "\n"), "brief with chained edit/investigation actions")

        // Indented and quoted command snippets included as task content
        expectUnchanged(
            """
            1. Add this example to README:
                npm test
            2. Keep existing badges intact.
            """,
            "4-space indented command snippet under README example"
        )
        expectUnchanged(
            """
            1. Add these lines to CONTRIBUTING.md:
              - Run npm test
            2. Save the file.
            """,
            "2-space indented bullet snippet under content introducer"
        )
        expectUnchanged(
            """
            1. Preserve the quoted warning in docs/testing.md:
            > Run swift test
            2. Fix the broken anchor link below it.
            """,
            "blockquoted command snippet"
        )
        expectStripped(
            keptLines: [
                "1. Add this example to README:",
                "    npm test",
                "2. Keep existing badges intact.",
            ],
            strippedLine: "3. Run npm test",
            "indented snippet preserved while trailing standalone check is stripped"
        )

        // (b) Positive cases that must strip the trailing standalone verification step

        expectStripped(
            keptLines: [
                "1. Edit Tivano/Core/Models/Hydra.swift to tighten the filter.",
                "2. Keep the doc comment accurate.",
            ],
            strippedLine: "3. Run swift test",
            "numbered English imperative swift test"
        )

        expectStripped(
            keptLines: [
                "- Update the error banner spacing in ChatView.swift.",
                "- Preserve existing accessibility labels.",
            ],
            strippedLine: "- Run `xcodebuild -scheme Tivano build`",
            "bulleted English imperative xcodebuild"
        )

        expectStripped(
            keptLines: [
                "- Add the missing zh-Hans string in Localizable.xcstrings.",
            ],
            strippedLine: "- `swift test`",
            "bulleted bare backticked swift test"
        )

        expectStripped(
            keptLines: [
                "1. Register the new check in scripts/verify.py.",
            ],
            strippedLine: "2. `python3 scripts/verify.py`",
            "numbered bare backticked python3 scripts/verify.py"
        )

        expectStripped(
            keptLines: [
                "1. Fix the parser edge case in Hydra.swift.",
                "2. Preserve existing formatting.",
            ],
            strippedLine: "Finally, run `python3 scripts/verify.py`",
            "Finally prefix with python3 scripts/verify.py"
        )

        expectStripped(
            keptLines: [
                "1. Fix the fixture path in helper.py.",
            ],
            strippedLine: "After editing, run pytest",
            "After editing prefix with pytest"
        )

        expectStripped(
            keptLines: [
                "1. 更新 Hydra.swift 中的过滤逻辑。",
                "2. 保留原有对外方法签名。",
            ],
            strippedLine: "最后，运行 `python3 scripts/verify.py`",
            "Chinese 最后， prefix with python3 scripts/verify.py"
        )

        expectStripped(
            keptLines: [
                "1. 修复字符串裁剪边界条件。",
            ],
            strippedLine: "2. 运行 swift test",
            "numbered Chinese imperative swift test"
        )

        expectStripped(
            keptLines: [
                "1. 修复字符串裁剪边界条件。",
            ],
            strippedLine: "2. 运行单元测试确认修改正确",
            "numbered Chinese pure check noun with confirmation suffix"
        )

        expectStripped(
            keptLines: [
                "1. Update LayoutMetrics.swift with the new inset values.",
                "2. Keep the public API unchanged.",
            ],
            strippedLine: "Finally, make sure it builds.",
            "Finally prefix with pure build confirmation phrase"
        )

        expectStripped(
            keptLines: [
                "1. Rename the private helper in Hydra.swift.",
            ],
            strippedLine: "After editing, verify that it builds.",
            "After editing prefix with pure build confirmation phrase"
        )

        expectStripped(
            keptLines: [
                "- Adjust the padding constant in ChromeCard.swift.",
            ],
            strippedLine: "- Confirm the build.",
            "bulleted pure build confirmation phrase"
        )

        expectStripped(
            keptLines: [
                "* Refactor the helper in Text.swift.",
            ],
            strippedLine: "* Make sure it compiles.",
            "asterisk-bulleted pure compile confirmation phrase"
        )

        expectStripped(
            keptLines: [
                "1. Fix the decoding fallback in Library.swift.",
                "2. Keep backward compatibility for older snapshots.",
            ],
            strippedLine: "3. Run the test suite.",
            "numbered run the test suite phrase"
        )

        expectStripped(
            keptLines: [
                "1. Edit Tivano/Core/Models/Hydra.swift to tighten the filter.",
                "2. Do not run xcodebuild inside your worktree.",
            ],
            strippedLine: "3. Run `swift test`",
            "mixed brief keeping negation step while stripping trailing verification step"
        )
    }
}
'''


def compile_and_run_swift(swiftc_cmd, filter_slice, failures):
    source = HARNESS_TEMPLATE.replace('__FILTER_SLICE__', filter_slice)
    with tempfile.TemporaryDirectory(prefix='tivano-hydra-brief-filter-') as temp:
        directory = Path(temp)
        swift_file = directory / 'Checks.swift'
        binary = directory / 'checks'
        swift_file.write_text(source, encoding='utf-8')
        try:
            build = subprocess.run(
                [*swiftc_cmd, '-swift-version', '6', '-parse-as-library', str(swift_file), '-o', str(binary)],
                capture_output=True,
                text=True,
                timeout=90,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f'failed to invoke swiftc for HydraBriefFilter: {exc}')
            return
        if build.returncode != 0:
            detail = (build.stderr or build.stdout).strip()
            failures.append(f'extracted HydraBriefFilter harness failed to compile:\n{detail}')
            return
        try:
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f'failed to execute compiled HydraBriefFilter harness: {exc}')
            return
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()
            failures.append(f'HydraBriefFilter behavioural assertions failed:\n{detail}')


def main():
    failures = []
    models = MODELS.read_text(encoding='utf-8')
    prompts_v2 = PROMPTS_V2.read_text(encoding='utf-8')

    v2_head_prompt = function_body(prompts_v2, 'static func v2HeadPrompt(')
    if v2_head_prompt is None:
        failures.append('could not extract HydraPrompts.v2HeadPrompt(); update the extraction marker')
    elif 'withoutVerificationSteps(delegation.prompt)' not in v2_head_prompt:
        failures.append(
            'HydraPrompts.v2HeadPrompt() is missing withoutVerificationSteps(delegation.prompt)'
        )

    filter_slice = extract_filter_slice(models, failures)
    signatures_ok = True
    if filter_slice is not None:
        for signature in REQUIRED_SIGNATURES:
            if signature not in filter_slice:
                signatures_ok = False
                failures.append(
                    f'verification step filter slice is missing required declaration: {signature}'
                )

    swiftc_cmd, swiftc_error = resolve_swiftc_command()
    if swiftc_cmd is None:
        failures.append(swiftc_error)
    elif filter_slice is not None and signatures_ok:
        compile_and_run_swift(swiftc_cmd, filter_slice, failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: Hydra brief verification-step filter preserves non-verification briefs and strips standalone verification steps')
    return 0


if __name__ == '__main__':
    sys.exit(main())
