#!/usr/bin/env python3
"""Declare a tier on every test module (ticket 86, phase 2).

Rewrites `use ExUnit.Case, async: X` and `use Forge.DataCase|ForgeWeb.ConnCase|ForgeWeb.ChannelCase,
async: X` to the tiered form, `tier: :e2e`, the tier nothing is refused in. A module that was not
async, and every other module of the project that is not yet held to its tier, goes on the
project's `test/legacy_modules.txt`. It is run once; `tiers_from_probe.py` then moves modules down.
"""
import re, subprocess, sys, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
USE = re.compile(r'^(\s*)use (ExUnit\.Case|Forge\.DataCase|ForgeWeb\.ConnCase|ForgeWeb\.ChannelCase|Slipstream\.SocketTest)(?:,\s*async:\s*(true|false))?\s*$')
DEF = re.compile(r'^(\s*)defmodule ([\w.]+) do\s*$')

def convert(path):
    lines = path.read_text().split('\n')
    stack = []  # (indent, name)
    out, modules = [], []
    for line in lines:
        m = DEF.match(line)
        if m:
            indent = len(m.group(1))
            while stack and stack[-1][0] >= indent:
                stack.pop()
            parent = stack[-1][1] if stack else None
            name = m.group(2)
            full = name if parent is None or '.' in name and name.startswith(parent.split('.')[0]) and parent.count('.') >= 0 and name.startswith(parent) else f'{parent}.{name}'
            stack.append((indent, name if parent is None else full))
        u = USE.match(line)
        if u and stack:
            indent, template, async_ = u.group(1), u.group(2), u.group(3)
            module = stack[-1][1]
            if template == 'Slipstream.SocketTest':
                new = [f'{indent}use ForgeTest.Case, tier: :e2e, async: false', '', f'{indent}import Slipstream.SocketTest']
                async_ = 'false'
            elif template == 'ExUnit.Case':
                new = [f'{indent}use ForgeTest.Case, tier: :e2e' + (', async: false' if async_ == 'false' else '')]
            else:
                new = [f'{indent}use {template}, tier: :e2e' + (', async: false' if async_ == 'false' else '')]
            out.extend(new)
            modules.append(module)
            continue
        out.append(line)
    if modules:
        path.write_text('\n'.join(out))
    return modules

legacy = {}
for project in ('core', 'worker', 'platform'):
    files = sorted((root / project / 'test').rglob('*_test.exs'))
    names = []
    for f in files:
        names += convert(f)
    legacy[project] = names
    (root / project / 'test' / 'legacy_modules.txt').write_text(
        '# Test modules not yet held to the tier docs/design/testing.md says they belong in (ticket 86).\n'
        '# The list only gets shorter. Nothing refuses a name added to it: the review lens does (.claude/skills/review/SKILL.md).\n'
        + '\n'.join(sorted(names)) + '\n')
    print(project, len(files), 'files', len(names), 'modules')
