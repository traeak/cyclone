#!/bin/sh
# Stores to different stripes at once (check 23): cyclone-d --writable on a
# copy of the basic fixture (two spans, four stripes), where each stripe
# has its own lock and aggregation buffer, as ATS's writers serialize on
# the stripe's mutex alone.
#
#  1. An upload to stripe X held in the middle of its body (past its first
#     buffer written) does not hold up a store to stripe Y: that one is
#     read back at once. A store to stripe X waits for it, and goes on once
#     the held upload is cut off.
#  2. Sixteen stores at once, four to each stripe, with a periodic sync
#     every second: each read back from cyclone-d as stored. After a stop,
#     ATS serves all sixteen byte for byte, every recorded object as
#     recorded or not at all (one the stores overwrote), and logs no
#     clearing.
#  3. Negative control: with one lock for every store (fault one_lock),
#     the store to stripe Y waits for the held upload (here cut off by a
#     4 s --body-timeout), and step 1 sees it.
#
# usage: tools/fixture/check-stripes.sh BASIC_FIXTURE ATS_PREFIX
# Ends with "N problems". KEEP=1 keeps the scratch directory.
set -eu

fix=$(cd "${1:?usage: $0 BASIC_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 BASIC_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18090
dport=18094
origin=http://127.0.0.1:18081
tmp=$(mktemp -d)
ts_pid=
d_pid=
hold_pid=
problems=0
cleanup() {
  if [ -n "$ts_pid" ]; then kill "$ts_pid" 2>/dev/null || true; fi
  if [ -n "$d_pid" ]; then kill "$d_pid" 2>/dev/null || true; fi
  if [ -n "$hold_pid" ]; then kill "$hold_pid" 2>/dev/null || true; fi
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM

problem() {
  echo "problem: $*"
  problems=$((problems + 1))
}
# A copy of the fixture's spans; they hash as the originals did: span0 by
# its original path, span1 by its hash_seed.
copy() { # DIR
  mkdir -p "$1"
  cp --sparse=always "$fix/spans/span0.db" "$fix/spans/span1.db" "$1/"
}
spans_of() { # DIR
  echo "--span $1/span0.db --seed $fix/spans/span0.db --span $1/span1.db --seed seed-span1"
}
enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g'; }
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
start_ats() { # SPAN_DIR LOG
  rr=$tmp/runroot
  if [ ! -d "$rr" ]; then
    "$prefix/bin/traffic_layout" init --path "$rr" --copy-style soft --absolute > /dev/null 2>&1 || true
    sed -i -e "s|^runtimedir:.*|runtimedir: $rr/var/run|" -e "s|^logdir:.*|logdir: $rr/var/log/trafficserver|" \
      -e "s|^cachedir:.*|cachedir: $rr/var/cache|" "$rr/runroot.yaml"
    mkdir -p "$rr/var/run" "$rr/var/cache"
    etc=$(sed -n 's/^sysconfdir: *//p' "$rr/runroot.yaml")
    fetc=$(sed -n 's/^sysconfdir: *//p' "$fix/runroot/runroot.yaml")
    sed "s/server_ports: .*/server_ports: \"$proxy_port\"/" "$fetc/records.yaml" > "$etc/records.yaml"
    cp "$fetc/remap.config" "$etc/remap.config"
  fi
  logdir=$rr/var/log/trafficserver
  rm -rf "$logdir"
  mkdir -p "$logdir"
  cat > "$etc/storage.yaml" << EOF
cache:
  spans:
    - name: span0
      path: $1/span0.db
      size: 512M
      hash_seed: $fix/spans/span0.db
    - name: span1
      path: $1/span1.db
      size: 384M
      hash_seed: seed-span1
  volumes:
    - id: 1
      size: 50%
    - id: 2
      size: 50%
EOF
  PROXY_CONFIG_HTTP_CACHE_WHEN_TO_REVALIDATE=3 \
    "$prefix/bin/traffic_server" --run-root="$rr/runroot.yaml" > "$2" 2>&1 &
  ts_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" && return 0
    sleep 0.2
  done
  problem "ATS did not start: $(tail -5 "$2")"
}
stop_ats() { # LOG
  kill -TERM "$ts_pid"
  wait "$ts_pid" || true
  ts_pid=
  bad=$(cat "$1" "$logdir/diags.log" 2> /dev/null |
    grep -i -e "clearing the disk" -e "clearing cache directory" -e "bad footer" -e "no valid directory" || true)
  if [ -n "$bad" ]; then problem "ATS log: $bad"; fi
}
now_ms() { echo $(($(date +%s%N) / 1000000)); }
stripe_of() { # URL
  curl -s "http://127.0.0.1:$dport/v1/lookup?url=$(enc "$1")" | python3 -I -c 'import json, sys; o = json.load(sys.stdin); print("%d:%d" % (o["span_index"], o["block_index"]))'
}
# object N SIZE: a response with SIZE random bytes of body in $tmp/oN.
object() {
  head -c "$2" /dev/urandom > "$tmp/o$1.body"
  { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$2"; cat "$tmp/o$1.body"; } > "$tmp/o$1"
}
# put N URL: "PUT_STATUS GET_STATUS SAME" (SAME: 1 if read back as stored).
put() {
  code=$(curl -s -o "$tmp/put$1.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/o$1" "http://127.0.0.1:$dport/v1/object?url=$(enc "$2")" || echo 000)
  get=$(curl -s -o "$tmp/get$1" -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$2")" || echo 000)
  if cmp -s "$tmp/get$1" "$tmp/o$1.body"; then same=1; else same=0; fi
  rm -f "$tmp/get$1"
  echo "$code $get $same"
}

for n in 1 2 3; do object "$n" 3000000; done
copy "$tmp/base"

# URLs by stripe, chosen on a read-only cyclone-d of the copy.
"$bin/cyclone-d" $(spans_of "$tmp/base") --listen "127.0.0.1:$dport" > "$tmp/ro.log" 2>&1 &
d_pid=$!
sleep 1
: > "$tmp/urls"
for n in $(seq 1 400); do echo "$origin/par/$n $(stripe_of "$origin/par/$n")" >> "$tmp/urls"; done
kill "$d_pid"
wait "$d_pid" || true
d_pid=
set -- $(cut -d' ' -f2 "$tmp/urls" | sort | uniq -c | sort -rn | awk '{print $2}')
[ $# -ge 2 ] || problem "the fixture has fewer than two stripes: $*"
sx=$1 sy=$2
url_a=$(awk -v s="$sx" '$2 == s {print $1}' "$tmp/urls" | sed -n 1p)
url_a2=$(awk -v s="$sx" '$2 == s {print $1}' "$tmp/urls" | sed -n 2p)
url_b=$(awk -v s="$sy" '$2 == s {print $1}' "$tmp/urls" | sed -n 1p)

# held NAME FAULT TIMEOUT: step 1 on a fresh copy; writes
# "B_RESULT B_MS A2_EARLY A2_RESULT A2_MS" to $tmp/NAME.res.
held() {
  rm -rf "${tmp:?}/$1"
  copy "$tmp/$1"
  CYCLONE_INSERT_FAULT=$2 D_ARGS="--body-timeout $3" start_d "$tmp/$1" "$tmp/$1.log"
  python3 -I "$here/cut.py" "$dport" "$(enc "$url_a")" 20000000 6000000 hold > "$tmp/$1.hold" 2>&1 &
  hold_pid=$!
  for _ in $(seq 50); do
    if grep -q sent "$tmp/$1.hold"; then break; fi
    sleep 0.1
  done
  sleep 1
  t0=$(now_ms)
  b=$(put 1 "$url_b")
  tb=$(($(now_ms) - t0))
  put 2 "$url_a2" > "$tmp/$1.a2" &
  a2_pid=$!
  sleep 2
  if [ -s "$tmp/$1.a2" ]; then early=done; else early=waiting; fi
  t0=$(now_ms)
  kill "$hold_pid" 2> /dev/null || true
  { wait "$hold_pid"; } 2> /dev/null || true
  hold_pid=
  wait "$a2_pid" || true
  ta=$(($(now_ms) - t0))
  stop_d "$tmp/$1.log"
  echo "$(echo "$b" | tr ' ' ,) $tb $early $(tr ' ' , < "$tmp/$1.a2") $ta" > "$tmp/$1.res"
}

held one none 20
set -- $(cat "$tmp/one.res")
if [ "$1" != "201,200,1" ] || [ "$2" -ge 1500 ]; then
  problem "a store to stripe $sy while an upload to $sx was held: $1 after $2 ms (want 201,200,1 at once)"
elif [ "$3" != waiting ] || [ "$4" != "201,200,1" ]; then
  problem "a store to stripe $sx with an upload held there: $3 after 2 s, then $4 (want waiting, then 201,200,1)"
else
  echo "an upload held on stripe $sx: a store to $sy read back in $2 ms; one to $sx waited, and was stored $5 ms after the held one was cut off"
fi

# 2. Sixteen stores at once, four to each stripe.
copy "$tmp/load"
D_ARGS="--sync-interval 1" start_d "$tmp/load" "$tmp/load.log"
: > "$tmp/load.urls"
for s in $(cut -d' ' -f2 "$tmp/urls" | sort -u); do
  awk -v s="$s" '$2 == s {print $1}' "$tmp/urls" | sed -n '3,6p' >> "$tmp/load.urls"
done
i=10
pids=
while read -r u; do
  object "$i" $((2000000 + i * 4099))
  (echo "$u $(put "$i" "$u")" > "$tmp/load.$i") &
  pids="$pids $!"
  i=$((i + 1))
done < "$tmp/load.urls"
for p in $pids; do wait "$p" || true; done
last=$((i - 1))
bad=
for j in $(seq 10 "$last"); do
  set -- $(cat "$tmp/load.$j")
  [ "$2 $3 $4" = "201 200 1" ] || bad="$bad $1:$2/$3/$4"
done
stores=$((last - 9))
[ "$stores" = 16 ] || problem "load: $stores URLs, not 16 (four on each of four stripes)"
[ -z "$bad" ] || problem "load: not read back as stored:$bad"
sleep 1.5
stop_d "$tmp/load.log"
start_ats "$tmp/load" "$tmp/load.ts"
notserved=
for j in $(seq 10 "$last"); do
  u=$(cut -d' ' -f1 "$tmp/load.$j")
  st=$(curl -s -H "Host: origin.test" -H "Cache-Control: only-if-cached" -o "$tmp/ats.got" -w '%{http_code}' "http://127.0.0.1:$proxy_port/${u#*//*/}" || echo 000)
  if [ "$st" != 200 ] || ! cmp -s "$tmp/ats.got" "$tmp/o$j.body"; then notserved="$notserved $u:$st"; fi
done
rec_ok=0 rec_gone=0 rec_bad=
while IFS="	" read -r u rh len sha; do
  [ "$u" = url ] && continue
  if [ "$rh" != - ]; then set -- -H "$rh"; else set --; fi
  st=$(curl -s -H "Host: origin.test" -H "Cache-Control: only-if-cached" "$@" -o "$tmp/ats.got" -w '%{http_code}' "http://127.0.0.1:$proxy_port/${u#*//*/}" || echo 000)
  if [ "$st" = 200 ]; then
    if [ "$(sha256sum < "$tmp/ats.got" | cut -d' ' -f1)" = "$sha" ]; then rec_ok=$((rec_ok + 1)); else rec_bad="$rec_bad $u"; fi
  else
    rec_gone=$((rec_gone + 1))
  fi
done < "$fix/manifest.tsv"
stop_ats "$tmp/load.ts"
if [ -n "$notserved" ]; then
  problem "ATS after 16 stores at once does not serve:$notserved"
elif [ -n "$rec_bad" ]; then
  problem "ATS after 16 stores at once serves recorded objects with other bytes:$rec_bad"
else
  echo "16 stores at once on 4 stripes (a periodic sync every second), each read back; ATS serves all 16, $rec_ok recorded objects as recorded ($rec_gone overwritten or not served)"
fi

# 3. Negative control: one lock for every store.
held ctl one_lock 4
set -- $(cat "$tmp/ctl.res")
if [ "$1" = "201,200,1" ] && [ "$2" -ge 2500 ]; then
  echo "control one_lock: the store to stripe $sy waited $2 ms for the upload held on $sx"
else
  problem "control one_lock: the store to stripe $sy answered $1 after $2 ms; the check would not see stores serialized"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
