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
#   9-14        empty objects (e, Content-Length 0: a head Doc with no
#               data, f.allow_empty_doc): e alone; s, then e; l, then e;
#               e, then s; s and e, then e revalidated (200): it keeps
#               its object key, the head keyed with the earliest key; e
#               and s, then e revalidated: s's body copied into the head
#
# The directory copies in use are compared byte for byte too (entries,
# chain links, free list heads).
#
# Then ATS caches one more language into scenario 1's copy and serves all
# of them after a restart; cyclone-d --writable stores scenario 1's
# response with a PUT, then an empty one (e), and ATS serves that copy
# too. Negative control:
# scenario 1 without the moved entry (CYCLONE_INSERT_FAULT=no_move) differs
# from ATS's, and ATS no longer serves s; scenario 13 with the empty
# replacement given the new earliest key (empty_new_key) differs too, and
# scenario 9 with its head keyed as a vector alone (empty_prev_key).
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
  kill_jobs
  if [ -n "$ts_pid" ]; then kill "$ts_pid" 2>/dev/null || true; fi
  if [ -n "$d_pid" ]; then kill "$d_pid" 2>/dev/null || true; fi
  if [ -n "$origin_pid" ]; then kill "$origin_pid" 2>/dev/null || true; fi
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"

. "$here/alts-lib.sh"
origin_up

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
    settle
  done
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
  settle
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
  # ATS on cyclone's copy: every language cached and kept, byte for byte
  # (the origin refusing: see get).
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

# Each scenario a job (alts-lib.sh), with its expect; every one is object
# 101 (n is the job's own), on its own copies.
KEEP_COPIES=moved
run() { # NAME MAX PRIOR LAST REVAL WHAT
  scenario "$1" "$2" "$3" "$4" "$5"
  expect "$1" "$6"
}
job moved run moved 5 "s" m 0 "alternate 1 of 2, resident body refiled"
job rewrite run rewrite 5 "s" l 0 "alternate 1 of 2, resident body rewritten"
job big run big 5 "m" l 0 "alternate 1 of 2, resident body refiled"
job evict0 run evict0 2 "s l" x 0 "alternate 1 of 2 (alternate 0 evicted)"
job evict1 run evict1 2 "s m" x 0 "alternate 1 of 2 (alternate 0 evicted), resident body refiled"
job update1 run update1 5 "s m" m 1 "alternate 1 of 2 (replacing 1)"
job update0 run update0 5 "s m" s 1 "alternate 0 of 2 (replacing 0), resident body refiled"
# 8: /vary/N, gzip then br: ATS stores the br request normalized (no
# Accept-Encoding); cyclone is given the client's "br" and must store the
# same.
vary() {
  kind=vary hdr=Accept-Encoding raw_header="Accept-Encoding: br"
  run vary 5 "gzip" br 0 "alternate 1 of 2, resident body refiled"
}
job vary vary
# Empty objects (e: Content-Length 0), which ATS writes as a head Doc with
# no data (f.allow_empty_doc).
job emptynew run emptynew 5 "" e 0 ""
job emptyres run emptyres 5 "s" e 0 "alternate 1 of 2, resident body refiled"
job emptyfrag run emptyfrag 5 "l" e 0 "alternate 1 of 2"
job emptyfirst run emptyfirst 5 "e" s 0 "alternate 1 of 2, resident body refiled"
job emptyupd run emptyupd 5 "s e" e 1 "alternate 1 of 2 (replacing 1)"
job emptyupd2 run emptyupd2 5 "e s" e 1 "alternate 0 of 2 (replacing 0), resident body rewritten"
# Negative controls, as jobs too.
control() {
  scenario control 5 "s" m 0 no_move
  if [ -n "$(cat "$tmp/control.diffs")" ] && grep -q "s:" "$tmp/control.bad"; then
    echo "control: without the moved entry cyclone differs from ATS, and ATS no longer serves s"
  else
    problem "control: no_move still matches ATS (diffs: $(cat "$tmp/control.diffs"); ATS:$(cat "$tmp/control.bad"))"
  fi
}
control2() {
  scenario control2 2 "s l" x 0 none 5
  if [ -n "$(cat "$tmp/control2.diffs")" ]; then
    echo "control: cyclone with max_alts 5 where ATS has 2 differs from ATS (it evicts nothing)"
  else
    problem "control: max_alts 5 still matches ATS's max_alts 2"
  fi
}
control3() {
  scenario control3 5 "s e" e 1 empty_new_key
  if [ -n "$(cat "$tmp/control3.diffs")" ]; then
    echo "control: an empty replacement given the new earliest key as its object key differs from ATS"
  else
    problem "control: empty_new_key still matches ATS"
  fi
}
control4() {
  scenario control4 5 "" e 0 empty_prev_key
  if [ -n "$(cat "$tmp/control4.diffs")" ]; then
    echo "control: an empty object's head keyed as a vector alone differs from ATS"
  else
    problem "control: empty_prev_key still matches ATS's empty object"
  fi
}
job control control
job control2 control2
job control3 control3
job control4 control4
jobs_wait

