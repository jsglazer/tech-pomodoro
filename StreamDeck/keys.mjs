// Writes the keys' resting images, drawn by the same code as the live ones. Run after changing src/render.ts.
import { writeFileSync } from "node:fs";
import { commandKey, remainingKey, sittingKey } from "./src/render.ts";

const images = { pause: commandKey("pause"), resume: commandKey("resume"), remaining: remainingKey(), sitting: sittingKey() };
for (const [name, svg] of Object.entries(images)) writeFileSync(`com.jsglazer.tech-pomodoro.sdPlugin/imgs/${name}-key.svg`, `${svg}\n`);
