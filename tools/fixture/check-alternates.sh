#!/bin/sh
# ATS's alternate vector update (check 21), on copies of the wrapped
# fixture: a URL cached already, given one more response, as ATS's writer
# changes it (CacheVC::updateVector, openWriteCloseHeadDone).
#
# Each scenario has ATS cache /alts/N for some languages (Vary:
# Accept-Language; the language picks the body's size, see origin.py),
# then copies that cache twice. On one copy ATS caches one more language;
# on the other cyc-insert stores the same response (ATS's earliest key,
# times and request fields), after ATS's startup recovery is applied to
# it as ATS applies it when it starts. The two must then be the same:
# the head Doc's fields but its length, every alternate, where each
# alternate's body is found, and every directory entry of the object,
# offsets included. ATS on cyclone's copy must serve each alternate it
# keeps byte for byte, and none it evicted.
#
#   1 moved     s, then m: the small resident body's entry moves to its key
#   2 rewrite   s, then l: the small resident body is copied into the head
#   3 big       m, then l: a resident body over 4096 bytes moves
#   4 evict0    max_alts 2: s, l, then x: alternate 0, resident, evicted
#   5 evict1    max_alts 2: s, m, then x: alternate 0 evicted, m moves
#   6 update1   s, m, then m revalidated (200): m replaced where it was
#   7 update0   s, m, then s revalidated: s replaced, m moves
#   8 vary      /vary/N: gzip, then br, which ATS stores normalized (no
#               Accept-Encoding); cyclone is given the client's br
#
# The directory copies in use are compared byte for byte too (entries,
# chain links, free list heads).
#
# Then ATS caches one more language into scenario 1's copy and serves all
# of them after a restart; cyclone-d --writable stores scenario 1's
# response with a PUT, and ATS serves that copy too. Negative control:
# scenario 1 without the moved entry (CYCLONE_INSERT_FAULT=no_move) differs
# from ATS's, and ATS no longer serves s.
#
# usage: tools/fixture/check-alternates.sh WRAPPED_FIXTURE ATS_PREFIX
# Ends with "N problems". KEEP=1 keeps the scratch directory.
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18095
origin_port=18081
dport=18096
d_pid=
tmp=$(mktemp -d)
ts_pid=
origin_pid=
problems=0
cleanup() {
  if [ -n "$ts_pid" ]; then kill "$ts_pid" 2>/dev/null || true; fi
  if [ -n "$d_pid" ]; then kill "$d_pid" 2>/dev/null || true; fi
  if [ -n "$origin_pid" ]; then kill "$origin_pid" 2>/dev/null || true; fi
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"

# The origin runs only while ATS is to cache: with it stopped, ATS can
# serve an alternate only from the cache (a body it fails to read there
# would otherwise be fetched again, only-if-cached or not).
origin_up() {
  python3 -I "$here/origin.py" "$origin_port" &
  origin_pid=$!
  sleep 0.5
}
origin_down() {
  kill "$origin_pid" 2>/dev/null || true
  wait "$origin_pid" 2>/dev/null || true
  origin_pid=
}
origin_up

# start_d DIR LOG / stop_d: cyclone-d --writable on DIR's copy.
start_d() {
  "$bin/cyclone-d" $(spans_of "$1") --writable --listen "127.0.0.1:$dport" > "$2" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && return 0
    sleep 0.1
  done
  problem "cyclone-d did not start: $(tail -2 "$2")"
}
stop_d() {
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d: $(tail -2 "$1")"
  d_pid=
}
# recover DIR: ATS's startup recovery applied to DIR's copy, written back.
recover() {
  "$bin/cyclone-d" $(spans_of "$1") --writable --listen "127.0.0.1:$dport" > "$tmp/d.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  stop_d "$tmp/d.log"
}
# The path and the header Vary names: /alts/ and Accept-Language, or
# /vary/ and Accept-Encoding (scenario 8).
kind=alts
hdr=Accept-Language
# get N VALUE [only-if-cached]: through ATS; prints "STATUS SHA256".
get() {
  python3 -I - "$proxy_port" "$1" "$2" "${3:-}" "$kind" "$hdr" <<'PY'
import hashlib, http.client, sys
port, n, lang, oic, kind, hdr = sys.argv[1:7]
h = {"Host": "origin.test", hdr: lang}
if oic:
    h["Cache-Control"] = "only-if-cached"
c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=30)
c.request("GET", "/%s/%s" % (kind, n), headers=h)
r = c.getresponse()
b = r.read()
print(r.status, hashlib.sha256(b).hexdigest())
PY
}
# origin_sha N LANG: what the origin sends.
origin_sha() {
  # ATS sends the origin the normalized request: for /vary/, gzip or no
  # Accept-Encoding at all.
  if [ "$kind" = vary ] && [ "$2" != gzip ]; then
    curl -s "http://127.0.0.1:$origin_port/$kind/$1" | sha256sum | cut -d' ' -f1
  else
    curl -s -H "$hdr: $2" "http://127.0.0.1:$origin_port/$kind/$1" | sha256sum | cut -d' ' -f1
  fi
}
url_of() { echo "http://127.0.0.1:$origin_port/$kind/$1"; }

