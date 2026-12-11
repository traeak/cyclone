#!/bin/sh
# cyclone-d --writable stopped without its shutdown sync, at fixed points,
# on copies of the wrapped fixture (check 18). After each crash, ATS and a
# restarted cyclone-d must agree on what the cache holds.
#
# usage: tools/fixture/check-crash.sh WRAPPED_FIXTURE ATS_PREFIX
#
# The crashes (objects of about 3 MB):
#  1. after ten stores, before any sync (SIGKILL): none of them survives.
#  2. after a periodic sync and five more stores (SIGKILL): the five
#     stored before the sync survive, the five after do not.
#  3. inside a periodic sync, after the copy's header and entries and
#     before its footer (fault crash_in_sync): the half-written copy is not
#     used, and none of the five stored survives.
#  4. five stores, then a periodic sync held after taking its copy of the
#     directory (CYCLONE_SYNC_PAUSE) while five more stores go through,
#     then the sync written, then SIGKILL: stores do not wait for a
#     directory write, and the copy is what it was when taken: the five
#     before survive, the five during it do not.
#  5. the same, killed while the sync is still held: stores carrying the
#     raised sync_serial lie past a directory on disk that has the old one
#     (recovery's "sync started between writes" case); none survives.
#  6. a sync before every buffer write (fault sync_before_write, the sync
#     a store makes before a lap; one copy written between a buffer's
#     Docs and the next's), then SIGKILL after ten stores: the nine stored
#     before the last one's first buffer survive, the tenth does not.
#  Negative control for 4: with the sync writing the live directory
#  (fault sync_live_directory), the five stored during it survive.
#
# For each: cyclone predicts the range ATS's recovery logs and reads with
# --recover what ATS serves (`predict`/`recovered`, ats-lib.sh); ATS serves
# exactly the stored objects that must survive; and cyclone-d --writable,
# started on another copy of the crashed span (it runs the same recovery),
# serves exactly what ATS served. Negative control: after crash 1, cyclone
# reading without --recover serves recorded objects ATS's recovery dropped.
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
origin=http://127.0.0.1:18081
origin_port=18081
proxy_port=18095
dport=18096
tmp=$(mktemp -d)
ts_pid=
d_pid=
origin_pid=
cleanup() {
  [ -n "$ts_pid" ] && kill "$ts_pid" 2>/dev/null || true
  [ -n "$d_pid" ] && kill "$d_pid" 2>/dev/null || true
  [ -n "$origin_pid" ] && kill "$origin_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
problems=0
. "$here/ats-lib.sh"
# ATS is stopped once its shutdown sync is done (see stop_ats).
quick_stop=1

start_d() { # DIR LOG [OPTIONS...]
  dir=$1 log=$2
  shift 2
  "$bin/cyclone-d" $(spans_of "$dir") --writable --listen "127.0.0.1:$dport" "$@" > "$log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -3 "$log")"
}
kill_d() {
  kill -KILL "$d_pid" 2>/dev/null || true
  wait "$d_pid" 2>/dev/null || true
  d_pid=
}
enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/&/%26/g'; }
put() { # FROM TO: stores /put/FROM..TO, each must answer 201
  for n in $(seq "$1" "$2"); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/r$n" \
      "http://127.0.0.1:$dport/v1/object?url=$(enc "$origin/put/$n")" || echo 000)
    [ "$code" = 201 ] || problem "PUT /put/$n: $code"
  done
}
# served_by_d DIR NAME: cyclone-d --writable on DIR, as ATS's fetch writes
# it: url, status, sha of the body.
served_by_d() {
  start_d "$1" "$tmp/$2.d.log" --sync-interval 0
  # Every URL over one connection: status 200 and the body's sha256, or
  # 504 and "-".
  python3 -I - "$dport" "$tmp/all" > "$tmp/$2.dgot" <<'PY'
import hashlib, http.client, sys, urllib.parse
c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=60)
for u in open(sys.argv[2]).read().split():
    c.request("GET", "/v1/body?url=" + urllib.parse.quote(u, safe=""))
    r = c.getresponse()
    body = r.read()
    if r.status == 200:
        print(u, 200, hashlib.sha256(body).hexdigest(), sep="\t")
    else:
        print(u, 504, "-", sep="\t")
PY
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "$2: restarted cyclone-d exited with an error"
  d_pid=
}
# judge DIR NAME SURVIVE: after a crash of cyclone-d on DIR, the checks
# above; SURVIVE lists the stored objects that must survive.
judge() {
  copy "$tmp/again"
  cp --sparse=always "$1/span0.db" "$tmp/again/span0.db"
  predict "$1" "$2"
  ats "$1" "$2"
  recovered "$2"
  out=$(python3 -I - "$tmp/new" "$3" "$tmp/$2.got" <<'PY'
import sys
sha = dict(l.rstrip("\n").split("\t") for l in open(sys.argv[1]))
survive = set(open(sys.argv[2]).read().split())
got = {u: (s, h) for u, s, h in (l.rstrip("\n").split("\t") for l in open(sys.argv[3]))}
bad = [u for u in sha if (got.get(u, ("-", "-")) == ("200", sha[u])) != (u in survive)]
if bad:
    print(f"{len(bad)} stored objects not as expected, first {bad[0]}: {got.get(bad[0])}")
PY
)
  if [ -n "$out" ]; then problem "$2: $out"; else echo "$2: ATS serves the $(wc -l < "$3") stored objects that must survive, and no other"; fi
  served_by_d "$tmp/again" "$2"
  out=$(same "$tmp/$2.dgot" "$tmp/$2.got")
  if [ -n "$out" ]; then problem "$2: restarted cyclone-d and ATS differ: $out"; else echo "$2: cyclone-d restarted on the crashed span serves the same $(awk -F'\t' '$2 == 200' "$tmp/$2.got" | wc -l) as ATS"; fi
  rm -rf "$tmp/again"
}

awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" > "$tmp/recorded"
: > "$tmp/new"
for n in $(seq 1 10); do
  len=$((3000000 + n * 13))
  head -c "$len" /dev/urandom > "$tmp/r$n.body"
  { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$len"; cat "$tmp/r$n.body"; } > "$tmp/r$n"
  printf '%s/put/%s\t%s\n' "$origin" "$n" "$(sha256sum < "$tmp/r$n.body" | cut -d' ' -f1)" >> "$tmp/new"
done
cut -f1 "$tmp/new" > "$tmp/new.urls"
cat "$tmp/recorded" "$tmp/new.urls" > "$tmp/all"

python3 "$here/origin.py" $origin_port > /dev/null 2>&1 &
origin_pid=$!
for _ in $(seq 100); do
  curl -s -o /dev/null "http://127.0.0.1:$origin_port/" && break
  sleep 0.02
done
kill -0 "$origin_pid" 2>/dev/null || problem "the test origin did not start (is port $origin_port in use?)"

# 1. Ten stores, no sync, SIGKILL.
copy "$tmp/c1"
start_d "$tmp/c1" "$tmp/c1.log" --sync-interval 0
put 1 10
kill_d
w read "$bin" "$(spans_of "$tmp/c1")" "$tmp/all" > "$tmp/c1.norec"
: > "$tmp/c1.survive"
judge "$tmp/c1" crash-unsynced "$tmp/c1.survive"
if [ -z "$(same "$tmp/c1.norec" "$tmp/crash-unsynced.got")" ]; then
  problem "control: without --recover cyclone serves what ATS serves after the crash; the check shows nothing"
else
  echo "control: without --recover, cyclone serves objects ATS's recovery dropped"
fi
rm -rf "$tmp/c1"

# 2. Five stores, a periodic sync, five more, SIGKILL.
copy "$tmp/c2"
start_d "$tmp/c2" "$tmp/c2.log" --sync-interval 3
put 1 5
for _ in $(seq 100); do
  grep -q "periodic sync: 1 directory" "$tmp/c2.log" && break
  sleep 0.1
done
grep -q "periodic sync: 1 directory" "$tmp/c2.log" || problem "no periodic sync logged: $(tail -2 "$tmp/c2.log")"
put 6 10
kill_d
n=$(grep -c "periodic sync" "$tmp/c2.log" || true)
[ "$n" = 1 ] || problem "periodic syncs: $n, not 1; the five after it may have been synced"
head -5 "$tmp/new.urls" > "$tmp/c2.survive"
judge "$tmp/c2" crash-after-sync "$tmp/c2.survive"
rm -rf "$tmp/c2"

# 3. Five stores, then the process ends inside the periodic sync.
copy "$tmp/c3"
CYCLONE_INSERT_FAULT=crash_in_sync start_d "$tmp/c3" "$tmp/c3.log" --sync-interval 1
put 1 5
for _ in $(seq 100); do
  kill -0 "$d_pid" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$d_pid" 2>/dev/null; then problem "crash_in_sync: cyclone-d did not end"; fi
wait "$d_pid" 2>/dev/null || true
d_pid=
grep -q "ending before the footer" "$tmp/c3.log" || problem "crash_in_sync: not in a sync: $(tail -2 "$tmp/c3.log")"
: > "$tmp/c3.survive"
judge "$tmp/c3" crash-in-sync "$tmp/c3.survive"
rm -rf "$tmp/c3"

# held NAME KILL [FAULT]: five stores, a periodic sync held after taking
# its copy (CYCLONE_SYNC_PAUSE) while five more go through, then SIGKILL:
# KILL "after" the sync is written, or "held" while it is not.
held() {
  copy "$tmp/$1"
  : > "$tmp/shold"
  CYCLONE_SYNC_PAUSE="$tmp/shold" CYCLONE_INSERT_FAULT="${3:-none}" start_d "$tmp/$1" "$tmp/$1.log" --sync-interval 3
  put 1 5
  for _ in $(seq 100); do
    grep -q "directory write paused" "$tmp/$1.log" && break
    sleep 0.1
  done
  grep -q "directory write paused" "$tmp/$1.log" || problem "$1: the sync did not pause: $(tail -2 "$tmp/$1.log")"
  for n in $(seq 6 10); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X PUT --data-binary @"$tmp/r$n" \
      "http://127.0.0.1:$dport/v1/object?url=$(enc "$origin/put/$n")" || echo 000)
    [ "$code" = 201 ] || problem "$1: PUT /put/$n while the sync was held: $code"
  done
  if grep -q "directory write resumed" "$tmp/$1.log"; then problem "$1: the sync was not held through the stores"; fi
  if [ "$2" = after ]; then
    rm -f "$tmp/shold"
    for _ in $(seq 100); do
      grep -q "periodic sync: 1 directory" "$tmp/$1.log" && break
      sleep 0.05
    done
  fi
  kill_d
  rm -f "$tmp/shold"
  n=$(grep -c "periodic sync: 1 directory" "$tmp/$1.log" || true)
  want=1
  [ "$2" = after ] || want=0
  [ "$n" = "$want" ] || problem "$1: periodic syncs written: $n, not $want"
}

