# Usage: python3 bin/build-debs.py <base-packages.txt> openssh-server bubblewrap  (in an empty directory)
# base-packages.txt is `dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n'` from a fresh sandbox.
# Resolves what the packages need on Debian trixie (amd64) beyond the sandbox base image and
# downloads those .deb files from the Aliyun mirror. Pack them with `tar -czf debs-trixie-amd64.tgz *.deb`
# and put it in the drive's bucket, named in <prefix>/runtime/manifest.json (see ../SOLO.md).
import lzma, re, sys, urllib.request, os
M = 'http://mirrors.aliyun.com'
INDEXES = [f'{M}/debian/dists/trixie/main/binary-amd64/Packages.xz',
           f'{M}/debian/dists/trixie-updates/main/binary-amd64/Packages.xz',
           f'{M}/debian-security/dists/trixie-security/main/binary-amd64/Packages.xz']
base = {}
for line in open(sys.argv[1]):
    parts = line.rstrip('\n').split('\t')
    if len(parts) == 3: base[parts[0]] = parts[1]
pkgs = {}  # name -> list of (version, fields, root)
for url in INDEXES:
    root = url.split('/dists/')[0]
    text = lzma.decompress(urllib.request.urlopen(url, timeout=120).read()).decode('utf-8', 'replace')
    for block in text.split('\n\n'):
        f = {}
        key = None
        for l in block.split('\n'):
            if l.startswith(' ') and key: f[key] += l; continue
            if ':' in l: key, v = l.split(':', 1); f[key] = v.strip()
        if 'Package' in f: pkgs.setdefault(f['Package'], []).append((f.get('Version', ''), f, root))
provides = {}
for name, entries in pkgs.items():
    for v, f, r in entries:
        for p in (f.get('Provides') or '').split(','):
            p = p.strip().split(' ')[0]
            if p: provides.setdefault(p, name)
def best(name):
    entries = pkgs.get(name)
    if not entries: return None
    # Prefer the version that matches what's installed for the openssh family, else the last seen (updates/security come later).
    want = base.get('openssh-client') if name.startswith('openssh') else None
    for v, f, r in entries:
        if want and v == want: return f, r
    return entries[-1][1], entries[-1][2]
need, order = {}, []
def visit(name):
    if name in base or name in need: return
    got = best(name)
    if got is None:
        alt = provides.get(name)
        if alt and alt not in base: return visit(alt)
        if alt: return
        print('missing', name); return
    need[name] = got
    for field in ('Pre-Depends', 'Depends'):
        for clause in (got[0].get(field) or '').split(','):
            options = [o.strip().split(' ')[0].split(':')[0] for o in clause.split('|') if o.strip()]
            if not options: continue
            if any(o in base or o in need for o in options): continue
            visit(options[0])
    order.append(name)
for root in sys.argv[2:]: visit(root)
for name in order:
    f, r = need[name]
    url = f"{r}/{f['Filename']}"
    out = os.path.basename(f['Filename'])
    urllib.request.urlretrieve(url, out)
    print(name, f['Version'], out, os.path.getsize(out))
