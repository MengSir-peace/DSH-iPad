import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, test } from 'node:test'
import { classify, makeFilter, recommendScope } from '../lib/scope.mjs'
import { scanFolder } from '../lib/sync.mjs'

let root

before(() => {
  root = mkdtempSync(join(tmpdir(), 'relay-scope-'))
  const put = (rel, text = 'x') => {
    mkdirSync(join(root, rel, '..'), { recursive: true })
    writeFileSync(join(root, rel), text)
  }
  put('合同/2026 年合同.docx')
  put('预算表.xlsx')
  put('node_modules/pkg/index.js')
  put('工具/venv/bin/python')
  put('__pycache__/a.pyc')
  put('~$预算表.xlsx')
  put('.git/config')
  put('.env')
  put('deploy.pem')
  put('服务器密码.txt')
  put('notes/looks-normal.txt', 'key: -----BEGIN OPENSSH PRIVATE KEY-----\nabc')
  put('notes/plain.txt', 'nothing to see')
})
after(() => rmSync(root, { recursive: true, force: true }))

test('paths fall into groups by their own name or a parent', () => {
  assert.equal(classify('合同/a.docx'), null)
  assert.equal(classify('a/node_modules/b/c.js'), 'deps')
  assert.equal(classify('a/__pycache__/b.pyc'), 'cache')
  assert.equal(classify('~$a.docx'), 'cache')
  assert.equal(classify('.git/config'), 'hidden')
  assert.equal(classify('a/.DS_Store'), 'hidden')
})

test('the recommendation counts groups and names suspected secrets', () => {
  const { totals, secrets, scope } = recommendScope(root)
  assert.equal(totals.docs.files, 6)
  assert.equal(totals.deps.files, 2)
  assert.equal(totals.cache.files, 2)
  assert.equal(totals.hidden.files, 2)
  assert.deepEqual(secrets.sort(), ['deploy.pem', 'notes/looks-normal.txt', '服务器密码.txt'].sort())
  assert.deepEqual(scope.skipPaths.sort(), secrets.sort())
})

test('the default scan leaves out every group', () => {
  const { files } = scanFolder(root)
  assert.deepEqual(Object.keys(files).sort(), ['deploy.pem', 'notes/looks-normal.txt', 'notes/plain.txt', '合同/2026 年合同.docx', '服务器密码.txt', '预算表.xlsx'].sort())
})

test('a named secret stays out, and can be kept in on purpose', () => {
  const { scope } = recommendScope(root)
  assert.equal(scanFolder(root, new Map(), makeFilter(scope)).files['deploy.pem'], undefined)
  const kept = { ...scope, skipPaths: scope.skipPaths.filter(path => path !== 'deploy.pem') }
  assert.notEqual(scanFolder(root, new Map(), makeFilter(kept)).files['deploy.pem'], undefined)
})

test('a content group can be turned off, and folders are still walked for the rest', () => {
  const { files } = scanFolder(root, new Map(), makeFilter({ skipGroups: ['deps', 'cache', 'hidden', 'docs'] }))
  assert.deepEqual(Object.keys(files), [])
})

test('turning a group on brings it in, and a kept path works inside a skipped group', () => {
  const on = scanFolder(root, new Map(), makeFilter({ skipGroups: ['cache', 'hidden'] })).files
  assert.notEqual(on['node_modules/pkg/index.js'], undefined)
  const kept = scanFolder(root, new Map(), makeFilter({ skipGroups: ['deps', 'cache', 'hidden'], keepPaths: ['node_modules/pkg/index.js'] })).files
  assert.notEqual(kept['node_modules/pkg/index.js'], undefined)
  assert.equal(kept['工具/venv/bin/python'], undefined)
})
