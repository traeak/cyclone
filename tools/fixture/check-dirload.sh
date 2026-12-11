#!/bin/sh
# ATS's checks when it loads a directory (check 28), against ATS master:
# `_dir_header_is_valid` (write positions outside the stripe: the whole
# directory cleared) and `_clear_corrupt_dir_segments` (a segment with
# corrupt links or an offset past the stripe: that segment cleared).
#
# usage: tools/fixture/check-dirload.sh WRAPPED_FIXTURE ATS_PREFIX
#
# A 2 GB span made by cyc-init (one stripe of several segments) gets
# objects from cyc-insert. Copies of it are damaged in the directory copy
# ATS uses: a free list through a bucket head, a loop in a free list, an
# entry's offset one block past the stripe's last (each in one segment),
# write_pos past the stripe; and an entry's offset at the last block, which
# ATS keeps. Before ATS starts on each, cyclone predicts its recovery;
# ATS must log the segment cleared (or the directory), serve some of the
# objects (none for write_pos), and cyclone with --recover serve exactly
# what ATS served, cyc-lookup and cyclone-d --disk-directories (reading
# buckets from the span) too. The undamaged copy: all served, nothing cleared. The
# entries of each damaged segment are counted on disk, so a reader that
# did not clear it would serve more. Then cyclone-d --writable starts and
# stops on the damaged copies: ATS on what it wrote back clears nothing
# more and serves the same. Last, a stripe ATS clears at start (write_pos
# outside; header serials leaving neither copy whole): cyclone-d --writable
# clears it too, to the same bytes but create_time as ATS (killed once its
# cache is initialized), and ATS on cyclone-d's copy clears nothing.
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18170
dport=18171
tmp=$(mktemp -d)
ts_pid=
d_pid=
problems=0
cleanup() {
  for p in $ts_pid $d_pid; do kill "$p" 2>/dev/null || true; done
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"
span_size=2G
count=60
enc() { echo "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/&/%26/g'; }

# The base span: objects under the fixture's origin, as ATS keys them.
mkdir -p "$tmp/base"
truncate -s 2G "$tmp/base/span0.db"
"$bin/cyc-init" --span "$tmp/base/span0.db" --volume 1=100% > /dev/null 2>&1 || problem "cyc-init failed"
: > "$tmp/all"
set --
for n in $(seq 1 $count); do
  len=$((2000 + n * 37))
  { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$len"; head -c "$len" /dev/urandom; } > "$tmp/r$n"
  echo "http://127.0.0.1:18081/dl/$n" >> "$tmp/all"
  set -- "$@" "http://127.0.0.1:18081/dl/$n" "$tmp/r$n"
done
"$bin/cyc-insert" $(spans_of "$tmp/base") "$@" > "$tmp/insert.out" 2>&1 || problem "cyc-insert failed: $(tail -3 "$tmp/insert.out")"
segments=$("$bin/cyc-doc" stripe $(spans_of "$tmp/base") | sed -n 's/.*: \([0-9]*\) segments x.*/\1/p')
echo "base: $count objects in one stripe of $segments segments"

# damage KIND DIR: changes the directory copy ATS uses; prints the
# segment changed and its entries in use.
damage() {
  python3 -I - "$1" "$2/span0.db" <<'PY'
import struct, sys
kind, path = sys.argv[1], sys.argv[2]
f = open(path, "r+b")
def rd(off, n):
    f.seek(off); return f.read(n)
def wr(off, b):
    f.seek(off); f.write(b)
skip = 8192
off, blocks = struct.unpack("<QQ", rd(skip + 32, 16))
ln = blocks * 8192
r8k = lambda n: (n + 8191) // 8192 * 8192
start = off
for _ in range(3):  # Stripe::_init_data
    entries = (ln - (start - off)) // 8000
    tb = entries // 4
    segs = (tb + 16383) // 16384
    bkts = (tb + segs - 1) // segs
    hl = r8k(80 + 2 * (segs - 1))
    dl = hl + r8k(segs * bkts * 4 * 10) + r8k(80)
    start = off + 2 * dl
def serial(o): return struct.unpack("<I", rd(o + 52, 4))[0]
ha, fa = serial(off), serial(off + dl - 8192)
hb, fb = serial(off + dl), serial(off + 2 * dl - 8192)
copy = off if ha == fa and (ha >= hb or hb != fb) else off + dl
n = bkts * 4
def seg_base(s): return copy + hl + s * n * 10
def entry(s, i): return bytearray(rd(seg_base(s) + i * 10, 10))
def offset(e):
    w = struct.unpack("<5H", e); return w[0] | (w[1] & 0xff) << 16 | w[4] << 24
def used(s):
    raw = rd(seg_base(s), n * 10)
    return sum(1 for i in range(n) if offset(raw[i * 10:i * 10 + 10]) != 0)
if kind == "links":      # free list of segment 0 through bucket 1's head
    s = 0
    wr(copy + 72, struct.pack("<H", 4))
elif kind == "loop":     # free list of the last segment: its head points at itself
    s = segs - 1
    head = struct.unpack("<H", rd(copy + 72 + 2 * s, 2))[0]
    e = entry(s, head); e[6:8] = struct.pack("<H", head); wr(seg_base(s) + head * 10, bytes(e))
elif kind in ("offset", "atmax"):  # an entry of segment 1 (or 0) one past
    # the stripe's last block, or at it (offset_to_vol_offset(skip + len - 1))
    s = min(1, segs - 1)
    raw = rd(seg_base(s), n * 10)
    i = next(i for i in range(n) if offset(raw[i * 10:i * 10 + 10]) != 0)
    e = bytearray(raw[i * 10:i * 10 + 10])
    big = (off + ln - 1 - start + 512) // 512 + (1 if kind == "offset" else 0)
    e[0:2] = struct.pack("<H", big & 0xffff); e[2] = (big >> 16) & 0xff; e[8:10] = struct.pack("<H", big >> 24)
    wr(seg_base(s) + i * 10, bytes(e))
elif kind == "serials":  # neither copy whole: header serials off their footers
    s = -1
    wr(off + 52, struct.pack("<I", ha + 5)); wr(off + dl + 52, struct.pack("<I", hb + 7))
elif kind == "outside":  # write_pos past the stripe
    s = -1
    wr(copy + 16, struct.pack("<q", off + ln + 8192))
print(s, used(s) if s >= 0 else 0)
PY
}

# One damaged copy: ATS's log and what it serves; cyclone's prediction
# and what it serves with --recover.
case_() { # KIND WANT_LOG
  mkdir -p "$tmp/$1"
  cp --sparse=always "$tmp/base/span0.db" "$tmp/$1/span0.db"
  read -r seg used <<EOF
$(damage "$1" "$tmp/$1")
EOF
  # Before ATS writes the directory back.
  "$bin/cyc-doc" stripe $(spans_of "$tmp/$1") > "$tmp/$1.stripe" 2>&1 || true
  if [ "$2" = none ]; then
    if grep -q "ATS clears them when it loads" "$tmp/$1.stripe"; then problem "$1: cyc-doc stripe reports a segment cleared"; fi
  else
    grep -q -e "ATS clears them when it loads" -e "ATS clears this directory" "$tmp/$1.stripe" || problem "$1: cyc-doc stripe does not report it"
  fi
  # cyclone-d without --writable, its directory read from the span
  # (--disk-directories), from a connection thread.
  "$bin/cyclone-d" $(spans_of "$tmp/$1") --disk-directories --listen "127.0.0.1:$dport" > "$tmp/$1.d.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  while read -r u; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$dport/v1/body?url=$(enc "$u")" || echo 000)
    if [ "$code" = 200 ]; then echo "$u"; fi
  done < "$tmp/all" | sort > "$tmp/$1.dhits"
  kill -TERM "$d_pid"
  { wait "$d_pid"; } 2>/dev/null || true
  d_pid=
  # cyc-lookup reads buckets from the span (no directory in memory).
  "$bin/cyc-lookup" $(spans_of "$tmp/$1") - < "$tmp/all" 2>/dev/null | awk -F'\t' '$3 == "hit" { print $5 }' | sort > "$tmp/$1.hits"
  predict "$tmp/$1" "$1"
  if [ "$1" = outside ]; then ats "$tmp/$1" "$1" cleared; else ats "$tmp/$1" "$1"; fi
  served=$(awk -F'\t' '$2 == 200' "$tmp/$1.got" | wc -l)
  if [ "$2" = none ]; then
    if cat "$tmp/$1.ts" "$logdir/diags.log" 2>/dev/null | grep -q "corrupt links"; then problem "$1: ATS cleared a segment"; fi
  elif ! cat "$tmp/$1.ts" "$logdir/diags.log" 2>/dev/null | grep -q "$2"; then
    problem "$1: ATS did not log '$2'"
  fi
  out=$(same "$tmp/$1.rec" "$tmp/$1.got")
  [ -n "$out" ] && problem "$1: cyclone with --recover and ATS differ: $out"
  awk -F'\t' '$2 == 200 { print $1 }' "$tmp/$1.got" | sort > "$tmp/$1.served"
  cmp -s "$tmp/$1.hits" "$tmp/$1.served" || problem "$1: cyc-lookup hits $(wc -l < "$tmp/$1.hits"), ATS served $(wc -l < "$tmp/$1.served")"
  cmp -s "$tmp/$1.dhits" "$tmp/$1.served" || problem "$1: cyclone-d --disk-directories served $(wc -l < "$tmp/$1.dhits"), ATS $(wc -l < "$tmp/$1.served")"
  if [ "$1" = outside ]; then
    [ "$served" = 0 ] || problem "outside: ATS served $served"
  elif [ "$2" = none ]; then
    :
  elif [ "$served" -ge "$count" ] || [ "$served" = 0 ]; then
    problem "$1: ATS served $served of $count; expected some lost with segment $seg"
  fi
  if [ "$2" = none ]; then logged="no segment cleared"; else logged="'$2'"; fi
  echo "$1: ATS logged $logged and served $served of $count; cyclone (--recover, cyc-lookup and cyclone-d from the span) the same (segment $seg had $used entries in use on disk)"
}

predict "$tmp/base" base
ats "$tmp/base" base
served=$(awk -F'\t' '$2 == 200' "$tmp/base.got" | wc -l)
[ "$served" = "$count" ] || problem "base: ATS served $served of $count"
if cat "$tmp/base.ts" "$logdir/diags.log" 2>/dev/null | grep -q "corrupt links"; then problem "base: ATS cleared segments"; fi
out=$(same "$tmp/base.rec" "$tmp/base.got")
[ -n "$out" ] && problem "base: cyclone with --recover and ATS differ: $out"
echo "base: ATS served all $count, cleared nothing; cyclone the same"

case_ links "cleared 1 of $segments cache directory segments"
case_ loop "cleared 1 of $segments cache directory segments"
case_ offset "cleared 1 of $segments cache directory segments"
case_ atmax none
case_ outside "write position outside the stripe"

# cyclone-d --writable writes the cleared segments back, as ATS's
# recovery writes its directory: ATS then clears nothing more.
for k in links offset; do
  # A fresh copy damaged the same way: ATS has written the one above.
  mkdir -p "$tmp/d.$k"
  cp --sparse=always "$tmp/base/span0.db" "$tmp/d.$k/span0.db"
  damage "$k" "$tmp/d.$k" > /dev/null
  "$bin/cyclone-d" $(spans_of "$tmp/d.$k") --writable --listen "127.0.0.1:$dport" > "$tmp/d.$k.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "cyclone-d on $k exited with an error: $(tail -2 "$tmp/d.$k.log")"
  d_pid=
  ats "$tmp/d.$k" "d.$k"
  if cat "$tmp/d.$k.ts" "$logdir/diags.log" 2>/dev/null | grep -q "corrupt links"; then
    problem "$k: ATS cleared segments again after cyclone-d"
  fi
  out=$(same "$tmp/$k.got" "$tmp/d.$k.got")
  if [ -n "$out" ]; then
    problem "$k: ATS on cyclone-d's copy serves otherwise: $out"
  else
    echo "$k: cyclone-d wrote the segment back cleared; ATS clears nothing more and serves the same"
  fi
done

# cyclone-d --writable on a stripe ATS clears at start clears it as ATS
# does: the same bytes (but create_time) as ATS killed once its cache is
# initialized, then ATS on cyclone-d's copy clears nothing and serves none.
d_clear() { # KIND WHY
  mkdir -p "$tmp/t.$1" "$tmp/c.$1"
  cp --sparse=always "$tmp/base/span0.db" "$tmp/t.$1/span0.db"
  cp --sparse=always "$tmp/base/span0.db" "$tmp/c.$1/span0.db"
  damage "$1" "$tmp/t.$1" > /dev/null
  damage "$1" "$tmp/c.$1" > /dev/null
  ats_init_kill "$tmp/t.$1" "$tmp/t.$1.ts"
  cat "$tmp/t.$1.ts" "$logdir/diags.log" 2>/dev/null | grep -q -e "clearing cache directory" -e "no good directory, clearing" || problem "$1: ATS did not clear the directory"
  "$bin/cyclone-d" $(spans_of "$tmp/c.$1") --writable --listen "127.0.0.1:$dport" > "$tmp/c.$1.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "$1: cyclone-d exited with an error: $(tail -2 "$tmp/c.$1.log")"
  d_pid=
  grep -q "clearing cache directory.*($2)" "$tmp/c.$1.log" || problem "$1: cyclone-d did not clear for $2: $(tail -2 "$tmp/c.$1.log")"
  case $(diff_bytes "$tmp/t.$1/span0.db" "$tmp/c.$1/span0.db") in
    same*) ;;
    *) problem "$1: cyclone-d's clear differs from ATS's: $(diff_bytes "$tmp/t.$1/span0.db" "$tmp/c.$1/span0.db")" ;;
  esac
  # Negative control: the damaged copy cyclone-d never touched differs.
  mkdir -p "$tmp/u.$1"
  cp --sparse=always "$tmp/base/span0.db" "$tmp/u.$1/span0.db"
  damage "$1" "$tmp/u.$1" > /dev/null
  case $(diff_bytes "$tmp/t.$1/span0.db" "$tmp/u.$1/span0.db") in
    same*) problem "$1: control: ATS's clear equals the damaged copy; the comparison would not see a clear missing" ;;
  esac
  rm -rf "$tmp/u.$1"
  ats "$tmp/c.$1" "dc.$1"
  if cat "$logdir/diags.log" "$tmp/dc.$1.ts" 2>/dev/null | grep -q -e "clearing cache directory" -e "no good directory, clearing"; then
    problem "$1: ATS cleared cyclone-d's cleared copy again"
  fi
  served=$(awk -F'\t' '$2 == 200' "$tmp/dc.$1.got" | wc -l)
  [ "$served" = 0 ] || problem "$1: ATS served $served after cyclone-d cleared"
  echo "$1: cyclone-d --writable cleared the directory ($2) as ATS does, byte for byte but create_time; ATS then clears nothing and serves none"
}
d_clear outside "no usable directory copy"
d_clear serials "no usable directory copy"

echo "$problems problems"
