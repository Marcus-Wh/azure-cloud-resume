'use strict';

const { app } = require('@azure/functions');
const { DefaultAzureCredential } = require('@azure/identity');
const {
  parseConnectionString,
  runCheck,
  toEnvelope,
  sendAvailability,
  validators
} = require('../availability');

let credential;

// Every five minutes: check the site and the counter API, and record both
// results as Application Insights availability results. An alert rule on the
// Availability metric (infra/modules/monitoring.bicep) emails when they fail.
app.timer('availabilityProbe', {
  schedule: '0 */5 * * * *',
  runOnStartup: false,
  handler: async (_timer, context) => {
    const siteUrl = process.env.SITE_URL;
    // WEBSITE_HOSTNAME is set by the platform, so the probe always targets
    // this app's own public hostname without a self-referencing app setting.
    const apiUrl = process.env.VISITOR_API_URL
      || (process.env.WEBSITE_HOSTNAME && `https://${process.env.WEBSITE_HOSTNAME}/api/visitors`);

    const checks = [];
    if (siteUrl) checks.push({ name: 'resume-site', url: siteUrl, validate: validators.site });
    if (apiUrl) checks.push({ name: 'visitor-api', url: apiUrl, validate: validators.api });
    if (checks.length === 0) {
      context.warn('Availability probe has nothing to check: set SITE_URL');
      return;
    }

    // GET only. A POST would add a visit every five minutes.
    const results = await Promise.all(checks.map((c) => runCheck(c)));
    for (const r of results) {
      const line = `Availability ${r.name}: ${r.success ? 'pass' : 'FAIL'} in ${r.durationMs} ms (${r.message})`;
      r.success ? context.log(line) : context.warn(line);
    }

    const { iKey, trackUrl } = parseConnectionString(process.env.APPLICATIONINSIGHTS_CONNECTION_STRING);
    const runLocation = process.env.REGION_NAME || 'Azure Functions';
    credential ??= new DefaultAzureCredential();
    await sendAvailability(results.map((r) => toEnvelope(r, { iKey, runLocation })), { trackUrl, credential });
  }
});
