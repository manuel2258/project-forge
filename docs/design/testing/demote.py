#!/usr/bin/env python3
"""Return modules a run failed to e2e and the legacy list (ticket 86, phase 5).

    demote.py <project> <log>...

A module moved down by `tiers_from_probe.py` that fails in its new tier (the guard names what it did,
or it needed a shared sandbox, or a global it writes) goes back where it was: `tier: :e2e`, with
`async: false` if the module had it at the ticket's base, and its name on `test/legacy_modules.txt`.
It is then migration work (the note's § Not built yet), not a placement.
"""
import re, subprocess, sys, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
project = sys.argv[1]
BASE = '23ed7da7e9f2ea262bf7f8f1cfc828c6a75ce505'
failed = set()
for log in sys.argv[2:]:
    for line in open(log, errors='replace'):
        m = re.match(r'\s*\d+\) test .* \(([\w.]+)\)\s*$', line)
        if m:
            failed.add(m.group(1))

files = {f: f.read_text() for f in (root / project / 'test').rglob('*_test.exs')}
legacy_path = root / project / 'test' / 'legacy_modules.txt'
legacy = [l for l in legacy_path.read_text().split('\n') if l and not l.startswith('#')]
header = [l for l in legacy_path.read_text().split('\n') if l.startswith('#')]
done = []
for module in sorted(failed):
    if module in legacy:
        continue
    cand = [f for f, t in files.items() if 'defmodule %s do' % module in t]
    if len(cand) != 1:
        print('skipped (not found):', module)
        continue
    f = cand[0]
    text = files[f]
    start = text.index('defmodule %s do' % module)
    nxt = re.search(r'^defmodule ', text[start + 1:], re.M)
    end = start + 1 + nxt.start() if nxt else len(text)
    body = text[start:end]
    rel = f.relative_to(root)
    base = subprocess.run(['git', 'show', f'{BASE}:{rel}'], cwd=root, capture_output=True, text=True).stdout
    bstart = base.find('defmodule %s do' % module)
    sync = bstart >= 0 and re.search(r'async:\s*false', base[bstart:bstart + 4000] if bstart >= 0 else '') is not None
    # the base use line of this module decides
    m = re.search(r'^\s*use [\w.]+(?:,\s*async:\s*(true|false))?\s*$', base[bstart:], re.M) if bstart >= 0 else None
    sync = bool(m and m.group(1) == 'false')
    new = re.sub(r'(use [\w.]+), tier: :(unit|integration)(, async: false)?',
                 lambda mm: f'{mm.group(1)}, tier: :e2e' + (', async: false' if sync else ''), body, count=1)
    if new == body:
        print('unchanged:', module)
        continue
    # a unit module moved from a database template back: the template is already the right one
    files[f] = text[:start] + new + text[end:]
    legacy.append(module)
    done.append(module)
for f, t in files.items():
    if f.read_text() != t:
        f.write_text(t)
legacy_path.write_text('\n'.join(header + sorted(set(legacy))) + '\n')
print(project, 'demoted', len(done))
for m in done:
    print('  ', m)
