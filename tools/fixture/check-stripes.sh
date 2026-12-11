#!/bin/sh
# Stores at once (check 23): cyclone-d --writable on a copy of the basic
# fixture (two spans, four stripes). Each stripe has its own lock and
# aggregation buffer; a streamed store takes its stripe's lock only to add
# a fragment, and its Docs share the buffer with other stores', as ATS's
# writers share a stripe's.
#
#  1. With an upload to stripe X held in the middle of its body (past its
#     first buffer written), a store to stripe Y and one to stripe X are
#     read back at once.
#  2. On stripe X, with an upload T held after its first fragment: a
#     second PUT and a PATCH of T's URL are refused (409: ATS's
#     ECACHE_DOC_BUSY); an upload C cut off after two fragments, sharing
#     the buffer with T's, is 400 and leaves no head entry; a cached URL D
#     deleted while its new upload is held answers 200, and that upload
#     409 once done (no head filed: dont_update_directory). T then
#     completes and reads back; ATS serves T, and neither C nor D.
#  3. An upload held while other stores write more than a lap of its
#     stripe: once done it is refused (409), not stored with a body
#     overwritten; ATS does not serve it.
#  4. Sixteen stores at once, four to each stripe, with a periodic sync
#     every second: each read back from cyclone-d as stored. After a stop,
#     ATS serves all sixteen byte for byte, every recorded object as
#     recorded or not at all (one the stores overwrote), and logs no
#     clearing.
#  5. Negative controls: with one lock held by each store from start to
#     end (fault one_lock), step 1's store to Y waits for the held upload;
#     with each streamed store holding its stripe (hold_stripe), the store
#     to X does; with a store cut short dropping every Doc in the buffer
#     (drop_all), step 2's T does not read back.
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
    curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" && break
    sleep 0.2
  done
  curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" || { problem "ATS did not start: $(tail -5 "$2")"; return 0; }
  # ATS answers on its port before its cache is initialized, and
  # proxies without caching until then: wait for "cache enabled"
  # (CacheProcessor::cacheInitialized), or "cache disabled", which every
  # failure ends with; not the bare word ("read while writing disabled").
  for _ in $(seq 600); do
    grep -q -e "cache enabled" -e "cache disabled" "$logdir/diags.log" 2> /dev/null && break
    kill -0 $ts_pid 2> /dev/null || break
    sleep 0.05
  done
  if ! grep -q -e "cache enabled" -e "cache disabled" "$logdir/diags.log" 2> /dev/null; then problem "ATS's cache not ready after 30 s: $(tail -3 "$2")"; fi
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

for n in 1 2 3 4; do object "$n" 3000000; done
copy "$tmp/base"

# URLs by stripe, chosen on a read-only cyclone-d of the copy.
"$bin/cyclone-d" $(spans_of "$tmp/base") --listen "127.0.0.1:$dport" > "$tmp/ro.log" 2>&1 &
d_pid=$!
for _ in $(seq 200); do
  curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
  sleep 0.02
done
# Over one connection.
python3 -I - "$dport" "$origin" > "$tmp/urls" <<'PY'
import http.client, json, sys, urllib.parse
c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=30)
for n in range(1, 401):
    u = "%s/par/%d" % (sys.argv[2], n)
    c.request("GET", "/v1/lookup?url=" + urllib.parse.quote(u, safe=""))
    o = json.loads(c.getresponse().read())
    print("%s %d:%d" % (u, o["span_index"], o["block_index"]))
PY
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
  # Answered within 2 s, or still waiting then.
  early=waiting
  for _ in $(seq 40); do
    if [ -s "$tmp/$1.a2" ]; then early=done; break; fi
    sleep 0.05
  done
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
elif [ "$3" != done ] || [ "$4" != "201,200,1" ]; then
  problem "a store to stripe $sx with an upload held there: $3 after 2 s, then $4 (want done, 201,200,1)"
