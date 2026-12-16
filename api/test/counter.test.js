'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { getCount, incrementCount, MAX_ATTEMPTS } = require('../src/counter');

function httpError(statusCode) {
  const err = new Error(`HTTP ${statusCode}`);
  err.statusCode = statusCode;
  return err;
}

// Minimal in-memory stand-in for TableClient with real ETag semantics.
function fakeTable() {
  let row = null;
  let version = 0;
  const calls = { get: 0, create: 0, update: 0 };
  return {
    calls,
    peek: () => row,
    async getEntity() {
      calls.get++;
      if (!row) throw httpError(404);
      return { ...row, etag: `v${version}` };
    },
    async createEntity(entity) {
      calls.create++;
      if (row) throw httpError(409);
      row = { ...entity };
      version++;
    },
    async updateEntity(entity, mode, { etag }) {
      calls.update++;
      if (etag !== `v${version}`) throw httpError(412);
      row = { ...entity };
      version++;
    },
    // Simulates another visitor writing between our read and our update.
    bumpBehindOurBack() {
      row = { ...row, count: row.count + 1 };
      version++;
    }
  };
}

test('getCount is 0 before anyone has visited', async () => {
  assert.equal(await getCount(fakeTable()), 0);
});

test('first increment creates the row at 1', async () => {
  const t = fakeTable();
  assert.equal(await incrementCount(t), 1);
  assert.equal(t.peek().count, 1);
});

test('increments accumulate and getCount reads without writing', async () => {
  const t = fakeTable();
  await incrementCount(t);
  await incrementCount(t);
  assert.equal(await incrementCount(t), 3);
  const updatesBefore = t.calls.update;
  assert.equal(await getCount(t), 3);
  assert.equal(t.calls.update, updatesBefore);
});

test('a concurrent write forces a retry and neither visit is lost', async () => {
  const t = fakeTable();
  await incrementCount(t); // count = 1
  const realGet = t.getEntity.bind(t);
  let raced = false;
  t.getEntity = async (...args) => {
    const e = await realGet(...args);
    if (!raced) { raced = true; t.bumpBehindOurBack(); } // someone else -> 2
    return e;
  };
  assert.equal(await incrementCount(t), 3);
  assert.equal(t.peek().count, 3);
});

test('losing the create race falls through to update', async () => {
  const t = fakeTable();
  const realCreate = t.createEntity.bind(t);
  t.createEntity = async (entity) => {
    await realCreate({ ...entity }); // the other visitor wins with 1
    throw httpError(409);
  };
  assert.equal(await incrementCount(t), 2);
});

test('gives up after repeated conflicts instead of looping forever', async () => {
  const t = fakeTable();
  await incrementCount(t);
  t.updateEntity = async () => { throw httpError(412); };
  await assert.rejects(incrementCount(t), /lost the race/);
  assert.equal(MAX_ATTEMPTS, 10);
});

test('unexpected storage errors surface instead of being swallowed', async () => {
  const t = fakeTable();
  t.getEntity = async () => { throw httpError(403); };
  await assert.rejects(incrementCount(t), /HTTP 403/);
  await assert.rejects(getCount(t), /HTTP 403/);
});
