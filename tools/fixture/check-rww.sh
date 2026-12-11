#!/bin/sh
# Reads while an object is being written (check 26): ATS's read while
# writer (openReadFromWriter, openReadMain following the writer), and
# cyclone-d --writable's, for a GET of an object whose store is under way.
#
# usage: tools/fixture/check-rww.sh WRAPPED_FIXTURE ATS_PREFIX
#
# ATS master, on a copy of the wrapped fixture, fetches 3000000-byte
# objects from an origin that sends part of the body, then holds the rest
# at a gate (gate_origin.py); a second client asks for the object 1.5 s
# after the first, the gate opens 2 s after that:
#  after  1500000 bytes sent (a fragment written): the second client
#         follows the writer and gets the whole body; the origin is asked
#         once.
#  before 500000 bytes sent (no fragment yet): the read waits for the
#         writer (read_while_writer.max_retries, about 0.9 s), gives up
#         (ECACHE_DOC_BUSY), and ATS asks the origin again.
#  abort  1500000 sent, then the origin closes: the second client is cut
#         short after the fragment written.
#  range  Range: bytes=100-199, in the written fragment: 206, at once.
#  cross  Range: bytes=1048000-1049999, across the first fragment's end:
#         206 once the writer has the second fragment.
#  off    enable_read_while_writer 0: the origin is asked again at once.
#  again  the same for an object cached already (stale after a second, so
#         the first GET replaces it): after a fragment, the second GET
#         follows the new writer (the origin asked once more); before
#         one, and with enable_read_while_writer 0, it goes to the origin.
# cyclone-d --writable on another copy, with uploads held the same way
# (cut.py), and GETs of them: the same, with 404 busy (after about 0.9 s,
# or at once with --read-while-writer 0) where ATS goes to the origin; for
# a URL stored already, stored again, the GET follows the new store, or
# is busy.
# Then ATS on cyclone-d's copy serves the objects stored whole, after
# cyclone-d's recovery predicts what it clears, and not the one cut off;
# and the objects stored with a read following them lie where they lie
# when stored with none (the buffer written early for the read changes
# no offset).
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18150
dport=18151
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

# check BODY KIND [START END]: the bytes are the object's (gate_origin's
# pattern, or cut.py's x then y), whole or from START to END; prints
# "whole", "range", "prefix N" (cut short) or "wrong".
check() {
  python3 -I - "$@" <<'PY'
import sys
b = open(sys.argv[1], "rb").read()
n = 3000000
want = bytes((i * 7) % 251 for i in range(n)) if sys.argv[2] == "ats" else b"x" * int(sys.argv[3]) + b"y" * (n - int(sys.argv[3]))
if len(sys.argv) > 5:
    print("range" if b == want[int(sys.argv[4]):int(sys.argv[5]) + 1] else "wrong")
elif b == want:
    print("whole")
elif want[:len(b)] == b:
    print(f"prefix {len(b)}")
else:
    print("wrong")
PY
}
# A second GET's outcome: status, bytes, curl's exit, seconds.
got() { cat "$tmp/$1.out"; }

# --- ATS ---
# ats_pair NAME SENT [close] [RANGE]: a GET of /rww/NAME, then after 1.5 s
# a second (NAME.b), the gate opened 2 s after that.
ats_pair() {
  name=$1 sent=$2 end=${3:-} rng=${4:-}
  q="len=$len&sent=$sent${extra:-}"
  [ "$end" = close ] && q="$q&end=close"
  u="http://127.0.0.1:$proxy_port/rww/$name?$q"
  curl -s -H 'Host: origin.test' -o "$tmp/$name.a" "$u" &
  a=$!
  sleep 1.5
  if [ -n "$rng" ]; then set -- -H "Range: bytes=$rng"; else set --; fi
  { curl -s -H 'Host: origin.test' "$@" -o "$tmp/$name.b" -w '%{http_code} %{size_download} %{time_total}' "$u" || echo " exit $?"; } > "$tmp/$name.out" &
  b=$!
  sleep 2
  touch "$tmp/o/$name.gate"
  wait "$a" || true
  wait "$b" || true
  settle
}
asked() { grep -c "^$1 " "$tmp/o/requests" || true; }
# ats_again NAME SENT: /rww/NAME cached first (fresh for a second), then
# ats_pair, whose first GET replaces it.
ats_again() {
  touch "$tmp/o/$1.gate"
  curl -s -H 'Host: origin.test' -o /dev/null "http://127.0.0.1:$proxy_port/rww/$1?len=$len&sent=$2&ma1=1"
  settle
  rm "$tmp/o/$1.gate"
  sleep 2
  extra="&ma1=1" ats_pair "$1" "$2"
}

