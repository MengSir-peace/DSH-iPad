// What syncs out of a folder. Plain content sorts into documents, images and scripts, which all sync
// by default. Three groups stay behind: dependencies, caches and temp files, and hidden files.
// Suspected secrets are named one by one and also stay behind, so the person decides; this is a
// recommendation, not a guarantee that no secret is uploaded.
import { lstatSync, openSync, readSync, closeSync, readdirSync } from 'node:fs'
import { join, relative, sep } from 'node:path'

export const CONTENT_GROUPS = ['docs', 'images', 'scripts']
export const GROUPS = ['deps', 'cache', 'hidden']
export const DEFAULT_SCOPE = { skipGroups: GROUPS, skipPaths: [], keepPaths: [] }

const IMAGE_FILES = /\.(png|jpe?g|gif|webp|heic|heif|tiff?|bmp|svg|ico|psd|ai|sketch|fig)$/i
const SCRIPT_FILES = /\.(py|js|mjs|cjs|ts|tsx|jsx|sh|bash|zsh|rb|pl|php|go|rs|swift|java|kt|c|h|cpp|hpp|cs|sql|r|lua|ipynb|ps1|bat)$/i

const DEP_DIRS = new Set(['node_modules', 'bower_components', 'site-packages', '__pypackages__', 'Pods', 'Carthage', 'DerivedData', 'venv', 'virtualenv'])
const CACHE_DIRS = new Set(['__pycache__', '__MACOSX', '$RECYCLE.BIN', 'System Volume Information'])
const CACHE_FILES = [/^~\$/, /\.tmp$/i, /\.temp$/i, /\.crdownload$/i, /\.part$/i, /\.swp$/i, /^Thumbs\.db$/i, /^desktop\.ini$/i]

const SECRET_NAMES = [
  /\.pem$/i, /\.key$/i, /\.p12$/i, /\.pfx$/i, /\.keystore$/i, /\.jks$/i,
  /^id_(rsa|dsa|ecdsa|ed25519)$/, /^credentials?(\.|$)/i, /^secrets?(\.|$)/i, /service[-_]?account.*\.json$/i,
  /密钥|密码|凭据|口令/, /(api[-_]?key|access[-_]?token|private[-_]?key)/i,
]
const SECRET_CONTENT = /-----BEGIN [A-Z ]*PRIVATE KEY-----|\bAKIA[0-9A-Z]{16}\b|\bsk-[A-Za-z0-9_-]{20,}\b|\bgh[pousr]_[A-Za-z0-9]{30,}\b/
const SNIFF_BYTES = 4096
const SNIFF_MAX_SIZE = 256 * 1024

const contentGroup = rel => IMAGE_FILES.test(rel) ? 'images' : SCRIPT_FILES.test(rel) ? 'scripts' : 'docs'

/** The group a relative path falls in because of its own name or a parent's, or null if it's plain content. */
export function classify(rel) {
  const segments = rel.split('/')
  if (segments.some(segment => segment.startsWith('.'))) return 'hidden'
  if (segments.some(segment => DEP_DIRS.has(segment))) return 'deps'
  if (segments.some(segment => CACHE_DIRS.has(segment))) return 'cache'
  if (CACHE_FILES.some(pattern => pattern.test(segments.at(-1)))) return 'cache'
  return null
}

const within = (rel, parent) => rel === parent || rel.startsWith(`${parent}/`)

/** `skip(rel)` hides a path; `skipDir(rel)` also needs nothing below it to be kept. */
export function makeFilter(scope = DEFAULT_SCOPE) {
  const groups = new Set(scope.skipGroups ?? GROUPS)
  const skipPaths = scope.skipPaths ?? []
  const keepPaths = scope.keepPaths ?? []
  const skip = rel => {
    if (keepPaths.some(path => within(rel, path))) return false
    if (skipPaths.some(path => within(rel, path))) return true
    return groups.has(classify(rel) ?? contentGroup(rel))
  }
  const skipDir = rel => {
    if (keepPaths.some(path => within(path, rel))) return false
    if (skipPaths.some(path => within(rel, path))) return true
    const group = classify(rel)
    return group !== null && groups.has(group)
  }
  return { skip, skipDir }
}

export const isExcluded = makeFilter().skip

function looksSecret(full, name, size) {
  if (SECRET_NAMES.some(pattern => pattern.test(name))) return true
  if (size === 0 || size > SNIFF_MAX_SIZE) return false
  const buffer = Buffer.alloc(Math.min(size, SNIFF_BYTES))
  const fd = openSync(full, 'r')
  try {
    readSync(fd, buffer, 0, buffer.length, 0)
  } finally {
    closeSync(fd)
  }
  return !buffer.includes(0) && SECRET_CONTENT.test(buffer.toString('latin1'))
}

/**
 * Looks through a folder and proposes what to sync. Totals are per group, which is what the setup
 * screen shows; suspected secrets come back by path because each one is the person's call.
 */
export function recommendScope(root) {
  const totals = Object.fromEntries([...CONTENT_GROUPS, ...GROUPS].map(group => [group, { files: 0, bytes: 0 }]))
  const secrets = []
  const walk = (dir, inherited) => {
    for (const name of readdirSync(dir)) {
      const full = join(dir, name)
      const rel = relative(root, full).split(sep).join('/').normalize('NFC')
      const stat = lstatSync(full)
      const group = inherited ?? classify(rel)
      if (stat.isDirectory()) { walk(full, group); continue }
      if (!stat.isFile()) continue
      const total = totals[group ?? contentGroup(rel)]
      total.files += 1
      total.bytes += stat.size
      if (group === null && looksSecret(full, name, stat.size)) secrets.push(rel)
    }
  }
  walk(root, null)
  return { totals, secrets, scope: { skipGroups: GROUPS, skipPaths: secrets, keepPaths: [] } }
}
