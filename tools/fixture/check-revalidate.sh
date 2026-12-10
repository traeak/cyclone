#!/bin/sh
# ATS's header-only update and alternate delete (check 22), on copies of
# the wrapped fixture: a cached alternate given new headers after a
# revalidation answered 304 (HttpSM::issue_cache_update: set_http_info,
# then the write closed with no data; CacheVC::updateVector with f.update
# and total_len 0), or deleted after one whose answer may not be cached
# (CacheAction_t::DELETE: the write closed with no alternate).
#
# Each scenario has ATS cache /rev/N for some languages (as /alts/N, with
# an ETag, and an X-Rev field the origin counts up; see origin.py), then
# copies that cache twice and takes steps on both copies, comparing them
# after each step as check 21 compares them:
#   h:LANG  ATS revalidates LANG (when_to_revalidate 2), the origin answers
#           304, and ATS writes the merged headers; cyc-insert
#           --headers-only stores the head ATS stored (its request fields,
#           times and head Doc key). ATS's own copy must show a
#           header-only update: the head moved, the alternate's object
#           key and fragment offsets unchanged, a new X-Rev.
#   n:LANG  ATS caches a new language (as check 21), cyc-insert stores it.
#   z:LANG  ATS revalidates LANG with X-Empty, the origin answers a
#           cacheable 200 with no body, and ATS stores it in LANG's place
#           (f.update, total_len 0, f.allow_empty_doc); cyc-insert stores
#           the same response (ATS's request fields, times and head key).
#   d:LANG  ATS revalidates LANG with X-No-Store, the origin answers 200
#           no-store, and ATS deletes the alternate (CacheAction_t::DELETE:
#           updateVector with no alternate); cyc-delete --alternate deletes
#           it on cyclone's copy (with ATS's head Doc key). ATS's own copy
#           must show LANG's alternate gone, the others' keys kept.
#   r:LANG  cyc-insert first laps the stripe with filler objects until its
#           write position has passed LANG's first data fragment (ATS no
#           longer trusts its entry) and not the object's head (see lap);
#           cyclone's copy is made the same.
#   c:LANG  as r:, but the write position stops short of the fragment, by
#           less than ATS's startup recovery clears past it. ATS reads LANG (only-if-cached): its
#           probe for the earliest fragment finds nothing, so it rewrites
#           the vector without LANG (openReadStartEarliest, then
#           openReadVecWrite) and, nothing else selected, misses (504);
#           cyc-delete --read does the same on cyclone's copy (with ATS's
#           head Doc key). ATS's own copy must show LANG's alternate gone.
# After the steps, ATS serves every language from both copies with the
# origin refusing (a 503 to X-Refuse, which only-if-cached requests carry:
# ATS cannot fetch an object again), and cyclone's copy must answer as
# ATS's: status, body and X-Rev. cyc-doc must read every alternate of ATS's copy whole, with
# the origin's body.
#
#   1 rewrite  s; h:s           the small resident body copied into the head
#   2 moved    m; h:m h:m       a resident body over 4096 bytes: its entry
#                               moves; then the vector-only head a second time
#   3 frags    l; h:l n:s       a body in fragments: offsets kept, nothing
#                               resident; then a new alternate over that head
#   4 other    max_alts 2: s l; h:l
#                               s, resident, kept; nothing evicted at max_alts
#   5 delres   s m; d:m         the resident alternate deleted: vector alone
#   6 delfrag  l s; d:l         a fragmented one: s's small body rewritten
#   7 delmoved l m; d:l         m's body over 4096 bytes: its entry moved
#   8 dellast  s; d:s           the last one: the head entry removed
#   9 delmax   s l m at max_alts 5; d:m at max_alts 2
#                               alternate 0 (s) evicted as well
#  10 readres  h s; r:h         a read drops h: s's resident body's entry
#                               moves to its own key, nothing copied
#  11 readvec  h l; r:h         the head is the vector alone, but its
#                               total_len is l's size: its entry is copied
#                               to its own key all the same (a writer
#                               would not: single_fragment() is false)
#  12 readzero h l; h:l r:h     after a header-only update the head's
#                               total_len is 0: nothing refiled
#  13 readlast h; r:h           the last one: the head entry removed
#  14 readresc h s; c:h         as 10 and 11, the fragment's entry cleared
#  15 readvecc h l; c:h         by recovery instead
#  16 emptyh   e; h:e           an empty object (e, Content-Length 0)
#                               revalidated: its head, no data, keyed with
#                               the earliest key (f.allow_empty_doc)
#  17 emptyh2  s e; h:e         the same with s's entry moved before
#  18 emptyh3  e s; h:e         s resident: its body copied into the head
#  19 emptyhs  s e; h:s         e's empty body, resident, "copied"
#  20 emptyd   s e; d:s         likewise for a delete
#  21 emptydl  e; d:e           the last one deleted
#  22 emptyz   s; z:s           s's resident body replaced by none: the
#                               alternate keeps its object key
#  23 emptyz2  s l; z:l         a fragmented one: s's body copied in
#  24 emptyz3  l m; z:l         m's body over 4096 bytes: its entry moved
# A deleted or dropped language must not be served from ATS's copy.
#
# Then cyclone-d --writable takes scenario 1's head with a PATCH, and ATS
# serves that copy; cyc-delete --alternate refuses a URL not cached and a
# request selecting none, the span unchanged; cyclone-d's DELETE
# ...&alternate=1 does scenario 6's delete, read back live and served by
# ATS, refuses misspelt parameters (400) and, during an upload of the URL,
# answers 409. cyclone-d's GET of h on scenario 10's lapped copy drops
# h's alternate as ATS's read does (X-Cyclone-Dropped), then misses; s is
# read back live, and ATS serves the copy; during an upload of the URL the
# GET drops nothing (ATS's open_write fails). Negative controls: scenario 2 without the moved entry
# (CYCLONE_INSERT_FAULT=no_move), and scenario 3's first step stored as a
# whole response (cyc-insert without --headers-only, the cached body
# given, which writes its fragments again): each differs from ATS's; and
# for the deletes, scenario 6 with the whole object removed, scenario 7
# with no_move, scenario 5 with keep_deleted_resident; for the reads,
# scenario 10 with no_move and scenario 11 refiling by the writer's test
# (read_move_single); for empty objects, scenario 16 with the head keyed
# as a vector alone (empty_prev_key). (For
# scenario 1 the two coincide: a body that rides in the head, given the
# alternate's own key, makes the same head Doc.)
#
# Merging the 304's fields into the cached response is ATS's HttpTransact
# (merge_and_update_headers_for_cache_update), not ported: cyclone is given
# the head ATS stored.
#
# usage: tools/fixture/check-revalidate.sh WRAPPED_FIXTURE ATS_PREFIX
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
  kill_jobs
  if [ -n "$ts_pid" ]; then kill "$ts_pid" 2>/dev/null || true; fi
  if [ -n "$d_pid" ]; then kill "$d_pid" 2>/dev/null || true; fi
  if [ -n "$origin_pid" ]; then kill "$origin_pid" 2>/dev/null || true; fi
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"
. "$here/alts-lib.sh"
kind=rev
# ATS's merged vector keeps dead heap space: see describe.
loose_head_size=1
origin_up

