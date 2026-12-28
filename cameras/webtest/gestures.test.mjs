import test from 'node:test';
import assert from 'node:assert/strict';
import { REST, zoomAt, pan, swipe } from '../web/gestures.js';

const size = { w: 400, h: 200 };

test('zooming keeps the point under the fingers still', () => {
  const v = zoomAt(REST, 2, 50, 20, size);
  assert.deepEqual(v, { scale: 2, x: -50, y: -20 });
});

test('zoom stays between 1x and 6x, and zooming out recentres', () => {
  assert.equal(zoomAt(REST, 50, 0, 0, size).scale, 6);
  const zoomed = zoomAt(REST, 3, 100, 50, size);
  assert.deepEqual(zoomAt(zoomed, 0.01, 0, 0, size), { scale: 1, x: 0, y: 0 });
});

test('panning stops at the edge of the picture', () => {
  const v = pan({ scale: 2, x: 0, y: 0 }, 9999, -9999, size);
  assert.deepEqual(v, { scale: 2, x: 200, y: -100 });
});

test('swipes', () => {
  assert.equal(swipe(-90, 10), 'next');
  assert.equal(swipe(90, -10), 'previous');
  assert.equal(swipe(10, 120), 'close');
  assert.equal(swipe(10, -120), null);
  assert.equal(swipe(3, 4), 'tap');
  assert.equal(swipe(30, 20), null);
});
