// Bundles the plugin into the .sdPlugin folder and stamps its manifest with the app's version.
import { readFileSync, writeFileSync } from "node:fs";
import { build } from "esbuild";

const plugin = "com.jsglazer.tech-pomodoro.sdPlugin";
const version = readFileSync("../project.yml", "utf8").match(/MARKETING_VERSION: "([\d.]+)"/)[1];
const manifest = JSON.parse(readFileSync(`${plugin}/manifest.json`, "utf8"));
manifest.Version = `${version}.0`;
writeFileSync(`${plugin}/manifest.json`, `${JSON.stringify(manifest, null, "\t")}\n`);

await build({
	entryPoints: ["src/plugin.ts"],
	outfile: `${plugin}/bin/plugin.js`,
	bundle: true,
	platform: "node",
	format: "esm",
	target: "node20",
	// ws is CommonJS and calls require() for Node's own modules.
	banner: { js: 'import { createRequire } from "node:module"; const require = createRequire(import.meta.url);' },
});
writeFileSync(`${plugin}/bin/package.json`, '{ "type": "module" }\n');
