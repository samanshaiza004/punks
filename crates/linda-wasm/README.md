# linda-wasm

JavaScript bindings for [Linda](../linda), with TypeScript types. Works in pages, workers
and Node. No dependencies, no network use beyond loading its own file.

```sh
rustup target add wasm32-unknown-unknown
cargo install wasm-bindgen-cli --version 0.2.130 --locked   # the version in Cargo.toml
node build.mjs OUT_DIR                   # everything
node build.mjs OUT_DIR --measure-only    # levels only, about 10 KB smaller compressed
```

```js
import init, { LevelMeter } from "./linda_wasm.js";
await init();                                            // in Node: initSync({ module: bytes })

const meter = new LevelMeter(44100, 2, new Float32Array([20, 250, 2500, 11000]));
const verse = meter.measureRegion([left, right], 0, 441000);
const chorus = meter.measureRegion([left, right], 441000, 882000);
verse.merge(chorus);                                     // as if measured together
const { rmsDbfs, bandShares } = verse.report();
if (rmsDbfs.status === "measured") console.log(rmsDbfs.value);
verse.free(); chorus.free(); meter.free();
```

Audio is copied 16,384 frames at a time, so a song takes no more WebAssembly memory than
a drum hit. Sounds encoded for comparison (`SoundEncoder`) are copied whole.

`npm run test:node` and `npm run test:browsers` repeat Linda's conformance checks through
these bindings, against the same stored results as every other platform.
