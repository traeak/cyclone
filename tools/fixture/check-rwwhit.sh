#!/bin/sh
# Hit evacuation for a read following a store (check 31): ATS's read
# from a writer never sets first_dir (Cache::open_read goes to Lwriter
# first), so it is the cleared Dir of a new CacheVC, and openReadClose
# forces anything only while dir_valid(&first_dir): in phase 0, where it
# then forces the earliest fragment (and the cleared Dir, at offset 0,
# which evac_range never takes), never the vector; in phase 1, nothing.
#
# usage: tools/fixture/check-rwwhit.sh WRAPPED_FIXTURE ATS_PREFIX
#
# ATS master (a debug build: its cache_evac and cache_hit_evac lines are
# read), hit_evacuate_percent 100 (every entry in the window), on copies
# of the wrapped fixture (one 128 MB stripe, in phase 1): a 3000000-byte
# object fetched from an origin that holds the rest of its body at a gate
# (gate_origin.py), a second GET 1.5 s later following the writer, the
# gate opened 2 s after that; then 34 objects of 4 MB, which lap the
# stripe past it. Cases:
#  p1     as the fixture is, phase 1: the read is marked (cache_hit_evac),
#         nothing forced, nothing evacuated.
#  p0     13 objects of 4 MB first, which wrap the stripe into phase 0:
#         the earliest fragment forced, it and the fragments after it
#         evacuated as the writes pass them.
#  alone  as p0 with no second GET (the control): nothing evacuated.
#  n304   as p0, the second GET with If-Modified-Since (now), answered 304:
#         ATS's read from the writer is opened and closed for it too, the
#         earliest fragment forced as for p0.
#  n412   as p0, the second GET with If-Match "nope", answered 412: the same.
#  n416   as p0, the second GET with a range past the end, answered 416
#         from the cache (the origin asked once): the same.
# In each, the object is lost after the lap: its vector was not forced.
# cyclone-d --writable --hit-evacuate-percent 100 on more copies, the
# uploads held the same way (cut.py), a GET following, the same objects
# stored with PUTs: as many Docs evacuated as ATS in each case, as many
# of them earliest fragments held by a reader and refiled from the
# lookaside, and the object lost.
#
# In each, the entries left for the object after the lap (its Docs
# carry its length: offset and length of each) are the same in ATS's
# copy and cyclone-d's, none in p1 and alone, some in the others: the
# evacuation seen on disk.
#
# RELEASE=1 for a Release ATS, whose cache_evac and cache_hit_evac lines
# are compiled out (DDbg): the counts and marks are not compared, only
# the answers, the object lost, and the entries left. That shows whether
# ATS evacuated, not how many Docs.
#
# Ends with "N problems". KEEP=1 keeps the scratch directory.
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18180
dport=18181
origin_port=18081
tmp=$(mktemp -d)
ts_pid=
d_pid=
origin_pid=
problems=0
cleanup() {
  for p in $ts_pid $d_pid $origin_pid; do kill "$p" 2>/dev/null || true; done
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"

mkdir -p "$tmp/o"
python3 -I "$here/gate_origin.py" $origin_port "$tmp/o" > /dev/null 2>&1 &
origin_pid=$!
enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/&/%26/g'; }
len=3000000
big=4000000
# left DIR: "offset:length" of each directory entry whose Doc is the
# object's (its length $len), sorted, on one line.
left() {
  "$bin/cyc-doc" dir $(spans_of "$1") --entries --docs 2>/dev/null |
    awk -v want=" object $len " '/first_key/ { if (index($0, want)) { for (i = 1; i <= NF; i++) if ($i == "len") l = $(i + 1); print off ":" l } next } { off = $4 }' |
    sort | tr '\n' ' ' | sed 's/ $//'
  echo
}

# --- ATS ---
# cond MODE: the second GET's conditional header for MODE (304, 412), if any.
cond() {
  case "$1" in
    304) echo "If-Modified-Since: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')" ;;
    412) echo 'If-Match: "nope"' ;;
    416) echo 'Range: bytes=4000000-' ;;
    *) echo 'X-None: 1' ;;
  esac
}
# want MODE: the second GET's expected status.
want() {
  case "$1" in
    304 | 412 | 416) echo "$1" ;;
    *) echo 200 ;;
  esac
}
# ats_x NAME [alone|304|412|416]: /rww/NAME fetched with a second GET
# following it (none, or a conditional one), the gate opened 2 s later.
ats_x() {
  u="http://127.0.0.1:$proxy_port/rww/$1?len=$len&sent=1500000"
  curl -s -H 'Host: origin.test' -o /dev/null "$u" &
  a=$!
  b=
  sleep 1.5
  if [ "${2:-}" != alone ]; then
    curl -s -H 'Host: origin.test' -H "$(cond "${2:-}")" -o "$tmp/$1.b" -D "$tmp/$1.h" "$u" &
    b=$!
  fi
  sleep 2
  touch "$tmp/o/$1.gate"
  wait "$a" || true
  if [ -n "$b" ]; then wait "$b" || true; fi
  settle
}
# ats_fill PREFIX N: N objects of 4 MB, whole at once.
ats_fill() {
  for i in $(seq "$2"); do
    touch "$tmp/o/$1$i.gate"
    curl -s -H 'Host: origin.test' -o /dev/null "http://127.0.0.1:$proxy_port/rww/$1$i?len=$big&sent=0"
  done
  settle
}
# ats_case NAME 0|1 [alone|304|412|416]: the case; NAME.ev the Docs evacuated, NAME.marked
# the reads marked for hit evacuation, NAME.after the object's status after
# the lap (only-if-cached).
ats_case() {
  copy "$tmp/$1"
  PROXY_CONFIG_DIAGS_DEBUG_ENABLED=1 PROXY_CONFIG_DIAGS_DEBUG_TAGS="cache_evac|cache_hit_evac|dir_lookaside" \
    PROXY_CONFIG_CACHE_HIT_EVACUATE_PERCENT=100 start_ats "$tmp/$1" "$tmp/$1.ts"
  if [ "$2" = 0 ]; then ats_fill "w$1" 13; fi
  ats_x "x$1" "${3:-}"
  grep -c "(cache_hit_evac) dir:" "$tmp/$1.ts" > "$tmp/$1.marked" || true
  ats_fill "l$1" 34
  grep -c "evacuateDocDone .*new_o" "$tmp/$1.ts" > "$tmp/$1.ev" || true
  # As check 25 counts them: earliest fragments evacuated while a reader
  # held them (their next fragment chained without force), and earliest
  # fragments filed from the lookaside.
  grep -c "next fragment .* force 0$" "$tmp/$1.ts" > "$tmp/$1.held" || true
  grep -c "(dir_lookaside) fixup" "$tmp/$1.ts" > "$tmp/$1.fixed" || true
  curl -s -o /dev/null -w '%{http_code}' -H 'Host: origin.test' -H 'Cache-Control: only-if-cached' \
    "http://127.0.0.1:$proxy_port/rww/x$1?len=$len&sent=1500000" > "$tmp/$1.after" || true
  stop_ats "$tmp/$1.ts"
  phase=$("$bin/cyc-doc" stripe $(spans_of "$tmp/$1") 2>/dev/null | sed -n 's/^write_pos .* phase \([01]\),.*/\1/p')
  left "$tmp/$1" > "$tmp/$1.left"
  echo "  ATS $1: read marked $(cat "$tmp/$1.marked") time(s), $(cat "$tmp/$1.ev") Docs evacuated ($(cat "$tmp/$1.held") held, $(cat "$tmp/$1.fixed") refiled), the object after: $(cat "$tmp/$1.after"); phase at the end $phase; entries left: $(cat "$tmp/$1.left")"
}
ats_case p1 1
ats_case p0 0
ats_case alone 0 alone
ats_case n304 0 304
ats_case n412 0 412
ats_case n416 0 416