copy "$tmp/ats"
# Objects go stale (when_to_revalidate 0) for the again cases; the others
# are fetched once.
when_to_revalidate=0 start_ats "$tmp/ats" "$tmp/ats.log"
ats_pair after 1500000
ats_pair before 500000
ats_pair abort 1500000 close
ats_pair range 1500000 "" 100-199
ats_pair cross 1500000 "" 1048000-1049999
ats_again againafter 1500000
ats_again againbefore 500000
stop_ats "$tmp/ats.log"
copy "$tmp/atsoff"
PROXY_CONFIG_CACHE_ENABLE_READ_WHILE_WRITER=0 when_to_revalidate=0 start_ats "$tmp/atsoff" "$tmp/atsoff.log"
ats_pair off 1500000
ats_again againoff 1500000
stop_ats "$tmp/atsoff.log"

r=$(check "$tmp/after.b" ats)
if [ "$r" = whole ] && [ "$(asked after)" = 1 ]; then echo "ATS after a fragment: the second GET follows the writer, whole; origin asked once"; else problem "ATS after: $(got after), $r, origin asked $(asked after)"; fi
r=$(check "$tmp/before.b" ats)
if [ "$r" = whole ] && [ "$(asked before)" = 2 ]; then echo "ATS before a fragment: the second GET gives up on the writer and goes to the origin (asked twice)"; else problem "ATS before: $(got before), $r, origin asked $(asked before)"; fi
r=$(check "$tmp/abort.b" ats)
if [ "$r" = "prefix 1048504" ]; then echo "ATS, the writer cut off: the second GET cut short after its first fragment ($(got abort))"; else problem "ATS abort: $(got abort), $r"; fi
r=$(check "$tmp/range.b" ats 0 100 199)
if [ "$r" = range ] && [ "$(cut -d' ' -f1 "$tmp/range.out")" = 206 ] && [ "$(asked range)" = 1 ]; then echo "ATS, a range in the written fragment: 206 from the writer"; else problem "ATS range: $(got range), $r, origin asked $(asked range)"; fi
r=$(check "$tmp/cross.b" ats 0 1048000 1049999)
if [ "$r" = range ] && [ "$(cut -d' ' -f1 "$tmp/cross.out")" = 206 ] && [ "$(asked cross)" = 1 ]; then echo "ATS, a range across the first fragment's end: 206 from the writer, once it has the second"; else problem "ATS cross: $(got cross), $r, origin asked $(asked cross)"; fi
if [ "$(asked off)" = 2 ]; then echo "ATS with enable_read_while_writer 0: the origin asked again"; else problem "ATS off: origin asked $(asked off)"; fi
r=$(check "$tmp/againafter.b" ats)
if [ "$r" = whole ] && [ "$(asked againafter)" = 2 ]; then echo "ATS, a cached object fetched again, after a fragment: the second GET follows the new writer"; else problem "ATS again after: $(got againafter), $r, origin asked $(asked againafter)"; fi
if [ "$(asked againbefore)" = 3 ] && [ "$(asked againoff)" = 3 ]; then echo "ATS, a cached object fetched again, before a fragment or with enable_read_while_writer 0: the origin asked again"; else problem "ATS again before/off: origin asked $(asked againbefore), $(asked againoff)"; fi