# describe DIR N OUT: the object (head, alternates, each alternate's
# fragments) and its directory entries, as JSON.
describe() {
  u=$(url_of "$2")
  sp=$(spans_of "$1")
  "$bin/cyc-doc" object $sp "$u" --alt 0 --json > "$3.obj0"
  n=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["alternates"]))' "$3.obj0")
  i=1
  while [ "$i" -lt "$n" ]; do
    "$bin/cyc-doc" object $sp "$u" --alt "$i" --json > "$3.obj$i"
    i=$((i + 1))
  done
  "$bin/cyc-doc" dir $sp --entries --docs --json > "$3.dir"
  # The directory copy in use: the free list heads and every entry, chain
  # links included (8 KiB of header, 16728 entries of 10 bytes).
  info=$("$bin/cyc-doc" stripe $sp)
  at=$(echo "$info" | sed -n 's/^directory .* A at \([0-9]*\), B at \([0-9]*\).*/\1 \2/p')
  use=$(echo "$info" | sed -n 's/^using *copy \([ab]\).*/\1/p')
  python3 -I - "$1/span0.db" "$at" "$use" > "$3.raw" <<'PY'
import hashlib, sys
path, at, use = sys.argv[1], sys.argv[2].split(), sys.argv[3]
with open(path, "rb") as f:
    f.seek(int(at[0] if use == "a" else at[1]))
    d = f.read(8192 + 16728 * 10)
print(hashlib.sha256(d[72:74] + d[8192:]).hexdigest())
PY
  python3 -I - "$3" "$n" > "$3.json" <<'PY'
import json, sys
base, n = sys.argv[1], int(sys.argv[2])
raw = open(base + ".raw").read().strip()
objs = [json.load(open("%s.obj%d" % (base, i))) for i in range(n)]
o = objs[0]
key = o["key"]
head = {k: o["head"][k] for k in ("total_len", "data_len", "first_key", "key", "single_fragment", "pinned")}
alts = []
for a in o["alternates"]:
    a = dict(a)
    a.pop("wks_identity", None)
    alts.append(a)
frags = [x["fragments"] for x in objs]
entries = []
for s in json.load(open(base + ".dir")):
    for e in s["entries"]:
        doc = e.get("doc") or {}
        if doc.get("first_key") != key or not e["valid"]:
            continue
        # ATS writes the bytes received so far as a data fragment's
        # total_len (see check-insert.sh); only a head's is compared.
        entries.append({k: e[k] for k in ("offset", "head", "pinned", "phase", "approx_size")} |
                       {"filed_under": doc["filed_under"], "key": doc["key"],
                        "total_len": doc["total_len"] if doc["hlen"] else None})
entries.sort(key=lambda x: (x["offset"], x["filed_under"]))
json.dump({"directory_sha256": raw, "head_offset": o["head_offset"], "head": head, "alternates": alts, "fragments": frags,
           "complete": [x["complete"] for x in objs], "entries": entries}, sys.stdout, indent=1, sort_keys=True)
