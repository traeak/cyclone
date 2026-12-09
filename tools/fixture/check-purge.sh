#!/bin/sh
# A full directory segment: ATS purges every tenth head (freelist_clean),
# and cyclone, writing into a full segment, purges the same ones.
#
# usage: tools/fixture/check-purge.sh WRAPPED_FIXTURE ATS_PREFIX
#
#  1. cyc-insert fills a copy of the wrapped fixture's one directory
#     segment with small objects, in rounds no larger than what is free or
#     stale, so cyclone never purges while filling: the free list ends
#     empty and every entry valid. ATS's startup recovery clears the
#     entries that point into the space just past write_pos, which would
#     free some again, so each round starts with cyclone-d --writable
#     started and stopped, which applies that recovery and writes the
#     directory back: the segment is full as ATS finds it.
#  2. ATS on a copy of that is asked for an object whose bucket is in use,
#     so its insert takes from the empty free list: it must log
#     "cache directory overflow" and purge.
#  3. cyc-insert stores the same object (the origin's response) into
#     another copy of the full directory, and must purge exactly the entries
#     ATS purged: both directories are the same, byte for byte (free list
#     head, every entry, chain links included), but for the new object's
#     entry. So must cyclone-d --writable storing it with a PUT.
#  4. ATS on cyc-insert's copy serves the new object and the filled
#     objects whose heads cyclone kept (as cyclone reads them after ATS's
#     startup recovery), and none of those it purged; it then caches more
#     objects into that directory, and serves them after a restart.
#  5. Negative control: with the purge shifted by one head
#     (CYCLONE_INSERT_FAULT=purge_shifted), step 3 must find differences.
#
# Ends with "N problems". KEEP=1 keeps the scratch directory.
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18093
origin_port=18081
dport=18094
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

# free DIR: entries free, and in use but no longer valid (stale), as
# "FREE STALE".
free_stale() {
  "$bin/cyc-doc" dir $(spans_of "$1") | sed -n 's/^entries *[0-9]* total: \([0-9]*\) in use (\([0-9]*\) valid), \([0-9]*\) free.*/\3 \1 \2/p' |
    awk '{ print $1, $2 - $3 }'
}
# recover DIR: ATS's startup recovery applied to DIR's copy and the
# directory written back (cyclone-d --writable, started and stopped).
recover() {
  "$bin/cyclone-d" $(spans_of "$1") --writable --listen "127.0.0.1:$dport" > "$tmp/d.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d: $(tail -2 "$tmp/d.log")"
  d_pid=
}
# entries DIR: every entry in use, one per line.
entries() {
  "$bin/cyc-doc" dir $(spans_of "$1") --entries | tail -n +3
}

printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 12\r\nCache-Control: public, max-age=86400\r\n\r\nfill object\n' > "$tmp/fill.resp"

# 1. Fill.
copy "$tmp/full"
next=1
rounds=0
while :; do
  recover "$tmp/full"
  set -- $(free_stale "$tmp/full")
  n=$(($1 + $2))
  [ "$n" -eq 0 ] && break
  rounds=$((rounds + 1))
  [ $rounds -le 40 ] || { problem "the segment never filled (free $1, stale $2)"; break; }
  args=
  i=0
  while [ $i -lt $n ]; do
    args="$args http://127.0.0.1:$origin_port/fill/$next $tmp/fill.resp"
    i=$((i + 1))
    next=$((next + 1))
  done
  # shellcheck disable=SC2086
  "$bin/cyc-insert" $(spans_of "$tmp/full") $args > "$tmp/fill.out" 2> "$tmp/fill.err" || {
    problem "filling: $(tail -2 "$tmp/fill.err")"
    break
  }
  if grep -q "overflow" "$tmp/fill.err"; then problem "cyclone purged while filling"; fi
done
filled=$((next - 1))
echo "filled: $filled objects in $rounds rounds; free and stale: $(free_stale "$tmp/full")"

# 2. A URL whose bucket is in use, not cached.
k=1
while :; do
  url=http://127.0.0.1:$origin_port/small/$((900000 + k))
  chain=$("$bin/cyc-lookup" $(spans_of "$tmp/full") "$url" | sed -n 's/.*chain of \([0-9]*\).*/\1/p')
  [ "${chain:-0}" -ge 1 ] && break
  k=$((k + 1))
done
echo "new object: $url (its bucket holds $chain)"

python3 -I "$here/origin.py" "$origin_port" &
origin_pid=$!
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$origin_port/" && break; sleep 0.1; done
# The origin's response, raw, for cyc-insert.
python3 -I - "$url" "$tmp/new.resp" <<'PY'
import sys, http.client, urllib.parse
u = urllib.parse.urlsplit(sys.argv[1])
c = http.client.HTTPConnection(u.hostname, u.port)
c.request("GET", u.path)
r = c.getresponse()
body = r.read()
with open(sys.argv[2], "wb") as f:
    f.write(b"HTTP/1.1 %d %s\r\n" % (r.status, r.reason.encode()))
    for k, v in r.getheaders():
        f.write(f"{k}: {v}\r\n".encode())
    f.write(b"\r\n" + body)
