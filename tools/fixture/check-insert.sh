#!/bin/sh
# Checks cyc-insert on copies of a fixture:
#  1. layout: an object ATS cached, inserted again by cyclone from the same
#     response (with ATS's earliest key and times), has the same Docs,
#     alternate and directory entries as ATS's own, but for what ATS cannot
#     make reproducible (serials, positions, a data fragment's total_len);
#  2. new objects (one small, one of several fragments and aggregation
#     writes) and a replaced one read back through cyclone; a second run
#     refuses them and changes nothing; bytes change only in the directory
#     copies and between each stripe's old and new write position;
#  3. ATS master started on the copy serves the inserted objects byte for
#     byte and every other recorded response as recorded, logs no clearing,
#     still caches a new object from the origin, and serves all of it again
#     after a restart;
#  4. an insert cut short after its Docs and before its directory leaves
#     the cache as it was, for ATS too; negative controls
#     (CYCLONE_INSERT_FAULT): write_pos not advanced, and a Doc write_serial
#     above the header's; ATS must not serve either.
#  Also: a refused insert (a stripe that has wrapped) changes nothing, even
#  with --replace.
#
# usage: tools/fixture/check-insert.sh [FIXTURE_DIR [ATS_PREFIX]]
#
# FIXTURE_DIR defaults to tests/fixtures/basic. Without ATS_PREFIX (an
# installed ATS master) parts 3 and 4 are skipped. Needs `zig build` first.
# Prints "N problems" last; exits non-zero if there are any.
set -eu

