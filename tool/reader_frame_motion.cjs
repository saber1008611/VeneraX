// Run with Node 18+ and ffmpeg / ffprobe on PATH.
// node tool/reader_frame_motion.cjs swipe.mp4 [swipe2.mp4 ...]
// Each clip should contain one vertical swipe in portrait. No frame rate
// conversion. Output distances are pixels at 512 rows, not panel pixels.
const { execFileSync } = require('node:child_process');
const { basename } = require('node:path');
// --subpixel fits a linear blend of adjacent rows for slow movement.
// A flat or newly loaded image cannot establish zero movement.
const subpixel = process.argv.includes('--subpixel');
const width = 96, height = 512, frameSize = width * height;
const median = values => [...values].sort((a, b) => a - b)[1];

function fractionalMatch(pixels, at, top, stride = 3) {
  let best = Infinity, dy = 0, still, energy = 0, currentEnergy = 0;
  for (let shift = -58; shift < 58; shift++) {
    let xx = 0, xy = 0, yy = 0;
    for (let y = top; y < top + 112; y += stride) {
      for (let x = 8; x < 88; x += stride) {
        const i = at + y * width + x, prev = i - frameSize + shift * width;
        const slope = pixels[prev + width] - pixels[prev];
        const delta = pixels[i] - pixels[prev];
        if (shift === 0) {
          const currentSlope = pixels[i + width] - pixels[i];
          currentEnergy += currentSlope * currentSlope;
        }
        xx += slope * slope;
        xy += slope * delta;
        yy += delta * delta;
      }
    }
    if (shift === 0) still = yy;
    const alpha = xx ? Math.max(0, Math.min(1, xy / xx)) : 0;
    const residual = yy - 2 * alpha * xy + alpha * alpha * xx;
    if (residual < best) {
      best = residual;
      dy = shift + alpha;
      energy = xx;
    }
  }
  const count = Math.ceil(112 / stride) * Math.ceil(80 / stride);
  const rms = n => +Math.sqrt(Math.max(0, n) / count).toFixed(2);
  return { dy: +dy.toFixed(3), err: rms(best), still: rms(still),
    // A blank band can match dozens of equally blank offsets in the
    // previous frame. A sharp edge just beyond one of those offsets can
    // give that candidate high energy even when the current band is flat.
    reliable: rms(currentEnergy) >= 3 && rms(energy) >= 3 && best < energy * 0.64 };
}

function match(pixels, at, top) {
  if (subpixel) return fractionalMatch(pixels, at, top);
  let best = Infinity, dy = 0, still;
  for (let shift = -58; shift <= 58; shift++) {
    let diff = 0;
    for (let y = top; y < top + 112; y += 3) {
      for (let x = 8; x < 88; x += 3) {
        const i = at + y * width + x;
        diff += Math.abs(pixels[i] - pixels[i - frameSize + shift * width]);
      }
    }
    if (shift === 0) still = diff;
    if (diff < best) {
      best = diff;
      dy = shift;
    }
  }
  return { dy, err: Math.round(best / 1026), still: Math.round(still / 1026) };
}

function measure(file) {
  const pts = execFileSync('ffprobe', [
    '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'frame=pts_time',
    '-of', 'csv=p=0', file,
  ]).toString().trim().split(/\r?\n/).filter(Boolean).map(x => parseFloat(x) * 1000);
  const raw = execFileSync('ffmpeg', [
    '-loglevel', 'error', '-i', file, '-map', '0:v:0', '-vf',
    'scale=96:512:flags=area', '-vsync', '0', '-enc_time_base', '1:1000000', '-f', 'rawvideo', '-pix_fmt', 'gray', 'pipe:1',
  ], { maxBuffer: 100e6 });
  if (pts.length !== raw.length / frameSize || !pts.every(Number.isFinite)) {
    throw Error('Missing or unmatched frame timestamps');
  }
  const frames = [];
  for (let k = 1; k < pts.length; k++) {
    const tops = [68, 198, 328];
    let bands = tops.map(y => match(raw, k * frameSize, y));
    if (subpixel) {
      // Thin strokes can fall between sampled rows. Check every pixel in
      // the downscaled bands before reporting inconsistent page motion.
      const valid = bands.filter(b => b.reliable).map(b => b.dy);
      if (valid.length >= 2 && Math.max(...valid) - Math.min(...valid) > 2) {
        bands = tops.map(y => fractionalMatch(raw, k * frameSize, y, 1));
      }
    }
    const shifts = bands.map(b => b.dy);
    const reliable = bands.filter(b => b.reliable);
    const dy = subpixel && reliable.length === 2
      ? (reliable[0].dy + reliable[1].dy) / 2 : median(shifts);
    frames.push({
      k, t: Math.round(pts[k]), dt: +(pts[k] - pts[k - 1]).toFixed(1),
      ...(subpixel && {
        reliable: reliable.length >= 2,
        reliableBands: bands.map(b => b.reliable),
      }),
      dy, err: median(bands.map(b => b.err)),
      d0: median(bands.map(b => b.still)), shifts,
    });
  }
  return frames;
}