# --- cyclone-d ---
start_d() { # DIR LOG
  "$bin/cyclone-d" $(spans_of "$1") --writable --sync-interval 0 --hit-evacuate-percent 100 --listen "127.0.0.1:$dport" > "$2" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -2 "$2")"
}
stop_d() {
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d exit status $?"
  d_pid=
}
# d_put NAME SIZE: http://.../rww/NAME stored whole.
d_put() {
  touch "$tmp/$1.gate"
  out=$(python3 -I "$here/cut.py" $dport "$(enc "http://127.0.0.1:$origin_port/rww/$1")" "$2" 0 gate "$tmp/$1.gate" 2>&1)
  echo "$out" | grep -q "^201 " || problem "cyclone-d: the PUT of /rww/$1: $out"
}
# d_x NAME [alone|304|412|416]: /rww/NAME's upload held after 1500000 bytes, a GET
# following it 1 s later (none, or a conditional one), the gate opened 2 s after that.
d_x() {
  u="http://127.0.0.1:$origin_port/rww/$1"
  python3 -I "$here/cut.py" $dport "$(enc "$u")" $len 1500000 gate "$tmp/$1.gate" > "$tmp/$1.put" 2>&1 &
  p=$!
  sleep 1
  b=
  if [ "${2:-}" != alone ]; then
    curl -s -H "$(cond "${2:-}")" -o "$tmp/$1.b" -D "$tmp/$1.h" "http://127.0.0.1:$dport/v1/body?url=$(enc "$u")" &
    b=$!
  fi
  sleep 2
  touch "$tmp/$1.gate"
  wait "$p" || true
  if [ -n "$b" ]; then wait "$b" || true; fi
  grep -q "^201 " "$tmp/$1.put" || problem "cyclone-d: the PUT of /rww/$1: $(cat "$tmp/$1.put")"
}
d_case() { # NAME 0|1 [alone|304|412|416]
  copy "$tmp/c$1"
  start_d "$tmp/c$1" "$tmp/c$1.log"
  if [ "$2" = 0 ]; then for i in $(seq 13); do d_put "cw$1$i" $big; done; fi
  d_x "cx$1" "${3:-}"
  if [ -z "${3:-}" ] && ! grep -qi "^X-Cyclone-Writer: following" "$tmp/cx$1.h"; then problem "cyclone-d $1: the GET did not follow the store: $(head -1 "$tmp/cx$1.h")"; fi
  for i in $(seq 34); do d_put "cl$1$i" $big; done
  curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "http://127.0.0.1:$origin_port/rww/cx$1")" > "$tmp/c$1.after" || true
  stop_d
  line=$(grep "evacuated .* Docs" "$tmp/c$1.log" || true)
  n=$(echo "$line" | sed -n 's/.*evacuated \([0-9]*\) Docs.*/\1/p')
  echo "${n:-0}" > "$tmp/c$1.ev"
  n=$(echo "$line" | sed -n 's/.*(\([0-9]*\) earliest fragments held.*/\1/p')
  echo "${n:-0}" > "$tmp/c$1.held"
  n=$(echo "$line" | sed -n 's/.*, \([0-9]*\) earliest fragments refiled.*/\1/p')
  echo "${n:-0}" > "$tmp/c$1.fixed"
  left "$tmp/c$1" > "$tmp/c$1.left"
  echo "  cyclone-d $1: $(cat "$tmp/c$1.ev") Docs evacuated ($(cat "$tmp/c$1.held") held, $(cat "$tmp/c$1.fixed") refiled), the object after: $(cat "$tmp/c$1.after"); entries left: $(cat "$tmp/c$1.left")"
}
d_case p1 1
d_case p0 0
d_case alone 0 alone
d_case n304 0 304
d_case n412 0 412
d_case n416 0 416

