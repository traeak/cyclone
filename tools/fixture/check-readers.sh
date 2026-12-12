#!/bin/sh
# A reader holding its object while writes pass it (check 25): ATS
# evacuates the fragments of an object being read (begin_read,
# PreservationTable::acquire) ahead of the space it overwrites, whatever
# the pinning, so the read finishes; so does cyclone-d --writable.
#
# usage: tools/fixture/check-readers.sh WRAPPED_FIXTURE ATS_PREFIX
#
#  1. ATS master, on a copy of the wrapped fixture, with flow control on (so
#     that it reads the object as the client takes it, not all at once),
#     serves a GET of /large/31 (four fragments, its earliest about 12 MB
#     ahead of the write position) at 60 KB/s, while it caches eight
#     objects of about 4 MB from the origin, which pass it. The GET gets
#     the whole body. ATS evacuates its four Docs (evac_range,
#     evacuateDocDone): the earliest fragment is written again but its
#     entry not moved (the reader holds it; it is no head to evacuate), the
#     three others moved and filed. A GET after it is a miss (504 with
#     only-if-cached): the vector was overwritten too.
#  2. cyclone-d --writable on a copy: a GET of /large/31's body paused
#     before its second fragment is looked up (CYCLONE_READ_FAULT=
#     pause@fragment, after the first is sent), the same eight responses
#     stored with PUTs, then the read resumed: the whole body sent. A GET
#     after it is a miss. cyclone-d evacuated as many Docs as ATS did, one
#     of them an earliest fragment held by the reader; each fragment key
#     of /large/31 looks up as after ATS's writes (cyc-lookup: hit for the
#     three moved, a miss for the earliest). ATS on cyclone-d's copy serves
#     /large/31 and the eight as on its own, and every recorded object as
#     cyclone reads it after ATS's startup recovery, which cyclone
#     predicts.
#  3. Negative control: the same with readers holding nothing
#     (CYCLONE_READ_FAULT=unheld+pause@fragment): the body is cut short,
#     its fragments overwritten, not evacuated.
#  4. Hit evacuation (proxy.config.cache.hit_evacuate_percent 10): ATS
#     serves /large/31 whole, at full speed, then caches the eight: it
#     evacuates the object's five Docs (its read forced its vector and
#     earliest fragment, within 10% of the stripe ahead of the write
#     position, into the table when it closed), its earliest fragment
#     filed from the lookaside once its fragments are, and serves it after
#     them. cyclone-d --hit-evacuate-percent 10 reading it, then storing
#     the eight, does the same: as many Docs evacuated and refiled, the
#     same fragment keys hit, /large/31 served after the stores, by
#     cyclone-d and by ATS on its copy. With hit_evacuate_size_limit below
#     the object's size, neither evacuates anything and both miss; nor
#     for a read its client gives up (closed with an error: closed < 0).
#     Ranges read by cyclone-d --writable across the fragment boundary are
#     the object's bytes.
#  5. A 416 (a range past the end), a 304 (If-Modified-Since now) and a
#     412 (If-Match "nope") answered from the cache, only-if-cached, hit evacuation 10%: ATS
#     opens its read before it looks at the range or conditionals and
#     closes it unread, so it evacuates the five Docs and serves the
#     object after, as for the read whole; cyclone-d the same.
#
# RELEASE=1 for a Release ATS, whose cache_evac and dir_lookaside lines
# are compiled out (DDbg): the Docs evacuated, held and refiled are not
# compared, only the reads, the fragment keys, what is served after the
# writes, and ATS on cyclone-d's copy. That shows whether ATS evacuated,
# not how many Docs.
#
# Ends with "N problems". KEEP=1 keeps the scratch directory.
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18120
dport=18121
origin_port=18081
origin=http://127.0.0.1:$origin_port
target=$origin/large/31
tmp=$(mktemp -d)
ts_pid=
d_pid=
get_pid=
origin_pid=
problems=0
cleanup() {
  if [ -n "$get_pid" ]; then kill "$get_pid" 2>/dev/null || true; fi
  if [ -n "$ts_pid" ]; then kill "$ts_pid" 2>/dev/null || true; fi
  if [ -n "$d_pid" ]; then kill "$d_pid" 2>/dev/null || true; fi
  if [ -n "$origin_pid" ]; then kill "$origin_pid" 2>/dev/null || true; fi
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"

python3 "$here/origin.py" $origin_port > /dev/null 2>&1 &
origin_pid=$!
for _ in $(seq 100); do
  curl -s -o /dev/null "$origin/small/1" && break
  sleep 0.1
done

enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/&/%26/g'; }
sha() { sha256sum < "$1" | cut -c1-64; }
body_sha=$(curl -s "$target" | sha256sum | cut -c1-64)
: > "$tmp/fill"
for n in $(seq 300 307); do
  curl -s -i "$origin/large/$n" > "$tmp/f$n"
  echo "$origin/large/$n" >> "$tmp/fill"
done
awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" | cat - "$tmp/fill" > "$tmp/all"

# /large/31's fragment keys, in order, from the untouched fixture.
"$bin/cyclone-d" --span "$fix/spans/span0.db" --listen "127.0.0.1:$dport" > "$tmp/ro.log" 2>&1 &
d_pid=$!
for _ in $(seq 100); do
  curl -s -o "$tmp/obj.json" "http://127.0.0.1:$dport/v1/object?url=$(enc "$target")" && break
  sleep 0.1
done
kill -TERM "$d_pid"
wait "$d_pid" || true
d_pid=
python3 -I -c 'import json, sys; [print(f["key"]) for f in json.load(open(sys.argv[1]))["fragments"]]' "$tmp/obj.json" > "$tmp/keys"
# Where the second fragment's body starts, for the ranges.
b1=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["fragments"][1]["body_start"])' "$tmp/obj.json")
[ "$(wc -l < "$tmp/keys")" = 4 ] || problem "/large/31 has $(wc -l < "$tmp/keys") fragments in the fixture, not 4"
# lookups DIR NAME: hit, miss or stale for each fragment key, in order.
lookups() {
  "$bin/cyc-lookup" $(spans_of "$1") - < "$tmp/keys" | awk '{ print $3 }' | tr '\n' ' ' > "$tmp/$2.keys"
}
# fills NAME: "URL status" for /large/31 and the eight, from NAME.got.
fills() {
  grep -F -e "$target	" -f "$tmp/fill" "$tmp/$1.got" | cut -f1,2 | sort
}

