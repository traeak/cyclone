#!/bin/sh
# cyc-insert on a stripe that has wrapped (the wrapped fixture, made by
# make-fixture.sh ... wrapped): Docs go over the previous lap's oldest
# objects and around the stripe's end, as ATS's writer puts them.
#
# usage: tools/fixture/check-insert-wrapped.sh WRAPPED_FIXTURE [ATS_PREFIX]
#
# INSERT_OBJECTS (default 20) sets how many 3 MB objects part 1 inserts;
# 35 come within a few MB of the longest run cyc-insert accepts.
#
# Which objects must still be served is worked out from where their Docs
# are (wrapped.py): those in the space written, those whose head or
# earliest fragment from the previous lap lies within AGG_SIZE after the
# new agg_pos (dir_agg_valid), and, for ATS, those its recovery clears on
# start, as it logs. Each check compares that with what is served, URL by
# URL, body included.
#
#  1. cyclone: INSERT_OBJECTS objects of 3 MB inserted from the middle of the stripe
#     wrap it; cyclone reads them back, and reads exactly the recorded
#     objects that must survive.
#  2. refusals that change nothing: a run of more than a lap less 20 MB, and
#     a pinned entry in the space to be written.
#  3. with ATS_PREFIX: ATS on an untouched copy (the baseline: its recovery
#     alone loses some), then on the inserted copy: it serves the inserted
#     objects and exactly the recorded ones that must survive.
#  4. an insert cut short after its Docs: ATS loses what the Docs overwrote
#     and nothing else.
#  5. ATS's startup recovery, ported (recover.zig): for every ATS start
#     on a copy cyclone changed, `cyc-doc stripe --recover` predicts the
#     range ATS logs clearing (or that it clears the whole directory), and
#     cyclone reading with --recover serves exactly what ATS served. The
#     runs cut short include ones longer than cyc-insert allows
#     (long_run_no_directory): one whose recovery clears the whole
#     directory, one just shorter, and one that went past the old
#     write_pos, where recovery clears little and leaves entries on
#     overwritten space (only its range is compared: a debug ATS aborts
#     reading one). Negative control: on the untouched copy, reads
#     without --recover differ from ATS's.
#  6. Negative control: a wrap that keeps phase and cycle must not pass the
#     check of part 3.
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE [ATS_PREFIX]}" && pwd)
prefix=${2:-}
[ -n "$prefix" ] && prefix=$(cd "$prefix" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
origin=http://127.0.0.1:18081
proxy_port=18092
origin_port=18081
tmp=$(mktemp -d)
ts_pid=
origin_pid=
cleanup() {
  [ -n "$ts_pid" ] && kill "$ts_pid" 2>/dev/null
  [ -n "$origin_pid" ] && kill "$origin_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
problems=0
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

awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" > "$tmp/recorded"
w snapshot "$bin" "$(spans_of "$fix/spans")" "$tmp/recorded" > "$tmp/snap.json"
w header "$bin" "$(spans_of "$fix/spans")" > "$tmp/before.json"

# The objects to insert: bodies of about 3 MB, 60 MB in all by default,
# from the middle of a 128 MB stripe, so the run wraps.
count=${INSERT_OBJECTS:-20}
: > "$tmp/new"
set --
for n in $(seq 1 "$count"); do
  len=$((3000000 + n * 7))
  head -c "$len" /dev/urandom > "$tmp/r$n.body"
  { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$len"; cat "$tmp/r$n.body"; } > "$tmp/r$n"
  printf '%s/ins/%s\t%s\n' "$origin" "$n" "$(sha256sum < "$tmp/r$n.body" | cut -d' ' -f1)" >> "$tmp/new"
  set -- "$@" "$origin/ins/$n" "$tmp/r$n"
done
cut -f1 "$tmp/new" > "$tmp/new.urls"
cat "$tmp/recorded" "$tmp/new.urls" > "$tmp/all"

# 1. cyclone.
copy "$tmp/a"
"$bin/cyc-insert" $(spans_of "$tmp/a") "$@" > "$tmp/a.out" 2>&1 || problem "cyc-insert failed: $(tail -3 "$tmp/a.out")"
grep -q "(wrapped; phase 0, cycle 2)" "$tmp/a.out" || problem "the insert did not wrap the stripe: $(tail -1 "$tmp/a.out")"
w header "$bin" "$(spans_of "$tmp/a")" > "$tmp/a.json"
w expect "$tmp/snap.json" "$tmp/before.json" "$tmp/a.json" > "$tmp/a.expect" 2> "$tmp/a.note"
lost=$(sed -n 's/.* lost //p' "$tmp/a.note")
[ "${lost:-0}" -gt 0 ] || problem "the insert overwrote no recorded object; the check would not see a wrong one"
cat "$tmp/a.expect" "$tmp/new" > "$tmp/a.want"
w read "$bin" "$(spans_of "$tmp/a")" "$tmp/all" > "$tmp/a.got"
compare "cyclone after the insert ($lost recorded objects overwritten)" "$tmp/a.want" "$tmp/a.got" || true

# The directory left: every entry it no longer trusts is one ATS also leaves
# (the other phase, overwritten: behind agg_pos); the wrap's cleanup
# removed the rest. Bytes changed only in the directory copies and the
# space written.
"$bin/cyc-doc" dir $(spans_of "$tmp/a") --entries --json > "$tmp/a.dir.json"
cmp -l "$fix/spans/span0.db" "$tmp/a/span0.db" | awk '{print $1 - 1}' > "$tmp/a.diff" || true
out=$(python3 -I - "$tmp/a.dir.json" "$tmp/before.json" "$tmp/a.json" "$tmp/a.diff" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))[0]
before, h = json.load(open(sys.argv[2])), json.load(open(sys.argv[3]))
bad = [e for e in d["entries"] if not e["valid"] and not (e["phase"] != h["phase"] and e["offset"] < h["agg_pos"])]
if bad:
    print(f"{len(bad)} entries no longer trusted that ATS would have cleaned, first at {bad[0]['offset']}")
written = [(before["write_pos"], h["end"]), (h["start"], h["write_pos"])]
dirs = (min(before["copy"], h["copy"]), h["start"])
outside = [o for o in map(int, open(sys.argv[4]).read().split())
           if not (dirs[0] <= o < dirs[1] or any(lo <= o < hi for lo, hi in written))]
if outside:
    print(f"{len(outside)} bytes changed outside the directories and the space written, first at {outside[0]}")
PY
)
if [ -n "$out" ]; then problem "$out"; else echo "directory: only stale entries ATS also leaves; bytes changed only where written"; fi

# 2. Refusals.
copy "$tmp/r"
long= # 60 objects, 180 MB: more than a lap
for n in $(seq 1 60); do long="$long $origin/long/$n $tmp/r$(((n - 1) % count + 1))"; done
if "$bin/cyc-insert" $(spans_of "$tmp/r") --dry-run $long > "$tmp/r.out" 2>&1; then
  problem "an insert of more than a lap succeeded"
fi
grep -q "refused: more than the stripe holds" "$tmp/r.out" || problem "no object refused for the run's length: $(tail -2 "$tmp/r.out")"
cmp -s "$tmp/r/span0.db" "$fix/spans/span0.db" || problem "a dry run changed the span"
# A pinned entry in the space to be written: the first recorded object whose
# head is just after write_pos.
copy "$tmp/p"
python3 -I - "$tmp/snap.json" "$tmp/before.json" "$tmp/p/span0.db" "$bin" "$(spans_of "$tmp/p")" > "$tmp/p.url" <<'PY'
import json, re, shlex, struct, subprocess, sys
snap, h = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
url = min((i["docs"][0]["at"], u) for u, i in snap.items() if i["hit"] and i["docs"][0]["at"] >= h["write_pos"])[1]
out = subprocess.run([f"{sys.argv[4]}/cyc-lookup", *shlex.split(sys.argv[5]), url], capture_output=True, text=True).stdout
seg = int(re.search(r"segment (\d+), bucket", out).group(1))
idx = int(re.search(r"index (\d+)", out).group(1))
buckets = json.loads(subprocess.run([f"{sys.argv[4]}/cyc-doc", "stripe", *shlex.split(sys.argv[5]), "--json"],
                                    capture_output=True, text=True).stdout)[0]["buckets"]
# Entries follow an 8 KB header (one segment: ROUND_TO_STORE_BLOCK).
at = h["copy"] + 8192 + (seg * buckets * 4 + idx) * 10 + 4
with open(sys.argv[3], "r+b") as f:
    f.seek(at)
    w2 = struct.unpack("<H", f.read(2))[0]
    f.seek(at)
    f.write(struct.pack("<H", w2 | 1 << 14))
print(url)
PY
cp --sparse=always "$tmp/p/span0.db" "$tmp/p/span0.marked"
"$bin/cyc-lookup" $(spans_of "$tmp/p") "$(cat "$tmp/p.url")" | grep -q "pinned" || problem "could not pin $(cat "$tmp/p.url")"
# With --replace of a cached object first: refused, it must stay.
keep=$(awk -F'\t' '$3 == 200 { print $1; exit }' "$fix/served.tsv")
if "$bin/cyc-insert" $(spans_of "$tmp/p") --replace "$keep" "$tmp/r1" "$@" > "$tmp/p.out" 2>&1; then
  problem "an insert over a pinned object succeeded"
fi
n=$(grep -c "refused: a pinned object" "$tmp/p.out" || true)
[ "$n" = $((count + 1)) ] || problem "$n of $((count + 1)) objects refused for the pinned one: $(tail -2 "$tmp/p.out")"
cmp -s "$tmp/p/span0.db" "$tmp/p/span0.marked" || problem "refusing for a pinned object changed the span"
"$bin/cyc-lookup" $(spans_of "$tmp/p") "$keep" | grep -q "^result *hit" || problem "the refused --replace removed $keep"
echo "refused, changing nothing: a run of more than a lap, inserts over a pinned object (one with --replace)"
rm -rf "$tmp/r" "$tmp/p"

if [ -z "$prefix" ]; then
  echo "skip ATS (no ATS_PREFIX)"
  echo "$problems problems"
  [ "$problems" = 0 ]
  exit
fi

# 3. ATS.
start_ats() { # SPAN_DIR LOG
  rr=$tmp/runroot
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
  logdir=$rr/var/log/trafficserver
  # traffic_layout copies the install's own logs; each start has none.
  rm -rf "$logdir"
  mkdir -p "$logdir"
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
  # The fixture's responses are fresh for a day after it was recorded; ATS
  # is told to treat cached objects as never stale (when_to_revalidate 3).
  PROXY_CONFIG_HTTP_CACHE_WHEN_TO_REVALIDATE=3 \
    "$prefix/bin/traffic_server" --run-root="$rr/runroot.yaml" > "$2" 2>&1 &
  ts_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$proxy_port/" && return 0
    sleep 0.2
  done
  problem "ATS did not start: $(tail -5 "$2")"
}
stop_ats() { # LOG [cleared]: keeps recovery's lines in LOG.recovery; with
  # "cleared", recovery clearing the whole directory is expected
  if ! kill -TERM $ts_pid 2>/dev/null; then
    echo "  (ATS had exited: $(grep -h -m1 -i -e 'fatal' -e 'assert' -e 'failed' "$1" "$logdir/diags.log" 2>/dev/null | head -1))"
  fi
  wait $ts_pid || true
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

# Nothing to revalidate against, but ATS must not reach a real origin.
python3 "$here/origin.py" $origin_port > /dev/null 2>&1 &
origin_pid=$!

# Baseline: the untouched fixture. Its recovery alone clears entries past
# write_pos.
copy "$tmp/b"
predict "$tmp/b" base
# Negative control: without --recover, cyclone reads what ATS loses.
w read "$bin" "$(spans_of "$tmp/b")" "$tmp/all" > "$tmp/base.norec"
ats "$tmp/b" base
w expect "$tmp/snap.json" "$tmp/before.json" "$tmp/before.json" "$tmp/base.ts.recovery" > "$tmp/base.want" 2> "$tmp/base.note"
cleared=$(sed -n 's/.* lost //p' "$tmp/base.note")
compare "ATS on the untouched copy (its recovery cleared $cleared)" "$tmp/base.want" "$tmp/base.got" || true
recovered base
if [ -z "$(same "$tmp/base.norec" "$tmp/base.got")" ]; then
  problem "control: cyclone without --recover serves what ATS serves; the recovery check shows nothing"
else
  echo "control: without --recover, cyclone serves objects ATS's recovery dropped"
fi

predict "$tmp/a" ins
ats "$tmp/a" ins
w expect "$tmp/snap.json" "$tmp/before.json" "$tmp/a.json" "$tmp/ins.ts.recovery" > "$tmp/ins.expect" 2> "$tmp/ins.note"
cat "$tmp/ins.expect" "$tmp/new" > "$tmp/ins.want"
compare "ATS after the insert ($(sed -n 's/.* lost //p' "$tmp/ins.note") recorded objects lost, the $count inserted served)" \
  "$tmp/ins.want" "$tmp/ins.got" || true
recovered ins

# ATS writing into the directory cyclone wrapped and cleaned: 300 new
# objects from the origin, then a restart (its own sync and recovery).
start_ats "$tmp/a" "$tmp/more.ts"
for n in $(seq 1000 1299); do
  curl -s -o /dev/null -H "Host: origin.test" "http://127.0.0.1:$proxy_port/small/$n" || true
done
stop_ats "$tmp/more.ts"
: > "$tmp/more.urls"
for n in $(seq 1000 1299); do echo "$origin/small/$n" >> "$tmp/more.urls"; done
start_ats "$tmp/a" "$tmp/more2.ts"
w fetch "$proxy_port" "$tmp/more.urls" > "$tmp/more.got"
w fetch "$proxy_port" "$tmp/new.urls" > "$tmp/more.new"
stop_ats "$tmp/more2.ts"
n=$(awk -F'\t' '$2 == 200' "$tmp/more.got" | wc -l)
[ "$n" = 300 ] || problem "after ATS wrote into the wrapped directory and restarted: $n of 300 new objects served"
n=$(awk -F'\t' '$2 == 200' "$tmp/more.new" | wc -l)
[ "$n" = "$count" ] || problem "after ATS wrote into the wrapped directory and restarted: $n of the $count inserted served"
echo "ATS cached 300 objects into the wrapped directory, and served them and the $count inserted after a restart"

# 4. Cut short after the Docs: the old directory, and recovery.
copy "$tmp/c"
CYCLONE_INSERT_FAULT=no_directory "$bin/cyc-insert" $(spans_of "$tmp/c") "$@" > /dev/null 2>&1 || problem "cut short: cyc-insert failed"
predict "$tmp/c" cut
ats "$tmp/c" cut
w expect "$tmp/snap.json" "$tmp/before.json" "$tmp/before.json" "$tmp/cut.ts.recovery" > "$tmp/cut.want" 2> "$tmp/cut.note"
grep -q "recovery clearing" "$tmp/cut.ts.recovery" || problem "cut short: ATS logged no recovery"
compare "cut short: ATS ($(sed -n 's/.* lost //p' "$tmp/cut.note") recorded objects lost to recovery, none inserted)" \
  "$tmp/cut.want" "$tmp/cut.got" || true
recovered cut
rm -rf "$tmp/c" "$tmp/b"

# 5. Runs cut short that cyc-insert would refuse. The first length (in
# 3 MB objects) for which cyclone predicts that recovery clears the whole
# directory, the one before it, and the first after it.
long_args() { # N: N objects, the bodies reused
  for n in $(seq 1 "$1"); do printf '%s %s ' "$origin/long/$n" "$tmp/r$(((n - 1) % count + 1))"; done
}
long_cut() { # N DIR
  copy "$2"
  CYCLONE_INSERT_FAULT=long_run_no_directory "$bin/cyc-insert" $(spans_of "$2") $(long_args "$1") > /dev/null 2>&1 ||
    problem "long run of $1 cut short: cyc-insert failed"
}
all_at=
for n in $(seq 30 45); do
  long_cut "$n" "$tmp/l"
  if "$bin/cyc-doc" stripe $(spans_of "$tmp/l") --recover | grep -q "^recovery *clears the whole"; then
    all_at=$n
    break
  fi
done
if [ -z "$all_at" ]; then
  problem "no run of 30 to 45 objects makes recovery clear the whole directory"
else
  cp "$tmp/all" "$tmp/all.short"
  for n in $((all_at - 1)) "$all_at" $((all_at + 3)); do
    long_cut "$n" "$tmp/l"
    long_args "$n" | tr ' ' '\n' | grep "^$origin/long/" > "$tmp/long.urls"
    cat "$tmp/all.short" "$tmp/long.urls" > "$tmp/all"
    predict "$tmp/l" "long$n"
    if [ "$n" = "$all_at" ]; then ats "$tmp/l" "long$n" cleared; else ats "$tmp/l" "long$n"; fi
    if [ "$n" -gt "$all_at" ]; then
      # Past the old write_pos recovery clears little, and entries are
      # left on overwritten space: a debug ATS aborts reading one
      # (ink_assert(doc->magic == DOC_MAGIC) in CacheVC::handleReadDone),
      # so only the range it logged at start is compared.
      recovered "long$n" range
    else
      recovered "long$n"
    fi
  done
  cp "$tmp/all.short" "$tmp/all"
fi
rm -rf "$tmp/l"

# 6. Negative control: a wrap that keeps phase and cycle.
copy "$tmp/n"
CYCLONE_INSERT_FAULT=wrap_keeping_phase "$bin/cyc-insert" $(spans_of "$tmp/n") "$@" > /dev/null 2>&1 || true
ats "$tmp/n" neg
before_problems=$problems
if compare "control" "$tmp/ins.want" "$tmp/neg.got" > /dev/null; then
  problem "control wrap_keeping_phase: ATS served what it serves after a correct insert"
else
  problems=$before_problems
  echo "control wrap_keeping_phase: ATS did not serve as after a correct insert"
fi

echo "$problems problems"
[ "$problems" = 0 ]
