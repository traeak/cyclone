# Helpers shared by check-alternates.sh (check 21) and check-revalidate.sh
# (check 22): the test origin started and stopped, cyclone-d, requests
# through ATS, and descriptions of an object to compare ATS's with
# cyclone's. Sourced after ats-lib.sh, with $tmp, $bin, $here,
# $proxy_port, $origin_port and $dport set.

# The origin runs only while ATS is to cache: with it stopped, ATS can
# serve an alternate only from the cache (a body it fails to read there
# would otherwise be fetched again, only-if-cached or not).
origin_up() {
  python3 -I "$here/origin.py" "$origin_port" &
  origin_pid=$!
  for _ in $(seq 200); do
    curl -s -o /dev/null "http://127.0.0.1:$origin_port/" && return 0
    sleep 0.02
  done
  problem "the test origin did not start (is port $origin_port in use?)"
}
origin_down() {
  kill "$origin_pid" 2>/dev/null || true
  wait "$origin_pid" 2>/dev/null || true
  origin_pid=
}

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
# get N VALUE [only-if-cached]: through ATS; prints "STATUS SHA256 X-REV"
# (X-Rev "-" when absent). With no_store set, the request carries
# X-No-Store (the origin then answers no-store; see origin.py).
get() {
  python3 -I - "$proxy_port" "$1" "$2" "${3:-}" "$kind" "$hdr" "${no_store:-}" <<'PY'
import hashlib, http.client, sys
port, n, lang, oic, kind, hdr, no_store = sys.argv[1:8]
h = {"Host": "origin.test", hdr: lang}
if oic:
    h["Cache-Control"] = "only-if-cached"
if no_store:
    h["X-No-Store"] = "1"
c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=30)
c.request("GET", "/%s/%s" % (kind, n), headers=h)
r = c.getresponse()
b = r.read()
print(r.status, hashlib.sha256(b).hexdigest(), r.getheader("X-Rev") or "-")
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
# fragments) and its directory entries, as JSON. With loose_head_size set
# (check 22), a head entry's approximate size is not compared between
# copies but against its own Doc ("own": the size ATS's rule gives that
# Doc's length), and the raw directory comparison masks head entries' size
# bits: ATS's vector after a merge keeps dead heap space cyclone does not
# write (docs/format.md), so its head Doc can be longer by a size unit.
describe() {
  u=$(url_of "$2")
  sp=$(spans_of "$1")
  # An object no longer cached (its last alternate deleted): its key alone.
  if "$bin/cyc-doc" object $sp "$u" --alt 0 --json > "$3.obj0" 2> /dev/null; then
    n=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["alternates"]))' "$3.obj0")
  else
    echo "{\"gone\": true, \"key\": \"$("$bin/cyc-key" "$u")\"}" > "$3.obj0"
    n=0
  fi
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
  python3 -I - "$1/span0.db" "$at" "$use" "${loose_head_size:-}" > "$3.raw" <<'PY'
import hashlib, sys
path, at, use, loose = sys.argv[1], sys.argv[2].split(), sys.argv[3], sys.argv[4]
with open(path, "rb") as f:
    f.seek(int(at[0] if use == "a" else at[1]))
    d = bytearray(f.read(8192 + 16728 * 10))
if loose:
    # Head entries (w[2] bit 13): their size and big bits (w[1] high byte).
    for e in range(8192, len(d), 10):
        if (d[e + 4] | d[e + 5] << 8) >> 13 & 1:
            d[e + 3] = 0
print(hashlib.sha256(bytes(d[72:74] + d[8192:])).hexdigest())
PY
  python3 -I - "$3" "$n" "${loose_head_size:-}" > "$3.json" <<'PY'
import json, sys
base, n, loose = sys.argv[1], int(sys.argv[2]), sys.argv[3]
def approx(length, sector=4096):
    # round_to_approx_size: the size unit (512 << 3*big, the smallest whose
    # 64 multiples reach it), then the sector.
    unit = 512
    while unit < 512 << 9 and length > 64 * unit:
        unit <<= 3
    r = -(-length // unit) * unit
    return -(-r // sector) * sector
raw = open(base + ".raw").read().strip()
objs = [json.load(open("%s.obj%d" % (base, i))) for i in range(max(n, 1))]
o = objs[0]
key = o["key"]
if o.get("gone"):
    o = {"head": None, "head_offset": None, "alternates": []}
    objs = []
head = o["head"] and {k: o["head"][k] for k in ("total_len", "data_len", "first_key", "key", "single_fragment", "pinned")}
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
        x = {k: e[k] for k in ("offset", "head", "pinned", "phase", "approx_size")}
        if loose and e["head"] and doc.get("hlen") and e["approx_size"] == approx(doc["len"]):
            x["approx_size"] = "own"
        entries.append(x |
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
# file OUT and the cyc-insert arguments, one per line. With head_only set,
# OUT is the head alone and the arguments are for --headers-only: the
# alternate keeps its object key, and ATS's head Doc key is passed when
# that Doc is the vector alone (keyed before the write's random earliest
# key).
store_args() {
  u=$(url_of "$2")
  "$bin/cyc-doc" object $(spans_of "$1") "$u" --req-header "$hdr: $3" --json > "$4.sel"
  "$bin/cyc-doc" object $(spans_of "$1") "$u" --req-header "$hdr: $3" --body > "$4.body"
  python3 -I - "$4.sel" "$4.body" "$4" "${raw_header:-}" "${head_only:-}" <<'PY'
import json, sys
o = json.load(open(sys.argv[1]))
a = o["alternates"][o["selected"]]
head = "HTTP/%s %d %s\r\n" % (a["response_version"], a["status"], a["reason"])
head += "".join("%s: %s\r\n" % (f["name"], f["value"]) for f in a["response_fields"]) + "\r\n"
if sys.argv[5]:
    open(sys.argv[3], "wb").write(head.encode())
    print("--headers-only")
    if o["head"]["data_len"] == 0:
        print("--head-key", o["head"]["key"])
else:
    open(sys.argv[3], "wb").write(head.encode() + open(sys.argv[2], "rb").read())
    print("--earliest-key", a["object_key"])
print("--time", a["request_sent_time"], "--response-time", a["response_received_time"])
# The client's own field, before ATS normalized it away (scenario 8).
if sys.argv[4]:
    print("--request-header", sys.argv[4])
for f in a["request_fields"][1:]:
    print("--request-header", "%s: %s" % (f["name"], f["value"]))
PY
}