PY
}
# differ A B: prints the first differences of two descriptions.
differ() {
  python3 -I - "$1" "$2" <<'PY'
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:3])
out = []
def walk(p, x, y):
    if type(x) != type(y) or not isinstance(x, (dict, list)):
        if x != y:
            out.append("%s: ATS %s, cyclone %s" % (p, json.dumps(x)[:160], json.dumps(y)[:160]))
        return
    if isinstance(x, dict):
        for k in sorted(x.keys() | y.keys()):
            walk(p + "." + k, x.get(k), y.get(k))
    else:
        if len(x) != len(y):
            out.append("%s: ATS %d items, cyclone %d" % (p, len(x), len(y)))
        for i, (u, v) in enumerate(zip(x, y)):
            walk("%s[%d]" % (p, i), u, v)
walk("", a, b)
print("; ".join(out[:4]) + ("; ... %d in all" % len(out) if len(out) > 4 else ""))
PY
}
# store_args DIR N LANG OUT: from ATS's alternate for LANG, the response
# file OUT and the cyc-insert arguments, one per line.
store_args() {
  u=$(url_of "$2")
  "$bin/cyc-doc" object $(spans_of "$1") "$u" --req-header "$hdr: $3" --json > "$4.sel"
  "$bin/cyc-doc" object $(spans_of "$1") "$u" --req-header "$hdr: $3" --body > "$4.body"
  python3 -I - "$4.sel" "$4.body" "$4" "${raw_header:-}" <<'PY'
import json, sys
o = json.load(open(sys.argv[1]))
a = o["alternates"][o["selected"]]
head = "HTTP/%s %d %s\r\n" % (a["response_version"], a["status"], a["reason"])
head += "".join("%s: %s\r\n" % (f["name"], f["value"]) for f in a["response_fields"]) + "\r\n"
open(sys.argv[3], "wb").write(head.encode() + open(sys.argv[2], "rb").read())
print("--earliest-key", a["object_key"], "--time", a["request_sent_time"], "--response-time", a["response_received_time"])
# The client's own field, before ATS normalized it away (scenario 8).
if sys.argv[4]:
    print("--request-header", sys.argv[4])
for f in a["request_fields"][1:]:
    print("--request-header", "%s: %s" % (f["name"], f["value"]))
PY
}

