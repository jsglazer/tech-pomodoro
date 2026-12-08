import assert from "node:assert/strict";
import { rmSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { test } from "node:test";

import { Client } from "../src/client.ts";
import { remainingKey, sittingKey } from "../src/render.ts";
import { canPerform } from "../src/status.ts";

test("pause and resume act on the timer or the sitting, never on the iPhone's timer", () => {
	for (const source of ["timer", "sitting"] as const) {
		assert.equal(canPerform("pause", { source, paused: false }), true);
		assert.equal(canPerform("resume", { source, paused: false }), false);
		assert.equal(canPerform("resume", { source, paused: true }), true);
	}
	assert.equal(canPerform("pause", { source: "phone", paused: false }), false);
	assert.equal(canPerform("pause", undefined), false);
});

test("the display keys show the minutes, or a dash", () => {
	assert.match(remainingKey({ source: "timer", paused: false, phase: "Long Break", remainingMinutes: 12 }), />12<.*>Break left</);
	assert.match(sittingKey({ source: "sitting", paused: false, sittingMinutes: 0 }), />0<.*>Sitting</);
	assert.match(sittingKey(undefined), />–</);
});

test("the client reads split lines, sends commands, and reconnects when the app comes back", async () => {
	const path = `/tmp/tp-sd-${process.pid}.sock`;
	const received: string[] = [];
	const until = async (done: () => boolean) => {
		for (let i = 0; i < 200 && !done(); i++) await new Promise((resolve) => setTimeout(resolve, 10));
		assert.ok(done());
	};
	let peer: Socket | undefined;
	const server = createServer((socket) => {
		peer = socket;
		socket.on("data", (data) => received.push(String(data)));
		socket.write('{"paused":false,"source":"ti');
		setTimeout(() => socket.write('mer","remainingMinutes":7}\n'), 20);
	});
	const client = new Client(path, () => {}, 20);
	client.start(); // The app is not running yet.
	await new Promise<void>((resolve) => setTimeout(() => server.listen(path, resolve), 50));
	await until(() => client.status?.remainingMinutes === 7);
	client.send("pause");
	await until(() => received.join("") === "pause\n");
	peer?.destroy();
	await until(() => client.status === undefined);
	await until(() => client.status?.remainingMinutes === 7);
	rmSync(path, { force: true });
	setImmediate(() => process.exit());
});