PY

copy_full() { # DIR: a copy of the filled span
  mkdir -p "$1"
  cp --sparse=always "$tmp/full/span0.db" "$1/span0.db"
}

# 3a. ATS purges.
copy_full "$tmp/ats"
entries "$tmp/ats" > "$tmp/before.entries"
start_ats "$tmp/ats" "$tmp/ats.ts"
status=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: origin.test" "http://127.0.0.1:$proxy_port/${url#http://*/}")
[ "$status" = 200 ] || problem "ATS answered $status for $url"
# Written to disk with the directory at shutdown.
sleep 2
stop_ats "$tmp/ats.ts"
overflow=$(grep -h "cache directory overflow" "$logdir/diags.log" || true)
if [ -n "$overflow" ]; then echo "ATS: ${overflow#*: }"; else problem "ATS logged no directory overflow"; fi
entries "$tmp/ats" > "$tmp/ats.entries"
# Entries in use before, less after, plus the new object's.
purged_ats=$(($(wc -l < "$tmp/before.entries") - $(wc -l < "$tmp/ats.entries") + 1))

# 3b. cyclone purges the same entries: the directories, listed entry by
# entry, are the same but perhaps for the new object's entry (where each
# wrote its Doc, and its size).
# newindex DIR: the new object's entry index.
newindex() {
  "$bin/cyc-lookup" $(spans_of "$1") "$url" | sed -n 's/^  offset .* index \([0-9]*\) .*/\1/p' | head -1
}
# newline DIR LISTING: the listing line of the new object's entry.
newline() {
  awk -v i="$(newindex "$1")" '$3 == i' "$2"
}
# raw DIR: the directory copy in use, its free list head and its entries
# (8 KiB of header, then 10 bytes an entry), with the new object's entry
# zeroed.
raw() {
  info=$("$bin/cyc-doc" stripe $(spans_of "$1"))
  at=$(echo "$info" | sed -n 's/^directory .* A at \([0-9]*\), B at \([0-9]*\).*/\1 \2/p')
  use=$(echo "$info" | sed -n 's/^using *copy \([ab]\).*/\1/p')
  python3 -I - "$1/span0.db" "$at" "$use" "$(newindex "$1")" <<'PY'
import sys
path, at, use, new = sys.argv[1], sys.argv[2].split(), sys.argv[3], int(sys.argv[4] or -1)
base = int(at[0] if use == "a" else at[1])
with open(path, "rb") as f:
    f.seek(base)
    d = bytearray(f.read(8192 + 16728 * 10))
if new >= 0:
    d[8192 + new * 10:8192 + new * 10 + 10] = bytes(10)
sys.stdout.buffer.write(bytes(d[72:74]) + bytes(d[8192:]))
PY
}
predict_purge() { # DIR NAME [FAULT]
  copy_full "$1"
  CYCLONE_INSERT_FAULT=${3:-none} "$bin/cyc-insert" $(spans_of "$1") "$url" "$tmp/new.resp" > "$tmp/$2.out" 2> "$tmp/$2.err" || {
    problem "$2: cyc-insert failed: $(tail -1 "$tmp/$2.err")"
    return
  }
  entries "$1" > "$tmp/$2.entries"
  grep -v -x -F "$(newline "$tmp/ats" "$tmp/ats.entries")" "$tmp/ats.entries" > "$tmp/ats.rest" || true
  grep -v -x -F "$(newline "$1" "$tmp/$2.entries")" "$tmp/$2.entries" > "$tmp/$2.rest" || true
  diff "$tmp/ats.rest" "$tmp/$2.rest" | grep '^[<>]' > "$tmp/$2.diff" || true
  raw "$1" > "$tmp/$2.raw"
  if ! cmp -s "$tmp/ats.raw" "$tmp/$2.raw"; then echo "raw: $(cmp "$tmp/ats.raw" "$tmp/$2.raw" | head -1)" >> "$tmp/$2.diff"; fi
}
raw "$tmp/ats" > "$tmp/ats.raw"
predict_purge "$tmp/cyc" cyc
cyc_purged=$(sed -n 's/.*, \([0-9]*\) heads purged.*/\1/p' "$tmp/cyc.out")
[ "${cyc_purged:-0}" -eq "$purged_ats" ] || problem "cyclone purged ${cyc_purged:-0} heads, ATS $purged_ats"
if [ -s "$tmp/cyc.diff" ]; then
  problem "cyclone's directory differs from ATS's: $(wc -l < "$tmp/cyc.diff") lines, first: $(head -1 "$tmp/cyc.diff")"
else
  echo "cyclone: $(sed -n 's/.*, \([0-9]*\) heads purged.*/\1/p' "$tmp/cyc.out") heads purged; ATS purged $purged_ats; the directories the same byte for byte but the new entry"
fi
grep -q "overflow" "$tmp/cyc.err" || problem "cyc-insert gave no overflow warning"