# 4. Stores while a periodic sync writes its copy.
held c4 after
echo "sync-held: five stores went through while the directory write was held"
head -5 "$tmp/new.urls" > "$tmp/c4.survive"
judge "$tmp/c4" sync-held "$tmp/c4.survive"
rm -rf "$tmp/c4"

# 5. Killed while the sync is held.
held c5 held
: > "$tmp/c5.survive"
judge "$tmp/c5" killed-in-held-sync "$tmp/c5.survive"
rm -rf "$tmp/c5"

# 6. A sync before every buffer write, ten stores, SIGKILL.
copy "$tmp/c7"
CYCLONE_INSERT_FAULT=sync_before_write start_d "$tmp/c7" "$tmp/c7.log" --sync-interval 0
put 1 10
kill_d
head -9 "$tmp/new.urls" > "$tmp/c7.survive"
judge "$tmp/c7" crash-synced-before-writes "$tmp/c7.survive"
rm -rf "$tmp/c7"

# Negative control for 4.
held c6 after sync_live_directory
predict "$tmp/c6" sync-live
ats "$tmp/c6" sync-live
n=$(python3 -I -c '
import sys
sha = dict(l.rstrip("\n").split("\t") for l in open(sys.argv[1]))
got = {u: (s, h) for u, s, h in (l.rstrip("\n").split("\t") for l in open(sys.argv[2]))}
print(sum(1 for u in list(sha)[5:10] if got.get(u) == ("200", sha[u])))
' "$tmp/new" "$tmp/sync-live.got")
if [ "$n" = 0 ]; then
  problem "control: with the sync writing the live directory, ATS serves none of the five stored during it; case 4 shows nothing"
else
  echo "control: with the sync writing the live directory (fault sync_live_directory), ATS serves $n of the five stored during it"
fi
rm -rf "$tmp/c6"

echo "$problems problems"
[ "$problems" = 0 ]