# answer_header r416|c304|c412: the request field for a 416 (a range past
# the end), a 304 (If-Modified-Since now) or a 412 (If-Match "nope").
answer_header() {
  case "$1" in
    r416) echo 'Range: bytes=99999999-' ;;
    c412) echo 'If-Match: "nope"' ;;
    *) echo "If-Modified-Since: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')" ;;
  esac
}
pget() { curl -s -o /dev/null -w '%{http_code}' -H 'Host: origin.test' "http://127.0.0.1:$proxy_port$1"; }
# ats_case NAME slow|fast|abort|r416|c304|c412 [VAR=VALUE...]: ATS on a copy reading
# /large/31 (at 60 KB/s, flow control on, while it caches the eight; at
# full speed, before them; or given up after 3 s at 60 KB/s, before them;
# or answering 416, 304 or 412 for it, before them), then asked for it again with only-if-cached; the
# body in NAME.body, its status and curl's exit in NAME.code and NAME.rc,
# the second answer in NAME.again; Docs evacuated, held by readers and
# filed from the lookaside in NAME.ev, NAME.held, NAME.fixed.
ats_case() {
  name=$1
  mode=$2
  shift 2
  copy "$tmp/$name"
  export PROXY_CONFIG_DIAGS_DEBUG_TAGS="cache_evac|cache_agg|dir_lookaside"
  export PROXY_CONFIG_HTTP_FLOW_CONTROL_ENABLED=1
  export PROXY_CONFIG_HTTP_FLOW_CONTROL_HIGH_WATER_MARK=65536
  export PROXY_CONFIG_HTTP_FLOW_CONTROL_LOW_WATER_MARK=65536
  for v in "$@"; do export "$v"; done
  start_ats "$tmp/$name" "$tmp/$name.w.ts"
  rate=
  [ "$mode" = slow ] && rate="--limit-rate 60k"
  [ "$mode" = abort ] && rate="--limit-rate 60k --max-time 3"
  if [ "$mode" = r416 ] || [ "$mode" = c304 ] || [ "$mode" = c412 ]; then
    # only-if-cached: an answer ATS would get from the origin is a 504.
    curl -s -H 'Host: origin.test' -H 'Cache-Control: only-if-cached' -H "$(answer_header "$mode")" -o "$tmp/$name.body" -w '%{http_code}' "http://127.0.0.1:$proxy_port/large/31" > "$tmp/$name.code" || true
    echo 0 > "$tmp/$name.rc"
    settle
  else
  curl -s $rate -H 'Host: origin.test' -o "$tmp/$name.body" -w '%{http_code}' "http://127.0.0.1:$proxy_port/large/31" > "$tmp/$name.code" &
  get_pid=$!
  if [ "$mode" = slow ]; then
    sleep 3
  elif [ "$mode" = abort ]; then
    if wait "$get_pid"; then echo 0 > "$tmp/$name.rc"; else echo $? > "$tmp/$name.rc"; fi
    get_pid=
    sleep 1
  else
    if wait "$get_pid"; then echo 0 > "$tmp/$name.rc"; else echo $? > "$tmp/$name.rc"; fi
    get_pid=
    settle
  fi
  fi
  for u in $(cat "$tmp/fill"); do
    c=$(pget "/${u#*://*/}")
    [ "$c" = 200 ] || problem "$name: ATS: $u: $c"
    settle
  done
  if [ -n "$get_pid" ]; then
    if wait "$get_pid"; then echo 0 > "$tmp/$name.rc"; else echo $? > "$tmp/$name.rc"; fi
    get_pid=
  fi
  curl -s -o "$tmp/$name.body2" -w '%{http_code}' -H 'Host: origin.test' -H 'Cache-Control: only-if-cached' "http://127.0.0.1:$proxy_port/large/31" > "$tmp/$name.again"
  stop_ats "$tmp/$name.w.ts"
  unset PROXY_CONFIG_DIAGS_DEBUG_TAGS PROXY_CONFIG_HTTP_FLOW_CONTROL_ENABLED PROXY_CONFIG_HTTP_FLOW_CONTROL_HIGH_WATER_MARK PROXY_CONFIG_HTTP_FLOW_CONTROL_LOW_WATER_MARK
  for v in "$@"; do unset "${v%%=*}"; done
  grep -c "evacuateDocDone .*new_o" "$tmp/$name.w.ts" > "$tmp/$name.ev" || true
  # A block readers hold chains its next fragment without force
  # (evacuate_fragments(..., !b->readers)).
  grep -c "next fragment .* force 0$" "$tmp/$name.w.ts" > "$tmp/$name.held" || true
  grep -c "(dir_lookaside) fixup" "$tmp/$name.w.ts" > "$tmp/$name.fixed" || true
}
# whole NAME: NAME.body is /large/31's, read whole.
whole() {
  [ "$(cat "$tmp/$1.code")" = 200 ] && [ "$(cat "$tmp/$1.rc")" = 0 ] && [ "$(sha "$tmp/$1.body")" = "$body_sha" ]
}
said() { # NAME: what NAME's read got
  echo "status $(cat "$tmp/$1.code"), curl exit $(cat "$tmp/$1.rc"), $(wc -c < "$tmp/$1.body") bytes, $([ "$(sha "$tmp/$1.body")" = "$body_sha" ] && echo right || echo wrong) body"
}

