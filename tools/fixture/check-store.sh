#!/bin/sh
# cyclone-d --writable on a copy of the wrapped fixture (check 17): objects
# stored over HTTP while it serves, written as ATS's writer writes them.
#
# usage: tools/fixture/check-store.sh WRAPPED_FIXTURE [ATS_PREFIX]
#
# STORE_OBJECTS (default 40) sets how many objects of about 3 MB are
# stored: 40 are more than a lap less 20 MB, so the store must sync once
# along the way, and they wrap the stripe.
#
#  0. With ATS: a fresh span ATS made, which cyclone-d starts and stops on
#     twice without writing (its directory is not dirty), then stores three
#     objects on, and starts on again; ATS serves the three.
#  1. With ATS: cyclone-d started --writable and stopped, storing nothing
#     (it runs ATS's recovery and writes the directory back): ATS then
#     serves exactly what it serves on the untouched copy.
#  1b. With ATS: three objects step 1 serves removed by DELETE, a miss on
#     cyclone-d at once; ATS then serves the rest of step 1 and not them,
#     the directory written on SIGTERM or by a periodic sync before a kill.
#     Negative control: with no directory written ATS serves all three.
#  2. A start where ATS's recovery would clear the whole directory: cleared
#     as ATS clears it (with ATS: the same bytes, and ATS then serving none
#     of the recorded objects), refused with --avg-obj-size wrong. Then the objects stored, four PUTs at a time
#     while other clients read recorded objects: each is read back from
#     cyclone-d, body included, as soon as its PUT returns; at least one
#     store synced first; every read alongside is a 200 with the recorded
#     body, a miss, or cut short (overwritten while it was sent: a
#     connection cyclone-d closed for that, and only the recorded body's
#     first bytes received), never other bytes. A second --writable cyclone-d on the same span is
#     refused.
#  3. With ATS, after cyclone-d stopped (writing its directories): ATS's
#     recovery clears what cyclone predicts (check-insert-wrapped.sh's
#     `predict`/`recovered`), cyclone with --recover serves what ATS serves,
#     and ATS serves every stored object and exactly the recorded ones that
#     must survive (wrapped.py expect).
#  4. Negative control: with the directories not written on shutdown
#     (fault no_directory), ATS serves none of five objects stored.
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE [ATS_PREFIX]}" && pwd)
prefix=${2:-}
[ -n "$prefix" ] && prefix=$(cd "$prefix" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
origin=http://127.0.0.1:18081
origin_port=18081
proxy_port=18093
dport=18094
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

start_d() { # DIR LOG
  "$bin/cyclone-d" $(spans_of "$1") --writable --listen "127.0.0.1:$dport" ${D_ARGS:-} > "$2" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -3 "$2")"
}
stop_d() { # LOG
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d exited with an error: $(tail -2 "$1")"
  d_pid=
}
enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/&/%26/g'; }

awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" > "$tmp/recorded"
awk -F'\t' 'NR > 1 { print $1 "\t" $4 }' "$fix/manifest.tsv" > "$tmp/recorded.sha"
w snapshot "$bin" "$(spans_of "$fix/spans")" "$tmp/recorded" > "$tmp/snap.json"
w header "$bin" "$(spans_of "$fix/spans")" > "$tmp/before.json"

