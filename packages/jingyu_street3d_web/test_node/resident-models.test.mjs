import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ResidentModels } from '../web/src/resident-models.js';

test('room viewer loses only the revoked friend model and discards late completion', async () => {
  const released = [];
  const changes = [];
  const models = new ResidentModels(id => changes.push(id), value => released.push(value));
  const ref = { ownerId: 'friend', modelId: 'a'.repeat(64) };
  await models.update('friend', ref, async () => 'first');
  assert.equal(models.template('friend', 'friend'), 'first');
  assert.equal(models.template('friend', 'self'), null);
  assert.equal(models.template('viewer', 'friend'), null);
  await models.update('friend', null);
  assert.equal(models.template('friend', 'friend'), null);
  let finish, signal;
  const pending = models.update('friend', ref, abort => {
    signal = abort;
    return new Promise(resolve => { finish = resolve; });
  });
  await models.update('friend', null);
  assert.equal(signal.aborted, true);
  await models.update('friend', ref, async () => 'renewed');
  finish('late');
  await pending;
  assert.equal(models.template('friend', 'friend'), 'renewed');
  assert.deepEqual(released, ['first', 'late']);
  assert.deepEqual(changes, ['friend', 'friend', 'friend']);
});
