#!/usr/bin/env python3
"""Mark single tests of a lower module as end to end (ticket 86, attempt 5).

    override_e2e.py waits <project>                 # tests that sleep or refute_receive
    override_e2e.py log <project> <reason> <log>... # tests a run refused (file:line in the log)

Writes `# Why end to end: <reason>` and `@tag tier: :e2e` above each such test, which
`docs/design/testing.md` § One test of a lower module allows: the test is judged and selected as e2e
until it is converted. A line the script cannot place in a test (a helper, a setup) is printed.
"""
import re, sys, glob, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
mode, project = sys.argv[1], sys.argv[2]
test_root = root / project / 'test'
legacy = set(l.strip() for l in (test_root / 'legacy_modules.txt').read_text().split('\n') if l.strip() and not l.startswith('#'))
TEST = re.compile(r'^(\s*)test\s+"')
WAIT = re.compile(r'\bProcess\.sleep\b|:timer\.sleep\b|\brefute_receive\b(?!d)')


def lower_file(text):
    if any('defmodule %s do' % m in text for m in legacy):
        return False
    return re.search(r'use [\w.]+,[^\n]*tier: :(unit|integration)', text) is not None


def heredoc_lines(lines):
    inside, out = False, set()
    for i, l in enumerate(lines):
        n = l.count('"""')
        if inside or n:
            out.add(i)
        if n % 2 == 1:
            inside = not inside
    return out


def insert(lines, test_index, reason):
    indent = TEST.match(lines[test_index]).group(1)
    j = test_index
    # above any attributes that belong to the test
    while j > 0 and re.match(r'\s*@(tag|tag\b|tag:|moduletag)', lines[j - 1]) and 'moduletag' not in lines[j - 1]:
        j -= 1
    if any('@tag tier: :e2e' in lines[k] for k in range(max(j - 3, 0), test_index)):
        return False
    lines[j:j] = [f'{indent}# Why end to end: {reason}.', f'{indent}@tag tier: :e2e']
    return True


todo = {}  # file -> {test_index: reason}
unplaced = []
if mode == 'waits':
    for f in glob.glob(str(test_root / '**/*_test.exs'), recursive=True):
        text = pathlib.Path(f).read_text()
        if not lower_file(text):
            continue
        lines = text.split('\n')
        skip = heredoc_lines(lines)
        for i, l in enumerate(lines):
            if i in skip or l.strip().startswith('#') or not WAIT.search(l):
                continue
            k = i
            while k >= 0 and not TEST.match(lines[k]):
                k -= 1
            if k < 0:
                unplaced.append((f, i + 1))
                continue
            kind = 'refute_receive' if 'refute_receive' in l else 'a sleep'
            todo.setdefault(f, {})[k] = f'waits on {kind}, a window the test does not drive; to be converted to a sync point'
elif mode == 'log':
    reason = sys.argv[3]
    for log in sys.argv[4:]:
        txt = open(log, errors='replace').read()
        import os
        skip = re.compile(os.environ.get('SKIP', r'(?!)'))
        for m in re.finditer(r'^\s+\d+\) test (.*) \(([\w.]+)\)\n\s+(test/\S+\.exs):(\d+)\n', txt, re.M):
            if skip.search(m.group(1)):
                continue
            f = str(root / project / m.group(3))
            todo.setdefault(f, {})[int(m.group(4)) - 1] = reason

for f, tests in todo.items():
    p = pathlib.Path(f)
    lines = p.read_text().split('\n')
    # bottom-up so indexes stay valid
    for k in sorted(tests, reverse=True):
        if not TEST.match(lines[k]):
            unplaced.append((f, k + 1))
            continue
        insert(lines, k, tests[k])
    p.write_text('\n'.join(lines))
print('files', len(todo), 'tests', sum(len(v) for v in todo.values()))
for u in unplaced:
    print('not placed:', u)
