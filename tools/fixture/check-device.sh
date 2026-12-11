#!/bin/sh
# Block devices as spans (check 29), against ATS master: what `Span::init`
# takes from a device (BLKGETSIZE64, BLKSSZGET, BLKALIGNOFF) where a file
# gives its size and its file system's block size.
#
# usage: CYCLONE_DEVICES="/dev/loopA /dev/loopB" tools/fixture/check-device.sh WRAPPED_FIXTURE ATS_PREFIX
#
# Each device must be writable by the user running this; everything on it
# is lost. Loop devices of different logical sector sizes show the most:
#   sudo losetup -f --show --sector-size 512 FILE; sudo chown $USER /dev/loopN
# On each device, reached through a link span0.db (so ATS's storage.yaml
# and cyclone see the same path):
#  1. Laid out by ATS (zeroed, ATS started and killed once its cache is
#     initialized) and by cyc-init: the same bytes but create_time; the
#     stripe's sector_size is the device's logical sector size. Negative
#     control: cyc-init with --force-sector-size 4096 (the file-system
#     block size cyclone used before, on a 512-byte device; else 8192)
#     differs.
#  2. Objects written by cyc-insert onto cyc-init's layout: cyc-lookup
#     finds them, cyclone-d reads them, ATS serves them.
#  3. write_pos put outside the stripe holding those objects: ATS clears the directory at start
#     and cyclone-d --writable clears it too, to the same bytes but
#     create_time (control: the damaged image differs); objects then
#     stored through cyclone-d (PUT, read back) are what ATS serves.
#  Also: --replace and --clear on ATS's layout give it again; cyc-init is
#  refused while cyclone-d has the device open, by either path; and an
#  insert cut short before its directory is recovered by ATS as cyclone
#  predicts (Docs rounded to the device's sector size).
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18180
dport=18181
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
devices=${CYCLONE_DEVICES:?set CYCLONE_DEVICES to block devices this user may overwrite}
count=20