# 3c. cyclone-d --writable stores it with a PUT, reads it back, and leaves
# the same directory.
copy_full "$tmp/d"
"$bin/cyclone-d" $(spans_of "$tmp/d") --writable --listen "127.0.0.1:$dport" > "$tmp/dput.log" 2>&1 &
d_pid=$!
for _ in $(seq 100); do curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break; sleep 0.1; done
q=$(echo "$url" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g')
put=$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/new.resp" "http://127.0.0.1:$dport/v1/object?url=$q" || echo 000)
get=$(curl -s -o "$tmp/dput.body" -w '%{http_code}' "http://127.0.0.1:$dport/v1/object?url=$q" || echo 000)
kill -TERM "$d_pid"
wait "$d_pid" || problem "cyclone-d: $(tail -2 "$tmp/dput.log")"
d_pid=
entries "$tmp/d" > "$tmp/d.entries"
raw "$tmp/d" > "$tmp/d.raw"
if [ "$put" != 201 ] && [ "$put" != 200 ] && [ "$put" != 204 ]; then
  problem "cyclone-d: PUT answered $put"
elif [ "$get" != 200 ]; then
  problem "cyclone-d: the stored object read back $get"
elif ! grep -q "overflow" "$tmp/dput.log"; then
  problem "cyclone-d gave no overflow warning"
elif ! cmp -s "$tmp/ats.raw" "$tmp/d.raw"; then
  problem "cyclone-d's directory differs from ATS's: $(cmp "$tmp/ats.raw" "$tmp/d.raw" | head -1)"
else
  echo "cyclone-d: stored with a PUT (read back at once), the same directory as ATS's byte for byte but the new entry"
fi

# 4. ATS on cyclone's copy: the new object, and the filled objects whose
# heads cyclone kept; not those it purged.
i=1
while [ $i -le $filled ]; do echo "http://127.0.0.1:$origin_port/fill/$i"; i=$((i + 1)); done > "$tmp/fill.urls"
w read "$bin" "$(spans_of "$tmp/cyc") --recover" "$tmp/fill.urls" > "$tmp/cyc.read"
awk -F'\t' '$2 == 200 { print $1 }' "$tmp/cyc.read" | awk 'NR % 40 == 1' > "$tmp/kept.urls"
awk -F'\t' '$2 != 200 { print $1 }' "$tmp/cyc.read" > "$tmp/gone.urls"
echo "$url" >> "$tmp/kept.urls"
gone=$(wc -l < "$tmp/gone.urls")
[ "$gone" -gt 0 ] || problem "cyclone reads every filled object after the purge"
start_ats "$tmp/cyc" "$tmp/cyc.ts"
w fetch "$proxy_port" "$tmp/kept.urls" > "$tmp/kept.got"
w fetch "$proxy_port" "$tmp/gone.urls" > "$tmp/gone.got"
# More objects into cyclone's directory (the origin answers misses).
i=1
while [ $i -le 5 ]; do echo "http://127.0.0.1:$origin_port/small/$((910000 + i))"; i=$((i + 1)); done > "$tmp/more.urls"
while read -r u; do
  curl -s -o /dev/null -H "Host: origin.test" "http://127.0.0.1:$proxy_port/${u#http://*/}"
done < "$tmp/more.urls"
sleep 2
stop_ats "$tmp/cyc.ts"
kill "$origin_pid" 2>/dev/null || true
wait "$origin_pid" 2>/dev/null || true
origin_pid=
start_ats "$tmp/cyc" "$tmp/cyc2.ts"
w fetch "$proxy_port" "$tmp/more.urls" > "$tmp/more.got"
stop_ats "$tmp/cyc2.ts"
more=$(awk -F'\t' '$2 == 200' "$tmp/more.got" | wc -l)
if [ "$more" -eq 5 ]; then
  echo "ATS cached 5 more objects into cyclone's directory, and served them after a restart"
else
  problem "ATS served $more of 5 objects it cached into cyclone's directory, after a restart"
fi
notserved=$(awk -F'\t' '$2 != 200' "$tmp/kept.got" | wc -l)
served=$(awk -F'\t' '$2 == 200' "$tmp/gone.got" | wc -l)
if [ "$notserved" -ne 0 ] || [ "$served" -ne 0 ]; then
  problem "ATS on cyclone's copy: $notserved kept not served, $served purged served"
else
  echo "ATS on cyclone's copy: serves the new object and $(($(wc -l < "$tmp/kept.urls") - 1)) kept (a sample), none of the $gone cyclone no longer reads"
fi

# 5. Negative control.
predict_purge "$tmp/shifted" shifted purge_shifted
if [ -s "$tmp/shifted.diff" ]; then
  echo "control: purge shifted by one head: $(wc -l < "$tmp/shifted.diff") lines differ from ATS's directory"
else
  problem "control: a shifted purge still matches ATS's directory"
fi

echo "$problems problems"
[ "$problems" -eq 0 ]
