// Hydra head budget for one prompt: pace a head that only reads, ask it to wrap up, then stop
// its tools so it writes the report. The limits and notes come from
// Tivano (`HydraBudget`, sent by TivanoCodeSession.swift).

import type { HydraBudget } from "./protocol.ts";

export const BUDGET_SPENT_REASON = "Budget spent: write your final report now.";

export class HydraTracker {
	private readonly budget: HydraBudget;
	private readonly steer: (text: string) => void;
	private tools = 0;
	/** Tool calls let through the gate: a parallel batch is admitted call by call. */
	private admitted = 0;
	private toolsSinceChange = 0;
	private startedAt = Date.now();
	private wrapUpSent = false;
	private finalSent = false;

	constructor(budget: HydraBudget, steer: (text: string) => void) {
		this.budget = budget;
		this.steer = steer;
	}

	/** True once the hard stop fired: the gate blocks every further tool. */
	get spent(): boolean {
		return this.finalSent;
	}

	/** Called for every `prompt` command: each prompt gets a fresh budget. */
	reset(): void {
		this.tools = 0;
		this.admitted = 0;
		this.toolsSinceChange = 0;
		this.startedAt = Date.now();
		this.wrapUpSent = false;
		this.finalSent = false;
	}

	/**
	 * Reserve one tool call at the gate; false once the budget is spent. Counting at admission
	 * keeps a parallel batch from running past `maxTools` before any of its calls end.
	 */
	admit(): boolean {
		if (this.check()) return false;
		if (this.admitted >= this.budget.maxTools) {
			this.stop();
			return false;
		}
		this.admitted += 1;
		return true;
	}

	/** Account one completed tool execution. A successful edit or write resets the pacing count. */
	onToolEnd(toolName: string, isError: boolean): void {
		this.tools += 1;
		if ((toolName === "edit" || toolName === "write") && !isError) {
			this.toolsSinceChange = 0;
		} else {
			this.toolsSinceChange += 1;
		}
		if (this.check()) return;
		const pacing = this.budget.pacingTools;
		if (pacing > 0 && this.toolsSinceChange > 0 && this.toolsSinceChange % pacing === 0) {
			this.steer(this.budget.pacingNote);
		}
	}

	/**
	 * Fire the wrap-up and the hard stop when their tool count or time is reached, each once.
	 * Returns true when the budget is spent (no further notes are sent after the final one).
	 */
	check(): boolean {
		if (this.finalSent) return true;
		const elapsedSeconds = (Date.now() - this.startedAt) / 1000;
		if (this.tools >= this.budget.maxTools || elapsedSeconds >= this.budget.maxSeconds) {
			this.stop();
			return true;
		}
		if (!this.wrapUpSent && (this.tools >= this.budget.wrapUpTools || elapsedSeconds >= this.budget.wrapUpSeconds)) {
			this.wrapUpSent = true;
			this.steer(this.budget.wrapUpNote + "\n\n" + this.budget.reportTrailer);
		}
		return false;
	}

	private stop(): void {
		if (this.finalSent) return;
		this.finalSent = true;
		this.steer(this.budget.finalNote + "\n\n" + this.budget.reportTrailer);
	}
}
