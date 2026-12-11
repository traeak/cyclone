#!/bin/sh
# Read throughput: cyclone-d against ATS serving the same cache.
#
# A copy of the wrapped fixture's span gets ATS's startup recovery
# (cyclone-d --writable started and stopped) and then objects from
# cyc-insert: 1000 of 8 KB (s), 100 of 256 KB (m) and 10 of 4 MB (l, in
# several fragments). Identical copies are then served, the origin
# stopped, by:
#   ats        ATS as a forward cache, its RAM cache at its default size
#   ats-noram  ATS with proxy.config.cache.ram_cache.size 0 (every hit read
#              from the span, as cyclone-d reads it)
#   cyclone-d  GET /v1/body?url=U, directories in memory
# Each is driven by h2load over HTTP/1.1 (keep-alive) for each size at 1,
# 16 and 64 connections, cycling through that size's URLs. ATS gets
# Cache-Control: only-if-cached, so a miss would show as a non-2xx; every
# response must be a 2xx. The spans sit in the page cache throughout: this
# measures the request path, not the disk.
#
# Reported: requests a second, median and 99th percentile time per
# request, MB/s, and CPU
# seconds the server process used per 1000 requests (from /proc, warm-up
# included). h2load runs on the same machine.
#
# ATS's records.yaml here is ATS's defaults but for the port and remap: the
# fixture's own turns debug logging on for a tag logged on every request.
#
# ATS_PREFIX must be a Release build (CMAKE_BUILD_TYPE=Release): a Debug
# one, such as the one the checks may use, is several times slower.
#
# usage: tools/fixture/bench.sh WRAPPED_FIXTURE ATS_PREFIX [SECONDS]
# KEEP=1 keeps the scratch directory. Needs h2load and a ReleaseFast build.
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX [SECONDS]}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX [SECONDS]}" && pwd)
secs=${3:-10}
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18097
dport=18098
origin=http://127.0.0.1:18081
tmp=$(mktemp -d)
ts_pid=
d_pid=
problems=0
cleanup() {
  if [ -n "$ts_pid" ]; then kill "$ts_pid" 2>/dev/null || true; fi
  if [ -n "$d_pid" ]; then kill "$d_pid" 2>/dev/null || true; fi
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
problem() {
  echo "problem: $*"
  problems=$((problems + 1))
}
command -v h2load > /dev/null || { echo "needs h2load (nghttp2)"; exit 2; }
spans_of() { echo "--span $1/span0.db --seed $fix/spans/span0.db"; }

# The cache.
mkdir -p "$tmp/base"
cp --sparse=always "$fix/spans/span0.db" "$tmp/base/span0.db"
"$bin/cyclone-d" $(spans_of "$tmp/base") --writable --listen "127.0.0.1:$dport" > "$tmp/d.log" 2>&1 &
d_pid=$!
for _ in $(seq 100); do curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break; sleep 0.1; done
kill -TERM "$d_pid"; wait "$d_pid"; d_pid=
python3 -I - "$tmp" <<'PY'
import email.utils, hashlib, sys
tmp = sys.argv[1]
for kind, size in (("s", 8192), ("m", 262144), ("l", 4194304)):
    body = (hashlib.sha256(kind.encode()).digest() * (size // 32 + 1))[:size]
    head = ("HTTP/1.1 200 OK\r\nDate: %s\r\nContent-Type: application/octet-stream\r\n"
            "Content-Length: %d\r\nCache-Control: public, max-age=86400\r\n\r\n"
            % (email.utils.formatdate(usegmt=True), size))
    open("%s/%s.resp" % (tmp, kind), "wb").write(head.encode() + body)
PY
set --
for kind in s m l; do
  case $kind in s) count=1000 ;; m) count=100 ;; l) count=10 ;; esac
  i=1
  : > "$tmp/$kind.urls"
  while [ $i -le $count ]; do
    set -- "$@" "$origin/bench/$kind/$i" "$tmp/$kind.resp"
    echo "$origin/bench/$kind/$i" >> "$tmp/$kind.urls"
    i=$((i + 1))
  done