copy "$tmp/base"
recover "$tmp/base"

# field FILE EXPR: a value from a description's JSON (Python expression on o).
jq_() { python3 -I -c 'import json, sys; o = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"; }
# alt_of DESC LANG: index of LANG's alternate in a description's obj0.
alt_of() {
  python3 -I -c '
import json, sys
o = json.load(open(sys.argv[1]))
for i, a in enumerate(o["alternates"]):
    if any(f["name"] == "Accept-Language" and f["value"] == sys.argv[2] for f in a["request_fields"]):
        print(i); break
else:
    print(-1)' "$1" "$2"
}
# xrev DESC I: the X-Rev of alternate I's stored response.
xrev() {
  python3 -I -c '
import json, sys
a = json.load(open(sys.argv[1]))["alternates"][int(sys.argv[2])]
print(next((f["value"] for f in a["response_fields"] if f["name"] == "X-Rev"), "-"))' "$1" "$2"
}

# lap DIR N LANG MODE: cyc-insert writes filler objects at DIR's write
# position, around the stripe, until a read of /KIND/N's alternate for
# LANG no longer finds its first data fragment, and does find the head and
# the other alternates' first fragments. ATS reads it after a restart, and
# its recovery then clears every entry from the write position to
# EVACUATION_SIZE (8 MB) past it (cyclone's recover the same), so the
# head and the others must be further on still (with AGG_SIZE to spare).
# MODE past: the write position has passed the fragment (its entry fails
# dir_valid). MODE cleared: it is less than 8 MB before it, and recovery
# clears its entry. Either way the probe returns nothing, and the read's
# dir is the head's. (A fragment within AGG_SIZE ahead in a running ATS,
# whose entry the probe returns, cannot be set up across a restart.)
# Prints where it stopped; fails when it cannot.
lap() {
  python3 -I - "$bin" "$1/span0.db" "$fix/spans/span0.db" "$(url_of "$2")" "$hdr: $3" "$1.fill" "$4" <<'PY'
import json, re, subprocess, sys
bin, span, seed, url, field, fill, mode = sys.argv[1:8]
sp = ["--span", span, "--seed", seed]
agg = 4 << 20
def run(*a):
    r = subprocess.run(a, capture_output=True, text=True)
    if r.returncode:
        sys.exit("%s failed: %s%s" % (a[0], r.stdout, r.stderr))
    return r.stdout
def stripe():
    t = run(bin + "/cyc-doc", "stripe", *sp)
    return int(re.search(r"^write_pos\s+(\d+)", t, re.M).group(1)), *map(int, re.search(r"^content\s+(\d+) \.\. (\d+)", t, re.M).groups())
def obj(*sel):
    return json.loads(run(bin + "/cyc-doc", "object", *sp, url, *(sel or ("--req-header", field)), "--json"))
def others(o):
    # The other alternates' first fragments (in the head: the head's offset).
    out = []
    for i in range(len(o["alternates"])):
        if i != o["selected"]:
            f = obj("--alt", str(i))["fragments"][0]
            out.append(f["offset"])
    return out
o = obj()
f0, h = o["fragments"][0]["offset"], o["head_offset"]
keep = others(o)
limit = min([h] + [x for x in keep if x is not None and x > f0])
# The filler stops up to 2 MB short of the target.
evac = 8 << 20
if mode == "past":
    lo, hi = f0 + 1, limit - evac - agg
else:
    lo, hi = f0 - evac + (1 << 20), min(f0, limit - evac - agg)
target = (lo + (2 << 20) + hi) // 2
if f0 is None or target - (2 << 20) < lo or target > hi:
    sys.exit("no room for the write position: first fragment at %s, the head and the others from %s" % (f0, limit))
wp, cs, ce = stripe()
if not cs < target < wp:
    sys.exit("the window is not behind the write position (%d, %d)" % (target, wp))
def body(n):
    b = bytes(n)
    return b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n" % n + b
i, wrapped, prev = 0, False, wp
while True:
    rem = target - wp if wrapped else (ce - wp) + (target - cs)
    if rem < 2 << 20:
        break
    if rem > 6 << 20:
        sizes = [3 << 20] * min(int((rem - (3 << 20)) // (3200 << 10)), 15) or [1 << 20]
    else:
        sizes = [rem - (1 << 20)]
    args = []
    for n in sizes:
        i += 1
        path = "%s.%d" % (fill, i)
        open(path, "wb").write(body(n))
        args += ["http://127.0.0.1:1/fill/%d" % i, path]
    run(bin + "/cyc-insert", *sp, *args)
    wp, _, _ = stripe()
    wrapped = wrapped or wp < prev
    prev = wp
    if wrapped and wp > target + agg:
        sys.exit("the write position ran past the window: %d, want about %d" % (wp, target))
o = obj()
f = o["fragments"][0]
if not o.get("found") or f.get("offset") is not None or o["head_offset"] != h or others(o) != keep or not lo <= wp <= hi:
    sys.exit("after the lap: write position %d (want %d to %d), head at %s (was %d), first fragment at %s, the others' at %s (were %s)"
             % (wp, lo, hi, o.get("head_offset"), h, f.get("offset"), others(o), keep))
print("%s: write position %d, first fragment at %d (%+d), the head and the others from %d" % (mode, wp, f0, f0 - wp, limit))
PY
}

n=0
# scenario NAME MAX_ALTS "PRIOR LANGS" "STEPS" [FAULT [FULL]]: FULL set
# stores each h: step as a whole response (a negative control).
scenario() {
  name=$1 max=$2 prior=$3 steps=$4 fault=${5:-none} full=${6:-}
  n=$((n + 1))
  num=$((n + 200))
  echo "$num" > "$tmp/$name.num"
  export PROXY_CONFIG_CACHE_LIMITS_HTTP_MAX_ALTS=$max
  gone= emptied=
  pre=$tmp/$name.pre
  mkdir -p "$pre"
  cp --sparse=always "$tmp/base/span0.db" "$pre/span0.db"
  start_ats "$pre" "$tmp/$name.pre.ts"
  for l in $prior; do
    set -- $(get "$num" "$l")
    [ "$1" = 200 ] || problem "$name: ATS answered $1 for $l"
    settle
  done
  stop_ats "$tmp/$name.pre.ts"
  # The steps' max_alts, when it differs from the one the prior languages
  # were cached at.
  if [ -n "${step_max:-}" ]; then max=$step_max; export PROXY_CONFIG_CACHE_LIMITS_HTTP_MAX_ALTS=$max; fi
  for d in ats cyc; do
    mkdir -p "$tmp/$name.$d"
    cp --sparse=always "$pre/span0.db" "$tmp/$name.$d/span0.db"
  done
  : > "$tmp/$name.diffs"
  : > "$tmp/$name.what"
  langs=$prior
  s=0
  for step in $steps; do
    s=$((s + 1))
    op=${step%%:*} l=${step#*:}
    if [ "$op" = r ] || [ "$op" = c ]; then
      # LANG's first fragment lapped on ATS's copy, and cyclone's made the
      # same; the lapped copy kept for cyclone-d's GET.
      if [ "$op" = r ]; then mode=past; else mode=cleared; fi
      lap "$tmp/$name.ats" "$num" "$l" "$mode" > "$tmp/$name.$s.lap" 2>&1 || problem "$name step $s: lap: $(cat "$tmp/$name.$s.lap")"
      rm -f "$tmp/$name.ats.fill".*
      cp --sparse=always "$tmp/$name.ats/span0.db" "$tmp/$name.cyc/span0.db"
      mkdir -p "$tmp/$name.lap"
      cp --sparse=always "$tmp/$name.ats/span0.db" "$tmp/$name.lap/span0.db"
    fi
    describe "$tmp/$name.ats" "$num" "$tmp/$name.$s.before"
    # ATS takes the step.
    oic= want=200
    case $op in
      h) when_to_revalidate=2 ;;
      z)
        when_to_revalidate=2 empty_body=1
        emptied="$emptied $l"
        ;;
      d | r | c)
        if [ "$op" = d ]; then when_to_revalidate=2 no_store=1; else oic=1 want=504; fi
        langs=$(echo " $langs " | sed "s/ $l / /; s/^ *//; s/ *$//")
        gone="$gone $l"
        ;;
      *) langs="$langs $l" ;;
    esac
    start_ats "$tmp/$name.ats" "$tmp/$name.$s.ats.ts"
    when_to_revalidate=3
    set -- $(get "$num" "$l" $oic)
    no_store= empty_body=
    [ "$1" = "$want" ] || problem "$name step $s: ATS answered $1 for $l, not $want"
    settle
    stop_ats "$tmp/$name.$s.ats.ts"
    describe "$tmp/$name.ats" "$num" "$tmp/$name.$s.atsd"
    if [ "$op" = d ] || [ "$op" = r ] || [ "$op" = c ]; then
      # ATS's own copy: LANG's alternate gone, the others as they were.
      ok=$(python3 -I -c '
import json, sys
b, a = (json.load(open(p)) for p in sys.argv[1:3])
lang = sys.argv[3]
def has(x):
    return any(f["name"] == "Accept-Language" and f["value"] == lang for f in x["request_fields"])
after = a.get("alternates", [])
before_keys = {x["object_key"] for x in b["alternates"]}
print(len(after) < len(b["alternates"]) and not any(has(x) for x in after) and all(x["object_key"] in before_keys for x in after)
      and (a.get("gone", False) or a["head_offset"] != b["head_offset"]))' "$tmp/$name.$s.before.obj0" "$tmp/$name.$s.atsd.obj0" "$l")
      [ "$ok" = True ] || problem "$name step $s: ATS's copy shows no delete of $l's alternate alone"
    fi
    if [ "$op" = h ]; then
      # ATS's own copy: a header-only update.
      b=$(alt_of "$tmp/$name.$s.before.obj0" "$l")
      a=$(alt_of "$tmp/$name.$s.atsd.obj0" "$l")
      same=$(python3 -I -c '
import json, sys
x = json.load(open(sys.argv[1]))["alternates"][int(sys.argv[3])]
y = json.load(open(sys.argv[2]))["alternates"][int(sys.argv[4])]
print(x["object_key"] == y["object_key"] and x["object_size"] == y["object_size"] and x.get("frag_offsets") == y.get("frag_offsets"))' \
        "$tmp/$name.$s.before.obj0" "$tmp/$name.$s.atsd.obj0" "$b" "$a")
      moved=$(python3 -I -c '
import json, sys
print(json.load(open(sys.argv[1]))["head_offset"] != json.load(open(sys.argv[2]))["head_offset"])' "$tmp/$name.$s.before.obj0" "$tmp/$name.$s.atsd.obj0")
      if [ "$same" != True ] || [ "$moved" != True ] || [ "$(xrev "$tmp/$name.$s.before.obj0" "$b")" = "$(xrev "$tmp/$name.$s.atsd.obj0" "$a")" ]; then
        problem "$name step $s: ATS's copy shows no header-only update of $l (same key, size and offsets: $same; head moved: $moved; X-Rev $(xrev "$tmp/$name.$s.before.obj0" "$b") -> $(xrev "$tmp/$name.$s.atsd.obj0" "$a"))"
      fi
    fi
    # cyclone takes the same step.
    recover "$tmp/$name.cyc"
    if [ "$op" = d ] || [ "$op" = r ] || [ "$op" = c ]; then
      # The new head Doc's key, when it is the vector alone.
      if [ "$op" = d ]; then
        set -- --alternate --request-header "Accept-Language: $l" --max-alts "$max"
      else
        set -- --read --request-header "Accept-Language: $l"
      fi
      hk=$(python3 -I -c '
import json, sys
o = json.load(open(sys.argv[1]))
print("" if o.get("gone") or o["head"]["data_len"] else o["head"]["key"])' "$tmp/$name.$s.atsd.obj0")
      [ -z "$hk" ] || set -- "$@" --head-key "$hk"
      # The control: the whole object removed instead.
      [ -z "$full" ] || set --
      CYCLONE_INSERT_FAULT=$fault "$bin/cyc-delete" $(spans_of "$tmp/$name.cyc") "$@" "$(url_of "$num")" \
        > "$tmp/$name.$s.cyc.out" 2> "$tmp/$name.$s.cyc.err" || problem "$name step $s: cyc-delete failed: $(cat "$tmp/$name.$s.cyc.out" "$tmp/$name.$s.cyc.err")"
      sed -n 's/^[0-9a-f]*	[0-9:]*	alternate [0-9]* \(deleted\|dropped\): \([^	]*\)	http.*/\2/p' "$tmp/$name.$s.cyc.out" | sed "s/^/$step: /" >> "$tmp/$name.what"
    else
      if [ "$op" = h ] && [ -z "$full" ]; then head_only=1; else head_only=; fi
      store_args "$tmp/$name.ats" "$num" "$l" "$tmp/$name.$s.resp" > "$tmp/$name.$s.args"
      head_only=
      set --
      while IFS= read -r line; do
        case $line in
          --request-header*) set -- "$@" --request-header "${line#--request-header }" ;;
          *) set -- "$@" $line ;;
        esac
      done < "$tmp/$name.$s.args"
      CYCLONE_INSERT_FAULT=$fault "$bin/cyc-insert" $(spans_of "$tmp/$name.cyc") --max-alts "$max" "$@" "$(url_of "$num")" "$tmp/$name.$s.resp" \
        > "$tmp/$name.$s.cyc.out" 2> "$tmp/$name.$s.cyc.err" || problem "$name step $s: cyc-insert failed: $(cat "$tmp/$name.$s.cyc.out" "$tmp/$name.$s.cyc.err")"
      sed -n 's/.*\(inserted\|headers updated\): [^,]*, [^,]*, \(.*\)	http.*/\2/p' "$tmp/$name.$s.cyc.out" | sed "s/^/$step: /" >> "$tmp/$name.what"
    fi
    describe "$tmp/$name.cyc" "$num" "$tmp/$name.$s.cycd"
    d=$(differ "$tmp/$name.$s.atsd.json" "$tmp/$name.$s.cycd.json")
    [ -z "$d" ] || echo "step $s ($step): $d" >> "$tmp/$name.diffs"
  done
  # Languages the steps evict (an alternate delete still evicts alternate
  # 0 at max_alts).
  for l in ${evicted:-}; do
    langs=$(echo " $langs " | sed "s/ $l / /; s/^ *//; s/ *$//")
    gone="$gone $l"
  done
  # cyclone's reading of ATS's copy: every alternate whole, the origin's body.
  unread=
  for l in $langs; do
    want=$(want_sha "$num" "$l")
    got=$("$bin/cyc-doc" object $(spans_of "$tmp/$name.ats") "$(url_of "$num")" --req-header "Accept-Language: $l" --body | sha256sum | cut -d' ' -f1)
    [ "$got" = "$want" ] || unread="$unread $l"
  done
  [ -z "$unread" ] || problem "$name: cyc-doc does not read ATS's copy whole for:$unread"
  # ATS serves both copies, the origin refusing (see get): cyclone's as
  # ATS's. A language deleted is asked for too: ATS's copy must not serve
  # it.
  for l in $langs; do want_sha "$num" "$l" > "$tmp/$name.sha.$l"; done
  for d in ats cyc; do
    start_ats "$tmp/$name.$d" "$tmp/$name.$d.serve.ts"
    : > "$tmp/$name.$d.gets"
    for l in $langs $gone; do echo "$l $(get "$num" "$l" oic)" >> "$tmp/$name.$d.gets"; done
    stop_ats "$tmp/$name.$d.serve.ts"
  done
  unserved=
  while read -r l st sha xr; do
    case " $gone " in
      *" $l "*) [ "$st" != 200 ] || unserved="$unserved ATS's:$l:served after its delete" ;;
      *) [ "$st" = 200 ] && [ "$sha" = "$(cat "$tmp/$name.sha.$l")" ] || unserved="$unserved ATS's:$l:$st" ;;
    esac
  done < "$tmp/$name.ats.gets"
  cmp -s "$tmp/$name.ats.gets" "$tmp/$name.cyc.gets" || unserved="$unserved cyclone's: $(tr '\n' ' ' < "$tmp/$name.cyc.gets")(ATS's: $(tr '\n' ' ' < "$tmp/$name.ats.gets"))"
  echo "$unserved" > "$tmp/$name.bad"
}
# want_sha N LANG: the body a language's alternate holds after the steps:
# none once a z: step emptied it, else the origin's.
want_sha() {
  case " $emptied " in
    *" $2 "*) printf '' | sha256sum | cut -d' ' -f1 ;;
    *) origin_sha "$1" "$2" ;;
  esac
}
# expect NAME "WHAT...": the scenario matched ATS at every step, with
# cyc-insert reporting each WHAT (one per step, in order).
expect() {
  diffs=$(cat "$tmp/$1.diffs")
  unserved=$(cat "$tmp/$1.bad")
  what=$(tr '\n' ';' < "$tmp/$1.what")
  if [ -n "$diffs" ]; then problem "$1: cyclone's object differs from ATS's: $diffs"; fi
  if [ -n "$unserved" ]; then problem "$1: served:$unserved"; fi
  [ "$what" = "$2" ] || problem "$1: cyc-insert reports '$what', expected '$2'"
  if [ -z "$diffs" ] && [ -z "$unserved" ] && [ "$what" = "$2" ]; then
    echo "$1: as ATS left it at every step ($what); ATS serves both copies alike (status, body, X-Rev)"
  fi
}

