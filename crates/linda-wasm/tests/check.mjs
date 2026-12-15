// The checks of crates/linda/tests/conformance.rs, through the JavaScript bindings, against the same references. Runs unchanged in
// Node, on a page and in a worker. `load(name)` returns a reference file's bytes.

const f = Math.fround;

// The signals, sample for sample. Math.fround after every operation gives 32-bit arithmetic, so these equal the Rust ones exactly.
function noise(n) {
  const out = new Float32Array(n);
  let state = 12345;
  for (let i = 0; i < n; i++) {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    out[i] = (state >>> 8) / 8388608 - 1;
  }
  return out;
}
function ring(n, c, decay) {
  c = f(c); decay = f(decay);
  const out = new Float32Array(n);
  let a = 0, b = f(0.05);
  for (let i = 0; i < n; i++) {
    const next = f(decay * f(f(c * b) - f(decay * a)));
    a = b; b = next; out[i] = a;
  }
  return out;
}
function fade(x, decay) {
  decay = f(decay);
  let level = f(0.8);
  return x.map(v => { level = f(level * decay); return f(v * level); });
}

export function signals() {
  const low = ring(22050, 1.99994, 0.9997), hiss = fade(noise(22050), 0.996);
  const behind = x => { const y = new Float32Array(1000 + x.length); y.set(x, 1000); return y; };
  return [
    { name: "drum-44100", rate: 44100, channels: [low.map((a, i) => f(f(f(0.1) * a) + f(0.5 * hiss[i])))] },
    { name: "hat-48000", rate: 48000, channels: [fade(noise(9600), 0.999)] },
    { name: "chord-stereo-96000", rate: 96000, channels: [behind(ring(40000, 1.99, 0.9999)), behind(ring(40000, 1.97, 0.9998))] },
    { name: "click-44100", rate: 44100, channels: [fade(noise(200), 0.97)] },
    { name: "tone-long-22050", rate: 22050, channels: [ring(66150, 1.98, 0.99995)] },
  ];
}

export async function check(linda, load) {
  const results = [], say = (ok, text) => results.push({ ok, text });
  const throws = (text, run) => {
    try { run(); say(false, `${text}: nothing was thrown`); } catch (e) { say(/^linda: /.test(e.message), `${text}: "${e.message}"`); }
  };
  const all = signals(), encoder = new linda.SoundEncoder();

  let bytes = 0, changed = 0, worst = 0;
  const stored = {};
  for (const s of all) for (const profile of [1, 2]) {
    const got = encoder.represent(s.channels, s.rate, profile), want = await load(`${s.name}.${profile}.bin`);
    stored[`${s.name}.${profile}`] = got;
    if (got.length !== want.length) { say(false, `${s.name} under profile ${profile}: ${got.length} bytes, not ${want.length}`); continue; }
    bytes += got.length;
    for (let i = 0; i < got.length; i++) { const d = Math.abs(got[i] - want[i]); if (d) changed++; worst = Math.max(worst, d); }
  }
  say(worst <= 1 && changed <= bytes / 100, `representations: ${changed} of ${bytes} bytes differ from native, by at most ${worst}`);

  const edges = new Float32Array([20, 60, 250, 800, 2500, 6000, 11000]);
  const lines = new TextDecoder().decode(await load("levels.txt")).trim().split("\n");
  let apart = 0;
  for (const [n, s] of all.entries()) {
    const meter = new linda.LevelMeter(s.rate, s.channels.length, edges), levels = meter.measureRegion(s.channels, 0, s.channels[0].length), r = levels.report();
    const one = o => o.status === "measured" ? o.value : -999;
    const got = [one(r.samplePeakDbfs), one(r.rmsDbfs), one(r.crestDb), one(r.sideEnergyFraction), ...(r.bandShares.status === "measured" ? r.bandShares.value : [])];
    const [name, ...want] = lines[n].split(" ");
    if (name !== s.name || want.length !== got.length) say(false, `${s.name}: ${got.length} levels, not ${want.length}`);
    got.forEach((v, i) => { apart = Math.max(apart, Math.abs(v - want[i])); });
    if (r.frames !== s.channels[0].length || r.sampleRate !== s.rate) say(false, `${s.name}: wrong coverage`);
    levels.free(); meter.free();
  }
  say(apart <= 1e-4, `levels: differ from native by at most ${apart.toExponential(1)} (references keep 9 decimals)`);

  { // Regions merge, ranges are respected, and nothing leaks from one region into the next.
    const s = all[2], n = s.channels[0].length, meter = new linda.LevelMeter(s.rate, 2, []);
    const whole = meter.measureRegion(s.channels, 0, n).report(), joined = meter.measureRegion(s.channels, 0, 20001);
    joined.merge(meter.measureRegion(s.channels, 20001, n));
    const j = joined.report();
    say(j.frames === n && Math.abs(j.rmsDbfs.value - whole.rmsDbfs.value) < 1e-9 && j.samplePeakDbfs.value === whole.samplePeakDbfs.value, "two merged regions equal the whole");
    const silence = meter.measureRegion(s.channels, 0, 1000).report();
    say(silence.rmsDbfs.status === "not_applicable" && silence.rmsDbfs.reason === "silent", "a silent region says so and is not 0");
    throws("a region past the end", () => meter.measureRegion(s.channels, 0, n + 1));
    throws("one channel for a stereo meter", () => meter.measureRegion([s.channels[0]], 0, 10));
    throws("channels of different lengths", () => meter.measureRegion([s.channels[0], s.channels[1].subarray(1)], 0, 10));
    throws("arrays of the wrong type", () => meter.measureRegion([[0.1], [0.1]], 0, 1));
    throws("a sample that is not a number", () => meter.measureRegion([new Float32Array([NaN]), new Float32Array(1)], 0, 1));
    say(meter.measureRegion(s.channels, 0, n).report().rmsDbfs.value === whole.rmsDbfs.value, "the meter still works after errors");
  }
  throws("falling band edges", () => new linda.LevelMeter(44100, 2, [200, 100]));

  const a = stored["drum-44100.1"], b = stored["hat-48000.1"];
  say(linda.compareSounds(1, a, a, "whole") === 0 && linda.compareSounds(1, a, b, "attack") > 0, "stored sounds compare");
  throws("an unknown profile", () => linda.compareSounds(99, a, b, "whole"));
  throws("a part the profile cannot compare", () => linda.compareSounds(2, stored["drum-44100.2"], stored["hat-48000.2"], "tail"));
  encoder.free();
  return results;
}
