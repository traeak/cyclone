# Helpers shared by the check scripts that run ATS on the wrapped fixture
# (check-insert-wrapped.sh, check-store.sh). Sourced, not run: the caller
# sets fix (the fixture), tmp (a scratch directory), here, bin, prefix
# (ATS_PREFIX), proxy_port, problems=0 and ts_pid= first, and kills
# $ts_pid on exit.

problem() {
  echo "problem: $*"
  problems=$((problems + 1))
}
w() { python3 -I "$here/wrapped.py" "$@"; }

copy() { # DIR
  mkdir -p "$1"
  cp --sparse=always "$fix/spans/span0.db" "$1/span0.db"
}
spans_of() { # DIR
  echo "--span $1/span0.db --seed $fix/spans/span0.db"
}

# compare NAME EXPECT GOT: every URL in EXPECT (url, sha) served with that
# body, every other URL not served.
compare() {
  out=$(python3 -I - "$2" "$3" <<'PY'
import sys
want = dict(l.rstrip("\n").split("\t") for l in open(sys.argv[1]) if l.strip())
bad = []
for l in open(sys.argv[2]):
    url, status, sha = l.rstrip("\n").split("\t")
    if url in want:
        if status != "200" or sha != want[url]:
            bad.append(f"{url} not served as it must be ({status})")
    elif status == "200":
        bad.append(f"{url} served, but it must be lost")
print(len(want))
for b in bad[:5]:
    print(b)
if len(bad) > 5:
    print(f"... {len(bad)} in all")
PY
)
  n=$(echo "$out" | head -1)
  rest=$(echo "$out" | tail -n +2)
  if [ -n "$rest" ]; then
    problem "$1: $rest"
    return 1
  fi
  echo "$1: $n served as they must be, the rest not"
}

start_ats() { # SPAN_DIR LOG (span_size: storage.yaml size, default 160M)
  # A job (alts-lib.sh) has its own runroot, for its own port.
  rr=${job_rr:-$tmp/runroot}
  if [ ! -d "$rr" ]; then
    "$prefix/bin/traffic_layout" init --path "$rr" --copy-style soft --absolute >/dev/null 2>&1 || true
    sed -i -e "s|^runtimedir:.*|runtimedir: $rr/var/run|" -e "s|^logdir:.*|logdir: $rr/var/log/trafficserver|" \
      -e "s|^cachedir:.*|cachedir: $rr/var/cache|" "$rr/runroot.yaml"
    mkdir -p "$rr/var/run" "$rr/var/cache"
    etc=$(sed -n 's/^sysconfdir: *//p' "$rr/runroot.yaml")
    fetc=$(sed -n 's/^sysconfdir: *//p' "$fix/runroot/runroot.yaml")
    sed "s/server_ports: .*/server_ports: \"$proxy_port\"/" "$fetc/records.yaml" > "$etc/records.yaml"
    cp "$fetc/remap.config" "$etc/remap.config"
  fi
  etc=$(sed -n 's/^sysconfdir: *//p' "$rr/runroot.yaml")
  logdir=$rr/var/log/trafficserver
  # traffic_layout copies the install's own logs; each start has none.
  rm -rf "$logdir"
  mkdir -p "$logdir"
  cat > "$etc/storage.yaml" <<EOF
cache:
  spans:
    - name: span0
      path: $1/span0.db
      size: ${span_size:-160M}
      hash_seed: $fix/spans/span0.db
  volumes:
    - id: 1
      size: 100%
EOF
  # The fixture's responses are fresh for a day after it was recorded; ATS
  # is told to treat cached objects as never stale (when_to_revalidate 3),
  # unless the caller sets when_to_revalidate.
  PROXY_CONFIG_HTTP_CACHE_WHEN_TO_REVALIDATE=${when_to_revalidate:-3} \
    "$prefix/bin/traffic_server" --run-root="$rr/runroot.yaml" > "$2" 2>&1 &
  ts_pid=$!
  for _ in $(seq 400); do
    curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" && break
    sleep 0.05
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
  # Not silently: requests before it would go uncached.
  if ! grep -q -e "cache enabled" -e "cache disabled" "$logdir/diags.log" 2> /dev/null; then problem "ATS's cache not ready after 30 s: $(tail -3 "$2")"; fi
}
# settle: waits until the running ATS has no cache operation under way:
# every proxy.process.cache.*.active gauge at 0 (a CacheVC counts until it
# is freed, free_CacheVCCommon, after its write is done). So a write a
# response started is finished before the next request or a stop.
settle() {
  for _ in $(seq 500); do
    if "$prefix/bin/traffic_ctl" --run-root="$rr/runroot.yaml" metric match 'proxy\.process\.cache\.[a-z]*\.active$' 2> /dev/null |
      awk 'NF == 2 { n++ } $2 != 0 { busy = 1 } END { exit (busy || n == 0) }'; then
      return 0
    fi
    sleep 0.02
  done
  problem "ATS's cache operations did not finish in 10 s"
}
stop_ats() { # LOG [cleared]: keeps recovery's lines in LOG.recovery; with
  # "cleared", recovery clearing the whole directory is expected
  if ! kill -TERM $ts_pid 2>/dev/null; then
    echo "  (ATS had exited: $(grep -h -m1 -i -e 'fatal' -e 'assert' -e 'failed' "$1" "$logdir/diags.log" 2>/dev/null | head -1))"
  elif [ -n "${quick_stop:-}" ]; then
    # A stop takes about a second: SignalContinuation sees the signal
    # within 500 ms, stopping the JSON-RPC server waits out its accept
    # poll (up to 1 s), and after the directory sync the main thread looks
    # for the end of the event system once a second (sleep(1) in main).
    # With quick_stop set, the last of these is saved: ATS is killed once it logs its
    # directory sync done (sync_cache_dir_on_shutdown; the fixture's
    # dir_sync debug tag): the spans are final then (shm directories are
    # off, and nothing after the sync in AutoStopCont writes them; the
    # spans were compared byte for byte at that line and after the exit),
    # and diags.log is line-buffered.
    for _ in $(seq 3000); do
      if grep -q "shutdown sync done" "$1" 2> /dev/null; then
        kill -KILL $ts_pid 2> /dev/null || true
        break
      fi
      kill -0 $ts_pid 2> /dev/null || break
      sleep 0.01
    done
  fi
  { wait $ts_pid; } 2> /dev/null || true
  ts_pid=
  grep -h -e "recovery clearing offsets" -e "no valid directory found while recovering" "$logdir/diags.log" > "$1.recovery" || true
  bad=$(cat "$1" "$logdir/diags.log" 2>/dev/null |
    grep -i -e "clearing the disk" -e "clearing cache directory" -e "bad footer" -e "no valid directory" || true)
  if [ -n "$bad" ] && [ "${2:-}" != cleared ]; then problem "ATS log: $bad"; fi
}
# ats DIR NAME [cleared]: ATS on DIR's copy; what it serves of all in
# NAME.got.
ats() {
  start_ats "$1" "$tmp/$2.ts"
  w fetch "$proxy_port" "$tmp/all" > "$tmp/$2.got"
  stop_ats "$tmp/$2.ts" "${3:-}"
}