count=${STORE_OBJECTS:-40}
: > "$tmp/new"
for n in $(seq 1 "$count"); do
  len=$((3000000 + n * 11))
  head -c "$len" /dev/urandom > "$tmp/r$n.body"
  { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$len"; cat "$tmp/r$n.body"; } > "$tmp/r$n"
  printf '%s/put/%s\t%s\n' "$origin" "$n" "$(sha256sum < "$tmp/r$n.body" | cut -d' ' -f1)" >> "$tmp/new"
done
cut -f1 "$tmp/new" > "$tmp/new.urls"
cat "$tmp/recorded" "$tmp/new.urls" > "$tmp/all"

# One store and its read-back: N -> "N PUT_STATUS GET_STATUS SHA".
cat > "$tmp/put1.sh" <<'EOF'
set -eu
dport=$1 tmp=$2 n=$3 url=$4
code=$(curl -s -o "$tmp/put$n.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/r$n" "http://127.0.0.1:$dport/v1/object?url=$url" || echo 000)
get=$(curl -s -o "$tmp/get$n" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$url" || echo 000)
echo "$n $code $get $(sha256sum < "$tmp/get$n" | cut -d' ' -f1)"
rm -f "$tmp/get$n"
EOF

if [ -n "$prefix" ]; then
  python3 "$here/origin.py" $origin_port > /dev/null 2>&1 &
  origin_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$origin_port/" && break
    sleep 0.02
  done
  kill -0 "$origin_pid" 2>/dev/null || problem "the test origin did not start (is port $origin_port in use?)"

  # 0. A fresh span: ATS makes it and stops; cyclone-d starts and stops
  # twice with nothing to store (nothing changed: no directory written),
  # stores three objects, stops, and starts again on what it wrote; ATS
  # then serves the three.
  mkdir -p "$tmp/f"
  truncate -s 160M "$tmp/f/span0.db"
  start_ats "$tmp/f" "$tmp/fresh0.ts"
  stop_ats "$tmp/fresh0.ts" cleared # a new span: ATS clears it
  for _ in 1 2; do
    start_d "$tmp/f" "$tmp/f.log"
    stop_d "$tmp/f.log"
  done
  start_d "$tmp/f" "$tmp/f.log"
  for n in 1 2 3; do
    sh "$tmp/put1.sh" "$dport" "$tmp" "$n" "$(enc "$origin/put/$n")" > /dev/null
  done
  stop_d "$tmp/f.log"
  start_d "$tmp/f" "$tmp/f.log"
  stop_d "$tmp/f.log"
  head -3 "$tmp/new.urls" > "$tmp/all.f"
  cp "$tmp/all" "$tmp/all.keep"
  cp "$tmp/all.f" "$tmp/all"
  ats "$tmp/f" fresh
  cp "$tmp/all.keep" "$tmp/all"
  n200=$(awk -F'\t' '$2 == 200' "$tmp/fresh.got" | wc -l)
  if [ "$n200" = 3 ]; then
    echo "fresh span: cyclone-d started and stopped on it, stored 3, restarted; ATS serves the 3"
  else
    problem "fresh span: ATS served $n200 of the 3 stored"
  fi
  rm -rf "$tmp/f"

  # 1. Started and stopped, nothing stored.
  copy "$tmp/z"
  start_d "$tmp/z" "$tmp/z.log"
  stop_d "$tmp/z.log"
  ats "$tmp/z" zero
  w expect "$tmp/snap.json" "$tmp/before.json" "$tmp/before.json" "$tmp/zero.ts.recovery" > "$tmp/zero.want" 2> /dev/null
  compare "ATS after cyclone-d started --writable and stopped" "$tmp/zero.want" "$tmp/zero.got" || true
  rm -rf "$tmp/z"

  # 1b. Deletes on what step 1 serves: one small object and two large ones
  # (the second by key), each read from cyclone-d before its DELETE (200)
  # and a miss right after it; a second DELETE of it, and one of a URL never
  # cached, are 404. Then the directory written by the sync on SIGTERM,
  # or, in a second run, by a periodic sync before cyclone-d is killed:
  # ATS serves every other object step 1 serves, and none of the three.
  # Negative control: no directory written (no_directory), and ATS still
  # serves the three.
  { grep '/small/' "$tmp/zero.want" | head -1; grep '/large/' "$tmp/zero.want" | head -2; } | cut -f1 > "$tmp/del.urls"
  grep -v -F -f "$tmp/del.urls" "$tmp/zero.want" > "$tmp/del.want"
  del_run() { # NAME STOP FAULT
    copy "$tmp/$1"
    CYCLONE_INSERT_FAULT=$3 D_ARGS="--sync-interval 1" start_d "$tmp/$1" "$tmp/$1.log"
    i=0
    while read -r u; do
      i=$((i + 1))
      q=$(enc "$u")
      if [ $i = 2 ]; then
        path=/v1/object/$(curl -s "http://127.0.0.1:$dport/v1/key?url=$q" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["key"])')
      else
        path="/v1/object?url=$q"
      fi
      pre=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$q" || echo 000)
      del=$(curl -s -o "$tmp/$1.del$i" -w '%{http_code}' -X DELETE "http://127.0.0.1:$dport$path" || echo 000)
      post=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$q" || echo 000)
      again=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$dport$path" || echo 000)
      [ "$pre $del $post $again" = "200 200 404 404" ] || problem "$1: $u read $pre, DELETE $del, read $post, DELETE again $again (want 200 200 404 404): $(cat "$tmp/$1.del$i")"
    done < "$tmp/del.urls"
    none=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$dport/v1/object?url=$(enc "$origin/never/cached")" || echo 000)
    [ "$none" = 404 ] || problem "$1: DELETE of a URL never cached answered $none, not 404"
    if [ "$2" = kill ]; then
      sleep 2.5
      kill -KILL "$d_pid"
      { wait "$d_pid"; } 2> /dev/null || true
      d_pid=
    else
      stop_d "$tmp/$1.log"
    fi
    ats "$tmp/$1" "$1"
  }
  del_run del term none
  compare "ATS after cyclone-d deleted 3 objects and stopped" "$tmp/del.want" "$tmp/del.got" || true
  del_run delk kill none
  compare "ATS after cyclone-d deleted 3 objects, synced and was killed" "$tmp/del.want" "$tmp/delk.got" || true
  del_run deln term no_directory
  kept=$(grep -c -F -f "$tmp/del.urls" "$tmp/deln.got" | tr -d ' ')
  served=$(grep -F -f "$tmp/del.urls" "$tmp/deln.got" | awk -F'\t' '$2 == 200' | wc -l | tr -d ' ')
  if [ "$served" = 3 ]; then
    echo "control no_directory: ATS serves the 3 objects deleted from a directory never written"
  else
    problem "control no_directory: ATS served $served of the 3 deleted objects ($kept fetched); the check would not see a delete lost"
  fi
  rm -rf "$tmp/del" "$tmp/delk" "$tmp/deln"
fi

# Cleared: a copy whose recovery would clear the whole directory (a run cut
# short that cyc-insert would not allow; the length as check-insert-wrapped.sh
# finds it). cyclone-d clears it as ATS's recovery does (Lclear,
# clear_dir_aio): with ATS, the same bytes (but create_time) as ATS killed
# once its cache is initialized, and ATS on cyclone-d's copy clears nothing
# and serves none of the recorded objects. Then with --avg-obj-size wrong:
# refused, the span unchanged.
cleared=
for n in $(seq 30 45); do
  copy "$tmp/c"
  args=
  for i in $(seq 1 "$n"); do args="$args $origin/long/$i $tmp/r$(((i - 1) % count + 1))"; done
  CYCLONE_INSERT_FAULT=long_run_no_directory "$bin/cyc-insert" $(spans_of "$tmp/c") $args > /dev/null 2>&1 || true
  if "$bin/cyc-doc" stripe $(spans_of "$tmp/c") --recover | grep -q "^recovery *clears the whole"; then
    cleared=$n # before compare, which sets n
    cp --sparse=always "$tmp/c/span0.db" "$tmp/c/span0.before"
    if timeout 20 "$bin/cyclone-d" $(spans_of "$tmp/c") --writable --avg-obj-size 4000 --listen "127.0.0.1:$((dport + 2))" > "$tmp/c.log" 2>&1; then
      problem "cyclone-d --writable started with --avg-obj-size wrong"
    elif ! grep -q "not cleared" "$tmp/c.log"; then
      problem "cyclone-d --writable with --avg-obj-size wrong failed otherwise: $(tail -1 "$tmp/c.log")"
    elif ! cmp -s "$tmp/c/span0.db" "$tmp/c/span0.before"; then
      problem "cyclone-d --writable refused, but changed the span"
    fi
    # The same bucket count would hide a wrong value from the footer: 8100
    # sizes the same directory length as 8000 with fewer buckets.
    if timeout 20 "$bin/cyclone-d" $(spans_of "$tmp/c") --writable --avg-obj-size 8100 --listen "127.0.0.1:$((dport + 2))" > "$tmp/c.log" 2>&1; then
      problem "cyclone-d --writable started with --avg-obj-size 8100"
    elif ! grep -q "not where their keys put them" "$tmp/c.log"; then
      problem "cyclone-d --writable with --avg-obj-size 8100 failed otherwise: $(tail -1 "$tmp/c.log")"
    elif ! cmp -s "$tmp/c/span0.db" "$tmp/c/span0.before"; then
      problem "cyclone-d --writable refused --avg-obj-size 8100, but changed the span"
    fi
    # The offline writers check the same before writing (cyc-delete's
    # probe misses with the wrong geometry, so it writes nothing anyway).
    "$bin/cyc-insert" $(spans_of "$tmp/c") --avg-obj-size 8100 "$origin/put/x" "$tmp/r1" > "$tmp/c.ins" 2>&1 || true
    "$bin/cyc-delete" $(spans_of "$tmp/c") --avg-obj-size 8100 "$origin/long/1" > "$tmp/c.del" 2>&1 || true
    grep -q "not where their keys put them" "$tmp/c.ins" || problem "cyc-insert with --avg-obj-size 8100 not refused for it: $(tail -1 "$tmp/c.ins")"
    grep -q -e "not where their keys put them" -e "not-found" "$tmp/c.del" || problem "cyc-delete with --avg-obj-size 8100 neither refused nor missed: $(tail -1 "$tmp/c.del")"
    cmp -s "$tmp/c/span0.db" "$tmp/c/span0.before" || problem "cyc-insert or cyc-delete with --avg-obj-size 8100 changed the span"
    start_d "$tmp/c" "$tmp/c.log"
    stop_d "$tmp/c.log"
    grep -q "clearing cache directory.*(no_valid_directory)" "$tmp/c.log" || problem "cyclone-d did not clear where recovery clears the whole directory: $(tail -2 "$tmp/c.log")"
    if [ -n "$prefix" ]; then
      mkdir -p "$tmp/ct"
      cp --sparse=always "$tmp/c/span0.before" "$tmp/ct/span0.db"
      ats_init_kill "$tmp/ct" "$tmp/ct.ts"
      grep -q "no valid directory found while recovering" "$logdir/diags.log" "$tmp/ct.ts" 2>/dev/null || problem "ATS's recovery did not clear the twin copy"
      case $(diff_bytes "$tmp/ct/span0.db" "$tmp/c/span0.db") in
        same*) ;;
        *) problem "cyclone-d's clear differs from ATS's: $(diff_bytes "$tmp/ct/span0.db" "$tmp/c/span0.db")" ;;
      esac
      # Stores into the cleared stripe, then ATS: the three served, and
      # none of the recorded objects.
      start_d "$tmp/c" "$tmp/c2.log"
      for i in 1 2 3; do
        sh "$tmp/put1.sh" "$dport" "$tmp" "$i" "$(enc "$origin/put/$i")" > /dev/null
      done
      stop_d "$tmp/c2.log"
      head -3 "$tmp/new" > "$tmp/cc.want"
      predict "$tmp/c" cc
      ats "$tmp/c" cc
      compare "ATS after cyclone-d cleared the stripe and stored 3 objects" "$tmp/cc.want" "$tmp/cc.got" || true
      recovered cc
      rm -rf "$tmp/ct"
    fi
    break
  fi