# Each scenario a job (alts-lib.sh), with its expect; each on its own
# copies, as object 201 (n is the job's own; the controls set theirs).
# The steps after use scenario 1's and 6's copies.
KEEP_COPIES="rewrite delfrag readres"
run() { # NAME MAX PRIOR STEPS WHAT
  scenario "$1" "$2" "$3" "$4"
  expect "$1" "$5"
}
job rewrite run rewrite 5 "s" "h:s" "h:s: alternate 0 of 1 (replacing 0), resident body rewritten;"
job moved run moved 5 "m" "h:m h:m" "h:m: alternate 0 of 1 (replacing 0), resident body refiled;h:m: alternate 0 of 1 (replacing 0), resident body rewritten;"
job frags run frags 5 "l" "h:l n:s" "h:l: alternate 0 of 1 (replacing 0);n:s: alternate 1 of 2, resident body refiled;"
job other run other 2 "s l" "h:l" "h:l: alternate 1 of 2 (replacing 1), resident body rewritten;"
job delres run delres 5 "s m" "d:m" "d:m: 1 left;"
job delfrag run delfrag 5 "l s" "d:l" "d:l: 1 left, resident body rewritten;"
job delmoved run delmoved 5 "l m" "d:l" "d:l: 1 left, resident body refiled;"
job dellast run dellast 5 "s" "d:s" "d:s: 0 left, head entry removed;"
delmax() {
  step_max=2 evicted=s
  run delmax 5 "s l m" "d:m" "d:m: 1 left (alternate 0 evicted);"
}
job delmax delmax
job readres run readres 5 "h s" "r:h" "r:h: 1 left, old head refiled;"
job readvec run readvec 5 "h l" "r:h" "r:h: 1 left, old head refiled;"
job readzero run readzero 5 "h l" "h:l r:h" "h:l: alternate 1 of 2 (replacing 1);r:h: 1 left;"
job readlast run readlast 5 "h" "r:h" "r:h: 0 left, head entry removed;"
job readresc run readresc 5 "h s" "c:h" "c:h: 1 left, old head refiled;"
job readvecc run readvecc 5 "h l" "c:h" "c:h: 1 left, old head refiled;"
job emptyh run emptyh 5 "e" "h:e" "h:e: alternate 0 of 1 (replacing 0);"
job emptyh2 run emptyh2 5 "s e" "h:e" "h:e: alternate 1 of 2 (replacing 1);"
job emptyh3 run emptyh3 5 "e s" "h:e" "h:e: alternate 0 of 2 (replacing 0), resident body rewritten;"
job emptyhs run emptyhs 5 "s e" "h:s" "h:s: alternate 0 of 2 (replacing 0), resident body rewritten;"
job emptyd run emptyd 5 "s e" "d:s" "d:s: 1 left, resident body rewritten;"
job emptydl run emptydl 5 "e" "d:e" "d:e: 0 left, head entry removed;"
job emptyz run emptyz 5 "s" "z:s" "z:s: alternate 0 of 1 (replacing 0);"
job emptyz2 run emptyz2 5 "s l" "z:l" "z:l: alternate 1 of 2 (replacing 1), resident body rewritten;"
job emptyz3 run emptyz3 5 "l m" "z:l" "z:l: alternate 0 of 2 (replacing 0), resident body refiled;"

