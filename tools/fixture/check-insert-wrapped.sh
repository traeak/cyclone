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
  [ -n "$ts_pid" ] && kill "$ts_pid" 2>/dev/null || true
  [ -n "$origin_pid" ] && kill "$origin_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
problems=0
. "$here/ats-lib.sh"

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
out=$(python3 -I - "$tmp/a.dir.json" "$tmp/before.json" "$tmp/a.json" "$fix/spans/span0.db" "$tmp/a/span0.db" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))[0]
before, h = json.load(open(sys.argv[2])), json.load(open(sys.argv[3]))
bad = [e for e in d["entries"] if not e["valid"] and not (e["phase"] != h["phase"] and e["offset"] < h["agg_pos"])]
if bad:
    print(f"{len(bad)} entries no longer trusted that ATS would have cleaned, first at {bad[0]['offset']}")
written = [(before["write_pos"], h["end"]), (h["start"], h["write_pos"])]
dirs = (min(before["copy"], h["copy"]), h["start"])
# The spans compared a block at a time; within a block that differs, only
# the parts outside the allowed ranges byte by byte.
allowed = sorted(written + [dirs])
count, first = 0, None
with open(sys.argv[4], "rb") as fa, open(sys.argv[5], "rb") as fb:
    off = 0
    while True:
        x, y = fa.read(1 << 20), fb.read(1 << 20)
        if not x and not y:
            break
        if x != y:
            pos, end = off, off + max(len(x), len(y))
            for lo, hi in allowed + [(end, end)]:
                if lo > pos:
                    seg_end = min(lo, end)
                    a, b = x[pos - off:seg_end - off], y[pos - off:seg_end - off]
                    if a != b:
                        for i, (u, v) in enumerate(zip(a, b)):
                            if u != v:
                                count += 1
                                first = pos + i if first is None else first
                pos = max(pos, hi)
                if pos >= end:
                    break
        off += max(len(x), len(y))
if count:
    print(f"{count} bytes changed outside the directories and the space written, first at {first}")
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

# Nothing to revalidate against, but ATS must not reach a real origin.
python3 "$here/origin.py" $origin_port > /dev/null 2>&1 &
origin_pid=$!
sleep 0.5
kill -0 "$origin_pid" 2>/dev/null || problem "the test origin did not start (is port $origin_port in use?)"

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
