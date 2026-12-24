import Foundation
import Testing

@Suite("HydraBriefFilter")
struct HydraBriefFilterTests {
    private static let validationNotice = "Make the assigned edits and report; the lead handles all validation."

    private func expectUnchanged(
        _ prompt: String,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let actual = HydraPrompts.withoutVerificationSteps(prompt)
        #expect(
            actual == prompt,
            "\(label): expected prompt to be kept unchanged",
            sourceLocation: sourceLocation
        )
    }

    private func expectKeptLine(
        _ line: String,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(
            !HydraPrompts.isStandaloneVerificationStep(Substring(line)),
            "\(label): expected isStandaloneVerificationStep == false for line: \(line)",
            sourceLocation: sourceLocation
        )
    }

    private func expectStrippedLine(
        _ line: String,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(
            HydraPrompts.isStandaloneVerificationStep(Substring(line)),
            "\(label): expected isStandaloneVerificationStep == true for line: \(line)",
            sourceLocation: sourceLocation
        )
    }

    private func expectStripped(
        keptLines: [String],
        strippedLine: String,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        expectStrippedLine(strippedLine, "\(label) [predicate]", sourceLocation: sourceLocation)
        for kept in keptLines where !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            expectKeptLine(kept, "\(label) [kept line]", sourceLocation: sourceLocation)
        }
        let prompt = (keptLines + [strippedLine]).joined(separator: "\n")
        let expected = keptLines.joined(separator: "\n") + "\n" + Self.validationNotice
        let actual = HydraPrompts.withoutVerificationSteps(prompt)
        #expect(
            actual == expected,
            "\(label): stripped prompt mismatch",
            sourceLocation: sourceLocation
        )
    }

    // MARK: - Regression cases that must be kept verbatim

    @Test("preserves single-line briefs including Remy, Odin 2, bare commands, Chinese, and surrounding blank lines")
    func preservesSingleLineBriefs() {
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
    }

    @Test("preserves multi-line briefs when every non-empty line matches a verification step")
    func preservesAllVerificationMultiLineBriefs() {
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
    }

    @Test("preserves English and Chinese negation lines reminding heads not to run builds or tests")
    func preservesNegationLines() {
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
    }

    @Test("preserves doc edits, Replace steps, and static array literal edits mentioning build/test commands")
    func preservesDocReplaceAndArrayLiteralEdits() {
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
    }

    @Test("preserves read-only investigation steps and chained edit or inspection-flag steps")
    func preservesReadOnlyAndChainedEditSteps() {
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
    }

    @Test("preserves indented and blockquoted command snippets included as task content")
    func preservesIndentedAndBlockquotedSnippets() {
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
    }

    // MARK: - Positive cases that must strip the trailing standalone verification step

    @Test("strips all 16 standalone verification step cases and appends validation notice")
    func stripsStandaloneVerificationSteps() {
        // 1. Indented snippet preserved while trailing standalone check is stripped
        expectStripped(
            keptLines: [
                "1. Add this example to README:",
                "    npm test",
                "2. Keep existing badges intact.",
            ],
            strippedLine: "3. Run npm test",
            "indented snippet preserved while trailing standalone check is stripped"
        )

        // 2. Numbered English imperative swift test
        expectStripped(
            keptLines: [
                "1. Edit Tivano/Core/Models/Hydra.swift to tighten the filter.",
                "2. Keep the doc comment accurate.",
            ],
            strippedLine: "3. Run swift test",
            "numbered English imperative swift test"
        )

        // 3. Bulleted English imperative xcodebuild
        expectStripped(
            keptLines: [
                "- Update the error banner spacing in ChatView.swift.",
                "- Preserve existing accessibility labels.",
            ],
            strippedLine: "- Run `xcodebuild -scheme Tivano build`",
            "bulleted English imperative xcodebuild"
        )

        // 4. Bulleted bare backticked swift test
        expectStripped(
            keptLines: [
                "- Add the missing zh-Hans string in Localizable.xcstrings.",
            ],
            strippedLine: "- `swift test`",
            "bulleted bare backticked swift test"
        )

        // 5. Numbered bare backticked python3 scripts/verify.py
        expectStripped(
            keptLines: [
                "1. Register the new check in scripts/verify.py.",
            ],
            strippedLine: "2. `python3 scripts/verify.py`",
            "numbered bare backticked python3 scripts/verify.py"
        )

        // 6. Finally prefix with python3 scripts/verify.py
        expectStripped(
            keptLines: [
                "1. Fix the parser edge case in Hydra.swift.",
                "2. Preserve existing formatting.",
            ],
            strippedLine: "Finally, run `python3 scripts/verify.py`",
            "Finally prefix with python3 scripts/verify.py"
        )

        // 7. After editing prefix with pytest
        expectStripped(
            keptLines: [
                "1. Fix the fixture path in helper.py.",
            ],
            strippedLine: "After editing, run pytest",
            "After editing prefix with pytest"
        )

        // 8. Chinese 最后， prefix with python3 scripts/verify.py
        expectStripped(
            keptLines: [
                "1. 更新 Hydra.swift 中的过滤逻辑。",
                "2. 保留原有对外方法签名。",
            ],
            strippedLine: "最后，运行 `python3 scripts/verify.py`",
            "Chinese 最后， prefix with python3 scripts/verify.py"
        )

        // 9. Numbered Chinese imperative swift test
        expectStripped(
            keptLines: [
                "1. 修复字符串裁剪边界条件。",
            ],
            strippedLine: "2. 运行 swift test",
            "numbered Chinese imperative swift test"
        )

        // 10. Numbered Chinese pure check noun with confirmation suffix
        expectStripped(
            keptLines: [
                "1. 修复字符串裁剪边界条件。",
            ],
            strippedLine: "2. 运行单元测试确认修改正确",
            "numbered Chinese pure check noun with confirmation suffix"
        )

        // 11. Finally prefix with pure build confirmation phrase
        expectStripped(
            keptLines: [
                "1. Update LayoutMetrics.swift with the new inset values.",
                "2. Keep the public API unchanged.",
            ],
            strippedLine: "Finally, make sure it builds.",
            "Finally prefix with pure build confirmation phrase"
        )

        // 12. After editing prefix with pure build confirmation phrase
        expectStripped(
            keptLines: [
                "1. Rename the private helper in Hydra.swift.",
            ],
            strippedLine: "After editing, verify that it builds.",
            "After editing prefix with pure build confirmation phrase"
        )

        // 13. Bulleted pure build confirmation phrase
        expectStripped(
            keptLines: [
                "- Adjust the padding constant in ChromeCard.swift.",
            ],
            strippedLine: "- Confirm the build.",
            "bulleted pure build confirmation phrase"
        )

        // 14. Asterisk-bulleted pure compile confirmation phrase
        expectStripped(
            keptLines: [
                "* Refactor the helper in Text.swift.",
            ],
            strippedLine: "* Make sure it compiles.",
            "asterisk-bulleted pure compile confirmation phrase"
        )

        // 15. Numbered run the test suite phrase
        expectStripped(
            keptLines: [
                "1. Fix the decoding fallback in Library.swift.",
                "2. Keep backward compatibility for older snapshots.",
            ],
            strippedLine: "3. Run the test suite.",
            "numbered run the test suite phrase"
        )

        // 16. Mixed brief keeping negation step while stripping trailing verification step
        expectStripped(
            keptLines: [
                "1. Edit Tivano/Core/Models/Hydra.swift to tighten the filter.",
                "2. Do not run xcodebuild inside your worktree.",
            ],
            strippedLine: "3. Run `swift test`",
            "mixed brief keeping negation step while stripping trailing verification step"
        )
    }

    // MARK: - Behavioral v2HeadPrompt wiring check

    @Test("v2HeadPrompt filters standalone verification steps and appends lead-validation notice")
    func v2HeadPromptStripsStandaloneVerificationStep() {
        let persona = HydraPersona("Lena", "hydra-head-11", 0x2FB8E6)
        let delegation = HydraDelegation(
            task: "Tighten verification filter",
            prompt: """
            1. Edit Tivano/Core/Models/Hydra.swift to tighten the filter.
            2. Keep the doc comment accurate.
            3. Run `swift test`
            """,
            files: ["Tivano/Core/Models/Hydra.swift"],
            filesGiven: true
        )
        let packet = HydraHandoffPacket(
            request: "Tighten the Hydra brief verification filter.",
            team: [
                HydraHandoffPacket.Member(
                    name: persona.name,
                    task: delegation.task,
                    files: delegation.files
                ),
            ]
        )

        let headPrompt = HydraPrompts.v2HeadPrompt(
            persona: persona,
            delegation: delegation,
            workplace: .ownCopy(path: "/tmp/tivano-head-copy"),
            packet: packet
        )

        let expectedTaskSection = """
        ## Your task: Tighten verification filter
        1. Edit Tivano/Core/Models/Hydra.swift to tighten the filter.
        2. Keep the doc comment accurate.
        \(Self.validationNotice)
        """
        #expect(headPrompt.contains(expectedTaskSection))
        #expect(!headPrompt.contains("3. Run `swift test`"))

        let cleanDelegation = HydraDelegation(
            task: "Document build workflow",
            prompt: "Update README.md to describe `xcodebuild` and `swift test`.",
            files: ["README.md"],
            filesGiven: true
        )
        let cleanPacket = HydraHandoffPacket(
            request: "Document the build workflow.",
            team: [
                HydraHandoffPacket.Member(
                    name: persona.name,
                    task: cleanDelegation.task,
                    files: cleanDelegation.files
                ),
            ]
        )
        let cleanHeadPrompt = HydraPrompts.v2HeadPrompt(
            persona: persona,
            delegation: cleanDelegation,
            workplace: .ownCopy(path: "/tmp/tivano-head-copy"),
            packet: cleanPacket
        )
        #expect(cleanHeadPrompt.contains("## Your task: Document build workflow\nUpdate README.md to describe `xcodebuild` and `swift test`."))
        #expect(!cleanHeadPrompt.contains(Self.validationNotice))
    }
}