done
rm -rf "$tmp/c"
if [ -n "$cleared" ]; then echo "cleared where recovery clears the whole directory ($cleared objects cut short), as ATS clears it; refused with --avg-obj-size wrong (no footer, or the same length with fewer buckets)"; else problem "no copy made where recovery clears the whole directory"; fi

# 2. Stores, with reads alongside.
copy "$tmp/a"
start_d "$tmp/a" "$tmp/a.log"
if timeout 10 "$bin/cyclone-d" $(spans_of "$tmp/a") --writable --listen "127.0.0.1:$((dport + 1))" > "$tmp/second.log" 2>&1; then
  problem "a second --writable cyclone-d on the same span started"
elif grep -q "is open in process" "$tmp/second.log"; then
  echo "a second --writable cyclone-d on the same span: refused"
else
  problem "a second --writable cyclone-d failed, but not for the span in use: $(tail -1 "$tmp/second.log")"
fi
# Each read: 200 with the recorded body, a miss (404), or cut short
# (a fragment overwritten while it was sent); never other bytes.
(
  for _ in 1 2 3; do
    while IFS="$(printf '\t')" read -r u sha; do
      rm -f "$tmp/side.body"
      if code=$(curl -s -o "$tmp/side.body" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$u")"); then
        if [ "$code" != 200 ]; then
          echo "$code"
        elif [ "$(sha256sum < "$tmp/side.body" | cut -d' ' -f1)" = "$sha" ]; then
          echo 200
        else
          echo "200-other-bytes"
        fi
      else
        # Cut short (18: short body; 52: nothing after the head): only
        # the recorded body's first bytes may have been sent.
        rc=$?
        [ -f "$tmp/side.body" ] || : > "$tmp/side.body"
        if [ "$rc" != 18 ] && [ "$rc" != 52 ]; then
          echo "curl-exit-$rc"
        elif "$bin/cyc-doc" object --span "$fix/spans/span0.db" "$u" --body > "$tmp/side.orig" &&
          python3 -I -c 'import sys; g, o = (open(p, "rb").read() for p in sys.argv[1:]); sys.exit(0 if o.startswith(g) else 1)' \
            "$tmp/side.body" "$tmp/side.orig"; then
          echo cut-short
        else
          echo "cut-short-other-bytes"
        fi
      fi
    done < "$tmp/recorded.sha"
  done
) > "$tmp/reads" &
reader=$!
while IFS="$(printf '\t')" read -r u _; do
  echo "${u##*/} $(enc "$u")"
