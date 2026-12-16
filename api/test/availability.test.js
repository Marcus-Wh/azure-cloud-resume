'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const {
  INGESTION_SCOPE,
  parseConnectionString,
  toTimeSpan,
  runCheck,
  toEnvelope,
  sendAvailability,
  validators
} = require('../src/availability');

const CS = 'InstrumentationKey=00000000-1111-2222-3333-444444444444;IngestionEndpoint=https://westus2-2.in.applicationinsights.azure.com/;LiveEndpoint=https://westus2.livediagnostics.monitor.azure.com/';

function fakeResponse(status, body) {
  return { status, text: async () => body };
}

test('parseConnectionString finds the key and builds the track URL', () => {
  const { iKey, trackUrl } = parseConnectionString(CS);
  assert.equal(iKey, '00000000-1111-2222-3333-444444444444');
  assert.equal(trackUrl, 'https://westus2-2.in.applicationinsights.azure.com/v2.1/track');
});

test('parseConnectionString copes with no trailing slash and odd casing', () => {
  const { trackUrl } = parseConnectionString('instrumentationkey=abc;ingestionendpoint=https://x.example.com');
  assert.equal(trackUrl, 'https://x.example.com/v2.1/track');
});

test('parseConnectionString rejects an incomplete string', () => {
  assert.throws(() => parseConnectionString('InstrumentationKey=abc'), /IngestionEndpoint/);
  assert.throws(() => parseConnectionString(undefined));
});

test('toTimeSpan formats milliseconds as hh:mm:ss.fff', () => {
  assert.equal(toTimeSpan(0), '00:00:00.000');
  assert.equal(toTimeSpan(1234), '00:00:01.234');
  assert.equal(toTimeSpan(3_723_045), '01:02:03.045');
});

test('runCheck passes on 200 with a valid body', async () => {
  const r = await runCheck({
    name: 'visitor-api',
    url: 'https://example.test/api/visitors',
    validate: validators.api,
    fetchImpl: async () => fakeResponse(200, '{"count":42}')
  });
  assert.equal(r.success, true);
  assert.equal(r.message, 'OK');
});

test('runCheck fails on a non-200', async () => {
  const r = await runCheck({ name: 'x', url: 'u', fetchImpl: async () => fakeResponse(503, 'down') });
  assert.equal(r.success, false);
  assert.equal(r.message, 'HTTP 503');
});

test('runCheck fails when the body is wrong, even on 200', async () => {
  const r = await runCheck({
    name: 'resume-site',
    url: 'u',
    validate: validators.site,
    fetchImpl: async () => fakeResponse(200, '<html>some other page</html>')
  });
  assert.equal(r.success, false);
  assert.match(r.message, /visitor-api meta tag/);
});

test('runCheck turns a network error into a failed result instead of throwing', async () => {
  const r = await runCheck({ name: 'x', url: 'u', fetchImpl: async () => { throw new Error('ECONNRESET'); } });
  assert.equal(r.success, false);
  assert.match(r.message, /ECONNRESET/);
});

test('api validator wants a non-negative integer count', () => {
  assert.equal(validators.api('{"count":0}'), null);
  assert.ok(validators.api('{"count":"7"}'));
  assert.ok(validators.api('{"error":"counter unavailable"}'));
  assert.ok(validators.api('not json'));
});

test('site validator wants the visitor-api meta tag', () => {
  assert.equal(validators.site('<meta name="visitor-api" content="https://x">'), null);
  assert.ok(validators.site('<html></html>'));
});

test('toEnvelope produces AvailabilityData', () => {
  const env = toEnvelope(
    { name: 'resume-site', url: 'https://s', success: false, message: 'HTTP 404', durationMs: 87, timestamp: '2026-12-16T00:00:00.000Z' },
    { iKey: 'k', runLocation: 'West US 2' }
  );
  assert.equal(env.name, 'Microsoft.ApplicationInsights.Availability');
  assert.equal(env.iKey, 'k');
  assert.equal(env.data.baseType, 'AvailabilityData');
  const d = env.data.baseData;
  assert.equal(d.ver, 2);
  assert.equal(d.name, 'resume-site');
  assert.equal(d.success, false);
  assert.equal(d.duration, '00:00:00.087');
  assert.equal(d.runLocation, 'West US 2');
  assert.equal(d.id, env.tags['ai.operation.id']);
});

test('sendAvailability posts with a bearer token for the Monitor scope', async () => {
  let seen;
  const credential = { getToken: async (scope) => { assert.equal(scope, INGESTION_SCOPE); return { token: 't0k' }; } };
  await sendAvailability([{ a: 1 }], {
    trackUrl: 'https://ingest/v2.1/track',
    credential,
    fetchImpl: async (url, init) => { seen = { url, init }; return fakeResponse(200, '{"itemsReceived":1,"itemsAccepted":1}'); }
  });
  assert.equal(seen.url, 'https://ingest/v2.1/track');
  assert.equal(seen.init.headers.Authorization, 'Bearer t0k');
  assert.deepEqual(JSON.parse(seen.init.body), [{ a: 1 }]);
});

test('sendAvailability throws when ingestion refuses, so the run shows as failed', async () => {
  const credential = { getToken: async () => ({ token: 't' }) };
  await assert.rejects(
    sendAvailability([], { trackUrl: 'u', credential, fetchImpl: async () => fakeResponse(403, 'forbidden') }),
    /HTTP 403/
  );
});