fix=$(cd "${1:-tests/fixtures/basic}" && pwd)
prefix=${2:-}
[ -n "$prefix" ] && prefix=$(cd "$prefix" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18090
origin_port=18081
origin=http://127.0.0.1:$origin_port

tmp=$(mktemp -d)
ts_pid=
origin_pid=
trap '[ -n "$ts_pid" ] && kill $ts_pid 2>/dev/null; [ -n "$origin_pid" ] && kill $origin_pid 2>/dev/null; rm -rf "$tmp"' EXIT
problems=0
problem() {
  echo "  $*" >&2
  problems=$((problems + 1))
}

# A copy of the fixture's spans in DIR; they hash as the originals did:
# span0 by its original path, span1 by its hash_seed.
copy() { # DIR
  mkdir -p "$1"
  cp --sparse=always "$fix/spans/span0.db" "$fix/spans/span1.db" "$1/"
}
spans_of() { # DIR
  echo "--span $1/span0.db --seed $fix/spans/span0.db --span $1/span1.db --seed seed-span1"
}
fixspans=$(spans_of "$fix/spans")

# A raw response file for a body: status 200, cacheable for a day.
response() { # FILE SIZE
  python3 -I - "$1" "$2" <<'PY'
import email.utils, hashlib, sys
path, n = sys.argv[1], int(sys.argv[2])
body = hashlib.sha256(path.encode()).digest() * (n // 32 + 1)
body = body[:n]
head = ("HTTP/1.1 200 OK\r\nDate: %s\r\nContent-Type: application/octet-stream\r\n"
        "Content-Length: %d\r\nCache-Control: public, max-age=86400\r\nETag: \"ins-%d\"\r\n\r\n"
        % (email.utils.formatdate(usegmt=True), n, n))
open(path, "wb").write(head.encode() + body)
open(path + ".body", "wb").write(body)
PY
}

# 1. Layout, against what ATS wrote for the same responses.
copy "$tmp/layout"
sp=$(spans_of "$tmp/layout")
"$bin/cyc-doc" stripe $fixspans --json > "$tmp/stripes.json"
for path in /small/1 /large/1; do
  url=$origin$path
  "$bin/cyc-doc" object $fixspans "$url" --json > "$tmp/ats.json"
  "$bin/cyc-doc" object $fixspans "$url" --body > "$tmp/ats.body"
  # The response file and arguments that reproduce ATS's request.
  python3 -I - "$tmp/ats.json" "$tmp/ats.body" "$tmp/resp" > "$tmp/args" <<'PY'
import json, sys
o = json.load(open(sys.argv[1]))
a = o["alternates"][o["selected"]]
head = "HTTP/%s %d %s\r\n" % (a["response_version"], a["status"], a["reason"])
head += "".join("%s: %s\r\n" % (f["name"], f["value"]) for f in a["response_fields"]) + "\r\n"
open(sys.argv[3], "wb").write(head.encode() + open(sys.argv[2], "rb").read())
assert a["request_sent_time"] == a["response_received_time"]
print("--earliest-key", a["object_key"], "--time", a["request_sent_time"])
for f in a["request_fields"][1:]:
    print("--request-header", "%s: %s" % (f["name"], f["value"]))
PY
  # One argument per line: header values hold spaces.
  set --
  while IFS= read -r line; do
    case $line in
      --request-header*) set -- "$@" --request-header "${line#--request-header }" ;;
      *) set -- "$@" $line ;;
    esac
  done < "$tmp/args"
  "$bin/cyc-insert" $sp --replace "$@" "$url" "$tmp/resp" > "$tmp/ins.out" 2> "$tmp/ins.err" ||
    problem "layout $path: cyc-insert failed: $(cat "$tmp/ins.out" "$tmp/ins.err")"
  "$bin/cyc-doc" object $sp "$url" --json > "$tmp/cyc.json"
  "$bin/cyc-doc" dir $fixspans --entries --docs --json > "$tmp/ats.dir"
  "$bin/cyc-doc" dir $sp --entries --docs --json > "$tmp/cyc.dir"
  out=$(python3 -I - "$tmp/ats.json" "$tmp/cyc.json" "$tmp/ats.dir" "$tmp/cyc.dir" "$tmp/stripes.json" <<'PY'
import json, sys
ats, cyc = (json.load(open(p)) for p in sys.argv[1:3])
ats_dir, cyc_dir, stripes = (json.load(open(p)) for p in sys.argv[3:6])
bad = []
def cmp(what, a, b):
    if a != b:
        bad.append("%s: ATS %s, cyclone %s" % (what, json.dumps(a)[:300], json.dumps(b)[:300]))
# Not reproducible: positions, serials, the writer's identity (cyclone
# writes MARSHALED, which has none), and the vector's length: ATS copies its
# header heaps as they are, dead space included; cyclone writes them compact
# (docs/format.md, "Writing alternates"). The alternates are compared field
# by field instead.
for k in ("magic", "total_len", "data_len", "first_key", "key", "doc_type", "version",
          "pinned", "checksum", "single_fragment"):
    cmp("head " + k, ats["head"][k], cyc["head"][k])
for x in (ats, cyc):
    for alt in x["alternates"]:
        alt.pop("wks_identity", None)
cmp("alternates", ats["alternates"], cyc["alternates"])
# With ATS's earliest key the replaced object's fragment entries (same keys)
# come first in their chains, so for /large/1 this reads ATS's own data
# fragments again; the directory entries below are what checks cyclone's.
cmp("fragments", [{k: v for k, v in f.items() if k != "offset"} for f in ats["fragments"]],
    [{k: v for k, v in f.items() if k != "offset"} for f in cyc["fragments"]])
cmp("complete", ats["complete"], cyc["complete"])
# Directory entries of the object: ATS's, and cyclone's new ones (past the
# fixture's write_pos; the replaced object's fragment entries stay).
key = ats["key"]
span, block = map(int, ats["stripe"].split(":"))
wp = [s for s in stripes if s["span_index"] == span and s["block_index"] == block][0]["header"]["write_pos"]
def entries(d, new_only):
    out = []
    for s in d:
        if (s["span_index"], s["block_index"]) != (span, block):
            continue
        for e in s["entries"]:
            doc = e.get("doc") or {}
            if doc.get("first_key") != key or not e["valid"] or (new_only and e["offset"] < wp):
                continue
            out.append({"head": e["head"], "pinned": e["pinned"], "phase": e["phase"], "approx_size": e["approx_size"],
                        "filed_under": doc["filed_under"], "key": doc["key"], "data_len": doc["len"] - 72 - doc["hlen"],
                        # ATS writes the bytes received so far as a data
                        # fragment's total_len.
                        "total_len": doc["total_len"] if doc["hlen"] else None})
    return sorted(out, key=lambda e: (e["key"], e["filed_under"]))
cmp("directory entries", entries(ats_dir, False), entries(cyc_dir, True))
print("\n".join(bad))
PY
)
  [ -n "$out" ] && problem "layout $path: $out"
  echo "layout $path: compared with ATS's own"