done < "$tmp/new" | xargs -P 4 -n 2 sh "$tmp/put1.sh" "$dport" "$tmp" > "$tmp/puts" || true
wait "$reader" || true
bad=$(python3 -I - "$tmp/new" "$tmp/puts" <<'PY'
import sys
want = {u.rsplit("/", 1)[1]: sha for u, sha in (l.rstrip("\n").split("\t") for l in open(sys.argv[1]))}
got = {f[0]: f[1:] for f in (l.split() for l in open(sys.argv[2]))}
bad = [f"{n}: PUT {got[n][0]}, GET {got[n][1]}" if n in got else f"{n}: no result" for n in want
       if n not in got or got[n][0] != "201" or got[n][1] != "200" or got[n][2] != want[n]]
print("; ".join(bad[:5]) + (f" ... {len(bad)} in all" if len(bad) > 5 else ""))
PY
)
if [ -n "$bad" ]; then problem "stored objects not read back as stored: $bad"; else echo "$count objects stored, each read back from cyclone-d as soon as its PUT returned"; fi
synced=$(cat "$tmp"/put*.json | grep -c '"synced_first": true' || true)
[ "$synced" -ge 1 ] || problem "no store synced first; the run never came near a lap"
reads=$(wc -l < "$tmp/reads")
failed=$(grep -cv -e '^200$' -e '^404$' -e '^cut-short$' "$tmp/reads" || true)
[ "$failed" = 0 ] || problem "$failed of $reads reads alongside the stores failed: $(grep -v -e '^200$' -e '^404$' -e '^cut-short$' "$tmp/reads" | sort | uniq -c | tr '\n' ' ')"
cut=$(grep -c '^cut-short$' "$tmp/reads" || true)
closed=$(grep -c 'connection closed: FragmentChanged' "$tmp/a.log" || true)
[ "$cut" = "$closed" ] || problem "$cut reads alongside were cut short, but cyclone-d closed $closed connections for an overwritten fragment"
echo "$reads reads of recorded objects alongside the stores ($(sort "$tmp/reads" | uniq -c | awk '{printf "%s%s %s", s, $1, $2; s=", "}'), every 200 with the recorded body); $synced store(s) synced first"
stop_d "$tmp/a.log"
grep -q "directories written" "$tmp/a.log" || problem "cyclone-d did not write its directories: $(tail -2 "$tmp/a.log")"
w header "$bin" "$(spans_of "$tmp/a")" > "$tmp/a.json"
python3 -I -c 'import json, sys; b, a = (json.load(open(p)) for p in sys.argv[1:]); sys.exit(0 if a["write_pos"] < b["write_pos"] else 1)' \
  "$tmp/before.json" "$tmp/a.json" || problem "the stores did not wrap the stripe"

