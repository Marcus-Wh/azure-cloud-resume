'use strict';

// The whole counter is one entity in one table. Incrementing it is a
// read-modify-write, so two visitors landing at the same moment could both
// read 41 and both write 42. Table Storage hands back an ETag with every read,
// and an update that sends a stale ETag fails with 412. We retry on that, so
// every visit is counted exactly once without needing a lock.

const PARTITION_KEY = 'site';
const ROW_KEY = 'resume';
const MAX_ATTEMPTS = 10;

// Small random pause before a retry, growing with each attempt, so writers
// that collided don't collide again in lockstep.
const backoff = (attempt) =>
  new Promise((resolve) => setTimeout(resolve, Math.random() * 25 * attempt));

function statusOf(err) {
  return err && (err.statusCode ?? err.status);
}

async function getCount(table) {
  try {
    const entity = await table.getEntity(PARTITION_KEY, ROW_KEY);
    return Number(entity.count) || 0;
  } catch (err) {
    if (statusOf(err) === 404) return 0;
    throw err;
  }
}

async function incrementCount(table) {
  for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt++) {
    let entity;
    try {
      entity = await table.getEntity(PARTITION_KEY, ROW_KEY);
    } catch (err) {
      if (statusOf(err) !== 404) throw err;
      // First visit ever. If someone else creates it first we get 409 and go
      // round again, this time down the update path.
      try {
        await table.createEntity({ partitionKey: PARTITION_KEY, rowKey: ROW_KEY, count: 1 });
        return 1;
      } catch (createErr) {
        if (statusOf(createErr) === 409) { await backoff(attempt); continue; }
        throw createErr;
      }
    }

    const next = (Number(entity.count) || 0) + 1;
    try {
      await table.updateEntity(
        { partitionKey: PARTITION_KEY, rowKey: ROW_KEY, count: next },
        'Replace',
        { etag: entity.etag }
      );
      return next;
    } catch (err) {
      if (statusOf(err) === 412) { await backoff(attempt); continue; } // lost the race, re-read
      throw err;
    }
  }
  throw new Error(`Visitor count update lost the race ${MAX_ATTEMPTS} times in a row`);
}

module.exports = { getCount, incrementCount, PARTITION_KEY, ROW_KEY, MAX_ATTEMPTS };
