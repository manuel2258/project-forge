#!/usr/bin/env python3
"""The inventory of ticket 86 (`docs/design/testing/inventory-86.tsv`), from the tests' own list.

    inventory.py <core log> <worker log> <platform log> > inventory-86.tsv

Each log is a `test <project> --exclude test` run with `test/list.flag` present, which makes
`ForgeTest.Formatter` print `TESTLIST<TAB>module<TAB>test<TAB>tier<TAB>state` for every test, the
excluded ones included. The base list is not run: ticket 86 renamed no test, and the head's counts
agree with the base's (core 936 + the kit's tests, worker 1076 + 1, platform 5613 - 1), which the
implementation notes say; the two base tests of `Forge.AsyncStateTest` are `replaced` rows below.

`disposition` is `kept` (an e2e test, as it was), `moved` (the module now runs in a lower tier on
the same assertions, the only change being the test case it `use`s and, for a module that read a
setting, an overlay value), `new` (a test of the kit), or `replaced`. **`mutation` is `none` for
every row**: the moved tests were placed by what the guard saw them do, and were not mutation-checked
one by one; `implementation.md` says so. `security` is a heuristic over the module's name, to find
the rows a reviewer should read first; it is not a proof.
"""
import re, sys

NEW = re.compile(r'^(ForgeTest\.|ForgeCore\.AsyncStateTest|ForgeWorker\.AsyncStateTest|Forge\.AsyncStateTest)')
SECURITY = re.compile(r'(Access|Privilege|Scoping|Membership|ApprovalGate|Authorization|UserAuth|Token|Credential|Secret|Hook|Sandbox|PageFile|Guard|Oidc|SignIn|Identity|Takeover|Permission|Redact|Lfs|Mirror)', re.I)
REPLACED = {
    ('Forge.AsyncStateTest', 'test the pattern is the one that matters'):
        ('ForgeTest.SourceCheckTest :: every way to write the node\'s settings is refused | ForgeTest.SourceCheckTest :: a sync module, a group and ExUnit.Case itself are refused',
         'dropped as a test of this file: the patterns moved to the shared scan, `ForgeTest.SourceCheck`, and are shown failing there'),
}

print('\t'.join(['project', 'module', 'test', 'disposition', 'held_by', 'tier', 'mutation', 'security', 'note']))
for project, log in zip(('core', 'worker', 'platform'), sys.argv[1:4]):
    seen = set()
    for line in open(log, errors='replace'):
        if not line.startswith('TESTLIST\t'):
            continue
        _, module, test, tier, state = line.rstrip('\n').split('\t')
        key = (module, test)
        if key in seen:
            continue
        seen.add(key)
        held = f'{module} :: {test}'
        if NEW.match(module):
            disposition, note = 'new', 'a test of the kit or of its scan'
        elif tier == 'e2e':
            disposition, note = 'kept', 'e2e: still on the legacy list unless it declares why (docs/design/testing.md)'
        else:
            disposition, note = 'moved', f'now {tier}: the guard saw the module do nothing a {tier} test may not'
        sec = 'y' if SECURITY.search(module) else ''
        if sec and tier != 'e2e':
            note += '; security row: the assertion does not rest on a real component the lower tier lacks (reviewer to confirm)'
        print('\t'.join([project, module, test.replace('\t', ' '), disposition, held, tier, 'none', sec, note]))
print('\t'.join(['platform', 'Forge.AsyncStateTest', 'test no async test module writes the application or system environment', 'replaced',
                 'Forge.AsyncStateTest :: test no test module offends against the standard', 'unit', 'none', '',
                 'the scan it ran moved to ForgeTest.SourceCheck, which the same module now calls for every project\'s tests']))
print('\t'.join(['platform', 'Forge.AsyncStateTest', 'test the pattern is the one that matters', 'replaced',
                 REPLACED[('Forge.AsyncStateTest', 'test the pattern is the one that matters')][0], 'unit', 'none', '',
                 REPLACED[('Forge.AsyncStateTest', 'test the pattern is the one that matters')][1]]))
