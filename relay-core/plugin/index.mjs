// First-party dsh plugin. Runs inside dsh and asks the local relay daemon before input and writes,
// so a stale window cannot fork a session and an Agent cannot write on the wrong side.
// Without RELAY_AGENT_URL it does nothing. If the daemon is unreachable it fails open:
// local work must not stop because the relay is down, and commit detects any conflict later.
const TIMEOUT_MS = 3000

export const name = 'excalidrawz-relay'

/** The file a write, edit or delete hook is about. dsh 0.2.2 passes { targetKey, displayPath }, the key being the real path; older ones a path. */
export const targetPath = target => typeof target === 'string' ? target : target?.targetKey ?? target?.absolutePath ?? target?.path

export function apply(ctx) {
  const url = process.env.RELAY_AGENT_URL
  if (!url) return

  const ask = async (path, body) => {
    try {
      const response = await fetch(`${url}${path}`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(body ?? {}),
        signal: AbortSignal.timeout(TIMEOUT_MS),
      })
      return await response.json()
    } catch {
      return undefined
    }
  }

  ctx.on('agent/pre-step', async (payload, next) => {
    const answer = await ask('/allow', {})
    if (answer?.allow === false) {
      ctx.logger?.warn?.(answer.reason)
      return { kind: 'reject' }
    }
    return next()
  })

  const guard = async (target, next) => {
    const path = targetPath(target)
    if (typeof path === 'string') {
      const answer = await ask('/lock', { path, owner: process.pid })
      if (answer?.ok === false) throw new Error(answer.message)
    }
    return next()
  }
  // First in line: dsh's own observation policy, when a profile turns it on, answers these
  // without passing them on, so a handler after it would never run.
  const first = { prepend: true }
  ctx.on('fs/write-intent', (target, _actor, next) => guard(target, next), first)
  ctx.on('fs/edit-intent', (target, _actor, next) => guard(target, next), first)
  ctx.on('fs/delete-intent', (target, _actor, next) => guard(target, next), first)

  ctx.on('session/event', (session, event) => {
    if (event.type === 'turn/start') void ask('/turn', { state: 'start', sessionId: session.id })
    if (event.type === 'turn/end') void ask('/turn', { state: 'end', sessionId: session.id })
  })
  ctx.on('session/created', session => void ask('/session', { state: 'open', sessionId: session.id }))
  ctx.on('session/disposed', session => void ask('/session', { state: 'closed', sessionId: session.id }))
}
