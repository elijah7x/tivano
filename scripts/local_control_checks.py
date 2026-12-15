#!/usr/bin/env python3
"""Compile/run production local-control code against synthetic data, never the App.

Pass a fresh external artifact directory; no fixtures, binary, caches or logs are
written in source. Keep its path short enough for Darwin's 104-byte socket path.
This is isolated evidence, not signed build, provider, GUI or App performance proof.
"""
import argparse
import datetime
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import textwrap

ROOT = Path(__file__).resolve().parents[1]


def main():
    if sys.flags.optimize:
        raise SystemExit("run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifacts", type=Path)
    args = parser.parse_args()
    output = args.artifacts.expanduser().absolute()
    if not output.is_absolute() or output == ROOT or ROOT in output.parents:
        parser.error("artifacts must be outside the source checkout")
    if output.exists():
        parser.error("use a fresh artifact directory; failure evidence is never overwritten")
    if len(os.fsencode(output / "data/q/control.sock")) >= 104:
        parser.error("artifact path is too long for the isolated Unix socket")
    output.mkdir(parents=True, mode=0o700)
    os.chmod(output, 0o700)
    swift = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    sources = [
        "Tivano/Core/Models/LocalControl.swift",
        "Tivano/Services/Control/ControlSocket.swift",
        "TivanoCLI/ControlClient.swift",
        "Tivano/Services/Control/ControlLedger.swift",
        "Tivano/Services/Control/ControlCLIInstaller.swift",
        "Tivano/Services/Store/ControlHistoryReader.swift",
        "scripts/fixtures/local_control/Checks.swift",
    ]
    command = [swift, "-parse-as-library", "-swift-version", "6", "-strict-concurrency=complete",
               "-target", "arm64-apple-macosx26.0", "-sdk", sdk, "-j", "4",
               "-module-cache-path", str(output / "ModuleCache"),
               *[str(ROOT / item) for item in sources], "-o", str(output / "checks")]
    record = {"started_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
              "compile_command": command, "scope": "synthetic non-GUI; no App product/signing fallback"}
    with (output / "compile.log").open("w") as log:
        result = subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
    record["compile_exit_status"] = result.returncode
    if result.returncode == 0:
        run = [str(output / "checks"), str(output / "data")]
        # Only this process's synthetic data is created, under the supplied artifact root.
        record["run_command"] = run
        with (output / "checks.log").open("w") as log:
            result = subprocess.run(run, cwd=output, stdout=log, stderr=subprocess.STDOUT, timeout=120)
        record["run_exit_status"] = result.returncode
    parser_results = []
    if result.returncode == 0:
        cli = (ROOT / "TivanoCLI/main.swift").read_text()
        assert cli.endswith("exit(CLI.run())\n")
        generated = output / "main.swift"
        branch_parser_checks = textwrap.dedent("""
            extension CLI {
                static func branchParserChecks() throws {
                    let ticket = ControlTicket(instance: UUID())
                    let thread = UUID()
                    let turn = UUID()
                    func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
                        guard condition() else { throw ControlFailure(code: .internalError, detail: label) }
                        print("PASS \\(label)")
                    }
                    func parse(_ values: [String]) throws -> ControlCommand {
                        var args = try Arguments(values)
                        let result = try command(&args, ticket: ticket)
                        try args.finished()
                        return result
                    }
                    func rejects(_ values: [String], _ label: String) throws {
                        do { _ = try parse(values) } catch let failure as ControlFailure {
                            guard [.invalidRequest, .bounds].contains(failure.code) else { throw failure }
                            print("PASS \\(label)")
                            return
                        }
                        throw ControlFailure(code: .internalError, detail: label)
                    }
                    try check(LocalControl.methods.contains("branch"), "LocalControl advertises branch method")
                    guard case .branch(let throughCmd) = try parse(["branch", thread.uuidString, "--turn", turn.uuidString]) else {
                        throw ControlFailure(code: .internalError, detail: "branch default through")
                    }
                    try check(throughCmd.ticket == ticket && throughCmd.threadID == thread && throughCmd.turnID == turn && throughCmd.mode == .through, "branch defaults to through mode")
                    try check(ControlCommand.branch(throughCmd).ticket == ticket, "branch command exposes write ticket")
                    let encoded = try LocalControl.encoder().encode(ControlCommand.branch(throughCmd))
                    let decoded = try LocalControl.decoder().decode(ControlCommand.self, from: encoded)
                    guard case .branch(let roundTripped) = decoded else { throw ControlFailure(code: .internalError, detail: "branch codable") }
                    try check(roundTripped.ticket == ticket && roundTripped.threadID == thread && roundTripped.turnID == turn && roundTripped.mode == .through, "branch command Codable round-trips")
                    guard case .branch(let beforeAfter) = try parse(["branch", thread.uuidString, "--turn", turn.uuidString, "--before"]) else {
                        throw ControlFailure(code: .internalError, detail: "branch --before")
                    }
                    try check(beforeAfter.mode == .before && beforeAfter.threadID == thread && beforeAfter.turnID == turn, "branch accepts --before after --turn")
                    guard case .branch(let beforeFirst) = try parse(["branch", thread.uuidString, "--before", "--turn", turn.uuidString]) else {
                        throw ControlFailure(code: .internalError, detail: "branch --before first")
                    }
                    try check(beforeFirst.mode == .before && beforeFirst.threadID == thread && beforeFirst.turnID == turn, "branch accepts --before before --turn")
                    try rejects(["branch", thread.uuidString], "branch requires --turn")
                    try rejects(["branch", thread.uuidString, "--turn", "not-a-uuid"], "branch validates --turn UUID")
                    try rejects(["branch", thread.uuidString, "--turn", turn.uuidString, "--before", "--before"], "branch rejects duplicate --before")
                    try rejects(["info", "--before"], "--before is rejected outside branch")
                }
            }
            try CLI.branchParserChecks()
        """)
        generated.write_text(cli.removesuffix("exit(CLI.run())\n") + (ROOT / "scripts/fixtures/local_control/CLIParserChecks.swift").read_text() + branch_parser_checks)
        # Validate the exact multiline English help key and every catalog object's key
        # uniqueness without rewriting or extracting strings into the source checkout.
        def unique(pairs):
            values = {}
            for key, value in pairs:
                assert key not in values, "duplicate catalog key: " + key
                values[key] = value
            return values
        catalog = json.loads((ROOT / "Tivano/Resources/Localizable.xcstrings").read_text(), object_pairs_hook=unique)
        usage = textwrap.dedent(cli.split('static let usage = """\n', 1)[1].split('\n    """', 1)[0])
        assert usage == textwrap.dedent("""\
            Tivano local control (the app must already be running and manually enabled in Settings › Connections).
            Commands: info | providers | projects | threads | thread UUID | history UUID
              create --workspace local|worktree --provider ID [--project UUID] [--model ID] [--hydra on|off]
              send UUID --text TEXT [--continuation automatic|fresh|providerSession|transcript]
              send UUID --stdin [--continuation MODE]
              interrupt UUID --turn UUID
              operation INSTANCE/UUID/TIMESTAMP
              settings get | settings set textGeneration automatic|claude|codex|grok|pi|off
              settings set weatherWindow true|false
            List flags: --limit N --cursor TOKEN
            Thread flags: --archive active|archived|all --role normal|helper|head|all
              --affiliation all|standalone|project|missing_project [--project UUID] [--search TEXT]
            Writes: --operation INSTANCE/UUID/TIMESTAMP reuses an existing ticket in that instance only.
            Save the ticket printed before delivery. A disconnect is not failure; query the ticket instead of repeating the write.
            JSON output reports acceptance, not task success. Expired/restarted outcomes are unknown. No automatic retries or app launch.""")
        for locale in ("zh-Hans", "zh-Hant", "ja", "ko", "fr"):
            unit = catalog["strings"][usage]["localizations"][locale]["stringUnit"]
            assert unit["state"] == "translated" and unit["value"].strip(), locale
        agent_usage = textwrap.dedent(cli.split('static let agentUsage = """\n', 1)[1].split('\n    """', 1)[0])
        assert agent_usage == textwrap.dedent("""\
            Agent bridge (no Local control switch needed; starts Tivano hidden if it is not running):
              agent models [--json]
              agent run [--json] --cwd DIR [--model ID] [--session SID] [--system-prompt TEXT] [--add-dir DIR]... [--image PATH]... [--video PATH]... [--allow-shell] [--strict-session]   (prompt from stdin, NDJSON events on stdout)""")
        for locale in ("zh-Hans", "zh-Hant", "ja", "ko", "fr"):
            unit = catalog["strings"][agent_usage]["localizations"][locale]["stringUnit"]
            assert unit["state"] == "translated" and unit["value"].strip(), ("agentUsage", locale)
        core = (ROOT / "Tivano/Core/Models/LocalControl.swift").read_text()
        messages = re.findall(r'case \.[^:\n]+: "([^"]+)"', core)
        assert len(messages) == 24, "all protocol error message keys must be checked"
        for message in messages:
            for locale in ("zh-Hans", "zh-Hant", "ja", "ko", "fr"):
                unit = catalog["strings"][message]["localizations"][locale]["stringUnit"]
                assert unit["state"] == "translated" and unit["value"].strip(), (message, locale)
        for edition in ["dev", "release", "preview"]:
            binary = output / ("cli-parser-" + edition)
            compile_cli = [swift, "-swift-version", "6", "-target", "arm64-apple-macosx26.0", "-sdk", sdk,
                           "-j", "4", "-module-cache-path", str(output / "ModuleCache"),
                           *(["-D", "DEBUG"] if edition == "dev" else []),
                           *(["-D", "TIVANO_PREVIEW"] if edition == "preview" else []),
                           *[str(ROOT / item) for item in sources[:3]], str(generated), "-o", str(binary)]
            row = {"edition": edition, "compile_command": compile_cli}
            with (output / ("cli-" + edition + "-compile.log")).open("w") as log:
                result = subprocess.run(compile_cli, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
            row["compile_exit_status"] = result.returncode
            if result.returncode == 0:
                with (output / ("cli-" + edition + ".log")).open("w") as log:
                    result = subprocess.run([str(binary)], cwd=output, stdout=log, stderr=subprocess.STDOUT, timeout=30)
                row["run_exit_status"] = result.returncode
            parser_results.append(row)
            if result.returncode:
                break
        record["cli_parser_checks"] = parser_results
        record["localization_help_key"] = "exact English help/error keys have zh-Hans; no duplicate catalog keys"
    record["ended_at"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    (output / "commands.json").write_text(json.dumps(record, indent=2) + "\n")
    print(json.dumps(record, indent=2))
    print((output / ("compile.log" if record["compile_exit_status"] else "checks.log")).read_text())
    for row in parser_results:
        path = output / ("cli-" + row["edition"] + ("-compile.log" if row["compile_exit_status"] else ".log"))
        print(path.read_text())
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
