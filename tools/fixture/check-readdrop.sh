#!/bin/sh
# Entries a read removes (check 30), against ATS master: what ATS's cache
# read removes from the directory when it meets a Doc it cannot use
# (`openReadStartHead`, `openReadStartEarliest`, `openReadReadDone`), and
# the vector rewrite on a read whose range is unsatisfiable.
#
# usage: tools/fixture/check-readdrop.sh WRAPPED_FIXTURE ATS_PREFIX
#
# On copies of the wrapped fixture, one Doc of /large/31 (four fragments,
# one alternate) is damaged; ATS reads the URL (only-if-cached) and stops,
# and cyclone-d --writable reads it (GET /v1/body) and stops. The
# directory copies they leave must be equal (free list heads and every
# entry), so must their answers (the status, and for a 2xx, 304 or 412 the
# body bytes that arrived, the Content-Length and Content-Range sent, and
# whether the connection closed before them; ATS's 504 for a miss is
# cyclone-d's 404), and each directory must differ from the directory cyclone-d leaves when
# it starts and stops without the read (negative control: a read that
# removed nothing would pass otherwise). Cases:
#   head_future    the head Doc from a future version: its entry removed
#   head_len       the head Doc's length past its entry's size: removed
#   earliest_future  the earliest fragment from a future version: its
#                  entry removed, then the alternate (the only one) has
#                  no earliest fragment, and the head entry goes too
#   middle_future  fragment 2 from a future version: the read fails there,
#                  the body cut short (200, the bytes before fragment 2),
#                  and the earliest fragment's entry is removed; a second
#                  read then drops the alternate (the head entry)
#   middle_key     fragment 2's Doc has another key (a collision, so the
#                  fragment is missing): the same
#   unsat          the earliest fragment's Doc has another key, and the
#                  read's range is past the end: ATS opens the read before
#                  it looks at the range, so the head entry goes
#   head_reads     fragment 2 from a future version, read by HEAD twice:
#                  200, no body read, so nothing is removed past the head
#   range_in       fragment 2 from a future version, a range inside it:
#                  the read seeks there past the earliest, fails (206, no
#                  body bytes), and the earliest fragment's entry goes
#   range_out      the same damage, a range in fragment 0: nothing read
#                  past it, nothing removed
#   cond_304, cond_412  fragment 2 from a future version, a GET with
#                  If-None-Match of its ETag (304) or If-Match of another
#                  (412): answered from the cache, no body read, nothing
#                  removed past the head
#   live           as middle_key, but cyclone-d's read is paused before it
#                  looks a later fragment up again, and fragment 2's Doc
#                  changed then: cyclone-d finds it gone where reading
#                  reaches it, as ATS's read does, and removes the same
#
# Where ATS's first answer is a hit, cyclone-d without --writable must
# answer it the same too (the body sent from the span by sendfile).
#
# With ATS_RELEASE set to a Release build of ATS master, two more cases
# run against it (a debug build asserts on a wrong magic in
# handleReadDone): head_magic (the head Doc's magic wrong: its entry
# removed) and middle_magic (fragment 2's: the read fails there, the
# earliest fragment's entry removed, then the head's).
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18190
dport=18191
tmp=$(mktemp -d)
ts_pid=
d_pid=
problems=0
cleanup() {
  for p in $ts_pid $d_pid; do kill "$p" 2>/dev/null || true; done
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"
url=http://127.0.0.1:18081/large/31
enc_url=$(echo "$url" | sed -e 's/:/%3A/g' -e 's|/|%2F|g')

# Where /large/31's Docs are.
"$bin/cyc-doc" object $(spans_of "$fix/spans") "$url" --json > "$tmp/obj.json" 2>/dev/null ||
  "$bin/cyc-doc" object --span "$fix/spans/span0.db" "$url" --json > "$tmp/obj.json"
read -r head f0 f2 <<EOF
$(python3 -I -c 'import json,sys; o=json.load(open(sys.argv[1])); f={x["index"]: x["offset"] for x in o["fragments"]}; print(o["head_offset"], f[0], f[2])' "$tmp/obj.json")
EOF

damage() { # KIND DIR
  python3 -I - "$1" "$2/span0.db" "$head" "$f0" "$f2" <<'PY'
import sys
kind, path, head, f0, f2 = sys.argv[1], sys.argv[2], *map(int, sys.argv[3:6])
f = open(path, "r+b")
def poke(o, b):
    f.seek(o); f.write(b)
def flip(o):
    f.seek(o); b = f.read(1); poke(o, bytes([b[0] ^ 0xFF]))
if kind == "head_future":
    poke(head + 53, b"\x63")
elif kind == "head_magic":
    flip(head)
elif kind == "middle_magic":
    flip(f2)
elif kind == "head_len":
    poke(head + 4, (0x3FFFFFFF).to_bytes(4, "little"))
elif kind == "earliest_future":
    poke(f0 + 53, b"\x63")
elif kind in ("middle_future", "head_reads", "range_in", "range_out", "cond_304", "cond_412"):
    poke(f2 + 53, b"\x63")
elif kind in ("middle_key", "live"):
    flip(f2 + 32 + 15)
elif kind == "unsat":
    flip(f0 + 32 + 15)
f.close()
PY
}

# One request: "STATUS BYTES LENGTH RANGE END": BYTES what arrived of the
# body, LENGTH and RANGE the Content-Length and Content-Range sent ("-"
# for none), END "whole", or "cut" when the connection closed before
# them. FIELD is a Range ("bytes=...") or a "Name: value" field.
fetch() { # PORT PATH HEAD|GET [FIELD] [via-ats]
  python3 -I - "$@" <<'PY'
import http.client, sys
port, path, method = sys.argv[1], sys.argv[2], sys.argv[3]
field = sys.argv[4] if len(sys.argv) > 4 else ""
via = len(sys.argv) > 5
h = {}
if via:
    h = {"Host": "origin.test", "Cache-Control": "only-if-cached", "X-Refuse": "1"}
if field.startswith("bytes="):
    h["Range"] = field
elif field:
    name, value = field.split(":", 1)
    h[name.strip()] = value.strip()
c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=30)
c.request(method, path, headers=h)
r = c.getresponse()
end = "whole"
try:
    n = len(r.read())
except http.client.IncompleteRead as e:
    n = len(e.partial)
    end = "cut"
except Exception:
    n = -1
    end = "cut"
cl = r.getheader("Content-Length") or "-"
cr = (r.getheader("Content-Range") or "-").replace(" ", "_")
print(r.status, n, cl, cr, end)
PY
}

