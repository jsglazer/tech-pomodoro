import { connect, type Socket } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";

import type { Command, Status } from "./status.ts";

export const socketPath = join(homedir(), "Library/Application Support/tech-pomodoro/control.sock");

/** The connection to TechPomodoro. Reconnects for as long as the plugin runs. */
export class Client {
	/** Undefined while TechPomodoro is not running. */
	status: Status | undefined;
	#socket: Socket | undefined;
	readonly #path: string;
	readonly #onChange: () => void;
	readonly #retryMs: number;

	constructor(path: string, onChange: () => void, retryMs = 3000) {
		this.#path = path;
		this.#onChange = onChange;
		this.#retryMs = retryMs;
	}

	start(): void {
		const socket = connect(this.#path);
		let buffer = "";
		socket.setEncoding("utf8");
		socket.on("connect", () => (this.#socket = socket));
		socket.on("data", (chunk) => {
			buffer += chunk;
			const lines = buffer.split("\n");
			buffer = lines.pop() ?? "";
			for (const line of lines) {
				try {
					this.status = JSON.parse(line) as Status;
				} catch {
					continue;
				}
				this.#onChange();
			}
		});
		// "close" always follows "error", and does the reconnecting.
		socket.on("error", () => {});
		socket.on("close", () => {
			this.#socket = undefined;
			if (this.status) {
				this.status = undefined;
				this.#onChange();
			}
			setTimeout(() => this.start(), this.#retryMs);
		});
	}

	send(command: Command): void {
		this.#socket?.write(`${command}\n`);
	}
}
