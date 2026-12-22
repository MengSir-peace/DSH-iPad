// Loopback-only fake of the Messages API used by dsh, for the session-move checks.
// Prompt directives: `TOOL <name> <json>` returns that tool call; `SLOW` stalls mid-stream.
// Every request's conversation is appended to the log so context can be compared.
import { createServer } from 'node:http'
import { appendFileSync, writeFileSync } from 'node:fs'

const [port, logPath, label] = process.argv.slice(2)
let count = 0

const blockText = block => {
  if (block.type === 'text') return block.text
  if (block.type === 'tool_use') return `[tool_use ${block.name} ${JSON.stringify(block.input)}]`
  if (block.type === 'tool_result') {
    return `[tool_result error=${block.is_error === true} ${JSON.stringify(block.content).slice(0, 600)}]`
  }
  if (block.type === 'image') return `[image ${block.source?.type} ${block.source?.file_id ?? block.source?.media_type ?? ''}]`
  return `[${block.type}]`
}
const textOf = content => typeof content === 'string' ? content : (content ?? []).map(blockText).join(' ')

const toolDirective = text => {
  const match = /TOOL (\w+) (\{.*?\})(?=\s|$)/s.exec(text)
  return match === null ? undefined : { name: match[1], input: JSON.parse(match[2]) }
}

createServer((req, res) => {
  let body = ''
  req.on('data', chunk => { body += chunk })
  req.on('end', () => {
    if (req.method !== 'POST' || !req.url.endsWith('/v1/messages')) {
      appendFileSync(logPath, JSON.stringify({ label, other: `${req.method} ${req.url}` }) + '\n')
      res.writeHead(req.method === 'GET' ? 200 : 404, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ data: [] }))
      return
    }
    const request = JSON.parse(body)
    const n = ++count
    const messages = request.messages.map(m => ({ role: m.role, text: textOf(m.content) }))
    appendFileSync(logPath, JSON.stringify({ label, n, messages }) + '\n')
    if (request.tools?.length > 0) writeFileSync(`${logPath}.tools.json`, JSON.stringify(request.tools))

    const last = request.messages.at(-1)
    const lastText = textOf(last.content)
    const afterTool = Array.isArray(last.content) && last.content.some(b => b.type === 'tool_result')
    const tool = afterTool ? undefined : toolDirective(lastText)
    const slow = !afterTool && lastText.includes('SLOW')
    const reply = `MOCK-${label}-${n} saw ${messages.length} messages`
    const usage = { input_tokens: 1, output_tokens: 1 }

    if (!request.stream) {
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end(JSON.stringify({
        id: `msg_${n}`, type: 'message', role: 'assistant', model: request.model,
        content: [{ type: 'text', text: reply }], stop_reason: 'end_turn', stop_sequence: null, usage,
      }))
      return
    }
    res.writeHead(200, { 'content-type': 'text/event-stream' })
    const send = (event, data) => res.write(`event: ${event}\ndata: ${JSON.stringify({ type: event, ...data })}\n\n`)
    send('message_start', { message: {
      id: `msg_${n}`, type: 'message', role: 'assistant', model: request.model,
      content: [], stop_reason: null, stop_sequence: null, usage,
    } })
    if (tool !== undefined) {
      send('content_block_start', { index: 0, content_block: { type: 'tool_use', id: `toolu_${n}`, name: tool.name, input: {} } })
      send('content_block_delta', { index: 0, delta: { type: 'input_json_delta', partial_json: JSON.stringify(tool.input) } })
      send('content_block_stop', { index: 0 })
      send('message_delta', { delta: { stop_reason: 'tool_use', stop_sequence: null }, usage: { output_tokens: 1 } })
      send('message_stop', {})
      res.end()
      return
    }
    send('content_block_start', { index: 0, content_block: { type: 'text', text: '' } })
    send('content_block_delta', { index: 0, delta: { type: 'text_delta', text: slow ? 'partial answer before the stall' : reply } })
    if (slow) return // Keep the stream open until the client or the test kills it.
    send('content_block_stop', { index: 0 })
    send('message_delta', { delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 1 } })
    send('message_stop', {})
    res.end()
  })
}).listen(Number(port), '127.0.0.1')