// A long stop has stationary neighbours too, so the local speed comparison
// alone misses it. Require visible motion on both sides in one swipe. Keep
// uncertain samples separate, especially where new page content is blank.
function holds(frames) {
  const result = [];
  let start = -1;
  for (let i = 0; i < frames.length; i++) {
    const f = frames[i];
    if (f.reliable && Math.abs(f.dy) < 0.04) {
      if (start < 0) start = i;
      continue;
    }
    if (start > 0 && i - start >= 2) {
      const before = frames[start - 1];
      if (before.reliable && f.reliable && before.dy * f.dy > 0 &&
          Math.min(Math.abs(before.dy), Math.abs(f.dy)) >= 0.10) {
        result.push({ first: frames[start].k, last: frames[i - 1].k,
          ms: frames[i - 1].t - before.t });
      }
    }
    start = -1;
  }
  return result;
}

function report(file) {
  const frames = measure(file);
  const speed = f => Math.abs(f.dy);
  const moving = r => subpixel ? r.reliable && speed(r) >= 0.25 : speed(r) >= 2;
  const start = frames.findIndex(moving);
  if (start < 0) throw Error('No measurable movement');
  const end = frames.findLastIndex(moving);
  const active = frames.slice(start, end + 1);
  const flags = [];
  for (let i = 2; i < active.length - 2; i++) {
    const f = active[i];
    const near = [-2, -1, 1, 2].map(j => speed(active[i + j])).sort((a, b) => a - b);
    const reference = (near[1] + near[2]) / 2;
    const reasons = [];
    if (subpixel && !f.reliable) {
      flags.push({ ...f, reasons: ['uncertain'] });
      continue;
    }
    if (subpixel && [-2, -1, 1, 2].some(j => !active[i + j].reliable)) {
      flags.push({ ...f, reasons: ['uncertain-neighbor'] });
      continue;
    }
    if (subpixel ? speed(f) < 0.04 && reference >= 0.25 : !speed(f) && reference >= 2) {
      reasons.push('stationary');
    }
    if (f.d0 === 0 && reference >= 2) reasons.push('unchanged');
    if (moving(f) && f.dy * active[0].dy < 0) reasons.push('reverse');
    if (f.err >= 14) reasons.push('poor-match');
    if (f.dt >= 20) reasons.push('capture-gap');
    if (Math.max(...f.shifts) - Math.min(...f.shifts) > 2) {
      const confident = f.shifts.filter((_, j) => !subpixel || f.reliableBands[j]);
      reasons.push(Math.max(...confident) - Math.min(...confident) > 2
        ? 'bands' : 'uncertain-band');
    }
    // A lasting speed change at lift can be close to the four-neighbor
    // median on both sides. Compare successive steps independently too.
    const prior = speed(active[i - 1]);
    if (subpixel && i >= 5 && prior >= 3 &&
        Math.abs(speed(f) - prior) >= Math.max(1, prior * 0.25)) {
      reasons.push('speed-change');
    }
    if (reference >= 3 && Math.abs(speed(f) - reference) >= Math.max(2, reference * .3)) {
      reasons.push('uneven');
    }
    if (reasons.length) flags.push({ ...f, reference, reasons });
  }
  // A flagged step can be a dropped capture. Compare against presentation logs.
  return { file: basename(file), intervals: active.length, flags,
    ...(subpixel && { holds: holds(frames) }),
    movement: active.map(f => f.dy) };
}

if (require.main === module) {
  for (const file of process.argv.slice(2)) {
    if (file !== '--subpixel') console.log(JSON.stringify(report(file)));
  }
}
module.exports = { fractionalMatch, holds };
