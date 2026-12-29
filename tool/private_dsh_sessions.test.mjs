// Run with node --test tool/private_dsh_sessions.test.mjs
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, rm, readFile } from 'node:fs/promises'
import { createHash } from 'node:crypto'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { localSessions } from '../apps/client_flutter/android/app/src/privateDsh/assets/jingyu/local-sessions.mjs'

const id = 'dsh-sample-1'
const base = { id, auth: 1, generation: 1 }
const digest = 'e'.repeat(64)
const prompt = 'literal test profile'
const material = {
  ...base, op: 'bind', name: 'test', scope: 'a'.repeat(64), prompt,
  persona: createHash('sha256').update(prompt).digest('hex'),
}

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'jingyu-session-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const presets = new Map()
  const logs = new Map()
  const pending = new Map()
  const workspace = {
    id: 'local', path: '/root/workspace', sessionIds: [],
    async attachSession(sid) { if (!this.sessionIds.includes(sid)) this.sessionIds.push(sid) },
    async detachSession(sid) { this.sessionIds = this.sessionIds.filter(s => s !== sid) },
  }
  const ctx = {
    agentPresets: {
      register(p) { presets.set(p.id, p); return () => presets.delete(p.id) },
      resolve(key) { return { id: key } },
    },
    workspaceRegistry: { list: () => [workspace], get: key => key === workspace.id ? workspace : null, archivedSessionIds: [], async archiveSession(id, opts) { assert.equal(opts.stopActivity, true); this.archivedSessionIds.push(id) } },
    sessionPersistence: {
      async flush() {
        for (const [id, data] of pending) logs.set(id, data)
        pending.clear()
      },
    },
    sessionData: {
      open(sid) {
        if (!logs.has(sid)) throw Object.assign(new Error(), { name: 'SessionPersistenceNotFoundError' })
        return logs.get(sid)
      },
      create(sid, meta, options) {
        assert.deepEqual(options.seed, [])
        assert.equal(logs.has(sid), false)
        return { async flush() { pending.set(sid, { header: { ...meta, id: sid } }) }, async close() { pending.delete(sid) } }
      },
    },
    sessionQuery: { listSessions: () => [...logs.values()].map(row => ({ ...row, persisted: true })) },
    sessionController: {
      async *follow({ address }, signal) {
        try { yield { type: 'snapshot', header: logs.get(address.sessionId).header, records: [], cursor: -1 } }
        finally { assert.ok(signal instanceof AbortSignal) }
      },
    },
  }
  const sessions = localSessions(ctx, root)
  const call = (op, options = {}) => sessions.handle({ ...base, op, ...options })
  return { sessions, root, call, logs, ctx, presets, workspace }
}

test('empty session flush, read-back, real snapshot check, restart and revocation', async t => {
  const { sessions, root, call, logs, ctx, presets, workspace } = await fixture(t)
  assert.equal((await call('inspect')).reason, 'revoked')
  assert.equal((await sessions.handle(material)).ok, true)
  assert.equal((await call('inspect')).exists, false)
  assert.equal((await call('create', { digest })).ok, true)
  assert.equal((await call('inspect')).ready, false)
  assert.equal((await call('attach')).ready, true)
  assert.equal((await call('create', { digest })).ok, true)
  assert.equal(logs.size, 1)
  assert.equal(workspace.sessionIds.length, 1)
  const receipt = await readFile(join(root, id), 'utf8')
  assert.ok(!receipt.includes(prompt))
  await sessions.close()
  assert.equal(presets.size, 0)
  const next = localSessions(ctx, root)
  await next.handle(material)
  assert.equal((await next.handle({ ...base, op: 'inspect' })).ready, true)
  assert.equal((await next.handle({ ...base, op: 'retire' })).ok, true)
  assert.equal((await next.handle({ ...base, op: 'inspect' })).reason, 'revoked')
  assert.deepEqual(ctx.workspaceRegistry.archivedSessionIds, [id])
  assert.equal((await next.handle(material)).reason, 'stale_generation')
  assert.equal(presets.size, 0)
  await next.close()
})

