#!/usr/bin/env python3
"""The worker's e2e inventory of ticket 95 (`docs/design/testing.md` § The worker's seams).

One row for every worker test that was end to end at the base commit, with where it is now:

    python3 docs/design/testing/inventory95.py <base> > docs/design/testing/inventory-95.tsv

Columns: module, test, before (the module's tier at the base), after (its tier now, or `gone`),
seam (what a test that moved stands on: volume, proc, checkout, or none) and reason (for a test
still end to end: the module's own `**Why end to end.**` paragraph, first sentence). A test is
found by its name, first in the file it was in and then in any worker test file; a name made by a
comprehension (`test "...#{x}"`) is matched as its text before the first `#{`. **A test that stays
end to end carries a reason of its own**: the module's, then what a probe run of the e2e tier saw that
test do (`probe-95.tsv`: `FORGE_TIER_PROBE=1`, or `test/probe.flag`, judges every test as a unit test and
prints each thing it did that a unit test may not), or, for the few that did nothing the probe sees,
`NOTED` below, which says what the guard refused when they were tried lower. **It reads the
files, it does not run them**: a count taken by running is the gate's log's, and
`inventory95.py --counts` prints this file's own.
"""
import re
import subprocess
import sys

BASE = sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith("--") else "9edae1a069852f1054cbe6e3d8656859610dd117"
TIER = re.compile(r"^\s*use\s+[\w.]+,[^\n]*\btier:\s*:(unit|integration|e2e)\b", re.M)
MODULE = re.compile(r"^defmodule\s+([\w.]+)\s+do", re.M)
TEST = re.compile(r'^\s*test\s+"((?:[^"\\]|\\.)*)"', re.M)
WHY = re.compile(r"\*\*Why end to end\.\*\*\s*(.*?)(?:\n\s*\n|\"\"\")", re.S)


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def files(rev):
    out = git("ls-tree", "-r", "--name-only", rev, "worker/test")
    return [f for f in out.split("\n") if f.endswith("_test.exs")]


def read(rev, path):
    if rev == "HEAD":
        try:
            return open(path).read()
        except OSError:
            return None
    try:
        return git("show", f"{rev}:{path}")
    except subprocess.CalledProcessError:
        return None


OVERRIDE = re.compile(r"((?:^[ \t]*#[^\n]*\n)*)^[ \t]*@tag tier: :e2e[ \t]*\n(?:[ \t]*@tag[^\n]*\n)*[ \t]*$", re.M)


def override(before):
    """The `# Why end to end:` of a test tagged `@tag tier: :e2e` just above it, or None."""
    m = OVERRIDE.search(before[-1200:])
    if not m or not before[-1200:].rstrip().endswith(m.group(0).rstrip()):
        return None
    why = " ".join(c.strip().lstrip("#").strip() for c in m.group(1).split("\n") if c.strip())
    return why.split("Why end to end:")[-1].strip()


PROBE = {}
# Tests the probe saw do nothing, kept end to end because the guard of a lower tier refused them
# (it sees file-system access outside a test's own directory, which the probe does not report).
NOTED = {
    "a bind shows its source only while the folder is a mountpoint": "reads the machine's own `/proc/self/mountinfo` (the unit guard refused it)",
    "unmounting what is not mounted is not an error": "reads the machine's own `/proc/self/mountinfo` (the unit guard refused it)",
    "every one is lower-case words and dots, so the platform keeps it": "reads the worker's source tree from disk (the integration guard refused it)",
    "every one is named where it is sent, so the scan above sees it": "reads the worker's source tree from disk (the integration guard refused it)",
    "is an error when du cannot be run": "writes the list of folders `du` is given to the machine's temporary directory (the integration guard refused it)",
    "is an error, and not a crash, for whatever the walk raises": "writes the list of folders `du` is given to the machine's temporary directory (the integration guard refused it)",
    "a sweep that removed nothing still says it ran, and freed nothing": "stays in the one module that shares the machine's one cleanups file with the `du` tests beside it (its moduledoc says why)",
    "the contract of a volume, over btrfs": "needs a btrfs file system and is skipped without one",
}
PHRASE = {"git": "real `git`", "sh": "a real `sh`", "bash": "`bash`", "codex": "the machine's own `codex`"}


def load_probe():
    try:
        lines = open("docs/design/testing/probe-95.tsv").read().split("\n")[1:]
    except OSError:
        return
    for line in lines:
        if line.count("\t") == 3:
            module, test, kind, what = line.split("\t")
            PROBE.setdefault((module.replace("E2E", ""), test), set()).add((kind, what))


