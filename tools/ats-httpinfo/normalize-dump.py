#!/usr/bin/env python3
"""Reads marshalq.cc dumps on stdin and writes them without the layout of
field slots: `= block` and `= slot` lines and the slot accelerators (slot
numbers) are dropped, and each field's B.S position (and its `next`
duplicate) becomes its ordinal among the live fields. For comparing an alternate ATS wrote, whose headers can have empty
slots left by deleted fields, with cyclone's compact re-encoding of it."""

import re
import sys

FIELD = re.compile(r"^= field (\d+\.\d+) (.*) next (\S+)$")


def flush(lines, out):
    order = {}
    for line in lines:
        m = FIELD.match(line)
        if m:
            order[m.group(1)] = str(len(order))
    for line in lines:
        if line.startswith("= block ") or line.startswith("= slot "):
            continue
        if line.startswith("= wks "):
            line = line.split(" accel ")[0]
        m = FIELD.match(line)
        if m:
            line = "= field %s %s next %s" % (order[m.group(1)], m.group(2), order.get(m.group(3), m.group(3)))
        out.append(line)


out, header = [], []
for line in sys.stdin.read().splitlines():
    if line.startswith("= req ") or line.startswith("= resp ") or not line.startswith("= "):
        flush(header, out)
        header = []
    header.append(line)
flush(header, out)
print("\n".join(out))
