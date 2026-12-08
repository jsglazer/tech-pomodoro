import { canPerform, type Command, type Status } from "./status.ts";

const colors = { background: "#1a1b1e", text: "#f2f2f2", dim: "#6b6e76", pause: "#f5c542", resume: "#4cc38a", paused: "#ff5c5c" };

const key = (body: string): string =>
	`<svg xmlns="http://www.w3.org/2000/svg" width="144" height="144" viewBox="0 0 144 144"><rect width="144" height="144" fill="${colors.background}"/>${body}</svg>`;

const text = (value: string, y: number, size: number, color: string): string =>
	`<text x="72" y="${y}" font-family="Helvetica, Arial, sans-serif" font-weight="bold" font-size="${size}" fill="${color}" text-anchor="middle">${value}</text>`;

const shapes: Record<Command, (color: string) => string> = {
	pause: (c) => `<rect x="46" y="28" width="18" height="60" rx="4" fill="${c}"/><rect x="80" y="28" width="18" height="60" rx="4" fill="${c}"/>`,
	resume: (c) => `<path d="M50 26 L104 58 L50 90 Z" fill="${c}"/>`,
};

/** Coloured while the button would do something, grey otherwise. */
export function commandKey(command: Command, status: Status | undefined): string {
	const color = canPerform(command, status) ? colors[command] : colors.dim;
	return key(shapes[command](color) + text(command === "pause" ? "Pause" : "Resume", 124, 24, color));
}

function minutesKey(minutes: number | undefined, label: string, paused: boolean): string {
	const color = minutes === undefined ? colors.dim : paused ? colors.paused : colors.text;
	const value = minutes === undefined ? "–" : String(minutes);
	return key(text(value, 84, value.length > 2 ? 60 : 76, color) + text(label, 124, 22, minutes === undefined ? colors.dim : color));
}

const phaseLabels: Record<string, string> = { Work: "Work", Rest: "Rest", "Long Break": "Break", "Session Rest": "Rest" };

/** Minutes left in the timer's phase; red while paused, as in the menu bar. */
export function remainingKey(status: Status | undefined): string {
	const label = status?.phase ? `${phaseLabels[status.phase] ?? "Timer"} left` : "Timer";
	return minutesKey(status?.remainingMinutes, label, status?.paused ?? false);
}

/** Total minutes of the sitting in progress; red while paused. */
export function sittingKey(status: Status | undefined): string {
	return minutesKey(status?.sittingMinutes, "Sitting", status?.paused ?? false);
}