# Forward: ATS caches another language into scenario 1's cyclone copy,
# and serves all three after a restart.
export PROXY_CONFIG_CACHE_LIMITS_HTTP_MAX_ALTS=5
start_ats "$tmp/moved.cyc" "$tmp/fwd1.ts"
set -- $(get 101 y)
[ "$1" = 200 ] || problem "forward: ATS answered $1 for y"
settle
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
# An empty response (e): a third alternate, read back live as an empty
# 200, a hit.
printf 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\nCache-Control: public, max-age=86400\r\nVary: Accept-Language\r\n\r\n' > "$tmp/empty.resp"
put3=$(curl -s -o "$tmp/put3.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/empty.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$q&req-header=Accept-Language%3Ae" || echo 000)
origin_sha 101 e > "$tmp/fwd.sha.e"
got_e=$(curl -s -D "$tmp/e.hdrs" -o "$tmp/e.body" -w '%{http_code}' -H "Accept-Language: e" "http://127.0.0.1:$dport/v1/body?url=$q" || echo 000)
if [ "$put3" != 201 ] || [ "$(python3 -I -c 'import json, sys; o = json.load(open(sys.argv[1])); print(o["alternate"], o["alternates"])' "$tmp/put3.json")" != "2 3" ]; then
  problem "cyclone-d: a PUT of an empty response: $put3 $(cat "$tmp/put3.json")"
elif [ "$got_e" != 200 ] || [ -s "$tmp/e.body" ] || ! tr -d '\r' < "$tmp/e.hdrs" | grep -qi '^X-Cyclone-Cache: hit$'; then
  problem "cyclone-d: the empty alternate read back as $got_e, $(wc -c < "$tmp/e.body") bytes: $(tr -d '\r' < "$tmp/e.hdrs" | tr '\n' ';')"
fi
# Again: e replaced by an empty response keeps its object key, the head
# Doc's key another; then new headers for it (PATCH). Each read back as
# an empty hit.
empty_hit() { # WHAT
  code=$(curl -s -D "$tmp/e.hdrs" -o "$tmp/e.body" -w '%{http_code}' -H "Accept-Language: e" "http://127.0.0.1:$dport/v1/body?url=$q" || echo 000)
  if [ "$code" != 200 ] || [ -s "$tmp/e.body" ] || ! tr -d '\r' < "$tmp/e.hdrs" | grep -qi '^X-Cyclone-Cache: hit$'; then
    problem "cyclone-d: after $1 the empty alternate read back as $code, $(wc -c < "$tmp/e.body") bytes"
  fi
}
put4=$(curl -s -o "$tmp/put4.json" -w '%{http_code}' -X PUT --data-binary @"$tmp/empty.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$q&req-header=Accept-Language%3Ae" || echo 000)
[ "$put4" = 201 ] && [ "$(python3 -I -c 'import json, sys; o = json.load(open(sys.argv[1])); print(o["alternate"], o["replaced"])' "$tmp/put4.json")" = "2 2" ] ||
  problem "cyclone-d: a second empty PUT: $put4 $(cat "$tmp/put4.json")"
empty_hit "a second empty PUT"
patch=$(curl -s -o "$tmp/patch.json" -w '%{http_code}' -X PATCH --data-binary @"$tmp/empty.resp" \
  "http://127.0.0.1:$dport/v1/object?url=$q&req-header=Accept-Language%3Ae" || echo 000)
[ "$patch" = 200 ] || problem "cyclone-d: a PATCH of the empty alternate: $patch $(cat "$tmp/patch.json")"
empty_hit "a PATCH"
stop_d "$tmp/put.log"
start_ats "$tmp/put" "$tmp/put.ts"
pb=
for l in s m e; do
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
  echo "cyclone-d: a PUT adds the alternate (1 of 2, the resident body refiled), both read back live, a second PUT replaces it, an empty response is a third read back live (stored again and given new headers, each read back), and ATS serves all three"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