# --- the comparison ---
# The following GETs' answers: a 304 or 412 from cyclone-d can only come
# from the store under way (the object is not in the directory before it
# ends; a miss is a 404).
for c in p1 p0 n304 n412 n416; do
  w=$(want "${c#n}")
  a=$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$tmp/x$c.h")
  d=$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$tmp/cx$c.h")
  if [ "$a" != "$w" ] || [ "$d" != "$w" ]; then problem "$c: the following GET answered $a by ATS, $d by cyclone-d ($w expected)"; fi
done
for c in p1 p0 alone n304 n412 n416; do
  a="$(cat "$tmp/$c.ev") evacuated, $(cat "$tmp/$c.held") held, $(cat "$tmp/$c.fixed") refiled"
  d="$(cat "$tmp/c$c.ev") evacuated, $(cat "$tmp/c$c.held") held, $(cat "$tmp/c$c.fixed") refiled"
  if [ -z "${RELEASE:-}" ] && [ "$a" != "$d" ]; then problem "$c: ATS $a, cyclone-d $d"; fi
  if [ "$(cat "$tmp/$c.left")" != "$(cat "$tmp/c$c.left")" ]; then problem "$c: entries left after the lap: ATS $(cat "$tmp/$c.left"), cyclone-d $(cat "$tmp/c$c.left")"; fi
  case $c in
    p1 | alone) if [ -n "$(cat "$tmp/$c.left")" ]; then problem "$c: ATS left entries of the object ($(cat "$tmp/$c.left")); none expected"; fi ;;
    *) if [ -z "$(cat "$tmp/$c.left")" ]; then problem "$c: ATS left no entry of the object (evacuated Docs expected)"; fi ;;
  esac
  if [ "$(cat "$tmp/$c.after")" = 200 ]; then problem "$c: ATS still serves the object after the lap"; fi
  if [ "$(cat "$tmp/c$c.after")" = 200 ]; then problem "$c: cyclone-d still serves the object after the lap"; fi