# dirsum DIR: the directory copy in use: free list head and every entry.
dirsum() {
  info=$("$bin/cyc-doc" stripe $(spans_of "$1"))
  at=$(echo "$info" | sed -n 's/^directory .* A at \([0-9]*\), B at \([0-9]*\).*/\1 \2/p')
  use=$(echo "$info" | sed -n 's/^using *copy \([ab]\).*/\1/p')
  python3 -I - "$1/span0.db" "$at" "$use" <<'PY'
import hashlib, sys
path, at, use = sys.argv[1], sys.argv[2].split(), sys.argv[3]
with open(path, "rb") as f:
    f.seek(int(at[0] if use == "a" else at[1]))
    d = f.read(8192 + 16728 * 10)
print(hashlib.sha256(d[72:74] + d[8192:]).hexdigest())
PY
}

# answers "S/N/L/R/E ...": an answer's status, and for a 2xx, 304 or 412
# the rest (the body bytes that arrived, the Content-Length and
# Content-Range, whether it was cut); ATS's 504 (only-if-cached, a miss)
# as cyclone-d's 404.
answers() {
  for x in $1; do
    s=${x%%/*}
    case $s in
      504 | 404) printf ' 404' ;;
      2?? | 304 | 412) printf ' %s' "$x" ;;
      *) printf ' %s' "$s" ;;
    esac
  done
}

d_start() { # DIR LOG [read-only]
  rw=--writable
  if [ -n "${3:-}" ]; then rw=; fi
  env ${D_ENV:-} "$bin/cyclone-d" $(spans_of "$1") $rw --listen "127.0.0.1:$dport" > "$2" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -2 "$2")"
}
d_stop() { # LOG
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d exited with an error: $(tail -2 "$1")"
  d_pid=
}

# case_ KIND METHOD READS RANGE some|none
case_() {
  for side in a c n; do
    copy "$tmp/$1.$side"
    damage "$1" "$tmp/$1.$side"
  done
  # ATS.
  start_ats "$tmp/$1.a" "$tmp/$1.a.ts"
  ats_got=
  for _ in $(seq 1 "$3"); do ats_got="$ats_got $(fetch "$proxy_port" /large/31 "$2" "$4" via-ats | tr ' ' /)"; done
  stop_ats "$tmp/$1.a.ts"
  # cyclone-d.
  if [ "$1" = live ]; then
    # Undamaged until the read is paused before fragment 1 is looked up
    # again; fragment 2 then damaged, and the read let go.
    copy "$tmp/$1.c"
    : > "$tmp/hold"
    D_ENV="CYCLONE_READ_FAULT=pause@fragment:$tmp/hold"
    d_start "$tmp/$1.c" "$tmp/$1.c.log"
    D_ENV=
    fetch "$dport" "/v1/body?url=$enc_url" GET "" > "$tmp/live.out" &
    fpid=$!
    for _ in $(seq 100); do
      grep -q "read paused" "$tmp/$1.c.log" && break
      sleep 0.1
    done
    grep -q "read paused" "$tmp/$1.c.log" || problem "$1: cyclone-d's read did not pause"
    damage "$1" "$tmp/$1.c"
    rm -f "$tmp/hold"
    wait "$fpid" || true
    d_got=" $(tr ' ' / < "$tmp/live.out")"
    for _ in $(seq 2 "$3"); do d_got="$d_got $(fetch "$dport" "/v1/body?url=$enc_url" "$2" "$4" | tr ' ' /)"; done
  else
    d_start "$tmp/$1.c" "$tmp/$1.c.log"
    d_got=
    for _ in $(seq 1 "$3"); do d_got="$d_got $(fetch "$dport" "/v1/body?url=$enc_url" "$2" "$4" | tr ' ' /)"; done
  fi
  d_stop "$tmp/$1.c.log"
  # Control: cyclone-d started and stopped, no read.
  d_start "$tmp/$1.n" "$tmp/$1.n.log"
  d_stop "$tmp/$1.n.log"
  # Without --writable (nothing removed, the body sent by sendfile), the
  # first answer, when ATS's is a hit: the same.
  ats_first=$(answers "$ats_got" | cut -d' ' -f2)
  case $ats_first in
    2??/* | 304/*)
      d_start "$tmp/$1.n" "$tmp/$1.r.log" read-only
      ro_got=$(answers "$(fetch "$dport" "/v1/body?url=$enc_url" "$2" "$4" | tr ' ' /)")
      d_stop "$tmp/$1.r.log"
      if [ "$ro_got" != " $ats_first" ]; then
        problem "$1: ATS answered $ats_first, cyclone-d without --writable$ro_got"
      else
        echo "$1: cyclone-d without --writable answers as ATS:$ro_got"
      fi
      ;;
  esac
  if [ "$(answers "$ats_got")" != "$(answers "$d_got")" ]; then
    problem "$1: ATS answered$ats_got, cyclone-d$d_got"
  fi
  a=$(dirsum "$tmp/$1.a")
  c=$(dirsum "$tmp/$1.c")
  n=$(dirsum "$tmp/$1.n")
  removed=$(grep -c "as ATS's read removes it\|X-Cyclone-Dropped" "$tmp/$1.c.log" || true)
  if [ "$a" != "$c" ]; then
    problem "$1: ATS's directory and cyclone-d's differ (ATS answered$ats_got, cyclone-d$d_got; cyclone-d's removals: $(grep "removes it" "$tmp/$1.c.log" | tr '\n' ' '))"
  elif [ "$5" = none ]; then
    if [ "$a" != "$n" ]; then problem "$1: ATS removed entries for a read that should not"; else echo "$1: neither ATS nor cyclone-d removes anything (ATS answered$ats_got, cyclone-d$d_got)"; fi
  elif [ "$a" = "$n" ]; then
    problem "$1: control: ATS's directory equals one with no read; the case shows nothing"
  else
    echo "$1: cyclone-d's directory equals ATS's after the read (ATS answered$ats_got, cyclone-d$d_got; $removed removal lines), and differs from one with no read"
  fi
  rm -rf "$tmp/$1.a" "$tmp/$1.c" "$tmp/$1.n"
}

case_ head_future GET 1 "" some
case_ head_len GET 1 "" some
case_ earliest_future GET 1 "" some
case_ middle_future GET 2 "" some
case_ middle_key GET 2 "" some
case_ unsat GET 1 "bytes=999999999-" some
case_ head_reads HEAD 2 "" none
case_ range_in GET 1 "bytes=2200000-2200099" some
case_ range_out GET 1 "bytes=0-99" none
case_ live GET 2 "" some
case_ cond_304 GET 1 'If-None-Match: "a3a39e03a80152af"' none
case_ cond_412 GET 1 'If-Match: "other"' none
if [ -n "${ATS_RELEASE:-}" ]; then
  prefix=$(cd "$ATS_RELEASE" && pwd)
  job_rr=$tmp/runroot.release
  case_ head_magic GET 1 "" some
  case_ middle_magic GET 2 "" some
fi

echo "$problems problems"