else
  echo "an upload held on stripe $sx: a store to $sy read back in $2 ms, and one to $sx within 2 s"
fi

# gate_put NAME URL TOTAL SENT: an upload sending SENT bytes, then the rest
# once $tmp/NAME.go exists; its answer in $tmp/NAME.out.
gate_put() {
  rm -f "$tmp/$1.go"
  python3 -I "$here/cut.py" "$dport" "$(enc "$2")" "$3" "$4" gate "$tmp/$1.go" > "$tmp/$1.out" 2>&1 &
  eval "${1}_pid=\$!"
  for _ in $(seq 100); do
    if grep -q sent "$tmp/$1.out" 2> /dev/null; then break; fi
    sleep 0.05
  done
  sleep 0.5
}
gate_sha() { # TOTAL SENT: the body a gated upload sends
  python3 -I -c 'import hashlib, sys; t, s = int(sys.argv[1]), int(sys.argv[2]); print(hashlib.sha256(b"x" * s + b"y" * (t - s)).hexdigest())' "$1" "$2"
}
head_entries() { # URL: valid head-flagged entries whose Doc names URL's key
  k=$(curl -s "http://127.0.0.1:$dport/v1/key?url=$(enc "$1")" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["key"])')
  curl -s "http://127.0.0.1:$dport/v1/dir?docs=1&heads=1&valid=1" | python3 -I -c '
import json, sys
k = sys.argv[1]
print(sum(1 for l in sys.stdin if (json.loads(l).get("doc") or {}).get("first_key") == k))' "$k"
}
ats_status() { # URL OUT: what ATS on the running proxy serves
  curl -s -H "Host: origin.test" -H "Cache-Control: only-if-cached" -o "$2" -w '%{http_code}' "http://127.0.0.1:$proxy_port/${1#*//*/}" || echo 000
}
on_x() { awk -v s="$sx" '$2 == s {print $1}' "$tmp/urls" | sed -n "${1}p"; }
sync_serial() { # stripe X's sync_serial, live
  curl -s "http://127.0.0.1:$dport/v1/stripes" | python3 -I -c '
import json, sys
s = sys.argv[1].split(":")
for x in json.load(sys.stdin):
    if x["span_index"] == int(s[0]) and x["block_index"] == int(s[1]):
        print(x["header"]["sync_serial"])' "$sx"
}

