const test = require('node:test');
const assert = require('node:assert/strict');
const { fractionalMatch, holds } = require('./reader_frame_motion.cjs');
const width = 96, size = width * 512;

test('detect a sustained hold even in slow motion and skip idle ends', () => {
  const frames = [0, 0, 0.18, 0, 0, 0, 0, 0.14, 0, 0].map(
    (dy, k) => ({ k, t: k * 7, dy, reliable: true }));
  assert.deepEqual(holds(frames), [{ first: 3, last: 6, ms: 28 }]);
  frames[4].reliable = false;
  assert.deepEqual(holds(frames), []);
  frames[4].reliable = true;
  frames[7].dy *= -1;
  assert.deepEqual(holds(frames), []);
});

test('an edge just outside a blank band does not prove movement', () => {
  const pixels = Buffer.alloc(size * 2);
  // All sampled points at the first candidate (-58) are black, but
  // the immediately following line is white, giving high slope energy.
  pixels.fill(255, 122 * width, 123 * width);
  assert.equal(fractionalMatch(pixels, size, 68).reliable, false);
});

test('feature-rich bands retain stationary, fractional and reverse motion', () => {
  for (const distance of [0, 2.5, -3.75]) {
    const pixels = Buffer.alloc(size * 2);
    for (let i = 0; i < size; i++) pixels[i] = (i * i + 19 * i) % 251;
    const step = Math.floor(distance);
    const blend = distance - step;
    for (let i = 60 * width; i < 400 * width; i++) {
      const prev = i + step * width;
      pixels[size + i] = Math.round(
        pixels[prev] * (1 - blend) + pixels[prev + width] * blend);
    }
    const match = fractionalMatch(pixels, size, 198);
    assert.ok(match.reliable);
    assert.ok(Math.abs(match.dy - distance) < 0.01);
  }
});