# Negative controls, as jobs too.
control() {
  n=1
  scenario control 5 "m" "h:m" no_move
  if [ -n "$(cat "$tmp/control.diffs")" ] && [ -n "$(cat "$tmp/control.bad")" ]; then
    echo "control: without the moved entry cyclone differs from ATS, and ATS no longer serves m alike"
  else
    problem "control: no_move still matches ATS (diffs: $(cat "$tmp/control.diffs"); served:$(cat "$tmp/control.bad"))"
  fi
}
control2() {
  n=2
  scenario control2 5 "l" "h:l" none full
  if [ -n "$(cat "$tmp/control2.diffs")" ]; then
    echo "control: the 304 stored as a whole response (its body written again) differs from ATS's header-only update"
  else
    problem "control: a whole response stored matches ATS's header-only update; the check shows nothing"
  fi
}
control3() {
  scenario control3 5 "l s" "d:l" none full
  if [ -n "$(cat "$tmp/control3.diffs")" ]; then
    echo "control: the whole object removed in place of the alternate delete differs from ATS's copy"
  else
    problem "control: removing the whole object matches ATS's alternate delete; the check shows nothing"
  fi
}
control4() {
  scenario control4 5 "l m" "d:l" no_move
  if [ -n "$(cat "$tmp/control4.diffs")" ]; then
    echo "control: an alternate delete without the resident body's moved entry differs from ATS"
  else
    problem "control: no_move still matches ATS's alternate delete"
  fi
}
control5() {
  scenario control5 5 "s m" "d:m" keep_deleted_resident
  if [ -n "$(cat "$tmp/control5.diffs")" ]; then
    echo "control: keeping the deleted alternate's own resident body differs from ATS"
  else
    problem "control: keep_deleted_resident still matches ATS's alternate delete"
  fi
}
control8() {
  scenario control8 5 "e" "h:e" empty_prev_key
  if [ -n "$(cat "$tmp/control8.diffs")" ]; then
    echo "control: new headers for an empty alternate with the head keyed as a vector alone differ from ATS"
  else
    problem "control: empty_prev_key still matches ATS's header-only update of an empty alternate"
  fi
}
control6() {
  scenario control6 5 "h s" "r:h" no_move
  if [ -n "$(cat "$tmp/control6.diffs")" ]; then
    echo "control: a read's vector rewrite without the old head's entry refiled differs from ATS"
  else
    problem "control: no_move still matches ATS's vector rewrite on a read"
  fi
}
control7() {
  scenario control7 5 "h l" "r:h" read_move_single
  if [ -n "$(cat "$tmp/control7.diffs")" ]; then
    echo "control: a read's vector rewrite refiling by single_fragment(), as a writer does, differs from ATS"
  else
    problem "control: read_move_single still matches ATS's vector rewrite on a read"
  fi
}
for c in control control2 control3 control4 control5 control6 control7 control8; do job "$c" "$c"; done
jobs_wait

