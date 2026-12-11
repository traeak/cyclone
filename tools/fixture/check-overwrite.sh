#!/bin/sh
# A reader of cyclone-d --writable whose fragment is overwritten while it
# reads (check 19). No ATS: the writer racing a reader is cyclone's own.
#
# usage: tools/fixture/check-overwrite.sh WRAPPED_FIXTURE
#
# A reader with a writer reads as ATS's does (object.zig, BodyReader): the
# earliest fragment whole before it answers, each later fragment's entry
# looked up again when it gets there and its Doc read whole, each read
# checked after it (dir.stillValid, and the Doc's magic, key and length).
#
# On a copy of the wrapped fixture, cyclone-d picks the recorded object
# whose second data fragment starts nearest ahead of write_pos. A GET of
# its body pauses (CYCLONE_READ_FAULT=pause) after that fragment's entry is
# looked up and before its Doc is read; stores then go on until write_pos
# is past the fragment, and the read resumes: the connection is closed
# with the body cut short, and every byte sent is the recorded body's
# (read from the untouched fixture). A fresh GET is then a miss, and the
# stored objects read back as stored. (The reader holds the earliest
# fragment, so the writer evacuated the fragment ahead of the stores,
# but the reader had its old entry already, as an ATS read in flight.)
#
# Negative control: the same with the checks after reading skipped
# (CYCLONE_READ_FAULT=unchecked) sends bytes other than the recorded
# body's.
#
# Then during the write: the read paused again, a store over the fragment
# held after its buffer is written and before write_pos moves past it
# (CYCLONE_WRITE_PAUSE), and the read resumed while it is held, with the
# Doc's own check skipped (unverified). Only agg_pos, moved before the
# write ("set write limit"), tells the reader: it is cut short with only
# the recorded body's bytes sent. Negative control: with agg_pos not moved
# first (CYCLONE_INSERT_FAULT=no_write_limit), other bytes are sent.
#
# Then the earliest fragment, read before the answer (pause@earliest):
# the object whose first data fragment starts nearest ahead of write_pos,
# its read paused there while stores pass the fragment: a miss (404), no
# body sent, as ATS's open read misses. Negative control (unchecked):
# answered 200 with other bytes.
#
# Then a body held in its head Doc: one larger than openHead reads whole
# (64 KB), whose body is read from the span as it is sent. The fixture has
# none, so the check stores one (500000 bytes, one fragment) at write_pos,
# pauses a GET of it before its body is read, and stores a whole lap until
# write_pos has wrapped past it. Cut short, only its own bytes sent, then
# a miss; the same negative control (unchecked) sends other bytes.
#
# Then the checks before the body: a request for the recorded object
# whose head Doc starts nearest ahead of write_pos paused (KIND@POINT) at
# each re-check, while stores pass its head Doc, then resumed:
#   probe      a lookup, after its Doc headers are read and before they
#              are checked again (Cache.probe): reported stale, not a
#              hit;
#   head       a GET, after the probe and before the head fragment is
#              read (openHead): a miss, though what it read is the
#              writer's bytes;
#   head_read  an object report, after the head fragment is read and
#              before it is checked again: not found. (A GET would miss
#              anyway: the object's data fragments, written before its
#              head, are overwritten too.)
# Negative controls: the same with that check skipped (unchecked@POINT):
# a hit, anything but a miss, found.
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
origin=http://127.0.0.1:18081
dport=18097
tmp=$(mktemp -d)
d_pid=
get_pid=
cleanup() {
  [ -n "$get_pid" ] && kill "$get_pid" 2>/dev/null || true
  [ -n "$d_pid" ] && kill "$d_pid" 2>/dev/null || true
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
problems=0
. "$here/ats-lib.sh"

enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/&/%26/g'; }
api() { curl -s "http://127.0.0.1:$dport$1"; }
write_pos() { api /v1/stripes | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[0]["header"]["write_pos"])'; }

for n in $(seq 1 30); do
  len=$((3000000 + n * 17))
  head -c "$len" /dev/urandom > "$tmp/r$n.body"
  { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$len"; cat "$tmp/r$n.body"; } > "$tmp/r$n"
done
head -c 500000 /dev/urandom > "$tmp/hsrc.body"
{ printf 'HTTP/1.1 200 OK\r\nContent-Length: 500000\r\nCache-Control: max-age=86400\r\n\r\n'; cat "$tmp/hsrc.body"; } > "$tmp/hsrc"
head -c 3500000 /dev/urandom > "$tmp/big.body"
{ printf 'HTTP/1.1 200 OK\r\nContent-Length: 3500000\r\nCache-Control: max-age=86400\r\n\r\n'; cat "$tmp/big.body"; } > "$tmp/big"
awk -F'\t' 'NR > 1 { print $1 "\t" $4 }' "$fix/manifest.tsv" > "$tmp/recorded.sha"

hdr() { api /v1/stripes | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[0]["header"][sys.argv[1]])' "$1"; }

# start NAME [VAR=VALUE...]: cyclone-d on a fresh copy of the fixture,
# with these test hooks in its environment.
start() {
  name=$1
  shift
  copy "$tmp/$name"
  env "$@" "$bin/cyclone-d" $(spans_of "$tmp/$name") --writable --sync-interval 0 \
    --listen "127.0.0.1:$dport" > "$tmp/$name.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    api /v1/stripes > /dev/null 2>&1 && return 0
    sleep 0.1
  done
  problem "$name: cyclone-d did not start: $(tail -2 "$tmp/$name.log")"
}
# nearest frag|frag1|head WP: of the recorded objects, the one whose first
# data fragment (frag: an object read whole, with one), second (frag1) or
# head Doc starts nearest at or after WP, as "FROM TO URL SHA"; every
# object asked for over one connection.
nearest() {
  python3 -I - "$dport" "$tmp/recorded.sha" "$1" "$2" <<'PY'
import http.client, json, sys, urllib.parse
port, recorded, mode, wp = int(sys.argv[1]), sys.argv[2], sys.argv[3], int(sys.argv[4])
c = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
found = []
for line in open(recorded):
    u, sha = line.rstrip("\n").split("\t")
    c.request("GET", "/v1/object?url=" + urllib.parse.quote(u, safe=""))
    d = json.loads(c.getresponse().read())
    if mode in ("frag", "frag1"):
        i = 0 if mode == "frag" else 1
        f = [x for x in d.get("fragments") or [] if not x.get("in_head") and x.get("offset") is not None]
        if d.get("found") and d.get("covered") == d.get("object_size") and len(f) > i:
            found.append((f[i]["offset"], f[i]["offset"] + f[i]["data_len"] + 72, u, sha))
    elif d.get("found") and d.get("head"):
        found.append((d["head_offset"], d["head_offset"] + d["head"]["len"], u, sha))
ahead = sorted(x for x in found if x[0] >= wp)
if ahead:
    print(*ahead[0], sep="\t")
PY
}
# pick NAME [frag|frag1]: the recorded object served whose second (or,
# with frag, first) data fragment starts nearest ahead of write_pos (the
# object reports read no body), into $tmp/NAME.target as FROM TO URL SHA;
# and sets those.
pick() {
  wp=$(write_pos)
  nearest "${2:-frag1}" "$wp" > "$tmp/$1.target"
  if [ ! -s "$tmp/$1.target" ]; then
    problem "$1: no recorded object ahead of write_pos $wp"
    return 1
  fi
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/$1.target"
}
# pick_head NAME: the recorded object served whose head Doc starts nearest
# ahead of write_pos, into $tmp/NAME.target as FROM TO URL SHA; and sets
# those.
pick_head() {
  wp=$(write_pos)
  nearest head "$wp" > "$tmp/$1.target"
  if [ ! -s "$tmp/$1.target" ]; then
    problem "$1: no recorded head Doc ahead of write_pos $wp"
    return 1
  fi
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/$1.target"
}
# again KIND POINT ENDPOINT NAME: cyclone-d paused at POINT (KIND pause or
# unchecked); a request to /v1/ENDPOINT for pick_head's target, paused
# there while stores pass its head Doc, then resumed: the answer in
# $tmp/NAME.out, its status in $tmp/NAME.code.
again() {
  rm -f "$tmp/hold"
  start "$4" CYCLONE_READ_FAULT="$1@$2:$tmp/hold"
  pick_head "$4" || return 0
  : > "$tmp/hold"
  curl -s -o "$tmp/$4.out" -w '%{http_code}' "http://127.0.0.1:$dport/v1/$3?url=$(enc "$url")" > "$tmp/$4.code" 2>/dev/null &
  get_pid=$!
  for _ in $(seq 100); do
    grep -q "read paused at $2" "$tmp/$4.log" && break
    sleep 0.1
  done
  grep -q "read paused at $2" "$tmp/$4.log" || problem "$4: the request did not pause at $2: $(tail -2 "$tmp/$4.log")"
  stored=0
  for n in $(seq 1 30); do
    put "$n"
    stored=$n
    now=$(write_pos)
    [ "$now" -ge "$to" ] && break
  done
  [ "$now" -ge "$to" ] || problem "$4: $stored stores did not pass the head Doc ($from to $to; write_pos $now)"
  rm -f "$tmp/hold"
  got "$4"
  echo "$stored" > "$tmp/$4.stored"
}
# field FILE NAME: a top-level field of a JSON answer.
field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$1" "$2" 2>/dev/null || echo unreadable; }

# get NAME: GET the target's body in the background, until its read pauses.
get() {
  curl -s -o "$tmp/$1.body" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$url")" > "$tmp/$1.code" 2>/dev/null &
  get_pid=$!
  for _ in $(seq 100); do
    grep -q "read paused" "$tmp/$1.log" && break
    sleep 0.1
  done
  grep -q "read paused" "$tmp/$1.log" || problem "$1: the read did not pause: $(tail -2 "$tmp/$1.log")"
}
# got NAME: the GET's end, its curl exit status into $tmp/NAME.rc.
got() {
  if wait "$get_pid"; then echo 0 > "$tmp/$1.rc"; else echo $? > "$tmp/$1.rc"; fi
  get_pid=
}
put() { # N: stores /over/N (body r1 to r30, again from r1 past 30), which must answer 201
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/r$((($1 - 1) % 30 + 1))" \
    "http://127.0.0.1:$dport/v1/object?url=$(enc "$origin/over/$1")" || echo 000)
  [ "$code" = 201 ] || problem "PUT /over/$1: $code"
}
stop() {
  kill -TERM "$d_pid"
  wait "$d_pid" || true
  d_pid=
}

# race FAULT NAME [frag|frag1]: the read paused, then stores until
# write_pos is past the fragment, then the read resumed.
race() {
  : > "$tmp/hold"
  start "$2" CYCLONE_READ_FAULT="$1:$tmp/hold"
  pick "$2" "${3:-frag1}" || return 0
  get "$2"
  stored=0
  for n in $(seq 1 30); do
    put "$n"
    stored=$n
    now=$(write_pos)
    [ "$now" -ge "$to" ] && break
  done
  [ "$now" -ge "$to" ] || problem "$2: $stored stores did not reach the fragment ($from to $to; write_pos $now)"
  rm -f "$tmp/hold"
  got "$2"
  echo "$stored" > "$tmp/$2.stored"
}

# mid INSERT_FAULT NAME: the read paused; stores up to just before the
# fragment; then a store whose buffer covers the fragment's start, held
# after its write and before write_pos moves (CYCLONE_WRITE_PAUSE); the
# read resumed while it is held. Only "set write limit" (agg_pos moved
# before the write) tells the reader.
mid() {
  : > "$tmp/hold"
  start "$2" CYCLONE_READ_FAULT="pause+unverified:$tmp/hold" CYCLONE_WRITE_PAUSE="$tmp/whold" CYCLONE_INSERT_FAULT="$1"
  pick "$2" || return 0
  get "$2"
  # Stores of 3 MB while they cannot reach the fragment, then one of
  # 3.5 MB (one buffer) that must.
  n=0
  while [ $((from - $(write_pos))) -ge 3100000 ] && [ "$n" -lt 25 ]; do
    n=$((n + 1))
    put "$n"
  done
  wp=$(write_pos)
  [ "$wp" -le "$from" ] && [ $((from - wp)) -lt 3100000 ] || problem "$2: write_pos $wp is not within a store before the fragment at $from"
  : > "$tmp/whold"
  curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/big" \
    "http://127.0.0.1:$dport/v1/object?url=$(enc "$origin/over/big")" > "$tmp/$2.bigput" &
  big=$!
  for _ in $(seq 100); do
    grep -q "write paused" "$tmp/$2.log" && break
    sleep 0.1
  done
  grep -q "write paused" "$tmp/$2.log" || problem "$2: the store did not pause: $(tail -2 "$tmp/$2.log")"
  # Held: the buffer is on the device, write_pos not yet past it.
  echo "$(write_pos) $(hdr agg_pos)" > "$tmp/$2.held"
  rm -f "$tmp/hold"
  got "$2"
  rm -f "$tmp/whold"
  wait "$big" || true
  [ "$(cat "$tmp/$2.bigput")" = 201 ] || problem "$2: the held store answered $(cat "$tmp/$2.bigput")"
}
got_sha() { sha256sum < "$1" | cut -d' ' -f1; }
# against FILE NAME [ORIG]: how the bytes received in FILE compare with
# the recorded body of the target, read from the untouched fixture (or
# ORIG): "same N" when they are its first N bytes, else "other N" (N bytes
# received).
against() {
  [ -f "$1" ] || : > "$1"
  if [ -n "${3:-}" ]; then
    cp "$3" "$tmp/$2.orig"
  else
    "$bin/cyc-doc" object --span "$fix/spans/span0.db" "$url" --body > "$tmp/$2.orig"
  fi
  python3 -I -c '
import sys
got, orig = (open(p, "rb").read() for p in sys.argv[1:])
print("same" if orig.startswith(got) else "other", len(got))
' "$1" "$tmp/$2.orig"
}

# head FAULT NAME: /over/head stored, its read paused, then stores until
# write_pos has wrapped and passed it, then the read resumed.
head_race() {
  : > "$tmp/hold"
  start "$2" CYCLONE_READ_FAULT="$1:$tmp/hold"
  url=$origin/over/head
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/hsrc" \
    "http://127.0.0.1:$dport/v1/object?url=$(enc "$url")" || echo 000)
  [ "$code" = 201 ] || { problem "$2: PUT /over/head: $code"; return 0; }
  api "/v1/object?url=$(enc "$url")" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
f = d.get("fragments") or []
if len(f) == 1 and f[0].get("in_head") and f[0].get("data_len") == 500000:
    print(f[0]["offset"], f[0]["offset"] + d["head"]["len"], sep="\t")
' > "$tmp/$2.target"
  if [ ! -s "$tmp/$2.target" ]; then
    problem "$2: /over/head was not stored as one fragment in its head Doc"
    return 0
  fi
  IFS="$(printf '\t')" read -r from to < "$tmp/$2.target"
  get "$2"
  stored=0
  wrapped=
  prev=$(write_pos)
  for n in $(seq 1 60); do
    put "$n"
    stored=$n
    now=$(write_pos)
    [ "$now" -lt "$prev" ] && wrapped=1
    prev=$now
    if [ -n "$wrapped" ] && [ "$now" -ge "$to" ]; then break; fi
  done
  [ -n "$wrapped" ] && [ "$now" -ge "$to" ] || problem "$2: $stored stores did not wrap past the head Doc ($from to $to; write_pos $now)"
  rm -f "$tmp/hold"
  got "$2"
  echo "$stored" > "$tmp/$2.stored"
}

# The race, checked.
race pause race
if [ -s "$tmp/race.target" ]; then
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/race.target"
  code=$(cat "$tmp/race.code" 2>/dev/null || true)
  rc=$(cat "$tmp/race.rc")
  set -- $(against "$tmp/race.body" race)
  if [ "$1" != same ]; then
    problem "race: ${url##*/}: $2 bytes received, not the recorded body's (status $code, curl exit $rc)"
  elif [ "$rc" = 0 ]; then
    problem "race: ${url##*/} served whole with its recorded body; the stores did not reach it (the check shows nothing)"
  else
    echo "race: ${url##*/} (fragment at $from), overwritten by $(cat "$tmp/race.stored") stores while its read was paused: cut short (curl exit $rc), $2 body bytes, all the recorded body's"
  fi
  grep -q "connection closed: FragmentChanged" "$tmp/race.log" || problem "race: cyclone-d did not log FragmentChanged: $(grep 'connection closed' "$tmp/race.log" | head -1)"
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$url")" || echo 000)
  [ "$code" = 404 ] || problem "race: a fresh GET of ${url##*/} after the overwrite: $code, not a miss (404)"
  bad=0
  for n in $(seq 1 "$(cat "$tmp/race.stored")"); do
    curl -s -o "$tmp/back" "http://127.0.0.1:$dport/v1/body?url=$(enc "$origin/over/$n")" || true
    [ "$(got_sha "$tmp/back")" = "$(got_sha "$tmp/r$n.body")" ] || bad=$((bad + 1))
  done
  if [ "$bad" = 0 ]; then echo "race: then a miss for ${url##*/}, and the $(cat "$tmp/race.stored") stored objects read back as stored"; else problem "race: $bad stored objects not read back as stored"; fi
fi
stop
rm -rf "$tmp/race"

# Negative control: the check after reading skipped.
race unchecked control
if [ -s "$tmp/control.target" ]; then
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/control.target"
  code=$(cat "$tmp/control.code" 2>/dev/null || true)
  set -- $(against "$tmp/control.body" control)
  if [ "$1" = other ]; then
    echo "control: without the check after reading, ${url##*/} is sent with other bytes than the recorded body's ($2 bytes, status $code, curl exit $(cat "$tmp/control.rc"))"
  else
    problem "control: without the check after reading, ${url##*/} was sent only with the recorded body's bytes ($2, status $code, curl exit $(cat "$tmp/control.rc")); the check shows nothing"
  fi
fi
stop
rm -rf "$tmp/control"

# The earliest fragment, read before the answer: a miss; without the
# checks after reading, other bytes.
race pause@earliest early frag
if [ -s "$tmp/early.target" ]; then
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/early.target"
  code=$(cat "$tmp/early.code" 2>/dev/null || true)
  set -- $(against "$tmp/early.body" early)
  if [ "$code" = 404 ] && ! grep -q '"found"' "$tmp/early.body" 2>/dev/null; then
    problem "early: ${url##*/}: a 404 without the object report"
  elif [ "$code" = 404 ]; then
    echo "early: ${url##*/} (earliest fragment at $from), overwritten by $(cat "$tmp/early.stored") stores while its open read was paused: a miss (404), no body sent"
  else
    problem "early: ${url##*/}: status $code, $1 $2 bytes, not a miss"
  fi
fi
stop
rm -rf "$tmp/early"
race unchecked@earliest early-control frag
if [ -s "$tmp/early-control.target" ]; then
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/early-control.target"
  code=$(cat "$tmp/early-control.code" 2>/dev/null || true)
  set -- $(against "$tmp/early-control.body" early-control)
  if [ "$code" = 200 ] && [ "$1" = other ]; then
    echo "control: without the checks after the open read, ${url##*/} is answered 200 with other bytes ($2 bytes)"
  else
    problem "control: without the checks after the open read, ${url##*/}: status $code, $1 $2 bytes; the check shows nothing"
  fi
fi
stop
rm -rf "$tmp/early-control"

# During the write: the store held after writing over the fragment.
for f in none no_write_limit; do
  mid "$f" "mid-$f"
  [ -s "$tmp/mid-$f.target" ] || { stop; continue; }
  IFS="$(printf '\t')" read -r from to url sha < "$tmp/mid-$f.target"
  read -r hwp hagg < "$tmp/mid-$f.held"
  rc=$(cat "$tmp/mid-$f.rc")
  set -- $(against "$tmp/mid-$f.body" "mid-$f")
  if [ "$f" = none ]; then
    [ "$hagg" -gt "$from" ] && [ "$hwp" -le "$from" ] || problem "mid: while the store was held, write_pos $hwp and agg_pos $hagg do not straddle the fragment at $from"
    if [ "$1" = same ] && [ "$rc" != 0 ]; then
      echo "mid: ${url##*/} read while the store over it was held (write_pos $hwp, agg_pos $hagg): cut short (curl exit $rc), $2 body bytes, all the recorded body's"
    else
      problem "mid: ${url##*/} read while the store over it was held: $1 $2 bytes, curl exit $rc"
    fi
  elif [ "$1" = other ]; then
    echo "control: with agg_pos not moved before the write (fault no_write_limit), ${url##*/} is sent with other bytes ($2 bytes, curl exit $rc)"
  else
    problem "control: with agg_pos not moved before the write, ${url##*/} was sent only the recorded body's bytes ($2, curl exit $rc); the check shows nothing"
  fi
  stop
  rm -rf "${tmp:?}/mid-$f"
done

# A body in its head Doc, read from the span as it is sent.
head_race pause head
if [ -s "$tmp/head.target" ]; then
  IFS="$(printf '\t')" read -r from to < "$tmp/head.target"
  rc=$(cat "$tmp/head.rc")
  set -- $(against "$tmp/head.body" head "$tmp/hsrc.body")
  if [ "$1" != same ]; then
    problem "head: $2 bytes received, not the stored body's (curl exit $rc)"
  elif [ "$rc" = 0 ]; then
    problem "head: served whole with its stored body; the stores did not reach it (the check shows nothing)"
  else
    echo "head: a 500000-byte body in its head Doc (at $from), overwritten by $(cat "$tmp/head.stored") stores (a lap) while its read was paused: cut short (curl exit $rc), $2 body bytes, all its own"
  fi
  grep -q "connection closed: FragmentChanged" "$tmp/head.log" || problem "head: cyclone-d did not log FragmentChanged: $(grep 'connection closed' "$tmp/head.log" | head -1)"
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$url")" || echo 000)
  [ "$code" = 404 ] || problem "head: a fresh GET after the overwrite: $code, not a miss (404)"