test('a restart acknowledges only the matching durable retirement without rebinding the persona', async t => {
  const { sessions, root, call, ctx, presets } = await fixture(t)
  await sessions.handle(material)
  assert.equal((await call('create', { digest })).ok, true)
  await sessions.close()
  const next = localSessions(ctx, root)
  const retire = { ...base, op: 'retire' }
  assert.equal((await next.handle(retire)).ok, false)
  assert.deepEqual(ctx.workspaceRegistry.archivedSessionIds, [])
  await next.handle(material)
  assert.equal((await next.handle({ op: 'revoke', ids: [id] })).ok, true)
  await next.close()
  const restarted = localSessions(ctx, root)
  assert.equal((await restarted.handle({ ...retire, auth: 2 })).ok, false)
  assert.equal((await restarted.handle({ ...retire, generation: 2 })).ok, false)
  assert.equal((await restarted.handle(retire)).ok, true)
  assert.deepEqual(ctx.workspaceRegistry.archivedSessionIds, [id])
  assert.equal((await restarted.handle(material)).reason, 'stale_generation')
  assert.equal(presets.size, 0)
  await restarted.close()
})

test('failed header persistence leaves no usable session and the same id can retry', async t => {
  const { sessions, call, ctx } = await fixture(t)
  await sessions.handle(material)
  const flush = ctx.sessionPersistence.flush
  ctx.sessionPersistence.flush = async () => { throw new Error('write failed') }
  await assert.rejects(call('create', { digest }), /write failed/)
  assert.equal((await call('inspect')).exists, false)
  assert.equal((await call('attach')).ok, false)
  ctx.sessionPersistence.flush = flush
  assert.equal((await call('create', { digest })).ok, true)
  assert.equal((await call('attach')).ready, true)
  await sessions.close()
})

test('stale, mismatched and unreadable state never yields a usable session', async t => {
  const { sessions, call, ctx } = await fixture(t)
  assert.equal((await sessions.handle({ ...material, prompt: 'changed' })).ok, false)
  assert.equal((await sessions.handle({ ...material, id: '../outside' })).ok, false)
  await sessions.handle(material)
  assert.equal((await call('create', { auth: 2, digest })).ok, false)
  assert.equal((await call('create', { workspace: 'not-ours', digest })).ok, false)
  assert.equal((await call('create', { digest })).ok, true)
  assert.equal((await call('create', { digest: 'd'.repeat(64) })).reason, 'session_conflict')
  assert.equal((await call('inspect', { generation: 2 })).reason, 'session_conflict')
  ctx.sessionController.follow = async function*() { yield { type: 'snapshot', header: { id: 'other' } } }
  assert.equal((await call('attach')).ready, false)
  await call('revoke', { ids: [id] })
  assert.equal((await call('retire')).ok, true)
  assert.deepEqual(ctx.workspaceRegistry.archivedSessionIds, [id])
  assert.equal((await call('inspect')).ok, false)
  await sessions.close()
})

test('literal persona never enters the exported preset and removal blocks further rendering', async t => {
  const { sessions, presets } = await fixture(t)
  const literal = '{{not_a_variable}}'
  await sessions.handle({ ...material, prompt: literal, persona: createHash('sha256').update(literal).digest('hex') })
  const [preset] = presets.values()
  assert.ok(!JSON.stringify(preset).includes(literal))
  const { apply } = await import('../apps/client_flutter/android/app/src/privateDsh/assets/jingyu/jingyu-persona.mjs')
  let section
  apply({ systemPrompt: {
    section(value) { section = value },
    getSectionOrder() { return 0 },
    suppressRuntimeContext() {},
  } }, preset.plugins[0].config)
  assert.equal(section.text(), literal)
  assert.equal(section.interpolate, false)
  assert.equal(section.complete, true)
  await sessions.close()
  assert.throws(() => section.text())
})