copy "$tmp/base"
recover "$tmp/base"
n=0
# scenario NAME MAX_ALTS "PRIOR LANGS" LAST REVALIDATE [FAULT [CYCLONE_MAX_ALTS]]
scenario() {
  name=$1 max=$2 prior=$3 last=$4 reval=$5 fault=${6:-none} cmax=${7:-$2}
  n=$((n + 1))
  num=$((n + 100))
  export PROXY_CONFIG_CACHE_LIMITS_HTTP_MAX_ALTS=$max
  pre=$tmp/$name.pre
  mkdir -p "$pre"
  cp --sparse=always "$tmp/base/span0.db" "$pre/span0.db"
  start_ats "$pre" "$tmp/$name.pre.ts"
  for l in $prior; do
    set -- $(get "$num" "$l")
    [ "$1" = 200 ] || problem "$name: ATS answered $1 for $l"
    sleep 0.3
  done
  sleep 1
  stop_ats "$tmp/$name.pre.ts"
  for d in ats cyc; do
    mkdir -p "$tmp/$name.$d"
    cp --sparse=always "$pre/span0.db" "$tmp/$name.$d/span0.db"
  done
  # ATS caches LAST.
  [ "$reval" = 1 ] && when_to_revalidate=2
  start_ats "$tmp/$name.ats" "$tmp/$name.ats.ts"
  when_to_revalidate=3
  set -- $(get "$num" "$last")
  [ "$1" = 200 ] || problem "$name: ATS answered $1 for $last"
  sleep 1
  stop_ats "$tmp/$name.ats.ts"
  describe "$tmp/$name.ats" "$num" "$tmp/$name.atsd"
  # cyclone stores the same response.
  store_args "$tmp/$name.ats" "$num" "$last" "$tmp/$name.resp" > "$tmp/$name.args"
  set --
  while IFS= read -r line; do
    case $line in
      --request-header*) set -- "$@" --request-header "${line#--request-header }" ;;
      *) set -- "$@" $line ;;
    esac
  done < "$tmp/$name.args"
  recover "$tmp/$name.cyc"
  CYCLONE_INSERT_FAULT=$fault "$bin/cyc-insert" $(spans_of "$tmp/$name.cyc") --max-alts "$cmax" "$@" "$(url_of "$num")" "$tmp/$name.resp" \
    > "$tmp/$name.cyc.out" 2> "$tmp/$name.cyc.err" || problem "$name: cyc-insert failed: $(cat "$tmp/$name.cyc.out" "$tmp/$name.cyc.err")"
  describe "$tmp/$name.cyc" "$num" "$tmp/$name.cycd"
  diffs=$(differ "$tmp/$name.atsd.json" "$tmp/$name.cycd.json")
  for l in $prior $last; do origin_sha "$num" "$l" > "$tmp/$name.sha.$l"; done
  # ATS on cyclone's copy: every language cached and kept, byte for byte.
  origin_down
  start_ats "$tmp/$name.cyc" "$tmp/$name.serve.ts"
  # (Not "bad": stop_ats uses that name.)
  unserved=
  for l in $prior $last; do
    set -- $(get "$num" "$l" oic)
    echo "$l $*" >> "$tmp/$name.gets"
    want=$(cat "$tmp/$name.sha.$l")
    kept=$(python3 -I -c '
import json, sys
o = json.load(open(sys.argv[1]))
print(sys.argv[3] == "vary" or any(f["name"] == "Accept-Language" and f["value"] == sys.argv[2] for a in o["alternates"] for f in a["request_fields"]))' "$tmp/$name.atsd.obj0" "$l" "$kind")
    if [ "$kept" = True ]; then
      if [ "$1" != 200 ] || [ "$2" != "$want" ]; then unserved="$unserved $l:$1"; fi
    elif [ "$1" = 200 ]; then unserved="$unserved $l:served-but-evicted"
    fi
  done
  stop_ats "$tmp/$name.serve.ts"
  origin_up
  echo "$diffs" > "$tmp/$name.diffs"
  echo "$unserved" > "$tmp/$name.bad"
  sed -n 's/.*inserted: [^,]*, [^,]*, \(.*\)	http.*/\1/p' "$tmp/$name.cyc.out" > "$tmp/$name.what"
}
# expect NAME WHAT: the scenario matched ATS, with cyc-insert reporting WHAT.
expect() {
  diffs=$(cat "$tmp/$1.diffs")
  unserved=$(cat "$tmp/$1.bad")
  what=$(cat "$tmp/$1.what")
  if [ -n "$diffs" ]; then problem "$1: cyclone's object differs from ATS's: $diffs"; fi
  if [ -n "$unserved" ]; then problem "$1: ATS on cyclone's copy:$unserved"; fi
  case $what in
    *"$2"*) ;;
    *) problem "$1: cyc-insert reports '$what', expected '$2'" ;;
  esac
  if [ -z "$diffs" ] && [ -z "$unserved" ]; then echo "$1: as ATS left it ($what); ATS serves every alternate kept"; fi
}

scenario moved 5 "s" m 0
expect moved "alternate 1 of 2, resident body refiled"
scenario rewrite 5 "s" l 0
expect rewrite "alternate 1 of 2, resident body rewritten"
scenario big 5 "m" l 0
expect big "alternate 1 of 2, resident body refiled"
scenario evict0 2 "s l" x 0
expect evict0 "alternate 1 of 2 (alternate 0 evicted)"
scenario evict1 2 "s m" x 0
expect evict1 "alternate 1 of 2 (alternate 0 evicted), resident body refiled"
scenario update1 5 "s m" m 1
expect update1 "alternate 1 of 2 (replacing 1)"
scenario update0 5 "s m" s 1
expect update0 "alternate 0 of 2 (replacing 0), resident body refiled"
# 8: /vary/N, gzip then br: ATS stores the br request normalized (no
# Accept-Encoding); cyclone is given the client's "br" and must store the
# same.
kind=vary hdr=Accept-Encoding raw_header="Accept-Encoding: br"
scenario vary 5 "gzip" br 0
expect vary "alternate 1 of 2, resident body refiled"
kind=alts hdr=Accept-Language raw_header=