done

# 2. New objects, and a replaced one.
copy "$tmp/c"
sp=$(spans_of "$tmp/c")
response "$tmp/r-small" 5000
response "$tmp/r-large" 5242880
response "$tmp/r-repl" 777
# The largest body that rides in the vector Doc: a fragment and a quarter.
response "$tmp/r-single" $((1048504 + 262126))
inserted="/new/small:r-small /new/large:r-large /small/2:r-repl /new/single:r-single"
"$bin/cyc-doc" stripe $sp --json > "$tmp/before.json"
"$bin/cyc-insert" $sp --request-header "Accept: */*" --replace \
  "$origin/new/small" "$tmp/r-small" "$origin/new/large" "$tmp/r-large" "$origin/small/2" "$tmp/r-repl" \
  "$origin/new/single" "$tmp/r-single" \
  > "$tmp/first.out" 2> "$tmp/first.err" || problem "cyc-insert failed: $(cat "$tmp/first.out" "$tmp/first.err")"
n=$(grep -c "	inserted: " "$tmp/first.out" || true)
[ "$n" = 4 ] || problem "inserted $n of 4: $(cat "$tmp/first.out")"
grep -q -E " docs in ([2-9]|[1-9][0-9]+) writes" "$tmp/first.out" || problem "no stripe took more than one aggregation write: $(cat "$tmp/first.out")"
for x in $inserted; do
  "$bin/cyc-doc" object $sp "$origin${x%%:*}" --body > "$tmp/got" 2>/dev/null || true
  cmp -s "$tmp/got" "$tmp/${x##*:}.body" || problem "cyclone reads ${x%%:*} back differently"
done
cp --sparse=always "$tmp/c/span1.db" "$tmp/span1.after"
if "$bin/cyc-insert" $sp "$origin/new/small" "$tmp/r-small" > "$tmp/second.out" 2>/dev/null; then
  problem "second insert of /new/small succeeded"
else
  grep -q "refused: already cached" "$tmp/second.out" || problem "second insert: $(cat "$tmp/second.out")"
fi
cmp -s "$tmp/c/span1.db" "$tmp/span1.after" || problem "the refused insert changed span1"
rm "$tmp/span1.after"

# A refused insert changes nothing: /small/2's stripe (1:0) marked as wrapped
# (cycle 1 in the header of the copy in use), then --replace of /small/2.
copy "$tmp/w"
wsp=$(spans_of "$tmp/w")
"$bin/cyc-doc" stripe $wsp --json > "$tmp/w.json"
python3 -I - "$tmp/w.json" "$tmp/w/span1.db" <<'PY'
import json, struct, sys
s = [s for s in json.load(open(sys.argv[1])) if (s["span_index"], s["block_index"]) == (1, 0)][0]
with open(sys.argv[2], "r+b") as f:
    f.seek(s["copy_" + s["using"]] + 48)
    f.write(struct.pack("<I", 1))
PY
cp --sparse=always "$tmp/w/span1.db" "$tmp/w/span1.marked"
for dry in --dry-run ""; do
  if "$bin/cyc-insert" $wsp --replace $dry "$origin/small/2" "$tmp/r-repl" > "$tmp/w.out" 2>&1; then
    problem "insert into a wrapped stripe succeeded ($dry)"
  else
    grep -q "refused: the stripe has wrapped" "$tmp/w.out" || problem "insert into a wrapped stripe ($dry): $(cat "$tmp/w.out")"
  fi
done
cmp -s "$tmp/w/span1.db" "$tmp/w/span1.marked" || problem "the refused --replace changed span1"
cmp -s "$tmp/w/span0.db" "$fix/spans/span0.db" || problem "the refused --replace changed span0"
"$bin/cyc-lookup" $wsp "$origin/small/2" | grep -q "^result *hit" || problem "the refused --replace removed /small/2"
rm -rf "$tmp/w"

# Bytes changed only in directory areas and between old and new write_pos.
"$bin/cyc-doc" stripe $sp --json > "$tmp/after.json"
for i in 0 1; do
  cmp -l "$fix/spans/span$i.db" "$tmp/c/span$i.db" | awk '{print $1 - 1}' > "$tmp/diff$i" || true