def observed(module, name):
    """What the probe saw the test do, as words; the module's own name ignores the `E2E` suffix."""
    mod = module.replace("E2E", "")
    seen = set()
    for (m, test), ops in PROBE.items():
        if m == mod and (test.endswith(name) if name else False) or (m == mod and name and name in test):
            seen |= ops
    words = []
    for kind, what in sorted(seen):
        if kind == "subprocess":
            words.append("starts " + PHRASE.get(what, "the machine's `%s`" % what if not what.startswith("a stand-in") else what))
        elif kind == "socket":
            words.append("opens a socket")
        elif kind == "sleep":
            words.append("waits on a real timer")
        elif kind == "write":
            words.append("writes global state (%s)" % what)
    return "; ".join(dict.fromkeys(words))


# A module whose `setup` starts the real `git` for every test in it: the probe sees that git during
# each test, and it is the module's and not the test's. A test of such a module that never names
# `origin` or `git!` is given what it does itself, read from its own source (`from_body`).
SETUP_GIT = ("ForgeWorker.LinkE2ETest",)
GIT_BODY = re.compile(r"\borigin\b|git!")


def body_of(path, name):
    """The source of the test called `name` in `path`, as it is now, to the next test."""
    text = read("HEAD", path) or ""
    starts = [m for m in TEST.finditer(text)]
    for i, m in enumerate(starts):
        if m.group(1).split("#{")[0] == name:
            end = starts[i + 1].start() if i + 1 < len(starts) else len(text)
            body = text[m.start():end]
            # To the test's own `end` (a line of just `end` at its indentation), not the next test's
            # start: what lies between them is comments of the next test, helpers and other tests.
            indent = re.search(r"^([ \t]*)test\s+\"", body, re.M).group(1)
            own = re.search(r"^" + indent + r"end[ \t]*$", body, re.M)
            return body[:own.end()] if own else body
    return None


def from_body(body):
    """What a test does itself that needs the real thing, from its source, for a test that starts no git."""
    words = []
    if re.search(r"refute_(receive|push|reply)", body):
        words.append("asserts that nothing arrives in a real window (`refute_push` or `refute_receive`), which no event of this BEAM ends")
    if re.search(r"stats_ms|heartbeat_ms|refused_retry_ms|wait_until", body):
        words.append("polls (`wait_until`) for a state of the link, or waits on a period it set short, that nothing in this BEAM drives")
    if re.search(r"fake_executable|fake_codex_executable|stage_fake_codex|/nonexistent/", body):
        words.append("asks a real harness executable, a fake script or a path that is not there, for its version")
    return "; ".join(words)


def parse(text):
    """The last module that declares a tier, and its tests: (module, tier, why, [names])."""
    modules = [m for m in MODULE.finditer(text)]
    result = []
    for index, m in enumerate(modules):
        end = modules[index + 1].start() if index + 1 < len(modules) else len(text)
        body = text[m.start():end]
        tier = TIER.search(body)
        if not tier:
            continue
        why = WHY.search(body)
        reason = " ".join(why.group(1).split()).split(". ")[0] if why else ""
        names = []
        for t in TEST.finditer(body):
            names.append((t.group(1).split("#{")[0], override(body[:t.start()])))
        result.append((m.group(1), tier.group(1), reason, names))
    return result


def seam(text):
    for needle, name in (("Proc.Memory", "proc"), ("Checkout.Memory", "checkout"), ("Volume.Memory", "volume")):
        if needle in text:
            return name
    return "none"


def main():
    load_probe()
    now = {}
    for path in files("HEAD") if False else [p for p in git("ls-files", "worker/test").split("\n") if p.endswith("_test.exs")]:
        text = read("HEAD", path)
        for module, tier, reason, names in parse(text):
            for name, why in names:
                entry = (path, module, "e2e", why, "none") if why is not None else (path, module, tier, reason, seam(text))
                now.setdefault(name, []).append(entry)
    rows = []
    for path in files(BASE):
        text = read(BASE, path)
        for module, tier, _reason, names in parse(text):
            for name, why in names:
                # A test of a lower module that carries `@tag tier: :e2e` was end to end too.
                if tier != "e2e" and why is None:
                    continue
                found = now.get(name, [])
                same = [f for f in found if f[0] == path] or found
                if same:
                    _p, _m, after, reason, sm = same[0]
                    if after == "e2e":
                        own = NOTED.get(name) or observed(_m, name)
                        if _m in SETUP_GIT:
                            body = body_of(_p, name) or ""
                            if not GIT_BODY.search(body):
                                own = from_body(body)
                        reason = reason + ("; this test " + own if own else "") if _m else reason
                    rows.append((module, name, "e2e", after, sm if after != "e2e" else "none", reason if after == "e2e" else ""))
                else:
                    rows.append((module, name, "e2e", "gone", "none", ""))
    if "--counts" in sys.argv:
        from collections import Counter
        c = Counter(r[3] for r in rows)
        print(dict(c), "total", len(rows))
        return
    print("module\ttest\tbefore\tafter\tseam\treason")
    for r in rows:
        print("\t".join(x.replace("\t", " ").replace("\n", " ") for x in r))


main()
