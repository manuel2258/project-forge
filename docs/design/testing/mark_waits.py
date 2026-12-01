#!/usr/bin/env python3
"""Mark the waits of tests that are held to a tier (ticket 86, attempt 5).

    mark_waits.py <project>

Every `Process.sleep`, `:timer.sleep` and `refute_receive` in a test file with no module on the
legacy list gets `# to be converted: <what it waits for>` on the line above it, which the source scan
(`ForgeTest.SourceCheck`) accepts and counts. It is a list of what is left to do (§ Time is not
waited for), not a way to be done with it: a line is deleted from it when the wait is a sync point.
"""
import re, sys, glob, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
project = sys.argv[1]
test_root = root / project / 'test'
legacy = set(l.strip() for l in (test_root / 'legacy_modules.txt').read_text().split('\n') if l.strip() and not l.startswith('#'))
WAIT = re.compile(r'\bProcess\.sleep\b|:timer\.sleep\b|\brefute_receive\b(?!d)')
n = 0
for f in sorted(glob.glob(str(test_root / '**/*_test.exs'), recursive=True)):
    p = pathlib.Path(f)
    text = p.read_text()
    if any('defmodule %s do' % m in text for m in legacy):
        continue
    lines = text.split('\n')
    inside, skip = False, set()
    for i, l in enumerate(lines):
        c = l.count('"""')
        if inside or c:
            skip.add(i)
        if c % 2 == 1:
            inside = not inside
    out = []
    for i, l in enumerate(lines):
        if i not in skip and not l.strip().startswith('#') and WAIT.search(l.split(' #')[0]) \
                and not re.search(r'#\s*to be converted:', l) \
                and not (out and re.search(r'#\s*to be converted:', out[-1])) \
                and not (out and re.search(r'#\s*outside:', out[-1])):
            what = 'a refute_receive window' if 'refute_receive' in l else 'a sleep'
            indent = re.match(r'\s*', l).group(0)
            out.append(f'{indent}# to be converted: {what}, which the test does not drive')
            n += 1
        out.append(l)
    p.write_text('\n'.join(out))
print('marked', n)
