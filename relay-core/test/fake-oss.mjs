// A stand-in for one OSS bucket: GET, HEAD, PUT (with x-oss-forbid-overwrite), DELETE and
// ListObjects, each checked against its V1 signature (header or query), STS token included.
// Tests start it in-process; the App's tests run it on the Mac: node fake-oss.mjs --port 9300.
import { createServer } from 'node:http'
import { parseArgs } from 'node:util'
import { sign, stringToSign } from '../lib/oss.mjs'

const escape = text => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;')

export function fakeOss({ bucket = 'test-bucket', accessKeyId = 'AK', accessKeySecret = 'SK', securityToken } = {}) {
  const objects = new Map()
  const requests = []
  const reply = (res, status, code) => {
    res.writeHead(status, { 'content-type': 'application/xml' })
    res.end(code === undefined ? '' : `<?xml version="1.0"?><Error><Code>${code}</Code></Error>`)
  }
  const server = createServer(async (req, res) => {
    const url = new URL(req.url, 'http://oss.local')
    const key = url.pathname.slice(1).split('/').map(decodeURIComponent).join('/')
    const chunks = []
    for await (const chunk of req) chunks.push(chunk)
    const body = Buffer.concat(chunks)
    requests.push({ method: req.method, key, query: Object.fromEntries(url.searchParams) })

    // Signed in the header, or in the query of a presigned URL.
    const ossHeaders = Object.fromEntries(Object.entries(req.headers).filter(([name]) => name.startsWith('x-oss-')))
    const type = req.headers['content-type'] ?? ''
    let given, date, subresources = {}
    if (req.headers.authorization !== undefined) {
      const match = /^OSS ([^:]+):(.+)$/.exec(req.headers.authorization)
      if (match === null || match[1] !== accessKeyId) return reply(res, 403, 'InvalidAccessKeyId')
      given = match[2]
      date = req.headers.date
      if (securityToken !== undefined && ossHeaders['x-oss-security-token'] !== securityToken) return reply(res, 403, 'InvalidSecurityToken')
    } else {
      if (url.searchParams.get('OSSAccessKeyId') !== accessKeyId) return reply(res, 403, 'AccessDenied')
      if (Number(url.searchParams.get('Expires')) * 1000 < Date.now()) return reply(res, 403, 'AccessDenied')
      given = url.searchParams.get('Signature')
      date = url.searchParams.get('Expires')
      if (url.searchParams.has('security-token')) subresources = { 'security-token': url.searchParams.get('security-token') }
      if (securityToken !== undefined && subresources['security-token'] !== securityToken) return reply(res, 403, 'InvalidSecurityToken')
    }
    const expected = sign(accessKeySecret, stringToSign({ method: req.method, type, date, ossHeaders, bucket, key, subresources }))
    if (given !== expected) return reply(res, 403, 'SignatureDoesNotMatch')

    if (req.method === 'GET' && key === '') {
      const prefix = url.searchParams.get('prefix') ?? ''
      const marker = url.searchParams.get('marker') ?? ''
      const max = Number(url.searchParams.get('max-keys') ?? 100)
      const keys = [...objects.keys()].filter(k => k.startsWith(prefix) && k > marker).sort()
      const page = keys.slice(0, max)
      const truncated = keys.length > page.length
      res.writeHead(200, { 'content-type': 'application/xml' })
      return res.end(`<?xml version="1.0"?><ListBucketResult><Prefix>${escape(prefix)}</Prefix><IsTruncated>${truncated}</IsTruncated>${truncated ? `<NextMarker>${escape(page.at(-1))}</NextMarker>` : ''}${page.map(k => `<Contents><Key>${escape(k)}</Key><ETag>"${objects.get(k).etag}"</ETag><Size>${objects.get(k).data.length}</Size></Contents>`).join('')}</ListBucketResult>`)
    }
    const found = objects.get(key)
    if (req.method === 'GET' || req.method === 'HEAD') {
      if (found === undefined) return reply(res, 404, req.method === 'HEAD' ? undefined : 'NoSuchKey')
      res.writeHead(200, { 'content-type': found.type, 'content-length': found.data.length, etag: `"${found.etag}"` })
      return res.end(req.method === 'HEAD' ? undefined : found.data)
    }
    if (req.method === 'PUT') {
      if (ossHeaders['x-oss-forbid-overwrite'] === 'true' && found !== undefined) return reply(res, 409, 'FileAlreadyExists')
      objects.set(key, { data: body, type: type || 'application/octet-stream', etag: String(Math.random()).slice(2, 14) })
      res.writeHead(200)
      return res.end()
    }
    if (req.method === 'DELETE') {
      objects.delete(key)
      res.writeHead(204)
      return res.end()
    }
    reply(res, 405, 'MethodNotAllowed')
  })
  return {
    objects,
    requests,
    server,
    listen: (port = 0, host = '127.0.0.1') => new Promise(resolve => server.listen(port, host, () => resolve(`http://${host}:${server.address().port}`))),
    close: () => new Promise(resolve => { server.close(() => resolve()); server.closeAllConnections() }),
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { values } = parseArgs({ options: { port: { type: 'string' }, host: { type: 'string' }, bucket: { type: 'string' }, ak: { type: 'string' }, sk: { type: 'string' }, token: { type: 'string' } } })
  const oss = fakeOss({ bucket: values.bucket, accessKeyId: values.ak, accessKeySecret: values.sk, securityToken: values.token })
  console.log(`fake OSS at ${await oss.listen(Number(values.port ?? 9300), values.host ?? '127.0.0.1')}`)
}