# cyclone-d --writable: scenario 1's head with a PATCH (its own keys).
mkdir -p "$tmp/patch"
cp --sparse=always "$tmp/rewrite.pre/span0.db" "$tmp/patch/span0.db"
start_d "$tmp/patch" "$tmp/patch.log"
q=$(url_of 201 | sed -e 's/:/%3A/g' -e 's|/|%2F|g')
want_rev=$(xrev "$tmp/rewrite.1.atsd.obj0" "$(alt_of "$tmp/rewrite.1.atsd.obj0" s)")
code=$(curl -s -o "$tmp/patch.json" -w '%{http_code}' -X PATCH --data-binary @"$tmp/rewrite.1.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$q&req-header=Accept-Language%3As" || echo 000)
live=$(curl -s -D "$tmp/patch.hdrs" -H "Accept-Language: s" "http://127.0.0.1:$dport/v1/body?url=$q" | sha256sum | cut -d' ' -f1)
live_rev=$(tr -d '\r' < "$tmp/patch.hdrs" | sed -n 's/^X-Rev: //p')
# A URL not cached is refused.
none=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH --data-binary @"$tmp/rewrite.1.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$(url_of 299 | sed -e 's/:/%3A/g' -e 's|/|%2F|g')&req-header=Accept-Language%3As" || echo 000)
# Refusals, after which the alternate reads as the PATCH left it: a request
# that selects no alternate (404), headers saying the body of an
# alternate that has one is empty (409: ATS would empty it, which no check
# reaches), bytes after the head (400).
python3 -I - "$tmp/rewrite.1.resp" "$tmp/empty.resp" "$tmp/tail.resp" <<'PY'
import re, sys
head = open(sys.argv[1], "rb").read()
fields = re.sub(rb"(?im)^content-length:[^\r\n]*\r\n", b"", head)
open(sys.argv[2], "wb").write(fields.replace(b"\r\n\r\n", b"\r\nContent-Length: 0\r\n\r\n", 1))
open(sys.argv[3], "wb").write(head + b"xyz")
PY
refused=
for c in "rewrite.1.resp Accept-Language%3Azz 404" "empty.resp Accept-Language%3As 409" "tail.resp Accept-Language%3As 400"; do
  set -- $c
  got=$(curl -s -o "$tmp/refused.json" -w '%{http_code}' -X PATCH --data-binary @"$tmp/$1" \
    "http://127.0.0.1:$dport/v1/object?url=$q&req-header=$2" || echo 000)
  [ "$got" = "$3" ] || refused="$refused $1/$2: $got (want $3: $(cat "$tmp/refused.json"));"
