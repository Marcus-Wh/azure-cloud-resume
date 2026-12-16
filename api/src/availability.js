'use strict';

// Synthetic availability checks, recorded as real Application Insights
// availability results.
//
// Why not the built-in Standard availability test? It bills every run
// ($0.0005 each), and two endpoints from five regions every five minutes is
// ~86k runs, about $43 a month. This probe runs inside the Function app we
// already have, on its free monthly grant, and writes the same
// AvailabilityData telemetry a Standard test would. The availability blade,
// the availabilityResults table and the Availability metric all light up, so
// alerting works the same way. The trade-off is one probe location (the
// app's own region) instead of several. See README, "Monitoring".

const crypto = require('node:crypto');

// Audience for Entra-authenticated telemetry ingestion. The double slash is
// intentional; it's the scope the Azure Monitor SDKs request.
const INGESTION_SCOPE = 'https://monitor.azure.com//.default';
const DEFAULT_TIMEOUT_MS = 10_000;

function parseConnectionString(cs) {
  const parts = Object.fromEntries(
    String(cs || '')
      .split(';')
      .map((kv) => kv.trim())
      .filter(Boolean)
      .map((kv) => {
        const i = kv.indexOf('=');
        return [kv.slice(0, i).toLowerCase(), kv.slice(i + 1)];
      })
  );
  if (!parts.instrumentationkey || !parts.ingestionendpoint) {
    throw new Error('APPLICATIONINSIGHTS_CONNECTION_STRING is missing InstrumentationKey or IngestionEndpoint');
  }
  return {
    iKey: parts.instrumentationkey,
    trackUrl: new URL('v2.1/track', parts.ingestionendpoint.replace(/\/?$/, '/')).toString()
  };
}

// .NET TimeSpan format, which is what the ingestion API expects for duration.
function toTimeSpan(ms) {
  const total = Math.max(0, Math.round(ms));
  const pad = (n, w = 2) => String(n).padStart(w, '0');
  const h = Math.floor(total / 3_600_000);
  const m = Math.floor((total % 3_600_000) / 60_000);
  const s = Math.floor((total % 60_000) / 1000);
  return `${pad(h)}:${pad(m)}:${pad(s)}.${pad(total % 1000, 3)}`;
}

// One check: GET the URL, then let `validate` inspect the response body.
// Never throws. A failure is a result, not an exception.
async function runCheck({ name, url, validate, fetchImpl = fetch, timeoutMs = DEFAULT_TIMEOUT_MS, now = Date.now }) {
  const started = now();
  let success = false;
  let message;
  try {
    const res = await fetchImpl(url, {
      method: 'GET',
      headers: { 'User-Agent': 'resume-availability-probe', 'Cache-Control': 'no-cache' },
      redirect: 'follow',
      signal: AbortSignal.timeout(timeoutMs)
    });
    const body = await res.text();
    if (res.status !== 200) {
      message = `HTTP ${res.status}`;
    } else {
      const problem = validate ? validate(body) : null;
      success = !problem;
      message = problem || 'OK';
    }
  } catch (err) {
    message = err && err.name === 'TimeoutError' ? `Timed out after ${timeoutMs} ms` : `Request failed: ${err && err.message}`;
  }
  return { name, url, success, message, durationMs: now() - started, timestamp: new Date(started).toISOString() };
}

function toEnvelope(result, { iKey, runLocation }) {
  const id = crypto.randomUUID();
  return {
    name: 'Microsoft.ApplicationInsights.Availability',
    time: result.timestamp,
    iKey,
    tags: { 'ai.cloud.role': 'availability-probe', 'ai.operation.id': id },
    data: {
      baseType: 'AvailabilityData',
      baseData: {
        ver: 2,
        id,
        name: result.name,
        duration: toTimeSpan(result.durationMs),
        success: result.success,
        runLocation,
        message: String(result.message).slice(0, 1000),
        properties: { url: result.url }
      }
    }
  };
}

// Sends the envelopes with an Entra token. Local auth is disabled on the
// App Insights resource, so the connection string alone can't write to it;
// the app's managed identity holds Monitoring Metrics Publisher there.
async function sendAvailability(envelopes, { trackUrl, credential, fetchImpl = fetch }) {
  const { token } = await credential.getToken(INGESTION_SCOPE);
  const res = await fetchImpl(trackUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    body: JSON.stringify(envelopes),
    signal: AbortSignal.timeout(DEFAULT_TIMEOUT_MS)
  });
  const text = await res.text();
  if (res.status !== 200) {
    throw new Error(`Telemetry ingestion returned HTTP ${res.status}: ${text.slice(0, 500)}`);
  }
  return text;
}

// Validators: return null when fine, or a short reason when not.
const validators = {
  // The real page, not an error page that happens to return 200.
  site: (body) => (body.includes('name="visitor-api"') ? null : 'Page loaded but the visitor-api meta tag is missing'),
  // The counter answers with a number.
  api: (body) => {
    try {
      const { count } = JSON.parse(body);
      return Number.isInteger(count) && count >= 0 ? null : `Unexpected body: ${body.slice(0, 200)}`;
    } catch {
      return `Body is not JSON: ${body.slice(0, 200)}`;
    }
  }
};

module.exports = {
  INGESTION_SCOPE,
  parseConnectionString,
  toTimeSpan,
  runCheck,
  toEnvelope,
  sendAvailability,
  validators
};