start_d() { # DIR NAME [VAR=VALUE...] [-- ARGS...]
  dir=$1
  name=$2
  shift 2
  envs=
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs="$envs $1"; shift; done
  [ $# -gt 0 ] && shift
  env $envs "$bin/cyclone-d" $(spans_of "$dir") --writable --sync-interval 0 --listen "127.0.0.1:$dport" "$@" > "$tmp/$name.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "$name: cyclone-d did not start: $(tail -2 "$tmp/$name.log")"
}
stop_d() { # NAME
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "$1: cyclone-d exit status $?"
  d_pid=
}
stores() { # NAME
  for u in $(cat "$tmp/fill"); do
    c=$(curl -s -o "$tmp/put.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/f${u##*/}" "http://127.0.0.1:$dport/v1/object?url=$(enc "$u")")
    [ "$c" = 201 ] || problem "$1: PUT $u: $c $(cat "$tmp/put.json")"
  done
}
# cyc_case NAME paused FAULT | NAME fast|abort|r416|c304|c412 ARGS...: cyclone-d on a
# copy: a GET of /large/31 paused before its second fragment is looked up
# while the eight are stored, then resumed; or a GET at full speed (or
# given up after 3 s at 60 KB/s, or answered 416, 304 or 412), then the stores. Then a GET of it again (NAME.again, its body NAME.body2); the
# evacuation counts cyclone-d logged in NAME.ev, NAME.held, NAME.fixed.
cyc_case() {
  name=$1
  mode=$2
  shift 2
  copy "$tmp/$name"
  if [ "$mode" = paused ]; then
    : > "$tmp/hold"
    start_d "$tmp/$name" "$name" CYCLONE_READ_FAULT="$1@fragment:$tmp/hold"
    curl -s -o "$tmp/$name.body" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$target")" > "$tmp/$name.code" &
    get_pid=$!
    for _ in $(seq 100); do
      grep -q "read paused at fragment" "$tmp/$name.log" && break
      sleep 0.1
    done
    grep -q "read paused at fragment" "$tmp/$name.log" || problem "$name: the read did not pause: $(tail -2 "$tmp/$name.log")"
    stores "$name"
    rm -f "$tmp/hold"
    if wait "$get_pid"; then echo 0 > "$tmp/$name.rc"; else echo $? > "$tmp/$name.rc"; fi
    get_pid=
  else
    start_d "$tmp/$name" "$name" -- "$@"
    rate=
    [ "$mode" = abort ] && rate="--limit-rate 60k --max-time 3"
    if [ "$mode" = r416 ] || [ "$mode" = c304 ] || [ "$mode" = c412 ]; then
      curl -s -H "$(answer_header "$mode")" -o "$tmp/$name.body" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$target")" > "$tmp/$name.code" || true
      echo 0 > "$tmp/$name.rc"
    elif curl -s $rate -o "$tmp/$name.body" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$target")" > "$tmp/$name.code"; then echo 0 > "$tmp/$name.rc"; else echo $? > "$tmp/$name.rc"; fi
    stores "$name"
  fi
  curl -s -o "$tmp/$name.body2" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$target")" > "$tmp/$name.again"
  stop_d "$name"
  line=$(grep "evacuated .* Docs" "$tmp/$name.log" || true)
  echo "$line" | sed -n 's/.*evacuated \([0-9]*\) Docs.*/\1/p' > "$tmp/$name.ev"
  echo "$line" | sed -n 's/.*(\([0-9]*\) earliest fragments held.*/\1/p' > "$tmp/$name.held"
  echo "$line" | sed -n 's/.*, \([0-9]*\) earliest fragments refiled.*/\1/p' > "$tmp/$name.fixed"
  for f in ev held fixed; do [ -s "$tmp/$name.$f" ] || echo 0 > "$tmp/$name.$f"; done
}
# alike ATS CYC: the same evacuation counts, fragment keys, and ATS
# serving /large/31 and the eight alike after either.
alike() {
  a="$(cat "$tmp/$1.ev") evacuated, $(cat "$tmp/$1.held") held, $(cat "$tmp/$1.fixed") refiled"
  c="$(cat "$tmp/$2.ev") evacuated, $(cat "$tmp/$2.held") held, $(cat "$tmp/$2.fixed") refiled"
  if [ -n "${RELEASE:-}" ]; then
    echo "$2: Docs $c (not compared: a Release ATS logs none)"
  elif [ "$a" = "$c" ]; then
    echo "$2: Docs $c, as ATS ($1)"
  else
    problem "$2: Docs $c; ATS ($1): $a"
  fi
  lookups "$tmp/$1" "$1"
  lookups "$tmp/$2" "$2"
  if [ "$(cat "$tmp/$1.keys")" = "$(cat "$tmp/$2.keys")" ]; then
    echo "$2: /large/31's fragment keys after the writes, as after ATS's: $(cat "$tmp/$2.keys")"
  else
    problem "$2: /large/31's fragment keys: after ATS's writes $(cat "$tmp/$1.keys"), after cyclone-d's $(cat "$tmp/$2.keys")"
  fi
  [ -s "$tmp/$1.got" ] || ats "$tmp/$1" "$1"
  predict "$tmp/$2" "$2"
  ats "$tmp/$2" "$2"
  recovered "$2"
  fills "$1" > "$tmp/$1.fills"
  fills "$2" > "$tmp/$2.fills"
  if cmp -s "$tmp/$1.fills" "$tmp/$2.fills"; then
    echo "$2: ATS serves /large/31 and the 8 as after its own writes: $(grep -F "$target	" "$tmp/$2.fills" | cut -f2), and $(grep -vcF "$target	" "$tmp/$2.fills") of 8"
  else
    problem "$2: ATS after its writes and after cyclone-d's: $(diff "$tmp/$1.fills" "$tmp/$2.fills" | grep '^[<>]' | head -3 | tr '\n' ';')"
  fi
}

# 1. ATS, a slow reader.
ats_case ats slow
if whole ats; then
  echo "ATS: /large/31 read whole at 60 KB/s while 8 objects passed it; $(cat "$tmp/ats.ev") Docs evacuated; then $(cat "$tmp/ats.again") with only-if-cached"
else
  problem "ATS: /large/31: $(said ats)"
fi
if [ -z "${RELEASE:-}" ] && [ "$(cat "$tmp/ats.held")" -le 0 ]; then problem "ATS evacuated nothing for the reader"; fi
[ "$(cat "$tmp/ats.again")" = 504 ] || problem "ATS: /large/31 after the writes: $(cat "$tmp/ats.again") with only-if-cached, not a miss (504)"

# 2. cyclone-d, the reader paused.
cyc_case cyc paused pause
if whole cyc; then
  echo "cyclone-d: /large/31 read whole while 8 stores passed it; then $(cat "$tmp/cyc.again")"
else
  problem "cyclone-d: /large/31: $(said cyc)"
fi
[ "$(cat "$tmp/cyc.again")" = 404 ] || problem "cyclone-d: /large/31 after the stores: $(cat "$tmp/cyc.again"), not a miss (404)"
alike ats cyc

# 3. Negative control.
cyc_case ctl paused unheld+pause
if [ "$(cat "$tmp/ctl.rc")" != 0 ] && [ "$(wc -c < "$tmp/ctl.body")" -lt "$(curl -s "$target" | wc -c)" ]; then
  echo "control: with readers holding nothing, /large/31 is cut short ($(said ctl))"
else
  problem "control: with readers holding nothing, /large/31: $(said ctl); the hold shows nothing"
fi

# Ranges read by cyclone-d --writable (each Doc read whole, the later
# fragments looked up again): inside the first fragment, starting in the
# second, across their boundary, the last bytes.
copy "$tmp/rng"
start_d "$tmp/rng" rng
n=0
for r in 100-4999 "$((b1 + 10))-$((b1 + 70009))" "$((b1 - 500))-$((b1 + 499))" -1000; do
  c=$(curl -s -o "$tmp/rng.part" -w '%{http_code}' -H "Range: bytes=$r" "http://127.0.0.1:$dport/v1/body?url=$(enc "$target")")
  case $r in
    -*) tail -c "${r#-}" "$tmp/cyc.body" > "$tmp/rng.want" ;;
    *) a=${r%-*}; e=${r#*-}; tail -c +$((a + 1)) "$tmp/cyc.body" | head -c $((e - a + 1)) > "$tmp/rng.want" ;;
  esac
  if [ "$c" = 206 ] && cmp -s "$tmp/rng.part" "$tmp/rng.want"; then n=$((n + 1)); else problem "range $r: $c, $(wc -c < "$tmp/rng.part") bytes, not the object's"; fi
done
stop_d rng
echo "cyclone-d --writable: $n of 4 ranges (the second fragment from byte $b1) as the object's bytes"
rm -rf "$tmp/rng"

# 4. Hit evacuation.
ats_case hit fast PROXY_CONFIG_CACHE_HIT_EVACUATE_PERCENT=10
whole hit || problem "ATS, hit evacuation: /large/31: $(said hit)"
if [ "$(cat "$tmp/hit.again")" = 200 ] && [ "$(sha "$tmp/hit.body2")" = "$body_sha" ]; then
  echo "ATS, hit evacuation 10%: /large/31 read, then 8 objects cached past it; $(cat "$tmp/hit.ev") Docs evacuated; then 200 with only-if-cached"
else
  problem "ATS, hit evacuation 10%: /large/31 after the writes: $(cat "$tmp/hit.again") with only-if-cached, not served"
fi
cyc_case dhit fast --hit-evacuate-percent 10
whole dhit || problem "cyclone-d --hit-evacuate-percent 10: /large/31: $(said dhit)"
if [ "$(cat "$tmp/dhit.again")" = 200 ] && [ "$(sha "$tmp/dhit.body2")" = "$body_sha" ]; then
  echo "cyclone-d --hit-evacuate-percent 10: /large/31 read, then 8 stores past it; then served whole"
else
  problem "cyclone-d --hit-evacuate-percent 10: /large/31 after the stores: $(cat "$tmp/dhit.again")"
fi
alike hit dhit
# A read the client gives up: closed with an error (closed < 0), not
# forced, as openReadClose forces only reads closed with closed > 0.
ats_case hab abort PROXY_CONFIG_CACHE_HIT_EVACUATE_PERCENT=10
cyc_case dhab abort --hit-evacuate-percent 10
if [ "$(cat "$tmp/hab.rc")" != 0 ] && [ "$(cat "$tmp/dhab.rc")" != 0 ] && [ "$(cat "$tmp/hab.again")" = 504 ] && [ "$(cat "$tmp/hab.ev")" = 0 ] && [ "$(cat "$tmp/dhab.again")" = 404 ] && [ "$(cat "$tmp/dhab.ev")" = 0 ]; then
  echo "hit evacuation 10%, the read given up: /large/31 not evacuated, a miss after the writes, by ATS and cyclone-d"
else
  problem "hit evacuation, the read given up: ATS ($(said hab)) $(cat "$tmp/hab.ev") evacuated, then $(cat "$tmp/hab.again"); cyclone-d ($(said dhab)) $(cat "$tmp/dhab.ev"), then $(cat "$tmp/dhab.again")"
fi
ats_case lim fast PROXY_CONFIG_CACHE_HIT_EVACUATE_PERCENT=10 PROXY_CONFIG_CACHE_HIT_EVACUATE_SIZE_LIMIT=3000000
cyc_case dlim fast --hit-evacuate-percent 10 --hit-evacuate-size-limit 3000000
if [ "$(cat "$tmp/lim.again")" = 504 ] && [ "$(cat "$tmp/lim.ev")" = 0 ] && [ "$(cat "$tmp/dlim.again")" = 404 ] && [ "$(cat "$tmp/dlim.ev")" = 0 ]; then
  echo "hit evacuation with a size limit of 3000000 bytes: /large/31 ($(curl -s "$target" | wc -c) bytes) not evacuated, a miss after the writes, by ATS and cyclone-d"
else
  problem "hit evacuation with a size limit: ATS $(cat "$tmp/lim.ev") evacuated, then $(cat "$tmp/lim.again"); cyclone-d $(cat "$tmp/dlim.ev"), then $(cat "$tmp/dlim.again")"
fi
# A 416, a 304 and a 412 answered from the cache: ATS opens the read (the head
# and the earliest fragment read) before it looks at the conditionals or
# the range (build_response_from_cache: INTERNAL_CACHE_NOOP) and closes
# it unread, with closed > 0, so it forces the vector and the earliest
# fragment as for the read whole.
for c in "416 r416" "304 c304" "412 c412"; do
  set -- $c
  ats_case "h$1" "$2" PROXY_CONFIG_CACHE_HIT_EVACUATE_PERCENT=10
  cyc_case "d$1" "$2" --hit-evacuate-percent 10
  a="$(cat "$tmp/h$1.code"), $(cat "$tmp/h$1.ev") evacuated, $(cat "$tmp/h$1.held") held, $(cat "$tmp/h$1.fixed") refiled, then $(cat "$tmp/h$1.again" | sed 's/504/miss/; s/200/served/')"
  d="$(cat "$tmp/d$1.code"), $(cat "$tmp/d$1.ev") evacuated, $(cat "$tmp/d$1.held") held, $(cat "$tmp/d$1.fixed") refiled, then $(cat "$tmp/d$1.again" | sed 's/404/miss/; s/200/served/')"
  if [ -n "${RELEASE:-}" ]; then
    a="$(cat "$tmp/h$1.code"), then $(cat "$tmp/h$1.again" | sed 's/504/miss/; s/200/served/')"
    d="$(cat "$tmp/d$1.code"), then $(cat "$tmp/d$1.again" | sed 's/404/miss/; s/200/served/')"
  fi
  if [ "$(cat "$tmp/h$1.code")" = "$1" ] && [ "$a" = "$d" ]; then
    echo "hit evacuation 10%, /large/31 answered $a, by ATS and cyclone-d"
  else
    problem "hit evacuation, a $1 from the cache: ATS $a; cyclone-d $d"
  fi
done

echo "$problems problems"