# shared NAME FAULT: step 2 on a fresh copy; T's read back ("1" if as
# sent) in $tmp/NAME.t.
shared() {
  nm=$1
  rm -rf "${tmp:?}/$1"
  copy "$tmp/$1"
  CYCLONE_INSERT_FAULT=$2 D_ARGS="--body-timeout 60 --sync-interval 1" start_d "$tmp/$1" "$tmp/$1.log"
  url_t=$(on_x 10) url_c=$(on_x 11) url_d=$(on_x 12)
  set -- $(put 3 "$url_d")
  [ "$1 $2 $3" = "201 200 1" ] || problem "$nm: $url_d not stored first: $*"
  gate_put "${nm}T" "$url_t" 5000000 1200000
  busy=$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/o3" "http://127.0.0.1:$dport/v1/object?url=$(enc "$url_t")" || echo 000)
  printf 'HTTP/1.1 200 OK\r\nContent-Length: 5000000\r\nCache-Control: max-age=60\r\n\r\n' > "$tmp/patch.head"
  pbusy=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH --data-binary @"$tmp/patch.head" "http://127.0.0.1:$dport/v1/object?url=$(enc "$url_t")" || echo 000)
  set -- $(python3 -I "$here/cut.py" "$dport" "$(enc "$url_c")" 20000000 2500000 close)
  cut_status=$1
  gate_put "${nm}D" "$url_d" 5000000 1200000
  del=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$dport/v1/object?url=$(enc "$url_d")" || echo 000)
  # A periodic sync while T is held, its Docs in the buffer.
  serial0=$(sync_serial)
  synced=unsynced
  for _ in $(seq 50); do
    if [ "$(sync_serial)" -gt "$serial0" ]; then synced=synced; break; fi
    sleep 0.1
  done
  touch "$tmp/${nm}T.go" "$tmp/${nm}D.go"
  eval "wait \$${nm}T_pid" || true
  eval "wait \$${nm}D_pid" || true
  t_status=$(tail -1 "$tmp/${nm}T.out" | cut -d' ' -f1)
  d_status=$(tail -1 "$tmp/${nm}D.out" | cut -d' ' -f1)
  got=$(curl -s "http://127.0.0.1:$dport/v1/body?url=$(enc "$url_t")" | sha256sum | cut -d' ' -f1)
  if [ "$got" = "$(gate_sha 5000000 1200000)" ]; then echo 1 > "$tmp/$nm.t"; else echo 0 > "$tmp/$nm.t"; fi
  left=$(head_entries "$url_c")
  d_get=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$url_d")" || echo 000)
  stop_d "$tmp/$nm.log"
  echo "$busy $pbusy $cut_status $left $del $t_status $d_status $d_get $synced" > "$tmp/$nm.res"
}
shared sh none
set -- $(cat "$tmp/sh.res")
if [ "$*" != "409 409 400 0 200 201 409 404 synced" ] || [ "$(cat "$tmp/sh.t")" != 1 ]; then
  problem "uploads sharing stripe $sx's buffer: busy PUT/PATCH $1/$2, cut-off $3 ($4 head entries left), DELETE $5, T $6 (read back: $(cat "$tmp/sh.t")), D $7 then read $8, $9 while T was held (want 409 409 400 0 200 201 409 404 synced, read back 1)"
else
  start_ats "$tmp/sh" "$tmp/sh.ts"
  ts=$(ats_status "$url_t" "$tmp/ats.t")
  cs=$(ats_status "$url_c" /dev/null)
  ds=$(ats_status "$url_d" /dev/null)
  stop_ats "$tmp/sh.ts"
  if [ "$ts" != 200 ] || [ "$(sha256sum < "$tmp/ats.t" | cut -d' ' -f1)" != "$(gate_sha 5000000 1200000)" ] || [ "$cs" = 200 ] || [ "$ds" = 200 ]; then
    problem "ATS after uploads sharing a buffer: T $ts, the cut-off one $cs, the deleted one $ds (want 200 as sent, not served, not served)"
  else
    echo "uploads sharing stripe $sx's buffer: a second PUT and a PATCH of one under way refused (409), one cut off dropped alone (no head entry left), one whose URL was deleted meanwhile not filed (409, then a miss); the held one, synced over while held, stored and read back; ATS serves it, and neither of the others"
  fi
fi

# SIGTERM with two uploads held on one stripe: a prompt stop, the
# directories written; ATS serves what was stored before, neither upload.
copy "$tmp/term"
start_d "$tmp/term" "$tmp/term.log"
url_q=$(on_x 13)
set -- $(put 4 "$url_q")
[ "$1 $2 $3" = "201 200 1" ] || problem "term: $url_q not stored: $*"
gate_put Q1 "$(on_x 14)" 5000000 1200000
gate_put Q2 "$(on_x 15)" 5000000 2300000
t0=$(now_ms)
kill -TERM "$d_pid"
if wait "$d_pid"; then term_exit=0; else term_exit=$?; fi
d_pid=
term_ms=$(($(now_ms) - t0))
kill "$Q1_pid" "$Q2_pid" 2> /dev/null || true
{ wait "$Q1_pid"; } 2> /dev/null || true
{ wait "$Q2_pid"; } 2> /dev/null || true
start_ats "$tmp/term" "$tmp/term.ts"
qs=$(ats_status "$url_q" "$tmp/ats.q")
q1=$(ats_status "$(on_x 14)" /dev/null)
q2=$(ats_status "$(on_x 15)" /dev/null)
stop_ats "$tmp/term.ts"
if [ "$term_exit" != 0 ] || ! grep -q "directories written" "$tmp/term.log" || [ "$term_ms" -ge 5000 ]; then
  problem "SIGTERM with two uploads held: exit $term_exit after $term_ms ms: $(tail -3 "$tmp/term.log")"
