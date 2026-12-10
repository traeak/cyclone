#!/bin/sh
# Pinned objects in the space a write overwrites (check 24): ATS with
# proxy.config.cache.permit.pinning 1 evacuates them ahead of its writes
# (evac_range), and so does cyclone with --permit-pinning 1; with 0 both
# write over them.
#
# usage: tools/fixture/check-evacuate.sh WRAPPED_FIXTURE ATS_PREFIX
#
#  1. Two bases. ATS, pinning permitted and a cache.config pinning "keep"
#     URLs for a day and "brief" ones for a second, on copies of the
#     wrapped fixture, caches four small /keep/ objects (each body in its
#     vector Doc), /large/901?keep (seven fragments) and two /brief/
#     objects, then other objects, and stops; nothing pinned is evacuated
#     yet. "ahead": the pinned objects at the fixture's write position,
#     then a lap less 5 to 24 MB, so they lie ahead of the write position,
#     of the other phase. "start": first a wrap, so the pinned objects lie
#     at the stripe's start, of the current phase, then on to 5 to 24 MB
#     short of the stripe's end: the writes below cross it, and the pinned
#     objects are found past the end (the scan's current-phase rule, the
#     second evac_range), or after the wrap.
#  2. On each base, ATS on copies caches 12 objects of about 4 MB, which
#     pass the pinned ones: with pinning 1 it then serves them, the /keep/
#     objects, and no /brief/ one (their pins have expired); with pinning
#     0, no pinned one.
#  3. On each base, cyc-insert writes the same 12 responses on copies:
#     with --permit-pinning 1 and 0, ATS serves the pinned objects and the
#     12 as after its own writes with pinning 1 and 0, and every recorded
#     object as cyclone reads it after ATS's startup recovery. With 1,
#     cyclone writes as many Docs again as ATS's log shows it did
#     (evacuateDocDone), reads as many it does not (the expired pins), and
#     leaves the same valid pinned entries as ATS, but for where they are
#     (bucket, size, tag, head and pinned bits). Without
#     --permit-pinning, each object whose write would reach a pinned one
#     is refused.
#  4. On "ahead": cyclone-d --writable --permit-pinning 1 stores the 12
#     with PUTs and serves the /keep/ objects; ATS serves them after it
#     stops. Without the flag, a PUT that would reach a pinned object is a
#     409.
#  5. Negative control, on "ahead": CYCLONE_INSERT_FAULT=no_evacuate
#     (pinning permitted, nothing evacuated): ATS serves no /keep/ object.
#
# Ends with "N problems". KEEP=1 keeps the scratch directory.
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18110
dport=18111
origin_port=18081
origin=http://127.0.0.1:$origin_port
tmp=$(mktemp -d)
ts_pid=
d_pid=
origin_pid=
problems=0
cleanup() {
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

# The runroot start_ats uses, with the pinning rules; pinning itself is
# set per start (PROXY_CONFIG_CACHE_PERMIT_PINNING).
rr=$tmp/runroot
"$prefix/bin/traffic_layout" init --path "$rr" --copy-style soft --absolute >/dev/null 2>&1 || true
sed -i -e "s|^runtimedir:.*|runtimedir: $rr/var/run|" -e "s|^logdir:.*|logdir: $rr/var/log/trafficserver|" \
  -e "s|^cachedir:.*|cachedir: $rr/var/cache|" "$rr/runroot.yaml"
mkdir -p "$rr/var/run" "$rr/var/cache"
etc=$(sed -n 's/^sysconfdir: *//p' "$rr/runroot.yaml")
fetc=$(sed -n 's/^sysconfdir: *//p' "$fix/runroot/runroot.yaml")
sed "s/server_ports: .*/server_ports: \"$proxy_port\"/" "$fetc/records.yaml" > "$etc/records.yaml"
cp "$fetc/remap.config" "$etc/remap.config"
printf 'url_regex=.*keep.* pin-in-cache=1d\nurl_regex=.*brief.* pin-in-cache=1s\n' > "$etc/cache.config"
# Each write position ATS reaches (aggWriteDone), and its evacuations.
export PROXY_CONFIG_DIAGS_DEBUG_TAGS="dir_sync|cache_agg|cache_evac"

copybase() { # BASE DIR: a copy of a base
  mkdir -p "$2"
  cp --sparse=always "$tmp/$1/span0.db" "$2/span0.db"
}
get() { # PATH: through ATS
  curl -s -o /dev/null -w '%{http_code}' -H 'Host: origin.test' "http://127.0.0.1:$proxy_port$1"
}
keep="$origin/keep/1 $origin/keep/2 $origin/keep/3 $origin/keep/4 $origin/large/901?keep"
brief="$origin/brief/1 $origin/brief/2"
for u in $keep $brief; do echo "$u"; done > "$tmp/pinned"
# The 12 objects written past the pinned ones, as the origin answers.
: > "$tmp/fill"
set --
for n in $(seq 300 311); do
  curl -s -i "$origin/large/$n" > "$tmp/f$n"
  echo "$origin/large/$n" >> "$tmp/fill"
  set -- "$@" "$origin/large/$n" "$tmp/f$n"
done
awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" | cat - "$tmp/pinned" "$tmp/fill" > "$tmp/all"
# sha256 of each pinned and written object's body.
python3 -I - "$here" "$tmp/pinned" "$tmp/fill" > "$tmp/bodies" <<'PY'
import hashlib, sys
sys.path.insert(0, sys.argv[1])
import origin
for f in sys.argv[2:]:
    for u in open(f).read().split():
        path = "/" + u.split("/", 3)[3]
        print(u, hashlib.sha256(origin.body_for(path)).hexdigest(), sep="\t")
PY

# status NAME: "URL status" for the pinned objects and the 12, from
# NAME.got; a body other than the origin's counts as "wrong".
status() {
  python3 -I - "$tmp/bodies" "$tmp/$1.got" <<'PY'
import sys
want = dict(l.rstrip("\n").split("\t") for l in open(sys.argv[1]))
for l in open(sys.argv[2]):
    url, st, sha = l.rstrip("\n").split("\t")
    if url in want:
        print(url, st if st != "200" or sha == want[url] else "wrong")
PY
}
# expect NAME KEEP BRIEF FILL: each group served (200) or not (-).
expect() {
  status "$1" > "$tmp/$1.status"
  bad=$(awk -v k="$2" -v b="$3" -v f="$4" '
    { want = ($1 ~ /keep/) ? k : ($1 ~ /brief/) ? b : f
      got = ($2 == "200") ? "200" : "-"
      if (got != want) print $1 " " $2 " (want " want ")" }' "$tmp/$1.status")
  if [ -n "$bad" ]; then
    problem "$1: $(echo "$bad" | head -3 | tr '\n' ';')"
  else
    echo "$1: /keep/ $2, /brief/ $3, the 12 $4"
  fi
}

# write_pos DIR
write_pos() {
  "$bin/cyc-doc" stripe $(spans_of "$1") | sed -n 's/^write_pos *\([0-9]*\).*/\1/p'
}
# last_write LOG: the last write position ATS reached (aggWriteDone).
last_write() {
  sed -n 's/.*(cache_agg) Dir .*, Write: \([0-9]*\),.*/\1/p' "$1" | tail -1
}
wraps() { # LOG
  cat "$1" "$logdir/diags.log" 2> /dev/null | grep -c "wraps around" || true
}
stripe_end=$("$bin/cyc-doc" stripe $(spans_of "$fix/spans") | sed -n 's/^location *offset \([0-9]*\), length \([0-9]*\).*/\1 \2/p' | awk '{ print $1 + $2 }')
mb=1048576

# 1. base NAME ahead|start
base() {
  copy "$tmp/$1"
  p0=$(write_pos "$tmp/$1")
  export PROXY_CONFIG_CACHE_PERMIT_PINNING=1
  start_ats "$tmp/$1" "$tmp/$1.ts"
  n=400
  if [ "$2" = start ]; then
    while [ "$(wraps "$tmp/$1.ts")" = 0 ] && [ $n -lt 440 ]; do
      get "/large/$n" > /dev/null
      settle
      n=$((n + 1))
    done
  fi
  for u in /keep/1 /keep/2 /keep/3 /keep/4 "/large/901?keep" /brief/1 /brief/2; do
    [ "$(get "$u")" = 200 ] || problem "$1: $u not fetched"
  done
  settle
  while [ $n -lt 480 ]; do
    get "/large/$n" > /dev/null
    settle
    n=$((n + 1))
    wp=$(last_write "$tmp/$1.ts")
    if [ "$2" = ahead ]; then
      if [ "$(wraps "$tmp/$1.ts")" = 1 ] && [ "${wp:-0}" -lt "$p0" ] && [ "${wp:-0}" -ge $((p0 - 20 * mb)) ]; then break; fi
    elif [ "${wp:-0}" -ge $((stripe_end - 20 * mb)) ]; then
      break
    fi
  done
  nw=$(wraps "$tmp/$1.ts")
  stop_ats "$tmp/$1.ts"
  if grep -q "evac_range evacuating" "$tmp/$1.ts"; then problem "$1: ATS evacuated already"; fi
  wp=$(write_pos "$tmp/$1")
  pinned=$("$bin/cyc-doc" dir $(spans_of "$tmp/$1") --entries | grep -c ' pinned' || true)
  if [ "$2" = ahead ]; then
    left=$(((p0 - wp) / mb))
    if [ "$nw" != 1 ] || [ "$left" -lt 5 ] || [ "$left" -gt 24 ]; then
      problem "$1: write_pos $wp, $left MB short of the pinned objects at $p0, $nw wraps (want 5 to 24, 1)"
    fi
    echo "$1: $pinned pinned entries, $left MB past write_pos"
  else
    left=$(((stripe_end - wp) / mb))
    if [ "$nw" != 1 ] || [ "$left" -lt 5 ] || [ "$left" -gt 24 ]; then
      problem "$1: write_pos $wp, $left MB short of the stripe's end, $nw wraps (want 5 to 24, 1)"
    fi
    echo "$1: $pinned pinned entries at the stripe's start, write_pos $left MB short of its end"
  fi
}

# pinned_entries NAME: the valid pinned entries of NAME's copy, without
# where they are (row, offset, and the phase, which follows: a Doc ATS
# evacuates after a wrap cyclone may evacuate before it).
pinned_entries() {
  "$bin/cyc-doc" dir $(spans_of "$tmp/$1") --entries | awk '/ pinned/ && !/STALE/ { $3 = ""; $4 = ""; $8 = ""; print }' | sort
}

# cases BASE: ATS's writes and cyclone's on copies of BASE.
cases() {
  b=$1
  shift
  for p in 1 0; do
    copybase "$b" "$tmp/$b-ats$p"
    export PROXY_CONFIG_CACHE_PERMIT_PINNING=$p
    start_ats "$tmp/$b-ats$p" "$tmp/$b-ats$p.w.ts"
    for u in $(cat "$tmp/fill"); do get "/${u#*://*/}" > /dev/null; settle; done
    stop_ats "$tmp/$b-ats$p.w.ts"
    # Docs written again, and Docs read and not (evac_range reads one
    # block at a time).
    ev=$(grep -c "evacuateDocDone .*new_o" "$tmp/$b-ats$p.w.ts" || true)
    rd=$(grep -c "evac_range evacuating" "$tmp/$b-ats$p.w.ts" || true)
    echo "$ev evacuated, $((rd - ev)) expired" > "$tmp/$b-ats$p.evac"
    export PROXY_CONFIG_CACHE_PERMIT_PINNING=1
    ats "$tmp/$b-ats$p" "$b-ats$p"
    echo "$b, ATS with pinning $p: $(cat "$tmp/$b-ats$p.evac")"
  done
  expect "$b-ats1" 200 - 200
  expect "$b-ats0" - - 200

  for p in 1 0; do
    copybase "$b" "$tmp/$b-cyc$p"
    "$bin/cyc-insert" $(spans_of "$tmp/$b-cyc$p") --permit-pinning $p "$@" > "$tmp/$b-cyc$p.out" 2>&1 || problem "$b: cyc-insert --permit-pinning $p failed: $(tail -2 "$tmp/$b-cyc$p.out")"
    echo "$b, cyc-insert --permit-pinning $p: $(tail -1 "$tmp/$b-cyc$p.out" | cut -f2)"
    predict "$tmp/$b-cyc$p" "$b-cyc$p"
    ats "$tmp/$b-cyc$p" "$b-cyc$p"
    recovered "$b-cyc$p"
  done
  expect "$b-cyc1" 200 - 200
  expect "$b-cyc0" - - 200
  status "$b-ats1" > "$tmp/$b.a1"
  status "$b-cyc1" > "$tmp/$b.c1"
  cmp -s "$tmp/$b.a1" "$tmp/$b.c1" || problem "$b, pinning 1: ATS after its writes and after cyclone's differ: $(diff "$tmp/$b.a1" "$tmp/$b.c1" | head -3 | tr '\n' ';')"
  # The same Docs evacuated, and the two /brief/ pins expired.
  grep -q "pinned: $(cat "$tmp/$b-ats1.evac") (written over)" "$tmp/$b-cyc1.out" ||
    problem "$b: cyc-insert --permit-pinning 1 did not evacuate as ATS did ($(cat "$tmp/$b-ats1.evac")): $(tail -1 "$tmp/$b-cyc1.out" | cut -f2)"
  # The same entries for them, but where they are.
  pinned_entries "$b-ats1" > "$tmp/$b.ea"
  pinned_entries "$b-cyc1" > "$tmp/$b.ec"
  if cmp -s "$tmp/$b.ea" "$tmp/$b.ec"; then
    echo "$b: the same $(wc -l < "$tmp/$b.ea") valid pinned entries as ATS's, but for where they are"
  else
    problem "$b: valid pinned entries differ from ATS's: $(diff "$tmp/$b.ea" "$tmp/$b.ec" | grep '^[<>]' | head -3 | tr '\n' ';')"
  fi
  # On "start" the writes cross the stripe's end: Docs evacuated from the
  # start (phase 1 now) and before the wrap (phase 0), in both.
  if [ "$b" = start ]; then
    for n in "$b-ats1" "$b-cyc1"; do
      ph=$("$bin/cyc-doc" dir $(spans_of "$tmp/$n") --entries | awk '/ pinned/ && !/STALE/ { print $8 }' | sort -u | tr -d '\n')
      [ "$ph" = 01 ] || problem "$n: valid pinned entries of phases '$ph', not both"
    done
  fi
}

base ahead ahead
base start start
# A second past the /brief/ pins at least.
sleep 1
cases ahead "$@"
cases start "$@"

copybase ahead "$tmp/unk"
if "$bin/cyc-insert" $(spans_of "$tmp/unk") "$@" > "$tmp/unk.out" 2>&1; then
  problem "cyc-insert without --permit-pinning wrote over pinned objects"
elif ! grep -q "refused: a pinned object" "$tmp/unk.out"; then
  problem "cyc-insert without --permit-pinning: $(tail -1 "$tmp/unk.out")"
fi
echo "cyc-insert without --permit-pinning: $(grep -c 'refused: a pinned object' "$tmp/unk.out") of 12 refused"

# 4. cyclone-d.
start_d() { # DIR LOG [ARGS]
  "$bin/cyclone-d" $(spans_of "$1") --writable --listen "127.0.0.1:$dport" ${3:-} > "$2" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -2 "$2")"
}
stop_d() {
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d: exit status $?"
  d_pid=
}
put() { # URL FILE: the status
  curl -s -o "$tmp/put.json" -w '%{http_code}' -X PUT --data-binary @"$2" "http://127.0.0.1:$dport/v1/object?url=$1"
}
copybase ahead "$tmp/d1"
start_d "$tmp/d1" "$tmp/d1.log" "--permit-pinning 1"
for u in $(cat "$tmp/fill"); do
  c=$(put "$u" "$tmp/f${u##*/}")
  [ "$c" = 201 ] || [ "$c" = 200 ] || problem "cyclone-d --permit-pinning 1: PUT $u: $c $(cat "$tmp/put.json")"
done
for u in $keep; do
  c=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/object?url=$(echo "$u" | sed 's/?/%3F/')")
  [ "$c" = 200 ] || problem "cyclone-d --permit-pinning 1: $u not served after the stores ($c)"
done
stop_d
ats "$tmp/d1" d1
expect d1 200 - 200
copybase ahead "$tmp/d"
start_d "$tmp/d" "$tmp/d.log"
codes=
for u in $(cat "$tmp/fill"); do codes="$codes $(put "$u" "$tmp/f${u##*/}")"; done
stop_d
case $codes in
  *409*) echo "cyclone-d without --permit-pinning: PUTs$codes" ;;
  *) problem "cyclone-d without --permit-pinning: no PUT refused:$codes" ;;
esac
grep -q "permit-pinning" "$tmp/put.json" || problem "cyclone-d without --permit-pinning: $(cat "$tmp/put.json")"

# 5. Negative control.
copybase ahead "$tmp/ctl"
CYCLONE_INSERT_FAULT=no_evacuate "$bin/cyc-insert" $(spans_of "$tmp/ctl") --permit-pinning 1 "$@" > "$tmp/ctl.out" 2>&1 || problem "control: cyc-insert failed"
ats "$tmp/ctl" ctl
status ctl > "$tmp/ctl.status"
if grep -q "keep.* 200$" "$tmp/ctl.status"; then
  problem "control: with nothing evacuated, ATS still serves $(grep -c 'keep.* 200$' "$tmp/ctl.status") /keep/ objects"
else
  echo "control: nothing evacuated, ATS serves no /keep/ object"
fi

echo "$problems problems"