# Forward: ATS caches another language into scenario 1's cyclone copy,
# and serves all three after a restart.
export PROXY_CONFIG_CACHE_LIMITS_HTTP_MAX_ALTS=5
start_ats "$tmp/moved.cyc" "$tmp/fwd1.ts"
set -- $(get 101 y)
[ "$1" = 200 ] || problem "forward: ATS answered $1 for y"
sleep 1
stop_ats "$tmp/fwd1.ts"
for l in s m y; do origin_sha 101 "$l" > "$tmp/fwd.sha.$l"; done
origin_down
start_ats "$tmp/moved.cyc" "$tmp/fwd2.ts"
fwd=
for l in s m y; do
  set -- $(get 101 "$l" oic)
  [ "$1" = 200 ] && [ "$2" = "$(cat "$tmp/fwd.sha.$l")" ] || fwd="$fwd $l:$1"
done
stop_ats "$tmp/fwd2.ts"
if [ -n "$fwd" ]; then problem "forward: after a restart ATS did not serve:$fwd"; else echo "forward: ATS cached a third language into cyclone's copy and served all three after a restart"; fi

# cyclone-d --writable: scenario 1's response with a PUT (its own keys).
mkdir -p "$tmp/put"
cp --sparse=always "$tmp/moved.pre/span0.db" "$tmp/put/span0.db"
start_d "$tmp/put" "$tmp/put.log"
q=$(url_of 101 | sed -e 's/:/%3A/g' -e 's|/|%2F|g')
put=$(curl -s -o "$tmp/put.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/moved.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$q&req-header=Accept-Language%3Am" || echo 000)
# Live: both alternates read back through cyclone-d, chosen by the
# request's own Accept-Language.
live=
for l in s m; do
  sha=$(curl -s -H "Accept-Language: $l" "http://127.0.0.1:$dport/v1/body?url=$q" | sha256sum | cut -d' ' -f1)
  [ "$sha" = "$(cat "$tmp/fwd.sha.$l")" ] || live="$live $l"
done
[ -z "$live" ] || problem "cyclone-d: read back differently while live:$live"
# The same request again: alternate 1 replaced.
put2=$(curl -s -o "$tmp/put2.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/moved.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$q&req-header=Accept-Language%3Am" || echo 000)
if [ "$put2" != 201 ] || [ "$(python3 -I -c 'import json, sys; o = json.load(open(sys.argv[1])); print(o["alternate"], o["alternates"], o["replaced"])' "$tmp/put2.json")" != "1 2 1" ]; then
  problem "cyclone-d: a second PUT for m: $put2 $(cat "$tmp/put2.json")"
fi
stop_d "$tmp/put.log"
start_ats "$tmp/put" "$tmp/put.ts"
pb=
for l in s m; do
  set -- $(get 101 "$l" oic)
  [ "$1" = 200 ] && [ "$2" = "$(cat "$tmp/fwd.sha.$l")" ] || pb="$pb $l:$1"
done
stop_ats "$tmp/put.ts"
origin_up
if [ "$put" != 201 ]; then
  problem "cyclone-d: PUT answered $put: $(cat "$tmp/put.json")"
elif [ "$(python3 -I -c 'import json, sys; o = json.load(open(sys.argv[1])); print(o["alternate"], o["alternates"], o["resident"])' "$tmp/put.json")" != "1 2 refiled" ]; then
  problem "cyclone-d: $(cat "$tmp/put.json")"
elif [ -n "$pb" ]; then
  problem "cyclone-d: ATS on its copy did not serve:$pb"
else
  echo "cyclone-d: a PUT adds the alternate (1 of 2, the resident body refiled), both read back live, a second PUT replaces it, and ATS serves both"
fi

# Negative controls.
n=0
scenario control 5 "s" m 0 no_move
if [ -n "$(cat "$tmp/control.diffs")" ] && grep -q "s:" "$tmp/control.bad"; then
  echo "control: without the moved entry cyclone differs from ATS, and ATS no longer serves s"
else
  problem "control: no_move still matches ATS (diffs: $(cat "$tmp/control.diffs"); ATS:$(cat "$tmp/control.bad"))"
fi
n=3
scenario control2 2 "s l" x 0 none 5
if [ -n "$(cat "$tmp/control2.diffs")" ]; then
  echo "control: cyclone with max_alts 5 where ATS has 2 differs from ATS (it evicts nothing)"
else
  problem "control: max_alts 5 still matches ATS's max_alts 2"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