done
"$bin/cyc-insert" $(spans_of "$tmp/base") "$@" > "$tmp/insert.out" 2> "$tmp/insert.err" ||
  { echo "cyc-insert failed: $(tail -2 "$tmp/insert.err")"; exit 1; }
echo "cache: $(grep -c 'inserted:' "$tmp/insert.out") objects inserted ($(tail -1 "$tmp/insert.out" | cut -f2))"

# ATS's runroot, with records ATS's defaults but for ports and remap.
rr=$tmp/runroot
"$prefix/bin/traffic_layout" init --path "$rr" --copy-style soft --absolute > /dev/null 2>&1 || true
sed -i -e "s|^runtimedir:.*|runtimedir: $rr/var/run|" -e "s|^logdir:.*|logdir: $rr/var/log/trafficserver|" \
  -e "s|^cachedir:.*|cachedir: $rr/var/cache|" "$rr/runroot.yaml"
mkdir -p "$rr/var/run" "$rr/var/cache" "$rr/var/log/trafficserver"
etc=$(sed -n 's/^sysconfdir: *//p' "$rr/runroot.yaml")
cat > "$etc/records.yaml" <<EOF
records:
  admin:
    user_id: "#-1"
  http:
    server_ports: "$proxy_port"
  url_remap:
    remap_required: 1
EOF
echo "map http://origin.test/ $origin/" > "$etc/remap.config"
start_ats() { # SPAN_DIR [RAM_CACHE_SIZE]
  cat > "$etc/storage.yaml" <<EOF
cache:
  spans:
    - name: span0
      path: $1/span0.db
      size: 160M
      hash_seed: $fix/spans/span0.db
  volumes:
    - id: 1
      size: 100%
EOF
  log_at=$(wc -c < "$rr/var/log/trafficserver/diags.log" 2> /dev/null || echo 0)
  if [ -n "${2:-}" ]; then
    PROXY_CONFIG_CACHE_RAM_CACHE_SIZE=$2 PROXY_CONFIG_HTTP_CACHE_WHEN_TO_REVALIDATE=3 \
      "$prefix/bin/traffic_server" --run-root="$rr/runroot.yaml" > "$tmp/ts.log" 2>&1 &
  else
    PROXY_CONFIG_HTTP_CACHE_WHEN_TO_REVALIDATE=3 \
      "$prefix/bin/traffic_server" --run-root="$rr/runroot.yaml" > "$tmp/ts.log" 2>&1 &
  fi
  ts_pid=$!
  for _ in $(seq 100); do curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" && break; sleep 0.2; done
  curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" || { echo "ATS did not start: $(tail -3 "$tmp/ts.log")"; exit 1; }
  # ATS answers on its port before its cache is initialized, and
  # proxies without caching until then: wait for "cache enabled"
  # (CacheProcessor::cacheInitialized), or "cache disabled", which every
  # failure ends with; not the bare word ("read while writing disabled").
  for _ in $(seq 600); do
    tail -c +$((log_at + 1)) "$rr/var/log/trafficserver/diags.log" 2> /dev/null | grep -q -e "cache enabled" -e "cache disabled" && break
    kill -0 $ts_pid 2> /dev/null || break
    sleep 0.05
  done
}
stop_ats() { kill -TERM "$ts_pid"; wait "$ts_pid" || true; ts_pid=; }

# uris SERVER KIND: h2load's input file.
uris() {
  if [ "$1" = cyclone-d ]; then
    sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e "s|^|http://127.0.0.1:$dport/v1/body?url=|" "$tmp/$2.urls"
  else
    sed -e "s|^$origin/|http://127.0.0.1:$proxy_port/|" "$tmp/$2.urls"
  fi
}
ticks() { awk '{ print $14 + $15 }' "/proc/$1/stat"; }
hz=$(getconf CLK_TCK)

