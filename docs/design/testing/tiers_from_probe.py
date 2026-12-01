#!/usr/bin/env python3
"""Move test modules down a tier by what a probe run saw them do (ticket 86, phase 5).

    tiers_from_probe.py <project> <probe log>...

A probe run (`test/probe.flag`, `ForgeTest.Guard.probe?/0`) judges every test as a unit test and
prints `PROBE <Module> <kind>:<n>,...` for each module that did something a unit test may not. A
module with no line did nothing: it is unit. One whose kinds are all of `database`, `socket`,
`app_env` and `env_read` is integration. Anything else (a subprocess, a file outside its own
directory, a write to global state, a sleep) keeps its tier and its place on the legacy list.

A module that a probe puts lower is also read for what the source scan refuses in unit and
integration tests (a sleep, `refute_receive`, `receive ... after`): it stays where it is and is
reported, because that is conversion work and not a placement.
"""
import re, sys, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
project = sys.argv[1]
INTEGRATION = {'database', 'socket', 'app_env', 'env_read'}
# Tests that run DDL on the shared database and redefine migration modules: no sandbox holds them.
MIGRATES = re.compile(r'Migrations\.|Migrator|back_to\(')
WAITS = re.compile(r'Process\.sleep|:timer\.sleep|refute_receive|\bafter\s+[1-9]')

kinds = {}
for log in sys.argv[2:]:
    for line in open(log, errors='replace'):
        m = re.match(r'PROBE (\S+) (\S+)$', line.strip())
        if m:
            kinds.setdefault(m.group(1), set()).update(k.split(':')[0] for k in m.group(2).split(','))

legacy_path = root / project / 'test' / 'legacy_modules.txt'
legacy = [l for l in legacy_path.read_text().split('\n') if l and not l.startswith('#')]
header = [l for l in legacy_path.read_text().split('\n') if l.startswith('#')]
USE = re.compile(r'^(\s*)use (ForgeTest\.Case|Forge\.Case|Forge\.DataCase|ForgeWeb\.ConnCase|ForgeWeb\.ChannelCase), tier: :e2e(, async: false)?\s*$')
DB = {'Forge.DataCase', 'ForgeWeb.ConnCase', 'ForgeWeb.ChannelCase'}

stay = set(l.strip() for l in (root / 'docs/design/testing/stay_e2e.txt').read_text().split('\n') if l.strip() and not l.startswith('#'))
moved, blocked, still = [], [], []
files = {f: f.read_text() for f in (root / project / 'test').rglob('*_test.exs')}
for module in legacy:
    seen = kinds.get(module, set())
    if module in stay:
        still.append(module)
        continue
    if 'write' in seen or not (seen <= INTEGRATION):
        still.append(module)
        continue
    tier = 'unit' if not seen else 'integration'
    target = [f for f, t in files.items() if re.search(r'defmodule %s do' % re.escape(module), t)]
    if len(target) != 1:
        still.append(module)
        continue
    f = target[0]
    text = files[f]
    start = text.index('defmodule %s do' % module)
    nxt = re.search(r'^defmodule ', text[start + 1:], re.M)
    end = start + 1 + nxt.start() if nxt else len(text)
    body = text[start:end]
    if MIGRATES.search(body):
        still.append(module)
        continue
    if WAITS.search(body):
        blocked.append(module)
        still.append(module)
        continue
    lines = body.split('\n')
    done = False
    for i, line in enumerate(lines):
        m = USE.match(line)
        if m and not done:
            template = m.group(2)
            if tier == 'unit' and template in DB:
                # A module on a database template stays on it (its imports are the module's), and is
                # integration: a template with a database is never unit.
                tier = 'integration'
            lines[i] = f'{m.group(1)}use {template}, tier: :{tier}'
            done = True
    if not done:
        still.append(module)
        continue
    files[f] = text[:start] + '\n'.join(lines) + text[end:]
    moved.append((module, tier))
for f, t in files.items():
    if f.read_text() != t:
        f.write_text(t)
legacy_path.write_text('\n'.join(header + sorted(still)) + '\n')
print(project, 'moved', len(moved), '(unit %d, integration %d)' % (sum(1 for _, t in moved if t == 'unit'), sum(1 for _, t in moved if t == 'integration')), 'blocked by waits', len(blocked), 'still legacy', len(still))
for m in blocked:
    print('  waits:', m)