done
out=$(python3 -I - "$tmp/before.json" "$tmp/after.json" "$tmp/diff0" "$tmp/diff1" <<'PY'
import json, sys
before, after = (json.load(open(p)) for p in sys.argv[1:3])
for i, path in enumerate(sys.argv[3:]):
    areas = []
    for b, a in zip(before, after):
        if b["span_index"] != i:
            continue
        areas.append((b["offset"], b["content_start"]))
        areas.append((b["header"]["write_pos"], a["header"]["write_pos"]))
    outside = [o for o in map(int, open(path).read().split()) if not any(x <= o < y for x, y in areas)]
    if outside:
        print("span%d: %d bytes changed outside the directories and new Docs, first at %d" % (i, len(outside), outside[0]))
PY
)
[ -n "$out" ] && problem "$out"

# 3. ATS on the copy.
start_ats() { # SPAN_DIR LOG
  rr=$tmp/runroot
  if [ ! -d "$rr" ]; then
    "$prefix/bin/traffic_layout" init --path "$rr" --copy-style soft --absolute >/dev/null 2>&1 || true
    logdir=$rr/var/log/trafficserver
    sed -i -e "s|^runtimedir:.*|runtimedir: $rr/var/run|" -e "s|^logdir:.*|logdir: $logdir|" \
      -e "s|^cachedir:.*|cachedir: $rr/var/cache|" "$rr/runroot.yaml"
    mkdir -p "$rr/var/run" "$rr/var/cache"
    etc=$(sed -n 's/^sysconfdir: *//p' "$rr/runroot.yaml")
    fetc=$(sed -n 's/^sysconfdir: *//p' "$fix/runroot/runroot.yaml")
    sed "s/server_ports: .*/server_ports: \"$proxy_port\"/" "$fetc/records.yaml" > "$etc/records.yaml"
    cp "$fetc/remap.config" "$etc/remap.config"
  fi
  # traffic_layout copies the install's own logs; each start has none.
  rm -rf "$logdir"
  mkdir -p "$logdir"
  cat > "$etc/storage.yaml" <<EOF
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
stop_ats() { # LOG
  kill -TERM $ts_pid
  wait $ts_pid || true
  ts_pid=
  bad=$(cat "$1" "$logdir/diags.log" "$logdir/traffic.out" 2>/dev/null |
    grep -i -e "clearing the disk" -e "clearing cache directory" -e "bad footer" -e "no valid directory" || true)
  if [ -n "$bad" ]; then problem "ATS log: $bad"; fi
}
cached() { # PATH OUT -> status
  curl -s -H "Host: origin.test" -H "Cache-Control: only-if-cached" -o "$2" -w '%{http_code}' "http://127.0.0.1:$proxy_port$1"
}
check_inserted() { # WHEN
  for x in $inserted; do
    status=$(cached "${x%%:*}" "$tmp/got")
    if [ "$status" != 200 ] || ! cmp -s "$tmp/got" "$tmp/${x##*:}.body"; then
      problem "ATS $1: ${x%%:*}: $status, body $(wc -c < "$tmp/got") bytes, expected the inserted one"
    fi
  done
}

if [ -z "$prefix" ]; then
  echo "skip  ATS on the copy and the negative controls (no ATS_PREFIX)" >&2
else
  python3 -I "$here/origin.py" $origin_port > "$tmp/origin.out" 2>&1 &
  origin_pid=$!
  start_ats "$tmp/c" "$tmp/ts1.out"
  if echo x > /dev/null && "$bin/cyc-insert" $sp "$origin/new/other" "$tmp/r-small" > /dev/null 2> "$tmp/refused"; then
    problem "cyc-insert wrote while ATS was running"
  else
    grep -q "is open in process" "$tmp/refused" || problem "cyc-insert failed otherwise: $(cat "$tmp/refused")"
  fi
  check_inserted "first start"
  # Every other recorded response, as recorded.
  served=0
  tail -n +2 "$fix/manifest.tsv" | while IFS="$(printf '\t')" read -r url hdr len sum; do
    path=${url#"$origin"}
    [ "$path" = /small/2 ] && continue
    set -- -s -H "Host: origin.test" -H "Cache-Control: only-if-cached"
    case $hdr in
      -) ;;
      Accept:*) set -- "$@" -H "$hdr" ;;
      *) set -- "$@" -H "Accept: */*" -H "$hdr" ;;
    esac
    status=$(curl "$@" -o "$tmp/body" -w '%{http_code}' "http://127.0.0.1:$proxy_port$path")
    got=$(sha256sum "$tmp/body" | cut -d' ' -f1)
    if [ "$status" = 200 ] && [ "$got" = "$sum" ]; then echo served
    else echo "ATS: $path ($hdr): $status, body $(wc -c < "$tmp/body") bytes, expected 200 and $len"; fi
  done > "$tmp/recorded"
  grep -v -x served "$tmp/recorded" > "$tmp/bad" || true
  [ -s "$tmp/bad" ] && problem "$(cat "$tmp/bad")"
  echo "ATS: $(grep -c -x served "$tmp/recorded" || true) recorded responses served, inserted objects checked"

  # ATS still caches: a new object from the origin, then from the cache.
  new=/small/4242
  curl -s -o "$tmp/fetched" -H "Host: origin.test" "http://127.0.0.1:$proxy_port$new" || problem "fetching $new through ATS failed"
  status=
  for _ in $(seq 25); do
    status=$(cached $new "$tmp/got")
    [ "$status" = 200 ] && break
    sleep 0.2
  done
  if [ "$status" != 200 ] || ! cmp -s "$tmp/got" "$tmp/fetched"; then
    problem "ATS did not cache $new after the insert: $status"
  fi
  stop_ats "$tmp/ts1.out"

  # Again after ATS's own shutdown sync and recovery.
  start_ats "$tmp/c" "$tmp/ts2.out"
  check_inserted "after a restart"
  status=$(cached $new "$tmp/got")
  { [ "$status" = 200 ] && cmp -s "$tmp/got" "$tmp/fetched"; } || problem "ATS after a restart: $new: $status"
  stop_ats "$tmp/ts2.out"
  echo "ATS: inserted objects served before and after a restart; $new cached in between"

  # 4. Cut short after the Docs: ATS serves the cache as it was, and
  #    clears nothing.
  copy "$tmp/cut"
  CYCLONE_INSERT_FAULT=no_directory "$bin/cyc-insert" $(spans_of "$tmp/cut") "$origin/new/small" "$tmp/r-small" > /dev/null 2>&1 ||
    problem "cut short: cyc-insert failed"
  start_ats "$tmp/cut" "$tmp/ts-cut.out"
  status=$(cached /new/small "$tmp/got")
  [ "$status" = 504 ] || problem "cut short: ATS answered $status for /new/small, expected 504"
  status=$(cached /small/1 "$tmp/got")
  want=$(awk -F'\t' '$1 == "'"$origin"'/small/1" { print $4; exit }' "$fix/manifest.tsv")
  { [ "$status" = 200 ] && [ "$(sha256sum "$tmp/got" | cut -d' ' -f1)" = "$want" ]; } || problem "cut short: /small/1: $status"
  stop_ats "$tmp/ts-cut.out"
  echo "cut short: ATS served the cache as it was"
  rm -rf "$tmp/cut"

  # Negative controls: each broken insert must not be served.
  for fault in no_advance write_serial; do
    copy "$tmp/n-$fault"
    nsp=$(spans_of "$tmp/n-$fault")
    CYCLONE_INSERT_FAULT=$fault "$bin/cyc-insert" $nsp "$origin/new/small" "$tmp/r-small" > /dev/null 2>&1 ||
      problem "control $fault: cyc-insert failed"
    start_ats "$tmp/n-$fault" "$tmp/ts-$fault.out"
    status=$(cached /new/small "$tmp/got")
    kill -TERM $ts_pid
    wait $ts_pid || true
    ts_pid=
    if [ "$status" = 200 ]; then
      problem "control $fault: ATS served the broken insert, so the checks above prove nothing"
    else
      echo "control $fault: ATS did not serve it ($status)"
    fi
  done
fi

echo "$problems problems"
[ $problems = 0 ]