printf '%-10s %-4s %5s %10s %10s %10s %9s %14s\n' server size conns "req/s" "p50 ms" "p99 ms" "MB/s" "cpu s/1k req" | tee "$tmp/results"
# run SERVER PID
run() {
  for kind in s m l; do
    uris "$1" "$kind" > "$tmp/uris"
    # Warm the server and check it serves: every response a 2xx.
    set -- "$1" "$2"
    if [ "$1" = cyclone-d ]; then extra=; else extra="-H :authority:origin.test -H cache-control:only-if-cached"; fi
    # shellcheck disable=SC2086
    h2load --h1 -c 4 -n "$(($(wc -l < "$tmp/uris") * 2))" -i "$tmp/uris" $extra > "$tmp/warm.out" 2>&1 || true
    ok=$(sed -n 's/^status codes: \([0-9]*\) 2xx.*/\1/p' "$tmp/warm.out")
    want=$(($(wc -l < "$tmp/uris") * 2))
    [ "${ok:-0}" -eq "$want" ] || problem "$1 $kind: warm-up $ok of $want answered 2xx: $(grep -e '^status codes' -e '^requests' "$tmp/warm.out" | tr '\n' ' ')"
    for c in 1 16 64; do
      t=$((c < 8 ? c : 8))
      before=$(ticks "$2")
      # shellcheck disable=SC2086
      h2load --h1 -c "$c" -t "$t" -D "$secs" -i "$tmp/uris" $extra > "$tmp/h2.out" 2>&1 || true
      after=$(ticks "$2")
      python3 -I - "$tmp/h2.out" "$1" "$kind" "$c" "$before" "$after" "$hz" <<'PY' | tee -a "$tmp/results"
import re, sys
text = open(sys.argv[1]).read()
server, kind, c, before, after, hz = sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6]), int(sys.argv[7])
fin = re.search(r"finished in ([\d.]+)s, ([\d.]+) req/s, ([\d.]+)([KMG]?)B/s", text)
req = re.search(r"requests: (\d+) total, \d+ started, (\d+) done, (\d+) succeeded, (\d+) failed", text)
codes = re.search(r"status codes: (\d+) 2xx", text)
lat = re.search(r"^request\s*:\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)", text, re.M)
if not (fin and req and codes and lat):
    print("%-10s %-4s %5d  h2load output not understood" % (server, kind, c))
    sys.exit()
rate = float(fin.group(2))
mbs = float(fin.group(3)) * {"": 1e-6, "K": 1e-3, "M": 1, "G": 1e3}[fin.group(4)]
done, ok2 = int(req.group(3)), int(codes.group(1))
def ms(m):
    return float(m[:-2]) if m.endswith("ms") else float(m[:-2]) / 1000 if m.endswith("us") else float(m[:-1]) * 1000
cpu = (after - before) / hz
# h2load counts status codes of responses finished outside the measured
# window too, so more 2xx than requests done is normal; fewer is not.
note = "" if ok2 >= done else "  (%d of %d 2xx)" % (ok2, done)
print("%-10s %-4s %5d %10.0f %10.3f %10.3f %9.0f %14.3f%s" % (server, kind, c, rate, ms(lat.group(3)), ms(lat.group(5)), mbs, cpu / done * 1000 if done else 0, note))
PY
    done
  done
}

for server in ats ats-noram cyclone-d; do
  mkdir -p "$tmp/$server"
  cp --sparse=always "$tmp/base/span0.db" "$tmp/$server/span0.db"
  case $server in
    ats) start_ats "$tmp/$server"; run ats "$ts_pid"; stop_ats ;;
    ats-noram) start_ats "$tmp/$server" 0; run ats-noram "$ts_pid"; stop_ats ;;
    cyclone-d)
      "$bin/cyclone-d" $(spans_of "$tmp/$server") --listen "127.0.0.1:$dport" > "$tmp/d.log" 2>&1 &
      d_pid=$!
      for _ in $(seq 100); do curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break; sleep 0.1; done
      run cyclone-d "$d_pid"
      kill -TERM "$d_pid"; wait "$d_pid" || true; d_pid= ;;
  esac
done
grep -q "2xx)" "$tmp/results" && problem "some responses were not 2xx (see the table)"
echo "$problems problems"
[ "$problems" -eq 0 ]
