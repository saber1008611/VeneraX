const test = require('node:test');
const assert = require('node:assert/strict');
const { analyze } = require('./reader_presentations.cjs');

const row = (request, present, ready) =>
  [request, present, ready].map(ms => ms * 1e6).join('\t');
const capture = [
  'START--1-75-340', '1001.000', '1001.093', '6944444',
  '0\t0\t0', row(980, 1001, 990), row(1024, 1043, 1028),
  row(1031, 1050, 1035), '6944444', row(1031, 1050, 1035),
  row(1044, 1064, 1048), row(2460, 2470, 2464),
  '1234\t9223372036854775807\t0',
].join('\r\n');

test('overlap and incomplete fences do not mask motion or inflate counts', () => {
  const { bins, gaps } = analyze(capture, 1000, 1000);
  assert.deepEqual(bins.all, { intervals: 4, long: 3, max: 1406 });
  assert.deepEqual(bins.window, { intervals: 2, long: 1, max: 14 });
  assert.deepEqual(gaps.map(g => g.phase), ['prior', 'window', 'later']);
  assert.equal(gaps[1].epochMs, 1001064);
  assert.equal(gaps[1].previousWait, 15);
  assert.equal(gaps[1].wait, 16);
});

test('a late ready fence keeps the first interval in the window', () => {
  const log = capture.replace(row(980, 1001, 990), row(980, 1001, 999));
  assert.equal(analyze(log, 1000, 1000).bins.window.max, 42);
});

test('unstable or stale time calibration is rejected', () => {
  assert.throws(() => analyze(capture, 1000, 1001), /calibration/);
  assert.throws(() => analyze(capture, 900, 900), /timestamps/);
});