# The device's size and logical sector size, as the kernel gives them.
dev_info() { # DEV -> "SIZE SECTOR"
  python3 -I - "$1" <<'PY'
import fcntl, struct, sys
with open(sys.argv[1], "rb") as f:
    size = struct.unpack("Q", fcntl.ioctl(f, 0x80081272, b"\0" * 8))[0]  # BLKGETSIZE64
    sector = struct.unpack("i", fcntl.ioctl(f, 0x1268, b"\0" * 4))[0]  # BLKSSZGET
print(size, sector)
PY
}
zero() { # DEV MB
  dd if=/dev/zero of="$1" bs=1M count="$2" oflag=direct conv=notrunc status=none
}
image() { # DEV MB FILE
  dd if="$1" of="$3" bs=1M count="$2" iflag=direct status=none
}
restore() { # FILE DEV
  dd if="$1" of="$2" bs=1M oflag=direct conv=notrunc status=none
}
responses() { # NAME N: N responses under /NAME/, their URLs in $tmp/NAME.urls
  : > "$tmp/$1.urls"
  : > "$tmp/$1.args"
  for n in $(seq 1 "$2"); do
    len=$((3000 + n * 41))
    head -c "$len" /dev/urandom > "$tmp/$1.b$n"
    { printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nCache-Control: max-age=86400\r\n\r\n' "$len"; cat "$tmp/$1.b$n"; } > "$tmp/$1.r$n"
    echo "http://127.0.0.1:18081/$1/$n" >> "$tmp/$1.urls"
    printf '%s %s ' "http://127.0.0.1:18081/$1/$n" "$tmp/$1.r$n" >> "$tmp/$1.args"
  done
}
# damage_outside SPAN: write_pos of the stripe's directory copy in use
# (chosen as ATS chooses it, check-dirload.sh's `damage`) past the stripe.
damage_outside() {
  python3 -I - "$1" <<'PY'
import struct, sys
f = open(sys.argv[1], "r+b")
def rd(o, n):
    f.seek(o); return f.read(n)
off, blocks = struct.unpack("<QQ", rd(8192 + 32, 16))
ln = blocks * 8192
r8k = lambda n: (n + 8191) // 8192 * 8192
start = off
for _ in range(3):  # Stripe::_init_data
    entries = (ln - (start - off)) // 8000
    tb = entries // 4
    segs = (tb + 16383) // 16384
    bkts = (tb + segs - 1) // segs
    dl = r8k(80 + 2 * (segs - 1)) + r8k(segs * bkts * 4 * 10) + r8k(80)
    start = off + 2 * dl
def serial(o): return struct.unpack("<I", rd(o + 52, 4))[0]
ha, fa = serial(off), serial(off + dl - 8192)
hb, fb = serial(off + dl), serial(off + 2 * dl - 8192)
copy = off if ha == fa and (ha >= hb or hb != fb) else off + dl
f.seek(copy + 16)
f.write(struct.pack("<q", off + ln + 8192))
f.close()
PY
}
served() { # GOT: how many 200s
  awk -F'\t' '$2 == 200' "$1" | wc -l | tr -d ' '
}

i=0
for dev in $devices; do
  i=$((i + 1))
  [ -b "$dev" ] || { problem "$dev: not a block device"; continue; }
  [ -w "$dev" ] || { problem "$dev: not writable by this user"; continue; }
  read -r size sector <<EOF
$(dev_info "$dev")
EOF
  mb=$((size / 1048576))
  span_size=${mb}M
  d=$tmp/d$i
  mkdir -p "$d"
  ln -s "$dev" "$d/span0.db"
  echo "$dev: $mb MB, logical sector size $sector"

  # 1. The layout.
  zero "$dev" "$mb"
  ats_init_kill "$d" "$tmp/d$i.lay.ts"
  image "$dev" "$mb" "$tmp/ats.img"
  zero "$dev" "$mb"
  "$bin/cyc-init" --span "$d/span0.db" --volume 1=100% > "$tmp/init.out" 2>&1 || problem "$dev: cyc-init failed: $(tail -2 "$tmp/init.out")"
  image "$dev" "$mb" "$tmp/cyc.img"
  case $(diff_bytes "$tmp/ats.img" "$tmp/cyc.img") in
    same*) echo "$dev: cyc-init lays it out as ATS does, byte for byte but create_time" ;;
    *) problem "$dev: cyc-init's layout differs from ATS's: $(diff_bytes "$tmp/ats.img" "$tmp/cyc.img")" ;;
  esac
  zero "$dev" "$mb"
  # The control's sector size: /dev's block size (what a file's span
  # would take, and cyclone took before) below 4096, else 8192.
  if [ "$sector" -lt 4096 ]; then forced=4096; else forced=8192; fi
  "$bin/cyc-init" --span "$d/span0.db" --volume 1=100% --force-sector-size $forced > /dev/null 2>&1 || true
  image "$dev" "$mb" "$tmp/forced.img"
  case $(diff_bytes "$tmp/ats.img" "$tmp/forced.img") in
    same*) problem "$dev: control: a layout with sector size $forced equals ATS's" ;;
    *) echo "$dev: control: with --force-sector-size $forced, cyc-init's layout differs" ;;
  esac
  rm -f "$tmp/forced.img"
  # ATS's layout laid out again (--replace) and cleared (--clear): the same.
  for how in --replace --clear; do
    restore "$tmp/ats.img" "$dev"
    if [ "$how" = --replace ]; then
      "$bin/cyc-init" --span "$d/span0.db" --volume 1=100% --replace > /dev/null 2>&1 || problem "$dev: cyc-init $how failed"
    else
      "$bin/cyc-init" --span "$d/span0.db" --clear > /dev/null 2>&1 || problem "$dev: cyc-init $how failed"
    fi
    image "$dev" "$mb" "$tmp/again.img"
    case $(diff_bytes "$tmp/ats.img" "$tmp/again.img") in
      same*) ;;
      *) problem "$dev: cyc-init $how on ATS's layout differs: $(diff_bytes "$tmp/ats.img" "$tmp/again.img")" ;;
    esac
  done
  rm -f "$tmp/again.img"
  # Refused while another process has the device open, by either path.
  "$bin/cyclone-d" --span "$dev" --listen "127.0.0.1:$dport" > "$tmp/hold.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  before=$(dd if="$dev" bs=1M count=16 iflag=direct status=none | sha256sum)
  for path in "$dev" "$d/span0.db"; do
    if "$bin/cyc-init" --span "$path" --volume 1=100% --replace > "$tmp/held.out" 2>&1; then
      problem "$dev: cyc-init --replace ran while cyclone-d had $path open"
    fi
  done
  kill -TERM "$d_pid"
  wait "$d_pid" || true
  d_pid=
  [ "$before" = "$(dd if="$dev" bs=1M count=16 iflag=direct status=none | sha256sum)" ] || problem "$dev: a refused cyc-init changed the device"
  echo "$dev: --replace and --clear on ATS's layout give it again; refused while the device is open elsewhere"

  # 2. Objects on cyc-init's layout.
  restore "$tmp/cyc.img" "$dev"
  responses dev$i "$count"
  cp "$tmp/dev$i.urls" "$tmp/all"
  # shellcheck disable=SC2046
  "$bin/cyc-insert" $(spans_of "$d") $(cat "$tmp/dev$i.args") > "$tmp/ins.out" 2>&1 || problem "$dev: cyc-insert failed: $(tail -2 "$tmp/ins.out")"
  hits=0
  while read -r u; do
    if "$bin/cyc-lookup" $(spans_of "$d") "$u" 2>/dev/null | grep -q "^result *hit"; then hits=$((hits + 1)); fi
  done < "$tmp/dev$i.urls"
  [ "$hits" = "$count" ] || problem "$dev: cyc-lookup finds $hits of $count"
  "$bin/cyclone-d" $(spans_of "$d") --listen "127.0.0.1:$dport" > "$tmp/d.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  url=$(head -1 "$tmp/dev$i.urls")
  curl -s "http://127.0.0.1:$dport/v1/body?url=$(echo "$url" | sed -e 's/:/%3A/g' -e 's|/|%2F|g')" > "$tmp/body1" || true
  kill -TERM "$d_pid"
  wait "$d_pid" || true
  d_pid=
  cmp -s "$tmp/body1" "$tmp/dev$i.b1" || problem "$dev: cyclone-d did not read $url as written"
  ats "$d" "d$i.objs"
  n=$(served "$tmp/d$i.objs.got")
  if [ "$n" = "$count" ]; then echo "$dev: $count objects from cyc-insert: cyc-lookup finds them, cyclone-d reads one, ATS serves all"; else problem "$dev: ATS served $n of $count objects from cyc-insert"; fi
  # An insert cut short before its directory: ATS's recovery at start, on
  # Docs rounded to this sector size, is what cyclone predicts.
  responses cut$i 5
  CYCLONE_INSERT_FAULT=no_directory "$bin/cyc-insert" $(spans_of "$d") $(cat "$tmp/cut$i.args") > /dev/null 2>&1 || problem "$dev: cut short: cyc-insert failed"
  cat "$tmp/dev$i.urls" "$tmp/cut$i.urls" > "$tmp/all"
  predict "$d" "d$i.cut"
  ats "$d" "d$i.cut"
  recovered "d$i.cut"

  # 3. Cleared at start, with the objects on it.
  image "$dev" "$mb" "$tmp/objs.img"
  damage_outside "$d/span0.db"
  sync
  image "$dev" "$mb" "$tmp/dmg.img"
  ats_init_kill "$d" "$tmp/d$i.clr.ts"
  grep -q "clearing cache directory" "$tmp/d$i.clr.ts" "$logdir/diags.log" 2>/dev/null || problem "$dev: ATS did not clear the damaged directory"
  image "$dev" "$mb" "$tmp/t.img"
  case $(diff_bytes "$tmp/t.img" "$tmp/dmg.img") in
    same*) problem "$dev: control: ATS's clear equals the damaged image" ;;
  esac
  restore "$tmp/dmg.img" "$dev"
  "$bin/cyclone-d" $(spans_of "$d") --writable --listen "127.0.0.1:$dport" > "$tmp/c.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "$dev: cyclone-d --writable exited with an error: $(tail -2 "$tmp/c.log")"
  d_pid=
  grep -q "clearing cache directory" "$tmp/c.log" || problem "$dev: cyclone-d did not clear: $(tail -2 "$tmp/c.log")"
  image "$dev" "$mb" "$tmp/c.img"
  case $(diff_bytes "$tmp/t.img" "$tmp/c.img") in
    same*) echo "$dev: cyclone-d --writable clears it as ATS does, byte for byte but create_time" ;;
    *) problem "$dev: cyclone-d's clear differs from ATS's: $(diff_bytes "$tmp/t.img" "$tmp/c.img")" ;;
  esac
  # Three stores into the cleared stripe through cyclone-d, each read back.
  responses new$i 3
  cat "$tmp/dev$i.urls" "$tmp/new$i.urls" > "$tmp/all"
  "$bin/cyclone-d" $(spans_of "$d") --writable --listen "127.0.0.1:$dport" > "$tmp/c2.log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$dport/v1/stripes" && break
    sleep 0.1
  done
  for n in 1 2 3; do
    u=$(sed -n "${n}p" "$tmp/new$i.urls" | sed -e 's/:/%3A/g' -e 's|/|%2F|g')
    code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @"$tmp/new$i.r$n" "http://127.0.0.1:$dport/v1/object?url=$u" || echo 000)
    curl -s -o "$tmp/got$n" "http://127.0.0.1:$dport/v1/body?url=$u" || true
    case $code in 2*) ;; *) problem "$dev: PUT $n: $code" ;; esac
    cmp -s "$tmp/got$n" "$tmp/new$i.b$n" || problem "$dev: store $n not read back as written"
  done
  kill -TERM "$d_pid"
  wait "$d_pid" || problem "$dev: cyclone-d --writable exited with an error: $(tail -2 "$tmp/c2.log")"
  d_pid=
  ats "$d" "d$i.after"
  old=$(grep -F -f "$tmp/dev$i.urls" "$tmp/d$i.after.got" | awk -F'\t' '$2 == 200' | wc -l | tr -d ' ')
  new=$(grep -F -f "$tmp/new$i.urls" "$tmp/d$i.after.got" | awk -F'\t' '$2 == 200' | wc -l | tr -d ' ')
  if [ "$old" = 0 ] && [ "$new" = 3 ]; then echo "$dev: after the clear, ATS serves the 3 objects cyclone-d stored and none from before"; else problem "$dev: after the clear ATS served $old old and $new of 3 new objects"; fi
  rm -f "$tmp"/*.img
done

echo "$problems problems"