# --- cyclone-d ---
start_d() { # DIR LOG [ARGS...]
  dir=$1 log=$2
  shift 2
  "$bin/cyclone-d" $(spans_of "$dir") --writable --sync-interval 0 --listen "127.0.0.1:$dport" "$@" > "$log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -2 "$log")"
}
stop_d() {
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d exit status $?"
  d_pid=
}
# d_pair NAME SENT [hold] [RANGE] [follow]: a PUT of /rww/cNAME held
# after SENT bytes, a GET 1 s later unless the last word is "none" (the
# store alone), the gate opened 2 s after that (with hold: the PUT killed
# 1 s after the GET).
d_pair() {
  name=$1 sent=$2 mode=${3:-gate} rng=${4:-} who=${5:-follow}
  u="http://127.0.0.1:$origin_port/rww/c$name"
  if [ "$mode" = hold ]; then
    python3 -I "$here/cut.py" $dport "$(enc "$u")" $len "$sent" hold > /dev/null 2>&1 &
  else
    python3 -I "$here/cut.py" $dport "$(enc "$u")" $len "$sent" gate "$tmp/c$name.gate" > "$tmp/c$name.put" 2>&1 &
  fi
  p=$!
  sleep 1
  b=
  if [ "$who" != none ]; then
    if [ -n "$rng" ]; then set -- -H "Range: bytes=$rng"; else set --; fi
    { curl -s "$@" -o "$tmp/c$name.b" -D "$tmp/c$name.h" -w '%{http_code} %{size_download} %{time_total}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$u")" || echo " exit $?"; } > "$tmp/c$name.out" &
    b=$!
  fi
  if [ "$mode" = hold ]; then
    sleep 1
    kill "$p"
  else
    sleep 2
    touch "$tmp/c$name.gate"
  fi
  wait "$p" 2>/dev/null || true
  if [ -n "$b" ]; then wait "$b" || true; fi
}
d_offsets() { # DIR NAME: /rww/cNAME's fragment offsets, read only
  "$bin/cyclone-d" $(spans_of "$1") --recover --listen "127.0.0.1:$dport" > /dev/null 2>&1 &
  ro=$!
  for _ in $(seq 100); do
    curl -s -o "$tmp/obj.json" "http://127.0.0.1:$dport/v1/object?url=$(enc "http://127.0.0.1:$origin_port/rww/c$2")" && break
    sleep 0.1
  done
  kill "$ro"
  wait "$ro" || true
  python3 -I -c 'import json, sys; print(" ".join(str(f["offset"]) for f in json.load(open(sys.argv[1]))["fragments"]))' "$tmp/obj.json"
}

# d_full NAME SENT: /rww/cNAME stored whole (as d_pair would store it).
d_full() {
  touch "$tmp/c$1.gate"
  python3 -I "$here/cut.py" $dport "$(enc "http://127.0.0.1:$origin_port/rww/c$1")" $len "$2" gate "$tmp/c$1.gate" > "$tmp/c$1.put0" 2>&1
  rm "$tmp/c$1.gate"
  grep -q "^201 " "$tmp/c$1.put0" || problem "cyclone-d: the first PUT of /rww/c$1: $(cat "$tmp/c$1.put0")"
}

copy "$tmp/cyc"
start_d "$tmp/cyc" "$tmp/cyc.log"
d_full againafter 1500000
d_full againbefore 500000
d_pair againafter 1500000
d_pair againbefore 500000
d_pair after 1500000
d_pair before 500000
d_pair abort 1500000 hold
d_pair range 1500000 gate 100-199
d_pair cross 1500000 gate 1048000-1049999
stop_d
copy "$tmp/cycoff"
start_d "$tmp/cycoff" "$tmp/cycoff.log" --read-while-writer 0
d_pair off 1500000
d_full againoff 1500000
d_pair againoff 1500000
stop_d
# The same stores up to /rww/cafter, with no read.
copy "$tmp/alone"
start_d "$tmp/alone" "$tmp/alone.log"
d_full againafter 1500000
d_full againbefore 500000
d_pair againafter 1500000 gate "" none
d_pair againbefore 500000 gate "" none
d_pair after 1500000 gate "" none
stop_d

st() { cut -d' ' -f1 "$tmp/c$1.out"; }
secs() { cut -d' ' -f3 "$tmp/c$1.out"; }
cache_hdr() { sed -n 's/^X-Cyclone-Cache: *//Ip' "$tmp/c$1.h" | tr -d '\r'; }
r=$(check "$tmp/cafter.b" cut 1500000)
if [ "$r" = whole ] && grep -qi "^X-Cyclone-Writer: following" "$tmp/cafter.h"; then echo "cyclone-d after a fragment: the GET follows the store, whole"; else problem "cyclone-d after: $(got cafter), $r"; fi
if [ "$(st before)" = 404 ] && [ "$(cache_hdr before)" = busy ] && python3 -c "import sys; sys.exit(not 0.85 <= float(sys.argv[1]) < 2)" "$(secs before)"; then
  echo "cyclone-d before a fragment: 404 busy after $(secs before) s (ATS went to the origin)"
else
  problem "cyclone-d before: $(got cbefore), $(cache_hdr before)"
fi
r=$(check "$tmp/cabort.b" cut 1500000)
case $r in
  "prefix "*) if [ "${r#prefix }" -le 1048504 ]; then ok=1; else ok=; fi ;;
  *) ok= ;;