done
if [ -z "${RELEASE:-}" ]; then
if [ "$(cat "$tmp/p1.marked")" != 1 ] || [ "$(cat "$tmp/p0.marked")" != 1 ] || [ "$(cat "$tmp/n304.marked")" != 1 ] || [ "$(cat "$tmp/n412.marked")" != 1 ] || [ "$(cat "$tmp/n416.marked")" != 1 ]; then
  problem "ATS did not mark the following read for hit evacuation once in each case: $(cat "$tmp/p1.marked"), $(cat "$tmp/p0.marked"), $(cat "$tmp/n304.marked"), $(cat "$tmp/n412.marked"), $(cat "$tmp/n416.marked")"
fi
fi
# A 416 could come from the origin (ATS tunnels a range it cannot serve
# from the cache): the origin was asked once for the object.
n=$(grep -c "^xn416 " "$tmp/o/requests" || true)
if [ "$n" != 1 ]; then problem "n416: ATS asked the origin $n times for the object (once expected)"; fi
if [ -z "${RELEASE:-}" ]; then
if [ "$(cat "$tmp/p1.ev")" != 0 ]; then problem "phase 1: ATS evacuated $(cat "$tmp/p1.ev") Docs (none expected)"; fi
for c in p0 n304 n412 n416; do
  if [ "$(cat "$tmp/$c.ev")" = 0 ]; then problem "$c: ATS evacuated nothing (the earliest fragment and those after it expected)"; fi
done
if [ "$(cat "$tmp/alone.ev")" != 0 ]; then problem "control: with no read, ATS evacuated $(cat "$tmp/alone.ev") Docs"; fi
fi
if [ -n "${RELEASE:-}" ]; then
  echo "Release ATS (no counts): entries left after the lap, ATS and cyclone-d alike: phase 1 $(cat "$tmp/p1.left" | wc -w), phase 0 $(cat "$tmp/p0.left" | wc -w), no read $(cat "$tmp/alone.left" | wc -w), a 304 $(cat "$tmp/n304.left" | wc -w), a 412 $(cat "$tmp/n412.left" | wc -w), a 416 $(cat "$tmp/n416.left" | wc -w); the object lost after the lap in each"
else
echo "phase 1: the read marked, nothing evacuated, by ATS and cyclone-d ($(cat "$tmp/cp1.ev")); phase 0: $(cat "$tmp/p0.ev") Docs evacuated ($(cat "$tmp/p0.held") held, $(cat "$tmp/p0.fixed") refiled) by ATS, $(cat "$tmp/cp0.ev") ($(cat "$tmp/cp0.held"), $(cat "$tmp/cp0.fixed")) by cyclone-d; with no read: $(cat "$tmp/alone.ev") and $(cat "$tmp/calone.ev"); a 304: $(cat "$tmp/n304.ev") and $(cat "$tmp/cn304.ev"); a 412: $(cat "$tmp/n412.ev") and $(cat "$tmp/cn412.ev"); a 416: $(cat "$tmp/n416.ev") and $(cat "$tmp/cn416.ev"); the object lost after the lap in each; entries left after the lap: phase 0 $(cat "$tmp/p0.left" | wc -w), a 304 $(cat "$tmp/n304.left" | wc -w), a 412 $(cat "$tmp/n412.left" | wc -w), a 416 $(cat "$tmp/n416.left" | wc -w), none in phase 1 or with no read"
fi
echo "$problems problems"
