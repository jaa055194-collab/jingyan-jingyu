// App-private, local-only DSH extension. No HTTP route, files containing
// personas, shell commands, host history, or model credentials cross this port.
import { createHash, randomUUID } from 'node:crypto'
import { fileURLToPath } from 'node:url'
import { installLiteral } from './jingyu-persona.mjs'
import { createInterface } from 'node:readline'
import { mkdir, readFile, writeFile, rename, lstat, rm } from 'node:fs/promises'
import { join } from 'node:path'

const hash = value => createHash('sha256').update(value).digest('hex')
const reject = reason => ({ ok: false, reason })
const validId = id => typeof id === 'string' && /^dsh-[a-z0-9]+-[a-z0-9]+$/.test(id) && id.length <= 80
const conflict = () => reject('session_conflict')

// A scope-specific preset prevents another session inheriting a new persona
// on revoke/rebind. Its definition lives only for the current engine lifetime.
export function localSessions(ctx, root) {
  const bindings = new Map()
  async function retire(id, binding, meta) {
    if (meta && meta.preset !== binding.preset) return conflict()
    if (meta) {
      const data = await open(id)
      if (data && (data.header.id !== id || data.header.agentPreset !== binding.preset)) return conflict()
      if (data) await ctx.workspaceRegistry.archiveSession(id, { stopActivity: true })
      if (!meta.retired) await save(id, { ...meta, retired: true, retiredAuth: binding.auth })
    }
    await drop(id)
    return { ok: true }
  }
  async function drop(id) {
    const old = bindings.get(id)
    if (!old) return
    bindings.delete(id)
    await old.release()
  }
  async function bind(q) {
    if (!validId(q.id) || !Number.isSafeInteger(q.auth) || q.auth < 1 ||
        !q.prompt || hash(q.prompt) !== q.persona ||
        !/^[0-9a-f]{64}$/.test(q.scope)) return reject('invalid_material')
    const preset = 'jingyu-' + hash(JSON.stringify([q.scope, q.id, q.auth, q.persona]))
    const old = bindings.get(q.id)
    if (old) return old.preset === preset ? { ok: true } : conflict()
    // A retired id must never register a live persona again, even after restart.
    const meta = await receipt(q.id)
    if (meta?.retired) return reject('stale_generation')
    if (meta && meta.preset !== preset) return conflict()
    // Keep user text out of the inspectable preset document. The bundled
    // generic persona plugin always evaluates templates on this DSH version.
    const removeText = installLiteral(preset, q.prompt)
    let unregister
    const release = async () => {
      removeText()
      await unregister?.()
    }
    try {
      unregister = await ctx.agentPresets.register({
        id: preset, name: q.name,
        plugins: [{ id: 'persona', name: fileURLToPath(new URL('./jingyu-persona.mjs', import.meta.url)),
          config: { preset } }],
      })
      const resolved = await ctx.agentPresets.resolve(preset)
      if (resolved.id !== preset || resolved.broken) throw new Error('preset unavailable')
      bindings.set(q.id, { preset, release, scope: q.scope, auth: q.auth })
      return { ok: true }
    } catch (e) {
      await release()
      throw e
    }
  }
  async function open(id) {
    try { return await ctx.sessionData.open(id, { mode: 'read' }) }
    catch (error) {
      if (error?.name === 'SessionPersistenceNotFoundError') return undefined
      throw error
    }
  }
  async function receipt(id) {
    try {
      if (!(await lstat(root)).isDirectory()) throw new Error('invalid receipt directory')
      return JSON.parse(await readFile(join(root, id), 'utf8'))
    }
    catch (error) {
      if (error?.code === 'ENOENT') return undefined
      throw error
    }
  }
  async function save(id, value) {
    const tmp = join(root, id + '.' + randomUUID() + '.tmp')
    try {
      await writeFile(tmp, JSON.stringify(value), { flag: 'wx', mode: 0o600 })
      await rename(tmp, join(root, id))
    } finally {
      await rm(tmp, { force: true })
    }
  }
  async function follow(id) {
    const abort = new AbortController()
    const timeout = setTimeout(() => abort.abort(), 4500)
    try {
      const stream = ctx.sessionController.follow({
        address: { kind: 'session', sessionId: id }, maxMessages: 20,
      }, abort.signal)
      for await (const frame of stream) {
        return frame.type === 'snapshot' && frame.header?.id === id &&
          Array.isArray(frame.records) && Number.isSafeInteger(frame.cursor)
      }
      return false
    } finally {
      clearTimeout(timeout)
      abort.abort()
    }
  }
  async function currentPreset(id) {
    const result = await ctx.sessionController.projections({ sessionId: id }, AbortSignal.timeout(4000))
    // A migration cache may still describe the original creation header.
    return result?.kind === 'sequenced' ? result.values : undefined
  }
  async function personaReady(id, preset, attach) {
    // The generic DSH home can reuse a blank session under Standard mode
    // after a restart. Its immutable header still names the original preset.
    const values = await currentPreset(id)
    let agent = ctx.agents.get(id)
    const matches = live => live?.id === id && ctx.agentPresets.composedPreset(live.ctx) === preset
    if (values?.agentPreset === preset && (!agent || matches(agent))) return true
    // Keep inspect read-only. Only a verified same-session attach can
    // recover the default fallback, never another profile or a started turn.
    if (!attach || values?.sessionListMetadata?.blank !== true ||
        values.agentPresetSelectable !== true ||
        (values.agentPreset !== 'standard' && values.agentPreset !== preset)) return false
    if (!agent) agent = (await ctx.sessionController.resolveAgent(id)).agent
    if (agent?.id !== id || agent.session.header.id !== id) return false
    const active = ctx.agentPresets.composedPreset(agent.ctx)
    if (active !== 'standard' && active !== preset) return false
    const boundary = ctx.agents.turnBoundaryOf(agent.session)
    if (boundary.lastTurn !== 0 || boundary.openTurnStartSeq !== null) return false
    if (await ctx.agentPresets.select(agent, preset) !== preset) return false
    const updated = await currentPreset(id)
    return updated?.agentPreset === preset && matches(ctx.agents.get(id))
  }
  async function handle(q) {
    if (q.op === 'bind') return bind(q)
    if (q.op === 'revoke') {
      let ok = true
      for (const id of q.ids.filter(validId)) {
        const binding = bindings.get(id)
        if (!binding) continue
        try {
          if (!(await retire(id, binding, await receipt(id))).ok) ok = false
        } catch { ok = false }
        finally { await drop(id) }
      }
      return ok ? { ok } : reject('runtime_unavailable')
    }
    if (!validId(q.id)) return reject('invalid_session')
    const b = bindings.get(q.id)
    // A pending retirement may outlive the engine that archived it. An
    // unbound retry can only confirm that receipt, never archive a live id.
    if (q.op === 'retire' && !b) {
      const prior = await receipt(q.id)
      if (prior?.retired === true && Number.isSafeInteger(prior.retiredAuth) &&
          prior.retiredAuth === q.auth && prior.generation === q.generation) return { ok: true }
    }
    if (!b || b.auth !== q.auth) return reject('revoked')
    await mkdir(root, { recursive: true, mode: 0o700 })
    const meta = await receipt(q.id)
    if (meta && (meta.preset !== b.preset || meta.generation !== q.generation ||
        !/^[0-9a-f]{64}$/.test(meta.digest))) return conflict()
    if (q.op === 'retire') return retire(q.id, b, meta)
    if (meta?.retired) return reject('stale_generation')
    let data = await open(q.id)
    if (data && (!meta || data.header.id !== q.id || data.header.agentPreset !== b.preset)) return conflict()
    if (q.op === 'inspect' && !data) return { ok: true, exists: false }
    const registry = ctx.workspaceRegistry
    const workspace = meta ? registry.get(meta.workspace) :
      (q.workspace ? registry.get(q.workspace) : registry.list().find(w => w.path === '/root/workspace'))
    if (q.op === 'create') {
      if (!/^[0-9a-f]{64}$/.test(q.digest) || (meta && meta.digest !== q.digest)) return conflict()
      if (!data) {
        if (!workspace && !meta && !q.workspace) await mkdir('/root/workspace', { recursive: true })
        const target = workspace ?? (!meta && !q.workspace &&
          (await registry.create('/root/workspace', '鲸言本机')))
        if (!target || target.path !== '/root/workspace') return reject('attach_failed')
        if (!meta) await save(q.id, { preset: b.preset, digest: q.digest,
          generation: q.generation, workspace: target.id })
        const log = await ctx.sessionData.create(q.id, {
          cwd: target.path, agentPreset: b.preset,
        }, { seed: [] })
        try {
          // sessionData.flush() only appends nonempty event suffixes. This
          // separate durability barrier materializes a zero-event header.
          await log.flush()
          await ctx.sessionPersistence.flush()
        } finally { await log.close() }
        data = await open(q.id)
      }
      if (!data || data.header.id !== q.id || data.header.agentPreset !== b.preset) return conflict()
      return { ok: true, digest: q.digest }
    }
    if (!data || !workspace || workspace.path !== data.header.cwd ||
        (q.workspace && workspace.id !== q.workspace)) return reject('session_not_found')
    if (registry.archivedSessionIds.includes(q.id)) return reject('stale_generation')
    if (q.op === 'attach') await workspace.attachSession(q.id)
    const attached = workspace.sessionIds.includes(q.id)
    const listed = attached && (await ctx.sessionQuery.listSessions()).some(
      row => row.header.id === q.id && row.persisted)
    const ready = listed && await follow(q.id) && await personaReady(q.id, b.preset, q.op === 'attach')
    return { ok: true, exists: true, digest: meta.digest, attached, listed, ready }
  }
  return { handle, close: async () => {
    for (const id of [...bindings.keys()]) await drop(id)
  } }
}

export function apply(ctx) {
  ctx.inject(['agents', 'agentPresets', 'sessionData', 'sessionPersistence', 'sessionQuery', 'workspaceRegistry', 'sessionController'], scope => {
    const sessions = localSessions(scope, '/root/.dsh/jingyu-session-receipts')
    const lines = createInterface({ input: process.stdin, terminal: false })
    let queue = Promise.resolve()
    let closed = false
    lines.on('line', line => {
      if (closed || !line.startsWith('JY1 ') || line.length > 524288) return
      let q
      try { q = JSON.parse(line.slice(4)) } catch { return }
      if (!/^[a-f0-9-]{36}$/.test(q.rid)) return
      queue = queue.then(async () => {
        if (closed) return
        let result
        try { result = await sessions.handle(q) }
        catch { result = reject('runtime_unavailable') }
        if (!closed) process.stdout.write('JY1 ' + JSON.stringify({ rid: q.rid, ...result }) + '\n')
      })
    })
    scope.effect(() => () => {
      closed = true
      lines.close()
      return queue.then(() => sessions.close())
    }, 'jingyu-local-sessions')
  })
}
