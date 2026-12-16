'use strict';

const { app } = require('@azure/functions');
const { TableClient } = require('@azure/data-tables');
const { DefaultAzureCredential } = require('@azure/identity');
const { getCount, incrementCount } = require('../counter');

// In Azure there is no connection string or key anywhere. The app's managed
// identity holds Storage Table Data Contributor on this one table, and
// DefaultAzureCredential picks that identity up at runtime. The connection
// string path exists only for the local Azurite emulator.
let table;
function tableClient() {
  if (table) return table;
  const name = process.env.VISITOR_TABLE_NAME || 'visitors';
  const localConn = process.env.VISITOR_TABLE_CONNECTION_STRING;
  table = localConn
    ? TableClient.fromConnectionString(localConn, name, { allowInsecureConnection: true })
    : new TableClient(process.env.VISITOR_TABLE_ENDPOINT, name, new DefaultAzureCredential());
  return table;
}

// GET  /api/visitors -> current count, no change
// POST /api/visitors -> count + 1, returns the new value
// The site calls POST once per browser session and GET otherwise, so a
// refresh doesn't inflate the number.
app.http('visitors', {
  methods: ['GET', 'POST'],
  authLevel: 'anonymous',
  route: 'visitors',
  handler: async (request, context) => {
    try {
      const isVisit = request.method === 'POST';
      const count = isVisit
        ? await incrementCount(tableClient())
        : await getCount(tableClient());
      // One trace per counted visit. The workbook charts visits per day from
      // these, which keeps the availability probe's GETs out of the numbers.
      if (isVisit) context.log(`Visitor counted: ${count}`);
      return {
        status: 200,
        jsonBody: { count },
        headers: { 'Cache-Control': 'no-store' }
      };
    } catch (err) {
      context.error('Visitor counter failed', err);
      return { status: 503, jsonBody: { error: 'counter unavailable' } };
    }
  }
});
