#!/bin/sh
# ATS's header-only update (check 22), on copies of the wrapped fixture: a
# cached alternate given new headers after a revalidation answered 304
# (HttpSM::issue_cache_update: set_http_info, then the write closed with
# no data; CacheVC::updateVector with f.update and total_len 0).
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
# After the steps, ATS serves every language from both copies with the
# origin stopped, and cyclone's copy must answer as ATS's: status, body
# and X-Rev. cyc-doc must read every alternate of ATS's copy whole, with
# the origin's body.
#
#   1 rewrite  s; h:s           the small resident body copied into the head
#   2 moved    m; h:m h:m       a resident body over 4096 bytes: its entry
#                               moves; then the vector-only head a second time
#   3 frags    l; h:l n:s       a body in fragments: offsets kept, nothing
#                               resident; then a new alternate over that head
#   4 other    max_alts 2: s l; h:l
#                               s, resident, kept; nothing evicted at max_alts
#
# Then cyclone-d --writable takes scenario 1's head with a PATCH, and ATS
# serves that copy. Negative controls: scenario 2 without the moved entry
# (CYCLONE_INSERT_FAULT=no_move), and scenario 3's first step stored as a
# whole response (cyc-insert without --headers-only, the cached body
# given, which writes its fragments again): each differs from ATS's. (For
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

n=0
# scenario NAME MAX_ALTS "PRIOR LANGS" "STEPS" [FAULT [FULL]]: FULL set
# stores each h: step as a whole response (a negative control).
scenario() {
  name=$1 max=$2 prior=$3 steps=$4 fault=${5:-none} full=${6:-}
  n=$((n + 1))
  num=$((n + 200))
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
  : > "$tmp/$name.diffs"
  : > "$tmp/$name.what"
  langs=$prior
  s=0
  for step in $steps; do
    s=$((s + 1))
    op=${step%%:*} l=${step#*:}
    describe "$tmp/$name.ats" "$num" "$tmp/$name.$s.before"
    # ATS takes the step.
    if [ "$op" = h ]; then when_to_revalidate=2; else langs="$langs $l"; fi
    start_ats "$tmp/$name.ats" "$tmp/$name.$s.ats.ts"
    when_to_revalidate=3
    set -- $(get "$num" "$l")
    [ "$1" = 200 ] || problem "$name step $s: ATS answered $1 for $l"
    sleep 1
    stop_ats "$tmp/$name.$s.ats.ts"
    describe "$tmp/$name.ats" "$num" "$tmp/$name.$s.atsd"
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
    recover "$tmp/$name.cyc"
    CYCLONE_INSERT_FAULT=$fault "$bin/cyc-insert" $(spans_of "$tmp/$name.cyc") --max-alts "$max" "$@" "$(url_of "$num")" "$tmp/$name.$s.resp" \
      > "$tmp/$name.$s.cyc.out" 2> "$tmp/$name.$s.cyc.err" || problem "$name step $s: cyc-insert failed: $(cat "$tmp/$name.$s.cyc.out" "$tmp/$name.$s.cyc.err")"
    describe "$tmp/$name.cyc" "$num" "$tmp/$name.$s.cycd"
    d=$(differ "$tmp/$name.$s.atsd.json" "$tmp/$name.$s.cycd.json")
    [ -z "$d" ] || echo "step $s ($step): $d" >> "$tmp/$name.diffs"
    sed -n 's/.*\(inserted\|headers updated\): [^,]*, [^,]*, \(.*\)	http.*/\2/p' "$tmp/$name.$s.cyc.out" | sed "s/^/$step: /" >> "$tmp/$name.what"
  done
  # cyclone's reading of ATS's copy: every alternate whole, the origin's body.
  unread=
  for l in $langs; do
    want=$(origin_sha "$num" "$l")
    got=$("$bin/cyc-doc" object $(spans_of "$tmp/$name.ats") "$(url_of "$num")" --req-header "Accept-Language: $l" --body | sha256sum | cut -d' ' -f1)
    [ "$got" = "$want" ] || unread="$unread $l"
  done
  [ -z "$unread" ] || problem "$name: cyc-doc does not read ATS's copy whole for:$unread"
  # ATS serves both copies, the origin stopped: cyclone's as ATS's.
  for l in $langs; do origin_sha "$num" "$l" > "$tmp/$name.sha.$l"; done
  origin_down
  for d in ats cyc; do
    start_ats "$tmp/$name.$d" "$tmp/$name.$d.serve.ts"
    : > "$tmp/$name.$d.gets"
    for l in $langs; do echo "$l $(get "$num" "$l" oic)" >> "$tmp/$name.$d.gets"; done
    stop_ats "$tmp/$name.$d.serve.ts"
  done
  origin_up
  unserved=
  while read -r l st sha xr; do
    [ "$st" = 200 ] && [ "$sha" = "$(cat "$tmp/$name.sha.$l")" ] || unserved="$unserved ATS's:$l:$st"
  done < "$tmp/$name.ats.gets"
  cmp -s "$tmp/$name.ats.gets" "$tmp/$name.cyc.gets" || unserved="$unserved cyclone's: $(tr '\n' ' ' < "$tmp/$name.cyc.gets")(ATS's: $(tr '\n' ' ' < "$tmp/$name.ats.gets"))"
  echo "$unserved" > "$tmp/$name.bad"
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

scenario rewrite 5 "s" "h:s"
expect rewrite "h:s: alternate 0 of 1 (replacing 0), resident body rewritten;"
scenario moved 5 "m" "h:m h:m"
expect moved "h:m: alternate 0 of 1 (replacing 0), resident body refiled;h:m: alternate 0 of 1 (replacing 0), resident body rewritten;"
scenario frags 5 "l" "h:l n:s"
expect frags "h:l: alternate 0 of 1 (replacing 0);n:s: alternate 1 of 2, resident body refiled;"
scenario other 2 "s l" "h:l"
expect other "h:l: alternate 1 of 2 (replacing 1), resident body rewritten;"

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
# that selects no alternate (404), headers saying the body is empty (409:
# ATS writes an empty Doc), bytes after the head (400).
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
  echo "cyclone-d: a PATCH writes the new headers (the resident body rewritten), read back live with X-Rev $want_rev; a URL not cached and a request selecting no alternate are refused (404), empty headers (409), a body given (400), the alternate unchanged; ATS serves the copy alike"
fi

# cyc-insert's refusals change nothing on the span: a URL not cached, no
# alternate selected, empty headers, a body given.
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
  echo "cyc-insert --headers-only: a URL not cached, no alternate selected, empty headers and a body given are refused, the span byte for byte unchanged"
fi

# Negative controls.
n=1
scenario control 5 "m" "h:m" no_move
if [ -n "$(cat "$tmp/control.diffs")" ] && [ -n "$(cat "$tmp/control.bad")" ]; then
  echo "control: without the moved entry cyclone differs from ATS, and ATS no longer serves m alike"
else
  problem "control: no_move still matches ATS (diffs: $(cat "$tmp/control.diffs"); served:$(cat "$tmp/control.bad"))"
fi
n=2
scenario control2 5 "l" "h:l" none full
if [ -n "$(cat "$tmp/control2.diffs")" ]; then
  echo "control: the 304 stored as a whole response (its body written again) differs from ATS's header-only update"
else
  problem "control: a whole response stored matches ATS's header-only update; the check shows nothing"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
