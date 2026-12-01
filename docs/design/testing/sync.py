#!/usr/bin/env python3
"""Put e2e modules on a project's list of modules that stay synchronous (ticket 86, attempt 8).

    sync.py <project> <Module>...

Adds `, async: false` to the module's `use` line and its name to `test/legacy_modules.txt`: the
module writes something that is global to the VM (the system environment, the logger, a global
telemetry handler) because that is what it tests, and it runs alone after every async module.
"""
import re, sys, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
project, modules = sys.argv[1], sys.argv[2:]
legacy_path = root / project / 'test' / 'legacy_modules.txt'
lines = legacy_path.read_text().split('\n')
header = [l for l in lines if l.startswith('#')]
legacy = sorted(set([l for l in lines if l and not l.startswith('#')] + modules))
for module in modules:
    for f in (root / project / 'test').rglob('*_test.exs'):
        text = f.read_text()
        if 'defmodule %s do' % module not in text:
            continue
        start = text.index('defmodule %s do' % module)
        nxt = re.search(r'^defmodule ', text[start + 1:], re.M)
        end = start + 1 + nxt.start() if nxt else len(text)
        body = text[start:end]
        new = re.sub(r'^(\s*use [\w.]+, tier: :e2e)(, async: false)?[ \t]*$', r'\1, async: false', body, count=1, flags=re.M)
        if new == body and 'async: false' not in body:
            print('unchanged', module)
        f.write_text(text[:start] + new + text[end:])
legacy_path.write_text('\n'.join(header + legacy) + '\n')
