// node tool/reader_presentations.cjs capture.log offsetBefore offsetAfter
// Android shell, per gesture: echo START-1-75-340; dumpsys SurfaceFlinger
// --latency-clear; date +%s.%N; input swipe ...; date +%s.%N; then collect
// overlapping --latency dumps of the reader SurfaceView every ~500 ms.
// Offset = epoch seconds minus monotonic seconds for the same logcat line.
// Use a fresh pair of markers around each run. Do not span a device sleep.
const fs = require('node:fs');

function analyze(log, before, after) {
  if (!Number.isFinite(before + after) || Math.abs(after - before) > 0.003) {
    throw Error('Missing or unstable clock calibration');
  }
  const offset = (before + after) / 2;
  const threshold = 1.5 * 1000 / 144;
  const groups = log.split(/^START-/m).slice(1);
  if (!groups.length) throw Error('No gestures');
  const bins = {};
  for (const name of ['all', 'prior', 'window', 'later']) {
    bins[name] = { intervals: 0, long: 0, max: 0 };
  }
  const gaps = [];
  function add(bin, d) {
    bin.intervals++;
    if (d > threshold) bin.long++;
    bin.max = Math.max(bin.max, +d.toFixed(2));
  }
  for (const [index, group] of groups.entries()) {
    const ms = Number(group.match(/^-?1-(\d+)-/)?.[1]);
    const stamps = [...group.matchAll(/^(\d+\.\d+)/gm)];
    if (!ms || stamps.length !== 2) throw Error('Missing swipe markers');
    const start = (Number(stamps[0][1]) - offset) * 1000;
    const byTime = new Map();
    for (const m of group.matchAll(/^(\d+)\t(\d+)\t(\d+)/gm)) {
      const [desired, present, ready] = m.slice(1).map(v => Number(v) / 1e6);
      if (present > 0 && present < 9e12) byTime.set(present, { desired, present, ready });
    }
    const rows = [...byTime.values()].sort((a, b) => a.present - b.present);
    if (rows.length < 2 || Math.abs(rows[0].present - start) > 1000) {
      throw Error('Check timestamps and layer for swipe ' + (index + 1));
    }
    // Keep the earlier comparison window. The command precedes touch
    // dispatch. Neither this window nor the ready fence proves pixel motion.
    const end = rows[0].present + ms + (ms > 500 ? 940 : ms > 120 ? 1440 : 1230);
    for (let j = 1; j < rows.length; j++) {
      const a = rows[j - 1], b = rows[j], dt = b.present - a.present;
      const prior = a.desired > 0 && a.ready > 0 &&
        Math.max(a.desired, a.ready) < start - 2;
      const phase = prior ? 'prior' : b.present <= end ? 'window' : 'later';
      add(bins.all, dt);
      add(bins[phase], dt);
      if (dt > threshold) {
        gaps.push({ swipe: index + 1, phase, fromCommand: Math.round(b.present - start),
          epochMs: Math.round(b.present + offset * 1000),
          dt: +dt.toFixed(2), readyDelta: +(b.ready - a.ready).toFixed(2),
          previousWait: +(a.present - a.ready).toFixed(2),
          wait: +(b.present - b.ready).toFixed(2) });
      }
    }
  }
  return { gestures: groups.length, bins, gaps };
}

if (require.main === module) {
  const [file, before, after] = process.argv.slice(2);
  console.log(JSON.stringify(analyze(fs.readFileSync(file, 'utf8'), +before, +after)));
}
module.exports = { analyze };