if [ -z "$prefix" ]; then
  echo "skip ATS (no ATS_PREFIX)"
  echo "$problems problems"
  [ "$problems" = 0 ]
  exit
fi

# 3. ATS on what cyclone-d left.
predict "$tmp/a" store
ats "$tmp/a" store
recovered store
w expect "$tmp/snap.json" "$tmp/before.json" "$tmp/a.json" "$tmp/store.ts.recovery" > "$tmp/store.expect" 2> "$tmp/store.note"
cat "$tmp/store.expect" "$tmp/new" > "$tmp/store.want"
compare "ATS after the stores ($(sed -n 's/.* lost //p' "$tmp/store.note") recorded objects lost, the $count stored served)" \
  "$tmp/store.want" "$tmp/store.got" || true
rm -rf "$tmp/a"

# 4. Negative control: no directories written on shutdown.
copy "$tmp/n"
CYCLONE_INSERT_FAULT=no_directory start_d "$tmp/n" "$tmp/n.log"
for n in 1 2 3 4 5; do
  sh "$tmp/put1.sh" "$dport" "$tmp" "$n" "$(enc "$origin/put/$n")" > /dev/null
done
stop_d "$tmp/n.log"
head -5 "$tmp/new.urls" > "$tmp/all"
ats "$tmp/n" neg
served=$(awk -F'\t' '$2 == 200' "$tmp/neg.got" | wc -l)
if [ "$served" = 0 ]; then
  echo "control no_directory: ATS served none of the 5 stored"
