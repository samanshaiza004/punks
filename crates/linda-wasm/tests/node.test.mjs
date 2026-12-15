// node tests/node.test.mjs [PACKAGE_DIR]   (build it first: npm run build)
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { check } from "./check.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const pkg = path.resolve(process.argv[2] ?? path.join(here, "../../../target/linda-wasm"));
const linda = await import(pathToFileURL(path.join(pkg, "linda_wasm.js")).href);
linda.initSync({ module: await readFile(path.join(pkg, "linda_wasm_bg.wasm")) });
const results = await check(linda, name => readFile(path.join(here, "../../linda/tests/reference", name)));
for (const r of results) console.log(`${r.ok ? "PASS" : "FAIL"} ${r.text}`);
if (results.some(r => !r.ok)) process.exit(1);