elif [ "$qs" != 200 ] || ! cmp -s "$tmp/ats.q" "$tmp/o4.body" || [ "$q1" = 200 ] || [ "$q2" = 200 ]; then
  problem "ATS after SIGTERM with two uploads held: stored $qs, uploads $q1 $q2 (want 200 as stored, not served, not served)"
else
  echo "SIGTERM with two uploads held on stripe $sx: stopped in $term_ms ms, directories written; ATS serves what was stored, neither upload"
fi
rm -rf "$tmp/term"

# 3. An upload held while others write more than a lap of its stripe.
copy "$tmp/lap"
D_ARGS="--body-timeout 120" start_d "$tmp/lap" "$tmp/lap.log"
lap=$(curl -s "http://127.0.0.1:$dport/v1/stripes" | python3 -I -c '
import json, sys
s = sys.argv[1].split(":")
for x in json.load(sys.stdin):
    if x["span_index"] == int(s[0]) and x["block_index"] == int(s[1]):
        print(x["len"])' "$sx")
url_l=$(on_x 20)
gate_put L "$url_l" 5000000 1200000
written=0 n=40 refused=
while [ "$written" -le $((lap + 16000000)) ]; do
  u=$(on_x $((n - 19)))
  [ "$u" != "$url_l" ] || { n=$((n + 1)); continue; }
  object "$n" 3000000
  set -- $(put "$n" "$u")
  [ "$1" = 201 ] || refused="$refused $u:$1"
  rm -f "$tmp/o$n" "$tmp/o$n.body"
  written=$((written + 3000000))
  n=$((n + 1))
done
touch "$tmp/L.go"
wait "$L_pid" || true
l_status=$(tail -1 "$tmp/L.out" | cut -d' ' -f1)
l_get=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$url_l")" || echo 000)
stop_d "$tmp/lap.log"
start_ats "$tmp/lap" "$tmp/lap.ts"
l_ats=$(ats_status "$url_l" /dev/null)
stop_ats "$tmp/lap.ts"
if [ -n "$refused" ]; then
  problem "lap: stores refused while one upload was held:$refused"
elif [ "$l_status $l_get" != "409 404" ] || [ "$l_ats" = 200 ]; then
  problem "an upload held over a lap of other stores: $l_status, then read $l_get, ATS $l_ats (want 409, 404, not served)"
else
  echo "an upload held while $((written / 1000000)) MB of other stores lapped its stripe ($((lap / 1000000)) MB): refused once done (409), a miss for cyclone-d and ATS"
fi
rm -rf "$tmp/lap"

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

# 5. Negative controls.
held ctl one_lock 4
set -- $(cat "$tmp/ctl.res")
if [ "$1" = "201,200,1" ] && [ "$2" -ge 2500 ]; then
  echo "control one_lock: the store to stripe $sy waited $2 ms for the upload held on $sx"
else
  problem "control one_lock: the store to stripe $sy answered $1 after $2 ms; the check would not see stores serialized"
fi
held ctl2 hold_stripe 4
set -- $(cat "$tmp/ctl2.res")
if [ "$3" = waiting ]; then
  echo "control hold_stripe: the store to stripe $sx waited for the upload held there"
else
  problem "control hold_stripe: the store to stripe $sx was $3 after 2 s; the check would not see stores to one stripe serialized"
fi
shared ctl3 drop_all
if [ "$(cat "$tmp/ctl3.t")" = 0 ]; then
  echo "control drop_all: with the cut-off upload dropping every Doc in the buffer, the held upload no longer reads back"
else
  problem "control drop_all: the held upload still reads back; the check would not see another store's Docs dropped"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
