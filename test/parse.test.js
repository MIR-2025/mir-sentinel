import { test } from 'node:test';
import assert from 'node:assert/strict';
import { parseLine, isProxyIp } from '../index.js';

test('parses a basic combined-log request line', () => {
  const r = parseLine('1.2.3.4 - - [10/Oct/2026:12:00:00] "GET /hello HTTP/1.1" 200 123');
  assert.equal(r.method, 'GET');
  assert.equal(r.path, '/hello');
  assert.equal(r.status, 200);
  assert.equal(r.statusClass, '2xx');
  assert.equal(r.ip, '1.2.3.4');
  assert.equal(r.isRequest, true);
});

test('extracts the [source] prefix and a 4xx status', () => {
  const r = parseLine('[curio] 9.9.9.9 "GET /missing HTTP/1.1" 404');
  assert.equal(r.source, 'curio');
  assert.equal(r.status, 404);
  assert.equal(r.statusClass, '4xx');
});

test('flags known probe paths as attacks', () => {
  assert.equal(parseLine('5.6.7.8 "GET /wp-login.php HTTP/1.1" 404').isAttack, true);
  assert.equal(parseLine('5.6.7.8 "GET /.env HTTP/1.1" 404').isAttack, true);
  assert.equal(parseLine('5.6.7.8 "GET /hello HTTP/1.1" 200').isAttack, false);
});

test('flags static assets', () => {
  assert.equal(parseLine('1.1.1.1 "GET /css/app.css HTTP/1.1" 200').isAsset, true);
  assert.equal(parseLine('1.1.1.1 "GET /img/logo.webp HTTP/1.1" 200').isAsset, true);
});

test('is safe on empty / non-string / non-request input', () => {
  const empty = parseLine('');
  assert.equal(empty.isRequest, false);
  assert.equal(empty.source, 'mir');

  const nul = parseLine(null);
  assert.equal(nul.raw, null);
  assert.equal(nul.isRequest, false);

  const heartbeat = parseLine('[mir] heartbeat ok');
  assert.equal(heartbeat.isRequest, false);
});

test('isProxyIp is a boolean for any input', () => {
  assert.equal(typeof isProxyIp('1.2.3.4'), 'boolean');
  assert.equal(isProxyIp(null), false);
});
