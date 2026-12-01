#!/usr/bin/env python3
"""Try legacy modules in a lower tier (ticket 86, attempt 5).

    lower.py <project> <tier> [--except NAME...]   # every module on the project's legacy list
    lower.py <project> <tier> --only NAME...

Sets `tier: :<tier>` on the module's `use` line (dropping `async: false`) and takes its name off
`test/legacy_modules.txt`. `demote.py` is the way back for the ones a real run refuses.
"""
import re, sys, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
project, tier = sys.argv[1], sys.argv[2]
rest = sys.argv[3:]
only = except_ = None
if rest and rest[0] == '--only':
    only = set(rest[1:])
elif rest and rest[0] == '--except':
    except_ = set(rest[1:])

legacy_path = root / project / 'test' / 'legacy_modules.txt'
lines = legacy_path.read_text().split('\n')
header = [l for l in lines if l.startswith('#')]
legacy = [l for l in lines if l and not l.startswith('#')]
files = {f: f.read_text() for f in (root / project / 'test').rglob('*_test.exs')}
USE = re.compile(r'^(\s*use [\w.]+), tier: :e2e(, async: false)?[ \t]*$', re.M)
moved = []
for module in legacy:
    if only is not None and module not in only:
        continue
    if except_ and module in except_:
        continue
    cand = [f for f, t in files.items() if re.search(r'defmodule %s do' % re.escape(module), t)]
    if len(cand) != 1:
        print('skipped (not found):', module)
        continue
    f = cand[0]
    text = files[f]
    start = text.index('defmodule %s do' % module)
    nxt = re.search(r'^defmodule ', text[start + 1:], re.M)
    end = start + 1 + nxt.start() if nxt else len(text)
    body = text[start:end]
    new = USE.sub(lambda m: f'{m.group(1)}, tier: :{tier}', body, count=1)
    if new == body:
        print('unchanged:', module)
        continue
    files[f] = text[:start] + new + text[end:]
    moved.append(module)
for f, t in files.items():
    if f.read_text() != t:
        f.write_text(t)
legacy_path.write_text('\n'.join(header + [l for l in legacy if l not in moved]) + '\n')
print('lowered', len(moved), 'to', tier)