esac
if [ -n "$ok" ] && grep -q "exit" "$tmp/cabort.out"; then echo "cyclone-d, the store cut off: the GET cut short within its first fragment ($(got cabort))"; else problem "cyclone-d abort: $(got cabort), $r"; fi
r=$(check "$tmp/crange.b" cut 1500000 100 199)
if [ "$r" = range ] && [ "$(st range)" = 206 ]; then echo "cyclone-d, a range in the written fragment: 206"; else problem "cyclone-d range: $(got crange), $r"; fi
r=$(check "$tmp/ccross.b" cut 1500000 1048000 1049999)
if [ "$r" = range ] && [ "$(st cross)" = 206 ]; then echo "cyclone-d, a range across the first fragment's end: 206, once the store has the second"; else problem "cyclone-d cross: $(got ccross), $r"; fi
if [ "$(st off)" = 404 ] && [ "$(cache_hdr off)" = busy ] && python3 -c "import sys; sys.exit(not float(sys.argv[1]) < 0.3)" "$(secs off)"; then
  echo "cyclone-d --read-while-writer 0: 404 busy at once (control)"
else
  problem "cyclone-d off: $(got coff), $(cache_hdr off)"
fi
r=$(check "$tmp/cagainafter.b" cut 1500000)
if [ "$r" = whole ] && grep -qi "^X-Cyclone-Writer: following" "$tmp/cagainafter.h"; then echo "cyclone-d, a stored URL stored again, after a fragment: the GET follows the new store"; else problem "cyclone-d again after: $(got cagainafter), $r"; fi
if [ "$(st againbefore)" = 404 ] && [ "$(cache_hdr againbefore)" = busy ] && [ "$(st againoff)" = 404 ] && [ "$(cache_hdr againoff)" = busy ]; then
  echo "cyclone-d, a stored URL stored again, before a fragment or with --read-while-writer 0: 404 busy (ATS went to the origin)"
else
  problem "cyclone-d again before/off: $(got cagainbefore) $(cache_hdr againbefore); $(got cagainoff) $(cache_hdr againoff)"
fi
for n in after before range cross againafter againbefore; do
  grep -q "^201 " "$tmp/c$n.put" || problem "cyclone-d: the PUT of /rww/c$n: $(cat "$tmp/c$n.put")"
done

# ATS on cyclone-d's copy, every recorded object and the five: as
# cyclone predicts after its recovery; the four stored whole served, the
# one cut off not.
awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" > "$tmp/all"
for n in after before range cross abort againafter againbefore; do echo "http://127.0.0.1:$origin_port/rww/c$n" >> "$tmp/all"; done
predict "$tmp/cyc" cyc
ats "$tmp/cyc" cyc
recovered cyc
for n in after before range cross abort againafter againbefore; do
  sent=1500000
  case $n in *before) sent=500000 ;; esac
  want=$(python3 -I -c 'import hashlib, sys; s = int(sys.argv[1]); print(hashlib.sha256(b"x" * s + b"y" * (3000000 - s)).hexdigest())' $sent)
  line=$(grep -F "/rww/c$n	" "$tmp/cyc.got" || true)
  if [ $n = abort ]; then
    [ "$(echo "$line" | cut -f2)" != 200 ] || problem "ATS on cyclone-d's copy: /rww/cabort, cut off, served"
  else
    [ "$(echo "$line" | cut -f2,3)" = "200	$want" ] || problem "ATS on cyclone-d's copy: /rww/c$n: $line"
  fi
done
echo "ATS on cyclone-d's copy serves the six stored whole, not the one cut off"

a=$(for n in againafter after; do d_offsets "$tmp/cyc" $n; done | tr '\n' ' ')
b=$(for n in againafter after; do d_offsets "$tmp/alone" $n; done | tr '\n' ' ')
if [ -n "${a% }" ] && [ "$a" = "$b" ]; then echo "stored with a read following them or with none, the same offsets: $a"; else problem "offsets with a read following: $a; with none: $b"; fi

echo "$problems problems"
