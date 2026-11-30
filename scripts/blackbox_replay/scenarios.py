from __future__ import annotations

from pathlib import Path
from typing import Any, Callable, Dict, Optional, Sequence, Tuple

from .assertions import assert_persisted_thread
from .common import ExpectedTurn
from .peers import PROVIDERS, ProviderSpec
from .runner import (
    AppRunner,
    ControlCLI,
    _poll_until,
    _wait_app_ready,
    _wait_for_disk_running_partial,
    _wait_library_last_status,
    _wait_providers_ready,
)


def run_provider_scenarios(
    spec: ProviderSpec,
    cli: ControlCLI,
    runner: AppRunner,
    replay_dir: Path,
    storage_dir: Path,
    peer_state: Path,
    current_instance: str,
    record_step: Callable[[str, Callable[[], Dict[str, Any]]], Dict[str, Any]],
    required_providers: Optional[Sequence[str]] = None,
) -> Tuple[str, Dict[str, Any], Dict[str, Any]]:
    """Run Scenarios 1, 2, 3 for a single provider. Returns (latest_instance, provider_report, sample_for_neg_a)."""
    provider = spec.provider_id
    prefix = spec.reply_prefix
    wait_providers = (
        tuple(required_providers)
        if required_providers is not None
        else tuple(p.provider_id for p in PROVIDERS)
    )
    report: Dict[str, Any] = {}
    sample_for_neg_a: Dict[str, Any] = {}

    # ── Scenario 1: Normal completed turn ──
    def _scenario_1() -> Dict[str, Any]:
        thread_id, create_ticket = cli.create_thread(provider)
        prompt = f"REPLAY_NORMAL:{provider}-1"
        send_ticket, turn_id = cli.send_text(thread_id, prompt)
        outcome = cli.wait_operation(send_ticket, terminal_states=("ended",), timeout=45.0)
        if outcome.get("turnStatus") != "completed":
            raise RuntimeError(f"Scenario 1 ({provider}) expected turnStatus=='completed', got {outcome!r}")
        _wait_library_last_status(storage_dir, thread_id, "completed", timeout=10.0)
        cli_thread = cli.thread(thread_id)
        cli_history = cli.history_all(thread_id)
        persisted = assert_persisted_thread(
            storage_dir,
            thread_id,
            cli_thread,
            cli_history,
            [
                ExpectedTurn(
                    turn_id=turn_id,
                    status="completed",
                    user_contains=prompt,
                    assistant_contains=f"{prefix} reply [{prompt}].",
                    require_turn_end=True,
                )
            ],
            expected_last_status="completed",
            expect_active_turn_id=None,
        )
        return {
            "thread_id": thread_id,
            "create_ticket": create_ticket,
            "send_ticket": send_ticket,
            "turn_id": turn_id,
            "persisted": persisted,
        }

    s1 = record_step(f"{provider}.scenario_1_normal", _scenario_1)
    report["scenario_1_normal"] = s1
    s1_thread_id = s1["thread_id"]
    s1_turn_id = s1["turn_id"]
    s1_session_id = s1["persisted"]["provider_session_id"]

    # ── Scenario 2: Mid-turn interrupt + follow-up continuation ──
    def _scenario_2() -> Dict[str, Any]:
        tag = f"int-{provider}"
        hold_prompt = f"REPLAY_HOLD:{tag}"
        streaming_marker = peer_state / f"{tag}.streaming"
        cancelled_marker = peer_state / f"{tag}.cancelled"

        send_ticket, int_turn_id = cli.send_text(s1_thread_id, hold_prompt)
        _poll_until(
            f"{streaming_marker} exists",
            lambda: streaming_marker.is_file(),
            timeout=30.0,
            interval=0.05,
        )
        _poll_until(
            f"CLI thread {s1_thread_id} activeTurnID=={int_turn_id}",
            lambda: str(cli.thread(s1_thread_id).get("activeTurnID") or "").lower() == int_turn_id.lower(),
            timeout=15.0,
            interval=0.1,
        )

        int_ticket = cli.interrupt_turn(s1_thread_id, int_turn_id)
        send_outcome = cli.wait_operation(send_ticket, terminal_states=("ended",), timeout=30.0)
        int_outcome = cli.wait_operation(int_ticket, terminal_states=("ended",), timeout=30.0)
        if send_outcome.get("turnStatus") != "interrupted":
            raise RuntimeError(
                f"Scenario 2 ({provider}) send outcome expected turnStatus=='interrupted', got {send_outcome!r}"
            )
        if int_outcome.get("turnStatus") != "interrupted":
            raise RuntimeError(
                f"Scenario 2 ({provider}) interrupt outcome expected turnStatus=='interrupted', got {int_outcome!r}"
            )
        _poll_until(
            f"{cancelled_marker} exists",
            lambda: cancelled_marker.is_file(),
            timeout=10.0,
            interval=0.05,
        )
        _wait_library_last_status(storage_dir, s1_thread_id, "interrupted", timeout=10.0)

        after_int_thread = cli.thread(s1_thread_id)
        after_int_history = cli.history_all(s1_thread_id)
        expected_after_int = [
            ExpectedTurn(
                turn_id=s1_turn_id,
                status="completed",
                user_contains=f"REPLAY_NORMAL:{provider}-1",
                assistant_contains=f"{prefix} reply [REPLAY_NORMAL:{provider}-1].",
                require_turn_end=True,
                require_sharded=True,
            ),
            ExpectedTurn(
                turn_id=int_turn_id,
                status="interrupted",
                user_contains=hold_prompt,
                assistant_contains=f"partial [{tag}]",
                require_turn_end=True,
            ),
        ]
        persisted_after_int = assert_persisted_thread(
            storage_dir,
            s1_thread_id,
            after_int_thread,
            after_int_history,
            expected_after_int,
            expected_last_status="interrupted",
            expect_active_turn_id=None,
            expected_provider_session_id=s1_session_id,
        )

        followup_prompt = f"REPLAY_NORMAL:{provider}-after-int"
        followup_ticket, followup_turn_id = cli.send_text(s1_thread_id, followup_prompt)
        followup_outcome = cli.wait_operation(followup_ticket, terminal_states=("ended",), timeout=45.0)
        if followup_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Scenario 2 ({provider}) follow-up expected turnStatus=='completed', got {followup_outcome!r}"
            )
        _wait_library_last_status(storage_dir, s1_thread_id, "completed", timeout=10.0)
        final_thread = cli.thread(s1_thread_id)
        final_history = cli.history_all(s1_thread_id)
        expected_final = [
            ExpectedTurn(
                turn_id=s1_turn_id,
                status="completed",
                user_contains=f"REPLAY_NORMAL:{provider}-1",
                assistant_contains=f"{prefix} reply [REPLAY_NORMAL:{provider}-1].",
                require_turn_end=True,
                require_sharded=True,
            ),
            ExpectedTurn(
                turn_id=int_turn_id,
                status="interrupted",
                user_contains=hold_prompt,
                assistant_contains=f"partial [{tag}]",
                require_turn_end=True,
                require_sharded=True,
            ),
            ExpectedTurn(
                turn_id=followup_turn_id,
                status="completed",
                user_contains=followup_prompt,
                assistant_contains=f"{prefix} reply [{followup_prompt}].",
                require_turn_end=True,
            ),
        ]
        persisted_final = assert_persisted_thread(
            storage_dir,
            s1_thread_id,
            final_thread,
            final_history,
            expected_final,
            expected_last_status="completed",
            expect_active_turn_id=None,
            expected_provider_session_id=s1_session_id,
        )
        peer_check = spec.assert_resumed(peer_state, s1_session_id, followup_prompt, 0)
        # Capture sharded turn sample for Negative Control (a).
        sample_for_neg_a.update(
            {
                "thread_id": s1_thread_id,
                "turn_id": s1_turn_id,
                "cli_thread": final_thread,
                "cli_history": final_history,
                "expected_turns": expected_final,
                "last_status": "completed",
                "provider_session_id": s1_session_id,
            }
        )
        return {
            "thread_id": s1_thread_id,
            "interrupted_turn_id": int_turn_id,
            "followup_turn_id": followup_turn_id,
            "persisted_after_interrupt": persisted_after_int,
            "persisted_after_followup": persisted_final,
            "peer_session": peer_check,
        }

    report["scenario_2_interrupt_and_resume"] = record_step(f"{provider}.scenario_2_interrupt_and_resume", _scenario_2)

    # ── Scenario 3: SIGKILL mid-turn, restart, verify recovery & follow-up ──
    latest_instance_box = [current_instance]

    def _scenario_3() -> Dict[str, Any]:
        old_instance = latest_instance_box[0]
        thread2_id, _ = cli.create_thread(provider)
        tag = f"kill-{provider}"
        hold_prompt = f"REPLAY_HOLD:{tag}"
        streaming_marker = peer_state / f"{tag}.streaming"

        old_send_ticket, killed_turn_id = cli.send_text(thread2_id, hold_prompt)
        _poll_until(
            f"{streaming_marker} exists",
            lambda: streaming_marker.is_file(),
            timeout=30.0,
            interval=0.05,
        )
        disk_pre_kill = _wait_for_disk_running_partial(
            storage_dir, thread2_id, killed_turn_id, f"partial [{tag}]", timeout=15.0
        )

        kill_rc = runner.sigkill()
        log_path = runner.start()
        new_instance, restart_handshake = _wait_app_ready(
            cli, runner, replay_dir, storage_dir, previous_instance=old_instance
        )
        if new_instance == old_instance:
            raise RuntimeError(f"Expected new instance UUID after restart, still got {new_instance!r}")
        latest_instance_box[0] = new_instance
        _wait_providers_ready(cli, required=wait_providers)

        # Verify old send ticket cannot succeed after restart:
        # 1) `operation <old_ticket>` returns exit 4 (state=='unknown') or exit 2 (instanceMismatch).
        op_rc, op_outcome, op_out, op_err = cli.operation_raw(old_send_ticket)
        op_rejected = (
            (op_rc == 4 and isinstance(op_outcome, dict) and op_outcome.get("state") == "unknown")
            or (op_rc == 2 and "instanceMismatch" in (op_out + op_err))
        )
        if not op_rejected:
            raise RuntimeError(
                f"Expected old send ticket operation query to fail after restart, got "
                f"rc={op_rc} outcome={op_outcome!r} out={op_out!r} err={op_err!r}"
            )

        # 2) Reusing `--operation <old_ticket>` on a write MUST fail with exit 2 and instanceMismatch.
        replay_rc, replay_out, replay_err = cli.raw(
            ["--operation", old_send_ticket, "send", thread2_id, "--text", hold_prompt]
        )
        replay_combined = replay_out + replay_err
        if replay_rc != 2 or "instanceMismatch" not in replay_combined:
            raise RuntimeError(
                f"Expected --operation old ticket replay to fail with exit 2 / instanceMismatch, "
                f"got rc={replay_rc} out={replay_out!r} err={replay_err!r}"
            )

        # Verify thread recovered to interrupted on restart (CLI thread + library.json).
        recovered_cli_thread = _poll_until(
            f"CLI thread {thread2_id} recovered lastStatus=='interrupted'",
            lambda: (
                t
                if (t := cli.thread(thread2_id)).get("lastStatus") == "interrupted"
                and t.get("activeTurnID") is None
                else None
            ),
            timeout=15.0,
            interval=0.1,
        )
        _wait_library_last_status(storage_dir, thread2_id, "interrupted", timeout=10.0)

        # Send follow-up after restart to trigger runtime history load + recovery persistence + new turn.
        after_kill_prompt = f"REPLAY_NORMAL:{provider}-after-kill"
        after_kill_ticket, after_kill_turn_id = cli.send_text(thread2_id, after_kill_prompt)
        after_kill_outcome = cli.wait_operation(after_kill_ticket, terminal_states=("ended",), timeout=45.0)
        if after_kill_outcome.get("turnStatus") != "completed":
            raise RuntimeError(
                f"Scenario 3 ({provider}) post-restart turn expected turnStatus=='completed', got {after_kill_outcome!r}"
            )
        _wait_library_last_status(storage_dir, thread2_id, "completed", timeout=10.0)

        pre_kill_session_id = str(disk_pre_kill["provider_session_id"])
        final_thread = cli.thread(thread2_id)
        final_history = cli.history_all(thread2_id)
        persisted = assert_persisted_thread(
            storage_dir,
            thread2_id,
            final_thread,
            final_history,
            [
                ExpectedTurn(
                    turn_id=killed_turn_id,
                    status="interrupted",
                    user_contains=hold_prompt,
                    assistant_contains=f"partial [{tag}]",
                    require_turn_end=True,
                    require_sharded=True,
                ),
                ExpectedTurn(
                    turn_id=after_kill_turn_id,
                    status="completed",
                    user_contains=after_kill_prompt,
                    assistant_contains=f"{prefix} reply [{after_kill_prompt}].",
                    require_turn_end=True,
                ),
            ],
            expected_last_status="completed",
            expect_active_turn_id=None,
            expected_provider_session_id=pre_kill_session_id,
        )
        peer_resumed = spec.assert_resumed(peer_state, pre_kill_session_id, after_kill_prompt, 1)
        return {
            "thread_id": thread2_id,
            "killed_turn_id": killed_turn_id,
            "after_kill_turn_id": after_kill_turn_id,
            "old_instance": old_instance,
            "new_instance": new_instance,
            "restart_handshake": restart_handshake,
            "sigkill_exit_code": kill_rc,
            "restart_log": str(log_path),
            "disk_pre_kill": disk_pre_kill,
            "old_ticket_operation_check": {"exit_code": op_rc, "state": op_outcome.get("state") if op_outcome else None},
            "old_ticket_replay_check": {"exit_code": replay_rc, "instance_mismatch": True},
            "recovered_last_status": recovered_cli_thread.get("lastStatus"),
            "persisted": persisted,
            "peer_session_resumed": peer_resumed,
        }

    report["scenario_3_sigkill_restart_recovery"] = record_step(
        f"{provider}.scenario_3_sigkill_restart_recovery", _scenario_3
    )
    return latest_instance_box[0], report, sample_for_neg_a
