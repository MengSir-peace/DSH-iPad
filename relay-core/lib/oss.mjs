// A bucket on Alibaba Cloud OSS, signed with signature V1, for a sandbox that keeps the drive there
// itself (no control plane in between). Credentials may be temporary (STS): they are read again
// whenever the caller's source of them changes.
import { createHmac } from 'node:crypto'

const PRESIGN_SECONDS = 30 * 60

const encodeKey = key => key.split('/').map(encodeURIComponent).join('/')
const xmlText = text => text.replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&quot;', '"').replaceAll('&apos;', "'").replaceAll('&amp;', '&')

/**
 * The V1 string to sign: verb, Content-MD5 (unused), Content-Type, Date (or Expires), the x-oss-
 * headers in order, then the resource with its sub-resources.
 */
export function stringToSign({ method, type = '', date, ossHeaders = {}, bucket, key = '', subresources = {} }) {
  const headers = Object.entries(ossHeaders)
    .map(([name, value]) => [name.toLowerCase(), String(value).trim()])
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([name, value]) => `${name}:${value}\n`).join('')
  const sub = Object.keys(subresources).sort()
    .map(name => (subresources[name] === '' ? name : `${name}=${subresources[name]}`)).join('&')
  return `${method}\n\n${type}\n${date}\n${headers}/${bucket}/${key}${sub === '' ? '' : `?${sub}`}`
}

export const sign = (secret, text) => createHmac('sha1', secret).update(text).digest('base64')

export class OssBucket {
  /**
   * bucket, region, internal (the bucket's region-internal endpoint, from a sandbox next to it),
   * credentials: () => ({ accessKeyId, accessKeySecret, securityToken? }), endpoint (tests: a plain
   * HTTP server standing in for the bucket's host).
   */
  constructor({ bucket, region, internal = false, credentials, endpoint, now = Date.now }) {
    Object.assign(this, { bucket, region, internal, credentials, endpoint, now })
  }

  origin(internal = this.internal) {
    return this.endpoint ?? `https://${this.bucket}.oss-${this.region}${internal ? '-internal' : ''}.aliyuncs.com`
  }

  async request(method, key, { body, type = '', headers = {}, query } = {}) {
    const { accessKeyId, accessKeySecret, securityToken } = this.credentials()
    const date = new Date(this.now()).toUTCString()
    const ossHeaders = { ...headers, ...securityToken === undefined ? {} : { 'x-oss-security-token': securityToken } }
    const signature = sign(accessKeySecret, stringToSign({ method, type, date, ossHeaders, bucket: this.bucket, key }))
    const search = query === undefined ? '' : `?${new URLSearchParams(query)}`
    const response = await fetch(`${this.origin()}/${encodeKey(key)}${search}`, {
      method,
      headers: { date, authorization: `OSS ${accessKeyId}:${signature}`, ...ossHeaders, ...type === '' ? {} : { 'content-type': type } },
      body,
    })
    if (response.status >= 400 && response.status !== 404) {
      const text = await response.text()
      const code = /<Code>([^<]+)/.exec(text)?.[1] ?? ''
      throw Object.assign(new Error(`oss ${method} ${key} ${response.status}: ${code}`), { status: response.status, ossCode: code })
    }
    return response
  }

  /** The object's bytes, or null when there is none. */
  async get(key) {
    const response = await this.request('GET', key)
    return response.status === 404 ? null : Buffer.from(await response.arrayBuffer())
  }

  async getJson(key) {
    const data = await this.get(key)
    return data === null ? null : JSON.parse(data.toString('utf8'))
  }

  async has(key) { return (await this.request('HEAD', key)).ok }

  /**
   * Writes the object. With `create` it is only written if there is none yet: OSS refuses with 409,
   * which comes back as `object/exists`. That makes the first writer of a key the only one.
   */
  async put(key, body, { create = false, type = 'application/octet-stream' } = {}) {
    try {
      await this.request('PUT', key, { body, type, headers: create ? { 'x-oss-forbid-overwrite': 'true' } : {} })
    } catch (error) {
      if (error.status === 409 && error.ossCode === 'FileAlreadyExists') throw Object.assign(new Error('object/exists'), { code: 'object/exists', key })
      throw error
    }
  }

  putJson(key, value, options) { return this.put(key, Buffer.from(JSON.stringify(value)), { type: 'application/json', ...options }) }

  async delete(key) { await this.request('DELETE', key) }

  /**
   * Keys under `prefix` after `marker`, in order, with their ETags. ListObjects (V1): its parameters
   * aren't sub-resources, so the request is signed for the bucket itself.
   */
  async list(prefix, { marker, limit = Infinity } = {}) {
    const found = []
    let next = marker
    while (found.length < limit) {
      const query = { prefix, 'max-keys': String(Math.min(1000, limit - found.length)), ...next === undefined ? {} : { marker: next } }
      const response = await this.request('GET', '', { query })
      const text = await response.text()
      for (const match of text.matchAll(/<Contents>([\s\S]*?)<\/Contents>/g)) {
        const key = xmlText(/<Key>([\s\S]*?)<\/Key>/.exec(match[1])?.[1] ?? '')
        const etag = xmlText(/<ETag>([\s\S]*?)<\/ETag>/.exec(match[1])?.[1] ?? '')
        found.push({ key, etag })
      }
      if (/<IsTruncated>true<\/IsTruncated>/.test(text) === false || found.length === 0) break
      next = xmlText(/<NextMarker>([\s\S]*?)<\/NextMarker>/.exec(text)?.[1] ?? found.at(-1).key)
    }
    return found
  }

  /** A URL anyone holding it can use for a while: what a sandbox's boot downloads with curl. */
  presign(method, key, { internal = this.internal, type = '', seconds = PRESIGN_SECONDS } = {}) {
    const { accessKeyId, accessKeySecret, securityToken } = this.credentials()
    const expires = Math.floor(this.now() / 1000) + seconds
    const subresources = securityToken === undefined ? {} : { 'security-token': securityToken }
    const signature = sign(accessKeySecret, stringToSign({ method, type, date: String(expires), bucket: this.bucket, key, subresources }))
    const query = new URLSearchParams({ OSSAccessKeyId: accessKeyId, Expires: String(expires), Signature: signature, ...subresources })
    return `${this.origin(internal)}/${encodeKey(key)}?${query}`
  }
}
