import streamDeck, { type KeyDownEvent, SingletonAction, type WillAppearEvent } from "@elgato/streamdeck";

import { Client, socketPath } from "./client.ts";
import { commandKey, remainingKey, sittingKey } from "./render.ts";
import { canPerform, type Command, type Status } from "./status.ts";

const uuid = "com.jsglazer.tech-pomodoro";
const image = (svg: string): string => `data:image/svg+xml,${encodeURIComponent(svg)}`;

/** A key drawn from the app's status. */
class StatusKey extends SingletonAction {
	override readonly manifestId: string;
	readonly #draw: (status: Status | undefined) => string;

	constructor(name: string, draw: (status: Status | undefined) => string) {
		super();
		this.manifestId = `${uuid}.${name}`;
		this.#draw = draw;
	}

	override async onWillAppear(ev: WillAppearEvent): Promise<void> {
		if (ev.action.isKey()) await ev.action.setImage(image(this.#draw(client.status)));
	}

	refresh(): void {
		const svg = image(this.#draw(client.status));
		for (const action of this.actions) {
			if (action.isKey()) action.setImage(svg).catch((error) => streamDeck.logger.error("setImage failed", error));
		}
	}
}

class CommandKey extends StatusKey {
	readonly #command: Command;

	constructor(command: Command) {
		super(command, (status) => commandKey(command, status));
		this.#command = command;
	}

	override async onKeyDown(ev: KeyDownEvent): Promise<void> {
		if (canPerform(this.#command, client.status)) client.send(this.#command);
		else await ev.action.showAlert();
	}
}

const keys = [new CommandKey("pause"), new CommandKey("resume"), new StatusKey("remaining", remainingKey), new StatusKey("sitting", sittingKey)];
const client = new Client(socketPath, () => keys.forEach((key) => key.refresh()));

for (const key of keys) streamDeck.actions.registerAction(key);
await streamDeck.connect();
client.start();
