/** What TechPomodoro sends, one JSON object per line (`ControlStatus` in TechPomodoroCore). */
export type Status = {
	source: "none" | "timer" | "sitting" | "phone";
	paused: boolean;
	phase?: string;
	remainingMinutes?: number;
	sittingMinutes?: number;
};

export type Command = "pause" | "resume";

/** Whether the command would do anything. The iPhone's timer is display only. */
export function canPerform(command: Command, status: Status | undefined): boolean {
	if (status?.source !== "timer" && status?.source !== "sitting") return false;
	return status.paused === (command === "resume");
}