fi
stop
rm -rf "$tmp/head"

head_race unchecked head-control
if [ -s "$tmp/head-control.target" ]; then
  set -- $(against "$tmp/head-control.body" head-control "$tmp/hsrc.body")
  if [ "$1" = other ]; then
    echo "control: without the check after reading, the head Doc's body is sent with other bytes than its own ($2 bytes, curl exit $(cat "$tmp/head-control.rc"))"
  else
    problem "control: without the check after reading, the head Doc's body was sent only with its own bytes ($2, curl exit $(cat "$tmp/head-control.rc")); the check shows nothing"
  fi
fi
stop
rm -rf "$tmp/head-control"

# The checks before the body.
for kind in pause unchecked; do
  again "$kind" probe lookup "probe-$kind"
  if [ -s "$tmp/probe-$kind.target" ]; then
    st=$(field "$tmp/probe-$kind.out" status)
    if [ "$kind" = pause ]; then
      if [ "$st" = stale ]; then echo "probe: ${url##*/} looked up while $(cat "$tmp/probe-$kind.stored") stores passed its head Doc (at $from): stale, not a hit"
      else problem "probe: ${url##*/} looked up while stores passed its head Doc: $st, not stale"; fi
    elif [ "$st" = hit ]; then echo "control: without the probe's check after reading, ${url##*/} is a hit on overwritten space"
    else problem "control: without the probe's check after reading, ${url##*/} was $st; the check shows nothing"; fi
  fi
  stop
  rm -rf "${tmp:?}/probe-$kind"
  again "$kind" head body "head-$kind"
  if [ -s "$tmp/head-$kind.target" ]; then
    code=$(cat "$tmp/head-$kind.code" 2>/dev/null || echo none)
    if [ "$kind" = pause ]; then
      if [ "$code" = 404 ]; then echo "head: ${url##*/} read while $(cat "$tmp/head-$kind.stored") stores passed its head Doc (at $from): a miss"
      else problem "head: ${url##*/} read while stores passed its head Doc: status $code, not a miss (404)"; fi
    elif [ "$code" != 404 ]; then echo "control: without openHead's check after reading (head), ${url##*/} answered $code, not a miss"
    else problem "control: without openHead's check after reading (head), ${url##*/} was still a miss; the check shows nothing"; fi
  fi
  stop
  rm -rf "${tmp:?}/head-$kind"
  again "$kind" head_read object "head_read-$kind"
  if [ -s "$tmp/head_read-$kind.target" ]; then
    found=$(field "$tmp/head_read-$kind.out" found)
    if [ "$kind" = pause ]; then
      if [ "$found" = False ]; then echo "head_read: ${url##*/} reported while $(cat "$tmp/head_read-$kind.stored") stores passed its head Doc (at $from), read before them: not found"
      else problem "head_read: ${url##*/} reported while stores passed its head Doc: found $found"; fi
    elif [ "$found" = True ]; then echo "control: without openHead's check after reading (head_read), ${url##*/} is found from overwritten space"
    else problem "control: without openHead's check after reading (head_read), ${url##*/} found $found; the check shows nothing"; fi
  fi
  stop
  rm -rf "${tmp:?}/head_read-$kind"
done

echo "$problems problems"
[ "$problems" = 0 ]
