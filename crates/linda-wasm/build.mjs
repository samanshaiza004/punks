// Builds the JavaScript package: node crates/linda-wasm/build.mjs OUT_DIR [--measure-only]
// --measure-only leaves out representations and comparisons.
// Needs the wasm32-unknown-unknown target and the wasm-bindgen-cli version named in Cargo.toml.
import { execFileSync } from "node:child_process";
import { readFileSync, statSync } from "node:fs";
import { createHash } from "node:crypto";
import { gzipSync } from "node:zlib";
import { homedir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const [out, ...flags] = process.argv.slice(2);
if (!out || flags.some(f => f !== "--measure-only")) { console.error("usage: build.mjs OUT_DIR [--measure-only]"); process.exit(2); }
// Panic messages hold source paths. Make them the same on every computer, and free of anyone's user name.
const home = process.env.CARGO_HOME ?? path.join(homedir(), ".cargo");
const flagsFor = [[home, "/cargo"], [root, "/linda"]].flatMap(([from, to]) => ["--remap-path-prefix", `${from}=${to}`]);
const env = { ...process.env, CARGO_ENCODED_RUSTFLAGS: flagsFor.join("\x1f") };
const run = (cmd, args) => execFileSync(cmd, args, { cwd: root, stdio: "inherit", env });

const wanted = /wasm-bindgen = "=([\d.]+)"/.exec(readFileSync(path.join(root, "crates/linda-wasm/Cargo.toml"), "utf8"))[1];
const found = execFileSync("wasm-bindgen", ["--version"]).toString().trim().split(" ")[1];
if (found !== wanted) { console.error(`wasm-bindgen-cli is ${found}; this needs ${wanted}: cargo install wasm-bindgen-cli --version ${wanted} --locked`); process.exit(1); }

run("cargo", ["build", "--locked", "--profile", "wasm", "--target", "wasm32-unknown-unknown", "-p", "linda-wasm", ...(flags.length ? ["--no-default-features"] : [])]);
run("wasm-bindgen", ["--target", "web", "--remove-name-section", "--remove-producers-section", "--out-dir", path.resolve(out), path.join(root, "target/wasm32-unknown-unknown/wasm/linda_wasm.wasm")]);
for (const f of ["linda_wasm_bg.wasm", "linda_wasm.js"]) {
  const file = path.join(path.resolve(out), f), bytes = readFileSync(file);
  console.log(`${f}: ${statSync(file).size} bytes, ${gzipSync(bytes).length} gzipped, sha256 ${createHash("sha256").update(bytes).digest("hex")}`);
}
