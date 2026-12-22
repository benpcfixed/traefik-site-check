#!/usr/bin/env python3
"""Lists the lines of a bash script never seen in an execution trace (bash -x)."""
import re
import sys

script, trace = sys.argv[1:3]
seen = set()
with open(trace, encoding="utf-8", errors="replace") as f:
    for line in f:
        m = re.match(r"\++L(\d+) ", line)
        if m:
            seen.add(int(m.group(1)))

SYNTAX = re.compile(
    r"^(#.*|\}|\)|fi|done|esac|else|then|;;|do|\{|case .* in|[^()]*\)|[\w-]+\(\) \{.*|done .*|fi .*|\} .*"
    r"|(while|until) .*|elif .*|local( -[aA])? [\w ]+|declare .*)$"
)
missing, skip_until, joined = [], None, False
source = open(script, encoding="utf-8").read().split("\n")
# a command written on several lines is traced on one of them only
start = None
for n, raw in enumerate(source, 1):
    start = start or n
    if raw.rstrip().endswith("\\"):
        continue
    if seen.intersection(range(start, n + 1)):
        seen.update(range(start, n + 1))
    start = None
in_python = False
for n, raw in enumerate(source, 1):
    line = raw.strip()
    # embedded python program: one single argument, traced on its last line
    if line.endswith("python3 -I -c '"):
        in_python = True
    if in_python:
        in_python = not line.startswith("'")
        continue
    if skip_until:
        if line == skip_until:
            skip_until = None
        continue
    was_joined, joined = joined, raw.rstrip().endswith("\\")
    heredoc = re.search(r"<< (\w+)$", line)
    if heredoc:
        skip_until = heredoc.group(1)
    if not line or was_joined or n in seen or SYNTAX.match(line):
        continue
    missing.append((n, line))
for n, line in missing:
    print("not executed %5d  %s" % (n, line[:110]))
print("%d line(s) never executed" % len(missing))
