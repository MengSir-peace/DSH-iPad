// Usage: FC_SANDBOX_API_KEY=… node runtime/build-pylibs.mjs  (in a directory with `npm i e2b@2.31.0`)
// Builds the Office Python libraries for the sandboxes' Python in a throwaway sandbox and saves
// pylibs-<python tag>-x86_64.tgz here. Put it in the drive's bucket and name it in
// <prefix>/runtime/manifest.json (see ../SOLO.md).
//
// python-pptx is patched: when it adds a notes master (any deck with speaker notes) it relates
// it to the presentation but leaves it out of <p:notesMasterIdLst>. PowerPoint copes; iPad's
// QuickLook then shows only a file card. The patch lists it, so Agents' decks preview everywhere.
import { writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
const { Sandbox } = createRequire(`${process.cwd()}/`)('e2b')
const opts = { apiKey: process.env.FC_SANDBOX_API_KEY, apiUrl: 'https://api.cn-beijing.e2b.fc.aliyuncs.com', domain: 'cn-beijing.e2b.fc.aliyuncs.com' }

const PATCH = `
import pathlib, sys
p = pathlib.Path('/tmp/pylibs/pptx/parts/presentation.py')
s = p.read_text()
old = "            self.relate_to(notes_master_part, RT.NOTES_MASTER)\\n"
new = (
    "            rId = self.relate_to(notes_master_part, RT.NOTES_MASTER)\\n"
    "            # Listed as well as related: iPad's QuickLook needs it (relay patch).\\n"
    "            from pptx.oxml.ns import qn\\n"
    "            if self._element.find(qn('p:notesMasterIdLst')) is None:\\n"
    "                lst = self._element.makeelement(qn('p:notesMasterIdLst'), {})\\n"
    "                entry = lst.makeelement(qn('p:notesMasterId'), {qn('r:id'): rId})\\n"
    "                lst.append(entry)\\n"
    "                self._element.find(qn('p:sldMasterIdLst')).addnext(lst)\\n"
)
if s.count(old) != 1: sys.exit('python-pptx changed: patch point not found')
p.write_text(s.replace(old, new))
print('patched')
`
const CHECK = `
import sys, zipfile
sys.path.insert(0, '/tmp/pylibs')
from pptx import Presentation
p = Presentation(); s = p.slides.add_slide(p.slide_layouts[6]); s.notes_slide.notes_text_frame.text = 'notes'
p.save('/tmp/check.pptx')
xml = zipfile.ZipFile('/tmp/check.pptx').read('ppt/presentation.xml').decode()
i, j = xml.find('sldMasterIdLst>'), xml.find('<p:notesMasterIdLst>')
print('check', 'ok' if j > i > 0 and xml.find('<p:sldIdLst') > j else 'FAILED')
`
const sandbox = await Sandbox.create('base', { ...opts, timeoutMs: 6 * 60_000, metadata: { role: 'relay-build' } })
try {
  await sandbox.files.write('/tmp/patch.py', PATCH)
  await sandbox.files.write('/tmp/check.py', CHECK)
  const r = await sandbox.commands.run([
    'set -e', 'rm -rf /tmp/pylibs && mkdir -p /tmp/pylibs',
    'python3 -m pip install --quiet --no-compile --target /tmp/pylibs -i https://mirrors.aliyun.com/pypi/simple/ --trusted-host mirrors.aliyun.com python-pptx python-docx openpyxl',
    'python3 /tmp/patch.py', 'python3 /tmp/check.py',
    'cd /tmp/pylibs && rm -rf bin *.dist-info/RECORD && find . -name __pycache__ -prune -exec rm -rf {} +',
    'TAG=$(python3 -c "import sys; print(f\'cp{sys.version_info.major}{sys.version_info.minor}\')")',
    'tar -czf /tmp/pylibs.tgz -C /tmp/pylibs .', 'echo "$TAG $(stat -c %s /tmp/pylibs.tgz)"',
  ].join('\n'), { timeoutMs: 300_000 })
  console.log(r.stdout)
  if (!r.stdout.includes('check ok')) throw new Error('the patched python-pptx did not list the notes master')
  const tag = r.stdout.trim().split('\n').at(-1).split(' ')[0]
  const name = `pylibs-${tag}-x86_64.tgz`
  writeFileSync(name, Buffer.from(await sandbox.files.read('/tmp/pylibs.tgz', { format: 'bytes' })))
  console.log('saved', name)
} catch (e) { console.log('[failed]', e.stdout ?? '', e.stderr ?? e.message); process.exitCode = 1 } finally { await sandbox.kill() }