# predict DIR NAME: before ATS starts on DIR's copy as NAME (it writes
# the directory it recovers), what cyclone predicts recovery does, and
# what cyclone reads with --recover.
predict() {
  "$bin/cyc-doc" stripe $(spans_of "$1") --recover | sed -n 's/^recovery *//p' > "$tmp/$2.pred"
  w read "$bin" "$(spans_of "$1") --recover" "$tmp/all" > "$tmp/$2.rec"
}
# recovered NAME [range]: the prediction matches the recovery ATS logged,
# and (unless "range") cyclone with --recover served what ATS served.
recovered() {
  pred=$(cat "$tmp/$1.pred")
  logged=$(cat "$tmp/$1.ts.recovery")
  case $pred in
    "clears offsets "*)
      want=$(echo "$pred" | sed 's/^clears offsets \(\[[0-9]*, [0-9]*\]\).*\(sync_serial [0-9]* next [0-9]*\)$/\1 \2/')
      got=$(echo "$logged" | sed -n 's/.*recovery clearing offsets of Stripe .* : //p' | head -1) ;;
    "clears the whole directory"*)
      want="the whole directory"
      got=$(echo "$logged" | grep -q "no valid directory found while recovering" && echo "the whole directory" || true) ;;
    *)
      want=$pred
      got=$logged ;;
  esac
  if [ "$want" != "$got" ]; then
    problem "$1: cyclone predicts recovery clears $want; ATS logged: $logged"
    return
  fi
  if [ "${2:-}" = range ]; then
    echo "$1: recovery clears $want, as ATS logged"
    return
  fi
  out=$(same "$tmp/$1.rec" "$tmp/$1.got")
  if [ -n "$out" ]; then
    problem "$1: cyclone with --recover and ATS differ: $out"
    return
  fi
  echo "$1: recovery clears $want, as ATS logged; cyclone with --recover serves the $(awk -F'\t' '$2 == 200' "$tmp/$1.got" | wc -l) ATS served"
}
# same A B: the same URLs served, with the same bodies; prints differences.
same() {
  python3 -I - "$1" "$2" <<'PY2'
import sys
def load(p):
    return {u: (s == "200", h if s == "200" else "-") for u, s, h in (l.rstrip("\n").split("\t") for l in open(p) if l.strip())}
a, b = load(sys.argv[1]), load(sys.argv[2])
diff = sorted(u for u in a.keys() | b.keys() if a.get(u) != b.get(u))
if diff:
    print(f"{len(diff)} URLs, first {diff[0]}: {a.get(diff[0])} and {b.get(diff[0])}")
PY2
}
# diff_bytes A B: "same N" when the files are equal but for N bytes of
# create_time (8 bytes at 8 in a stripe header or footer: after a stripe
# magic at a store block, in both files), else what differs.
diff_bytes() {
  python3 -I - "$1" "$2" <<'PY'
import sys
a, b = open(sys.argv[1], "rb").read(), open(sys.argv[2], "rb").read()
if len(a) != len(b):
    print(f"sizes differ: {len(a)} and {len(b)}"); sys.exit()
magic = (0xF1D0F00D).to_bytes(4, "little")
bad, masked, step = [], 0, 1 << 16
for base in range(0, len(a), step):
    if a[base:base + step] == b[base:base + step]:
        continue
    for o in range(base, min(base + step, len(a))):
        if a[o] != b[o]:
            p = o - o % 8 - 8
            if p % 8192 == 0 and a[p:p + 4] == magic == b[p:p + 4]:
                masked += 1
            else:
                bad.append(o)
print(f"{len(bad)} bytes differ, first at {bad[0]}" if bad else f"same {masked}")
PY
}
# ats_init_kill DIR LOG: ATS started on DIR and killed once its cache is
# initialized, before any sync: the spans hold what it wrote at start
# (a directory cleared, a recovery written back).
ats_init_kill() {
  start_ats "$1" "$2"
  for _ in $(seq 400); do
    grep -q "total_cache_bytes" "$2" && break
    sleep 0.05
  done
  grep -q "total_cache_bytes" "$2" || problem "ATS did not initialize its cache: $(tail -2 "$2")"
  kill -KILL $ts_pid 2>/dev/null || true
  { wait $ts_pid; } 2>/dev/null || true
  ts_pid=
}