done
after=$(curl -s -D "$tmp/after.hdrs" -H "Accept-Language: s" "http://127.0.0.1:$dport/v1/body?url=$q" | sha256sum | cut -d' ' -f1)
after_rev=$(tr -d '\r' < "$tmp/after.hdrs" | sed -n 's/^X-Rev: //p')
[ "$after" = "$live" ] && [ "$after_rev" = "$live_rev" ] || refused="$refused read after them: X-Rev '$after_rev', body $after;"
stop_d "$tmp/patch.log"
origin_down
start_ats "$tmp/patch" "$tmp/patch.ts"
set -- $(get 201 s oic)
stop_ats "$tmp/patch.ts"
origin_up
if [ "$code" != 200 ] || [ "$(jq_ "$tmp/patch.json" 'o["resident"]')" != rewritten ]; then
  problem "cyclone-d: PATCH answered $code: $(cat "$tmp/patch.json")"
elif [ "$live" != "$(cat "$tmp/rewrite.sha.s")" ] || [ "$live_rev" != "$want_rev" ]; then
  problem "cyclone-d: after the PATCH, read back live with X-Rev '$live_rev' (want $want_rev), body $live"
elif [ "$none" != 404 ]; then
  problem "cyclone-d: a PATCH of a URL not cached answered $none, not 404"
elif [ -n "$refused" ]; then
  problem "cyclone-d: refusals:$refused"
