// The same checks in real browsers, on the page and in a module worker:
//   node tests/browsers.test.mjs [chromium firefox webkit]   (build first; npx playwright install)
import http from "node:http";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as playwright from "playwright";

const here = path.dirname(fileURLToPath(import.meta.url));
const folders = { pkg: path.join(here, "../../../target/linda-wasm"), reference: path.join(here, "../../linda/tests/reference"), tests: here };
const run = `import init, * as linda from "/pkg/linda_wasm.js";
import { check } from "/tests/check.mjs";
const results = async () => {
  await init();
  return check(linda, async name => new Uint8Array(await (await fetch("/reference/" + name)).arrayBuffer()));
};`;
const made = {
  "/": ["text/html", "<!doctype html><title>linda</title>"],
  "/page.mjs": ["text/javascript", `${run}\nexport default results;`],
  "/worker.mjs": ["text/javascript", `${run}\nresults().then(r => postMessage(r), e => postMessage([{ ok: false, text: String(e) }]));`],
};
const types = { ".js": "text/javascript", ".mjs": "text/javascript", ".wasm": "application/wasm" };
const server = http.createServer(async (req, res) => {
  const { pathname } = new URL(req.url, "http://x");
  if (made[pathname]) return res.writeHead(200, { "Content-Type": made[pathname][0] }).end(made[pathname][1]);
  const [, folder, name] = pathname.split("/");
  try {
    if (!folders[folder] || name !== path.basename(name)) throw new Error("not served");
    const body = await readFile(path.join(folders[folder], name));
    res.writeHead(200, { "Content-Type": types[path.extname(name)] ?? "application/octet-stream" }).end(body);
  } catch { res.writeHead(404).end(); }
});
await new Promise(ready => server.listen(0, "127.0.0.1", ready));

let failed = 0;
const wanted = process.argv.slice(2);
for (const name of wanted.length ? wanted : ["chromium", "firefox", "webkit"]) {
  const browser = await playwright[name].launch();
  const page = await browser.newPage();
  await page.goto(`http://127.0.0.1:${server.address().port}/`);
  const found = {
    page: await page.evaluate(async () => (await import("/page.mjs")).default()),
    worker: await page.evaluate(() => new Promise((done, fail) => {
      const w = new Worker("/worker.mjs", { type: "module" });
      w.onmessage = e => done(e.data);
      w.onerror = e => fail(new Error(e.message || "the worker did not start"));
    })),
  };
  for (const [where, results] of Object.entries(found)) {
    const bad = results.filter(r => !r.ok);
    failed += bad.length;
    console.log(`${bad.length ? "FAIL" : "PASS"} ${name} ${browser.version()}, ${where}: ${results.length - bad.length} of ${results.length} checks`);
    for (const r of bad.length ? bad : results.slice(0, 2)) console.log(`     ${r.text}`);
  }
  await browser.close();
}
server.close();
if (failed) process.exit(1);