else
  problem "control no_directory: ATS served $served of 5 objects whose directory was never written"
fi

# 5. Streamed bodies (with ATS). Uploads cut off (the client closing
# after 6 MB of a 20 MB body, past the first buffer written: a new URL and
# a recorded one) are 400, the daemon and stripe go on, and no head-flagged
# entry of the new URL's object is left (ATS's openWriteCloseDir removes
# the earliest fragment's); an upload stalled past --body-timeout is 400
# after it; a body over a lap, announced with Expect: 100-continue, is
# refused (409) after its head alone. An 80 MB object (past the old 64 MiB
# limit) is stored and read back, with cyclone-d's peak memory under 32 MB;
# then a 3 MB one. After a stop, ATS serves the two stored and the recorded
# objects that must survive, and neither cut-off URL with a new body.
# Then a crash in the middle of two bodies: cyclone-d killed (-9) while
# two uploads wait, their Docs sharing the buffer; ATS's recovery is cyclone's prediction. Negative control:
# with the earliest entry kept (fault keep_aborted), the entry is found.
cutput() { python3 -I "$here/cut.py" "$dport" "$@"; }
head_entries() { # URL: valid head-flagged entries whose Doc names URL's key
  k=$(curl -s "http://127.0.0.1:$dport/v1/key?url=$(enc "$1")" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["key"])')
  curl -s "http://127.0.0.1:$dport/v1/dir?docs=1&heads=1&valid=1" | python3 -I -c '
import json, sys
k = sys.argv[1]
print(sum(1 for l in sys.stdin if (json.loads(l).get("doc") or {}).get("first_key") == k))' "$k"
}
big=80000000
head -c "$big" /dev/urandom > "$tmp/big.body"
{ printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$big"; cat "$tmp/big.body"; } > "$tmp/big"
want_big=$(sha256sum < "$tmp/big.body" | cut -d' ' -f1)
cut_url=$origin/put/cut
old_url=$(grep '/large/' "$tmp/recorded" | head -1)
copy "$tmp/s"
w header "$bin" "$(spans_of "$tmp/s")" > "$tmp/s.before.json"
D_ARGS="--body-timeout 2" start_d "$tmp/s" "$tmp/s.log"
set -- $(cutput "$(enc "$cut_url")" 20000000 6000000 close)
[ "$1" = 400 ] || problem "streamed: an upload cut off after 6 MB answered $1, not 400"
set -- $(cutput "$(enc "$old_url")" 20000000 6000000 close)
[ "$1" = 400 ] || problem "streamed: an upload over a recorded URL cut off answered $1, not 400"
left=$(head_entries "$cut_url")
[ "$left" = 0 ] || problem "streamed: $left head entries of the cut-off object left (openWriteCloseDir removes the earliest fragment's)"
set -- $(cutput "$(enc "$origin/put/stall")" 20000000 3000000 stall)
if [ "$1" != 400 ] || [ "${2%.*}" -lt 2 ] || [ "${2%.*}" -ge 10 ]; then
  problem "streamed: a stalled upload answered $1 after $2 s (want 400 after the 2 s --body-timeout)"
fi
set -- $(cutput "$(enc "$origin/put/huge")" 1000000000 0 expect)
[ "$1" = 409 ] || problem "streamed: a body over a lap, its head alone sent, answered $1, not 409"
code=$(curl -s -o "$tmp/big.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/big" "http://127.0.0.1:$dport/v1/object?url=$(enc "$origin/put/big")" || echo 000)
got=$(curl -s "http://127.0.0.1:$dport/v1/body?url=$(enc "$origin/put/big")" | sha256sum | cut -d' ' -f1)
hwm=$(sed -n 's/^VmHWM:[[:space:]]*\([0-9]*\) kB/\1/p' "/proc/$d_pid/status")
[ "$code" = 201 ] && [ "$got" = "$want_big" ] || problem "streamed: the 80 MB object: PUT $code, read back $got (want 201, $want_big)"
[ "$hwm" -lt 32768 ] || problem "streamed: cyclone-d's peak memory $hwm kB after an 80 MB store"
set -- $(sh "$tmp/put1.sh" "$dport" "$tmp" 1 "$(enc "$origin/put/1")")
[ "$2 $3" = "201 200" ] || problem "streamed: a store after the cut-off ones: PUT $2, read $3"
stop_d "$tmp/s.log"
w header "$bin" "$(spans_of "$tmp/s")" > "$tmp/s.json"
printf '%s\n%s\n%s\n%s\n' "$origin/put/big" "$origin/put/1" "$cut_url" "$origin/put/stall" | cat "$tmp/recorded" - > "$tmp/all"
predict "$tmp/s" stream
ats "$tmp/s" stream
recovered stream
# The recorded object a cut-off upload went to: as `expect` says (kept,
# or overwritten), and never with other bytes (compare).
w expect "$tmp/snap.json" "$tmp/s.before.json" "$tmp/s.json" "$tmp/stream.ts.recovery" > "$tmp/stream.want" 2> /dev/null
printf '%s\t%s\n' "$origin/put/big" "$want_big" >> "$tmp/stream.want"
grep -F "$origin/put/1	" "$tmp/new" >> "$tmp/stream.want"
compare "ATS after streamed stores and cut-off uploads (cyclone-d's peak memory ${hwm} kB for 80 MB)" "$tmp/stream.want" "$tmp/stream.got" || true
rm -rf "$tmp/s"

# A crash with an upload in the middle of its body.
copy "$tmp/k"
start_d "$tmp/k" "$tmp/k.log"
sh "$tmp/put1.sh" "$dport" "$tmp" 2 "$(enc "$origin/put/2")" > /dev/null
# Two uploads in the middle of their bodies at once, sharing the buffer.
cutput "$(enc "$cut_url")" 20000000 6000000 hold > "$tmp/hold.out" 2>&1 &
hold_pid=$!
cutput "$(enc "$cut_url.2")" 20000000 5000000 hold > "$tmp/hold2.out" 2>&1 &
hold2_pid=$!
for _ in $(seq 50); do
  if grep -q sent "$tmp/hold.out" 2> /dev/null && grep -q sent "$tmp/hold2.out" 2> /dev/null; then break; fi
  sleep 0.1
done
sleep 1
kill -KILL "$d_pid"
{ wait "$d_pid"; } 2> /dev/null || true
d_pid=
kill "$hold_pid" "$hold2_pid" 2> /dev/null || true
{ wait "$hold_pid"; } 2> /dev/null || true
{ wait "$hold2_pid"; } 2> /dev/null || true
printf '%s\n%s\n%s\n' "$origin/put/2" "$cut_url" "$cut_url.2" | cat "$tmp/recorded" - > "$tmp/all"
predict "$tmp/k" crashbody
ats "$tmp/k" crashbody
recovered crashbody
if [ "$(grep -F "$cut_url	" "$tmp/crashbody.got" | cut -f2)" = 200 ] || [ "$(grep -F "$cut_url.2	" "$tmp/crashbody.got" | cut -f2)" = 200 ]; then
  problem "streamed: after a crash in the middle of two bodies ATS serves a cut-off object"
else
  echo "crash in the middle of two bodies sharing the buffer: neither cut-off object served"
fi
rm -rf "$tmp/k"

# Negative control: the earliest fragment's entry kept.
copy "$tmp/c"
CYCLONE_INSERT_FAULT=keep_aborted start_d "$tmp/c" "$tmp/c.log"
cutput "$(enc "$cut_url")" 20000000 6000000 close > /dev/null
kept=$(head_entries "$cut_url")
stop_d "$tmp/c.log"
if [ "$kept" = 1 ]; then
  echo "control keep_aborted: the cut-off object's earliest entry found"
else
  problem "control keep_aborted: $kept head entries of the cut-off object; the check would not see one left"
fi
rm -rf "$tmp/c"

echo "$problems problems"
[ "$problems" = 0 ]