elif [ "$1" != 200 ] || [ "$2" != "$(cat "$tmp/rewrite.sha.s")" ] || [ "$3" != "$want_rev" ]; then
  problem "cyclone-d: ATS on its copy answered $1 with X-Rev $3 (want 200, $want_rev)"
else
  echo "cyclone-d: a PATCH writes the new headers (the resident body rewritten), read back live with X-Rev $want_rev; a URL not cached and a request selecting no alternate are refused (404), headers emptying an alternate with a body (409), a body given (400), the alternate unchanged; ATS serves the copy alike"
fi

# cyc-insert's refusals change nothing on the span: a URL not cached, no
# alternate selected, headers emptying an alternate with a body, a body given.
cp --sparse=always "$tmp/rewrite.cyc/span0.db" "$tmp/refuse.db"
mkdir -p "$tmp/refuse"
mv "$tmp/refuse.db" "$tmp/refuse/span0.db"
cp --sparse=always "$tmp/refuse/span0.db" "$tmp/refuse.orig"
bad=
for c in "299 s rewrite.1.resp not_cached" "201 zz rewrite.1.resp selects_none" "201 s empty.resp body_is_empty" "201 s tail.resp bytes_after"; do
  set -- $c
  why=$(echo "$4" | tr _ ' ')
  if "$bin/cyc-insert" $(spans_of "$tmp/refuse") --headers-only --request-header "Accept-Language: $2" "$(url_of "$1")" "$tmp/$3" \
    > "$tmp/refuse.out" 2>&1; then
    bad="$bad $1/$2/$3 accepted;"
  elif ! grep -q "$why" "$tmp/refuse.out"; then
    bad="$bad $1/$2/$3 not refused as $why: $(cat "$tmp/refuse.out");"
  fi
done
cmp -s "$tmp/refuse/span0.db" "$tmp/refuse.orig" || bad="$bad the span changed;"
if [ -n "$bad" ]; then
  problem "cyc-insert --headers-only refusals:$bad"
else
  echo "cyc-insert --headers-only: a URL not cached, no alternate selected, headers emptying an alternate with a body and a body given are refused, the span byte for byte unchanged"
fi

# cyc-delete --alternate's refusals change nothing: a URL not cached, a
# request selecting no alternate.
mkdir -p "$tmp/arefuse"
cp --sparse=always "$tmp/delfrag.pre/span0.db" "$tmp/arefuse/span0.db"
recover "$tmp/arefuse"
cp --sparse=always "$tmp/arefuse/span0.db" "$tmp/arefuse.orig"
num=$(cat "$tmp/delfrag.num")
bad=
for c in "299 s not.cached" "$num zz selects.none"; do
  set -- $c
  why=$(echo "$3" | tr . ' ')
  if "$bin/cyc-delete" $(spans_of "$tmp/arefuse") --alternate --request-header "Accept-Language: $2" "$(url_of "$1")" > "$tmp/arefuse.out" 2>&1; then
    bad="$bad $1/$2 accepted;"
  elif ! grep -q "$why" "$tmp/arefuse.out"; then
    bad="$bad $1/$2 not refused as $why: $(cat "$tmp/arefuse.out");"
  fi
done
cmp -s "$tmp/arefuse/span0.db" "$tmp/arefuse.orig" || bad="$bad the span changed;"
if [ -n "$bad" ]; then
  problem "cyc-delete --alternate refusals:$bad"
else
  echo "cyc-delete --alternate: a URL not cached and a request selecting no alternate are refused, the span byte for byte unchanged"
fi

# cyclone-d --writable: the delfrag scenario's delete with DELETE
# ...&alternate=1, read back live and served by ATS; parameters checked
# strictly; and refused (409) while the URL is being stored.
mkdir -p "$tmp/adel"
cp --sparse=always "$tmp/delfrag.pre/span0.db" "$tmp/adel/span0.db"
start_d "$tmp/adel" "$tmp/adel.log"
q=$(url_of "$num" | sed -e 's/:/%3A/g' -e 's|/|%2F|g')
key=$("$bin/cyc-key" "$(url_of "$num")")
dl() { curl -s -o "$tmp/adel.json" -w '%{http_code}' -X DELETE "http://127.0.0.1:$dport/v1/object$1" || echo 000; }
body() { curl -s -o "$tmp/adel.body" -w '%{http_code}' -H "Accept-Language: $1" "http://127.0.0.1:$dport/v1/body?url=$q" || echo 000; }
strict="$(dl "?url=$q&alternat=1&req-header=Accept-Language%3Al") $(dl "/$key?alternate=1&req-header=Accept-Language%3Al") $(dl "?url=$q&alternate=yes") $(dl "?url=$q&req-header=Accept-Language%3Al")"
still=$(body l)
code=$(dl "?url=$q&alternate=1&req-header=Accept-Language%3Al")
cp "$tmp/adel.json" "$tmp/adel.ok.json"
l_after=$(body l)
s_after=$(body s)
s_sha=$(sha256sum < "$tmp/adel.body" | cut -d' ' -f1)
again=$(dl "?url=$q&alternate=1&req-header=Accept-Language%3Al")
stop_d "$tmp/adel.log"
origin_down
start_ats "$tmp/adel" "$tmp/adel.ts"
set -- $(get "$num" s oic)
ats_s="$1 $2"
set -- $(get "$num" l oic)
ats_l=$1
stop_ats "$tmp/adel.ts"
origin_up
want_s=$(origin_sha "$num" s)
if [ "$strict" != "400 400 400 400" ] || [ "$still" != 200 ]; then
  problem "cyclone-d: DELETE with a misspelt or misplaced parameter answered $strict, then l read $still (want 400 400 400 400, then 200)"
elif [ "$code" != 200 ] || [ "$(jq_ "$tmp/adel.ok.json" 'o["left"], o["resident"]')" != "(1, 'rewritten')" ]; then
  problem "cyclone-d: DELETE of l's alternate answered $code: $(cat "$tmp/adel.ok.json")"
elif [ "$l_after" = 200 ] || [ "$s_after" != 200 ] || [ "$s_sha" != "$want_s" ] || [ "$again" != 404 ]; then
  problem "cyclone-d: after the alternate delete, l read $l_after, s $s_after (body as the origin's: $([ "$s_sha" = "$want_s" ] && echo yes || echo no)), a second delete $again (want not 200, 200, yes, 404)"
elif [ "$ats_s" != "200 $want_s" ] || [ "$ats_l" = 200 ]; then
  problem "cyclone-d: ATS on its copy answered $ats_s for s, $ats_l for l (want 200 with the origin's body, not 200)"
else
  echo "cyclone-d: DELETE ...&alternate=1 deletes l's alternate alone (s's resident body rewritten), read back live, a second delete 404; misspelt or misplaced parameters 400, nothing removed; ATS serves s, not l"
fi
# Busy: an alternate delete while the URL is being stored.
start_d "$tmp/adel" "$tmp/adel2.log"
rm -f "$tmp/adel.go"
python3 -I "$here/cut.py" "$dport" "$q" 3000000 1200000 gate "$tmp/adel.go" > "$tmp/adel.up" 2>&1 &
up_pid=$!
for _ in $(seq 100); do
  if grep -q sent "$tmp/adel.up" 2> /dev/null; then break; fi
  sleep 0.05
done
sleep 0.5
busy=$(dl "?url=$q&alternate=1&req-header=Accept-Language%3As")
touch "$tmp/adel.go"
wait "$up_pid" || true
up=$(tail -1 "$tmp/adel.up" | cut -d' ' -f1)
s_left=$(body s)
stop_d "$tmp/adel2.log"
if [ "$busy $up $s_left" != "409 201 200" ]; then
  problem "cyclone-d: an alternate delete during an upload of its URL answered $busy (upload $up, s then $s_left; want 409, 201, 200)"
else
  echo "cyclone-d: an alternate delete while its URL is being stored is refused (409, as ATS's second writer); the upload completes, s still cached"
fi

# cyclone-d --writable: a GET of h on scenario 10's lapped copy drops h's
# alternate as ATS's read does, then misses; s is read back live, and ATS
# serves the copy as cyclone-d left it. Then on the lapped copy again,
# during an upload of the URL: nothing dropped (ATS's open_write fails).
num=$(cat "$tmp/readres.num")
q=$(url_of "$num" | sed -e 's/:/%3A/g' -e 's|/|%2F|g')
mkdir -p "$tmp/vread"
cp --sparse=always "$tmp/readres.lap/span0.db" "$tmp/vread/span0.db"
start_d "$tmp/vread" "$tmp/vread.log"
gbody() { # LANG: STATUS DROPPED (DROPPED "-" without X-Cyclone-Dropped)
  st=$(curl -s -o "$tmp/vread.body" -D "$tmp/vread.hdrs" -w '%{http_code}' -H "Accept-Language: $1" "http://127.0.0.1:$dport/v1/body?url=$q" || echo 000)
  dr=$(tr -d '\r' < "$tmp/vread.hdrs" | sed -n 's/^X-Cyclone-Dropped: //p')
  echo "$st ${dr:--}"
}
first=$(gbody h)
again=$(gbody h)
s_live=$(gbody s)
s_sha=$(sha256sum < "$tmp/vread.body" | cut -d' ' -f1)
alts=$(curl -s -H "Accept-Language: s" "http://127.0.0.1:$dport/v1/object?url=$q" | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)["alternates"]))')
stop_d "$tmp/vread.log"
start_ats "$tmp/vread" "$tmp/vread.ts"
set -- $(get "$num" s oic)
ats_s="$1 $2"
set -- $(get "$num" h oic)
ats_h=$1
stop_ats "$tmp/vread.ts"
want_s=$(origin_sha "$num" s)
cp --sparse=always "$tmp/readres.lap/span0.db" "$tmp/vread/span0.db"
start_d "$tmp/vread" "$tmp/vread2.log"
rm -f "$tmp/vread.go"
python3 -I "$here/cut.py" "$dport" "$q" 3000000 1200000 gate "$tmp/vread.go" > "$tmp/vread.up" 2>&1 &
up_pid=$!
for _ in $(seq 100); do
  if grep -q sent "$tmp/vread.up" 2> /dev/null; then break; fi
  sleep 0.05
done
sleep 0.5
busy=$(gbody h)
touch "$tmp/vread.go"
wait "$up_pid" || true
up=$(tail -1 "$tmp/vread.up" | cut -d' ' -f1)
stop_d "$tmp/vread2.log"
if [ "$first" != "404 0" ] || [ "$again" != "404 -" ] || [ "$s_live" != "200 -" ] || [ "$s_sha" != "$want_s" ] || [ "$alts" != 1 ]; then
  problem "cyclone-d: a GET of h answered '$first', again '$again', s '$s_live' (body as the origin's: $([ "$s_sha" = "$want_s" ] && echo yes || echo no)), $alts alternates left (want '404 0', '404 -', '200 -', yes, 1)"
elif [ "$ats_s" != "200 $want_s" ] || [ "$ats_h" = 200 ]; then
  problem "cyclone-d: after the GET's vector rewrite, ATS on its copy answered $ats_s for s, $ats_h for h (want 200 with the origin's body, not 200)"
elif [ "$busy $up" != "404 - 201" ]; then
  problem "cyclone-d: a GET of h during an upload of its URL answered '$busy' (upload $up; want '404 -', 201)"
else
  echo "cyclone-d: a GET of h whose first fragment is gone drops its alternate (X-Cyclone-Dropped: 0) and misses, then misses with nothing to drop; s read back live; ATS serves s from the copy, not h; during an upload of the URL nothing is dropped"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
