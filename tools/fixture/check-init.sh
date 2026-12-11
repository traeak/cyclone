#!/bin/sh
# Creating and clearing a cache (check 27): cyc-init against ATS master.
#
# usage: tools/fixture/check-init.sh WRAPPED_FIXTURE ATS_PREFIX
#
# 1. New spans: ATS started on new (zero) files lays them out and clears
#    them; cyc-init on files of the same sizes writes the same bytes, but
#    for each stripe's create_time. Layouts: the fixture's (one volume of
#    100%), no volumes, two volumes, absolute and shared sizes, two spans,
#    and a stripe of several segments; volumes given spans (`spans:`): a
#    span a volume uses whole (by its entry complemented to 100%, or given
#    100%), two such spans, a volume with a percentage and an exclusive
#    span, a span used at 50% (the volume gets nothing), one used with a
#    size in bytes (taken from every span), two volumes sharing a span.
#    Each of those differs from the layout of its volumes without spans:
#    (negative control). One that does not fit: ATS creates
#    no volumes, cyc-init refuses and writes nothing. A span with no
#    usable blocks exclusive to a volume: laid out as ATS lays it out when
#    the volume is under 128 MB; otherwise ATS crashes at start (its grow
#    path, on new spans and on spans laid out already), and cyc-init and
#    cyclone-d --writable --storage refuse, writing nothing.
#    Spans laid out already, storage.yaml then changed (cplist_update):
#    ATS started with the new one changes the layout; cyc-init --update on
#    a copy must write the span headers ATS writes (ATS started on them
#    afterwards leaves them as they are), and after ATS ran on both, the
#    spans must be the same. Cases: a volume deleted; a volume deleted and
#    another created in its space; volumes whose percentages changed (kept
#    as they are); volumes to none and none to volumes; a span added; a
#    span made exclusive to a volume; a span whose size changed. Negative
#    control: --replace with the new storage.yaml (laid out anew) differs
#    in the cases where what ATS keeps matters. cyclone-d --writable
#    --storage started and stopped on another copy must leave the spans as
#    ATS left them, and each must clear the directories ATS logs clearing
#    (Cache::open: the stripes made, and every stripe on a span cleared).
#    Over objects: the wrapped fixture's volume replaced by another in its
#    place, nothing found after any of the three; the new span header
#    alone over the old directory finds them (the control). A storage.yaml
#    written by hand lays out as ATS lays it out. cyc-init and cyclone-d read the storage.yaml ATS starts
#    with (--storage); new spans are also planned from the flags, which
#    must give the same stripes.
# 2. Clearing: `traffic_server -C clear` on a copy of the wrapped fixture,
#    and cyc-init --clear and --replace on two more: the same bytes.
# 3. ATS on what cyc-init wrote, logging no clearing: on the cleared copy,
#    after cyclone predicts its recovery, every recorded object missing (in
#    cyc-lookup too); on a new span, objects fetched through ATS, found by
#    cyc-lookup, and served again by ATS restarted.
# 4. Negative controls: the comparison fails on a byte changed; ATS
#    clears a span with num_blocks wrong and a stripe with its magic wrong.
# 5. Refusals: a span with a header (without --replace), a span another
#    process has open, --dry-run: nothing written.
#
# Ends with "N problems".
set -eu

fix=$(cd "${1:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
prefix=$(cd "${2:?usage: $0 WRAPPED_FIXTURE ATS_PREFIX}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$here/../.." && pwd)/zig-out/bin
proxy_port=18160
d_port=18161
origin_port=18081
origin=http://127.0.0.1:$origin_port
tmp=$(mktemp -d)
ts_pid=
origin_pid=
holder_pid=
d_pid=
problems=0
cleanup() {
  for p in $ts_pid $origin_pid $holder_pid $d_pid; do kill "$p" 2>/dev/null || true; done
  if [ -z "${KEEP:-}" ]; then rm -rf "${tmp:?}"; else echo "kept $tmp"; fi
}
trap cleanup EXIT INT TERM
. "$here/ats-lib.sh"

awk -F'\t' 'NR > 1 { print $1 }' "$fix/manifest.tsv" | sort -u > "$tmp/all"

# same_bytes NAME ATS_FILE CYC_FILE
same_bytes() {
  out=$(diff_bytes "$2" "$3")
  case $out in
    same*) echo "$1: the same bytes as ATS's, but for create_time" ;;
    *) problem "$1: $out" ;;
  esac
}

# run_ats DIR YAML LOG [clear|crash]: ATS on DIR with YAML as storage.yaml,
# stopped once its cache is initialized; with "clear", `-C clear`, which
# exits by itself; with "crash", ATS is expected to die on the way.
rr2=$tmp/rr2
"$prefix/bin/traffic_layout" init --path "$rr2" --copy-style soft --absolute >/dev/null 2>&1 || true
sed -i -e "s|^runtimedir:.*|runtimedir: $rr2/var/run|" -e "s|^logdir:.*|logdir: $rr2/var/log/trafficserver|" \
  -e "s|^cachedir:.*|cachedir: $rr2/var/cache|" "$rr2/runroot.yaml"
mkdir -p "$rr2/var/run" "$rr2/var/cache"
etc2=$(sed -n 's/^sysconfdir: *//p' "$rr2/runroot.yaml")
fetc=$(sed -n 's/^sysconfdir: *//p' "$fix/runroot/runroot.yaml")
sed "s/server_ports: .*/server_ports: \"$proxy_port\"/" "$fetc/records.yaml" > "$etc2/records.yaml"
cp "$fetc/remap.config" "$etc2/remap.config"
run_ats() {
  cp "$2" "$etc2/storage.yaml"
  rm -rf "$rr2/var/log/trafficserver"
  mkdir -p "$rr2/var/log/trafficserver"
  if [ "${4:-}" = clear ]; then
    timeout 120 "$prefix/bin/traffic_server" --run-root="$rr2/runroot.yaml" -C clear > "$3" 2>&1 || problem "traffic_server -C clear failed: $(tail -3 "$3")"
    cat "$rr2/var/log/trafficserver/diags.log" >> "$3" 2>/dev/null || true
    return
  fi
  "$prefix/bin/traffic_server" --run-root="$rr2/runroot.yaml" > "$3" 2>&1 &
  ts_pid=$!
  # Initialized, or given up ("theCache is nullptr": no volume created).
  for _ in $(seq 600); do
    grep -q -e "total_cache_bytes" -e "theCache is nullptr" "$3" && break
    kill -0 $ts_pid 2> /dev/null || break
    sleep 0.05
  done
  if ! grep -q -e "total_cache_bytes" -e "theCache is nullptr" "$3" && [ "${4:-}" != crash ]; then problem "ATS did not initialize its cache: $(tail -3 "$3")"; fi
  kill -TERM $ts_pid 2> /dev/null || true
  { wait $ts_pid; } 2>/dev/null || true
  ts_pid=
  cat "$rr2/var/log/trafficserver/diags.log" >> "$3" 2>/dev/null || true
}

# layout NAME "SIZES" "VOLUMES": the files spanI.db of SIZES in DIR, and
# storage.yaml and cyc-init's arguments for them; VOLUMES as
# ID[=SIZE][@NAME[=SIZE],...], the part after @ the volume's spans:.
layout() { # DIR SIZES VOLUMES
  i=0
  args=
  echo "cache:" > "$1/storage.yaml"
  echo "  spans:" >> "$1/storage.yaml"
  for s in $2; do
    truncate -s "$s" "$1/span$i.db"
    printf '    - name: span%d\n      path: %s/span%d.db\n      size: %s\n' "$i" "$1" "$i" "$s" >> "$1/storage.yaml"
    args="$args --span $1/span$i.db --size $s --name span$i"
    i=$((i + 1))
  done
  if [ -n "$3" ]; then
    echo "  volumes:" >> "$1/storage.yaml"
    for spec in $3; do
      v=${spec%%@*}
      printf '    - id: %s\n' "${v%%=*}" >> "$1/storage.yaml"
      case $v in *=*) printf '      size: %s\n' "${v#*=}" >> "$1/storage.yaml" ;; esac
      args="$args --volume $v"
      case $spec in
        *@*)
          echo "      spans:" >> "$1/storage.yaml"
          for u in $(echo "${spec#*@}" | tr , ' '); do
            printf '        - use: %s\n' "${u%%=*}" >> "$1/storage.yaml"
            case $u in *=*) printf '          size: %s\n' "${u#*=}" >> "$1/storage.yaml" ;; esac
            args="$args --use $u"
          done
          ;;
      esac
    done
  fi
  echo "$args"
}

# 1. New spans.
fresh() { # NAME "SIZES" "VOLUMES" [nocontrol]
  mkdir -p "$tmp/a.$1" "$tmp/c.$1"
  layout "$tmp/a.$1" "$2" "$3" > /dev/null
  run_ats "$tmp/a.$1" "$tmp/a.$1/storage.yaml" "$tmp/a.$1/ts.log"
  args=$(layout "$tmp/c.$1" "$2" "$3")
  # The flags give what storage.yaml gives.
  "$bin/cyc-init" --dry-run $args > "$tmp/c.$1/flags" 2>&1 || true
  "$bin/cyc-init" --dry-run --storage "$tmp/c.$1/storage.yaml" > "$tmp/c.$1/yaml" 2>&1 || true
  if ! cmp -s "$tmp/c.$1/flags" "$tmp/c.$1/yaml"; then problem "$1: cyc-init with --storage plans another layout than with the flags: $(diff "$tmp/c.$1/flags" "$tmp/c.$1/yaml" | head -3)"; fi
  if ! "$bin/cyc-init" --storage "$tmp/c.$1/storage.yaml" > "$tmp/c.$1/out" 2> "$tmp/c.$1/err"; then
    problem "$1: cyc-init failed: $(grep -v 'could not see' "$tmp/c.$1/err")"
    return
  fi
  i=0
  for _ in $2; do
    same_bytes "$1 span$i ($(wc -l < "$tmp/c.$1/out") stripes in all)" "$tmp/a.$1/span$i.db" "$tmp/c.$1/span$i.db"
    i=$((i + 1))
  done
  # Negative control, for volumes given spans: the same volumes without
  # their spans: (no --use) must lay out something else.
  case ${4:-}$3 in
    nocontrol*) ;;
    *@*)
      mkdir -p "$tmp/n.$1"
      args=$(layout "$tmp/n.$1" "$2" "$(for v in $3; do printf '%s ' "${v%%@*}"; done)")
      "$bin/cyc-init" $args > /dev/null 2>&1 || true
      i=0
      differ=0
      for _ in $2; do
        case $(diff_bytes "$tmp/a.$1/span$i.db" "$tmp/n.$1/span$i.db") in
          same*) ;;
          *) differ=$((differ + 1)) ;;
        esac
        i=$((i + 1))
      done
      if [ "$differ" = 0 ]; then problem "$1: control: without spans: the layout is ATS's too; the case shows nothing"; else echo "$1: control: without spans:, $differ span(s) differ from ATS's"; fi
      rm -rf "$tmp/n.$1"
      ;;
  esac
}
fresh one "160M" "1=100%"
fresh novol "600M" ""
fresh twovol "600M" "1=50% 2=50%"
fresh mb "600M" "1=256M 2=50%"
fresh share "1G" "1=20% 2 3"
fresh twospan "300M 500M" "1=30% 2=70%"
fresh segments "3G" ""
fresh excl "300M 500M" "1@span1 2=100%"
fresh excl2 "300M 500M 400M" "1=50% 2@span0=100%,span2=100% 3"
fresh pctexcl "300M 500M" "1=100%@span1 2"
fresh part "600M 300M" "1@span0=50% 2=50%"
fresh bytes "600M 300M" "1@span1=256M 2=50%"
fresh shared "600M 300M" "1@span0 2@span0 3=50%"
# A span with no usable blocks (16 KB: its skip and header), exclusive to
# a volume: fillExclusiveDisks makes no stripe on it. With the volume's
# size under 128 MB, ATS makes the volume nothing and goes on. Without
# spans: it gets nothing either, so that control shows nothing here; the
# cases below, where its size is larger, are theirs.
fresh tinyexcl "600M 16K" "1@span1 2=100%" nocontrol
fresh tinysmall "600M 16K" "1=100M@span1=100% 2=50%" nocontrol

# grow_crash NAME "SIZES" "VOLUMES" ["BEFORE"]: the same with the volume's
# size 128 MB or more (a percentage of the other spans, bytes, or no size
# and its spans: entries coming to that): ATS
# takes the grow path of cplist_reconfigure for a volume with no stripe
# and crashes at start (Debug: its assertion on the volume's largest
# stripe; Release: SIGSEGV). On new spans, or with BEFORE, on spans ATS
# laid out with those volumes first. cyc-init and cyclone-d --writable
# --storage refuse, nothing written.
grow_crash() {
  a=$tmp/g.$1.a
  c=$tmp/g.$1.c
  mkdir -p "$a" "$c"
  if [ -n "${4:-}" ]; then
    layout "$a" "$2" "$4" > /dev/null
    run_ats "$a" "$a/storage.yaml" "$a/ts1.log"
    flag=--update
  else
    layout "$a" "$2" "" > /dev/null
    flag=
  fi
  i=0
  for _ in $2; do
    cp --sparse=always "$a/span$i.db" "$c/span$i.db"
    cp --sparse=always "$a/span$i.db" "$c/span$i.orig"
    i=$((i + 1))
  done
  layout "$a" "$2" "$3" > /dev/null
  run_ats "$a" "$a/storage.yaml" "$a/ts2.log" crash
  layout "$c" "$2" "$3" > /dev/null
  for f in "$c"/span*.db; do truncate -s "$(stat -c %s "${f%.db}.orig")" "$f"; done
  same=yes
  if ! grep -q -e "Segmentation fault" -e "failed assertion .cp->disk_stripes\[sorted_vols" "$a/ts2.log"; then
    problem "$1: ATS did not crash: $(grep -c total_cache_bytes "$a/ts2.log") initializations"
    return
  fi
  if "$bin/cyc-init" $flag --storage "$c/storage.yaml" > /dev/null 2> "$c/err"; then
    problem "$1: cyc-init $flag wrote a layout ATS crashes on"
    return
  fi
  if ! grep -q "ATS master would crash" "$c/err"; then problem "$1: cyc-init $flag failed otherwise: $(tail -2 "$c/err")"; return; fi
  for f in "$c"/span*.db; do cmp -s "$f" "${f%.db}.orig" || same=no; done
  if [ $same = no ]; then problem "$1: cyc-init $flag refused but wrote"; return; fi
  if timeout 30 "$bin/cyclone-d" --storage "$c/storage.yaml" --writable --listen "127.0.0.1:$d_port" > "$c/d.log" 2>&1; then
    problem "$1: cyclone-d --writable --storage started on a layout ATS crashes on"
    return
  fi
  if ! grep -q "ATS master would crash" "$c/d.log"; then problem "$1: cyclone-d --writable --storage failed otherwise: $(tail -2 "$c/d.log")"; return; fi
  for f in "$c"/span*.db; do cmp -s "$f" "${f%.db}.orig" || same=no; done
  if [ $same = no ]; then problem "$1: cyclone-d --writable --storage refused but wrote"; return; fi
  echo "$1: ATS crashes at start ($(grep -o -m1 -e 'Segmentation fault' -e 'failed assertion' "$a/ts2.log")); cyc-init${flag:+ $flag} and cyclone-d --writable --storage refuse: $(grep -o 'ATS master crashes.*' "$c/err" | head -1); nothing written"
  rm -rf "$a" "$c"
}
grow_crash g_pct "600M 16K" "1=50%@span1=100% 2=50%"
grow_crash g_bytes "600M 16K" "1=256M@span1=100% 2=50%"
grow_crash g_spans "600M 16K" "1@span1=100%,span0=256M 2=50%"
grow_crash g_update "600M 16K" "1=50%@span1=100% 2=50%" "2=100%"

# update NAME "SIZES" "VOLUMES" "NEW_SIZES" "NEW_VOLUMES" differ|same: ATS
# lays out the first, then starts with the second; cyc-init --update with
# the second on a copy of the first. The last argument: whether --replace
# with the second must lay out another header than ATS's (the control).
update() {
  a=$tmp/u.$1.a
  c=$tmp/u.$1.c
  r=$tmp/u.$1.r
  d=$tmp/u.$1.d
  mkdir -p "$a" "$c" "$r" "$d"
  layout "$a" "$2" "$3" > /dev/null
  run_ats "$a" "$a/storage.yaml" "$a/ts1.log"
  for f in "$a"/span*.db; do
    cp --sparse=always "$f" "$c/"
    cp --sparse=always "$f" "$r/"
    cp --sparse=always "$f" "$d/"
    head -c 16384 "$f" > "$f.before"
  done
  layout "$a" "$4" "$5" > /dev/null
  run_ats "$a" "$a/storage.yaml" "$a/ts2.log"
  # cyclone-d --writable --storage started and stopped on a copy: the
  # spans as ATS left them.
  layout "$d" "$4" "$5" > /dev/null
  "$bin/cyclone-d" --storage "$d/storage.yaml" --writable --listen "127.0.0.1:$d_port" > "$d/log" 2>&1 &
  d_pid=$!
  for _ in $(seq 100); do
    curl -s -o /dev/null "http://127.0.0.1:$d_port/v1/stripes" && break
    kill -0 "$d_pid" 2> /dev/null || break
    sleep 0.1
  done
  kill -TERM "$d_pid" 2> /dev/null || true
  wait "$d_pid" || problem "$1: cyclone-d --writable --storage exited with an error: $(tail -2 "$d/log")"
  d_pid=
  i=0
  changed=0
  for _ in $4; do
    same_bytes "$1 span$i, cyclone-d --writable --storage ($(grep -c ': new, directory cleared$' "$d/log") new stripe(s))" "$a/span$i.db" "$d/span$i.db"
    head -c 16384 "$a/span$i.db" > "$a/span$i.after"
    if [ ! -f "$a/span$i.db.before" ] || ! cmp -s "$a/span$i.db.before" "$a/span$i.after"; then changed=$((changed + 1)); fi
    i=$((i + 1))
  done
  # Control for cyclone-d: the headers ATS changed, which cyclone-d
  # without --storage would have left.
  echo "$1: control: ATS changed $changed span header(s) of $(echo $4 | wc -w)"
  args=$(layout "$c" "$4" "$5")
  if ! "$bin/cyc-init" --update --storage "$c/storage.yaml" > "$c/out" 2> "$c/err"; then
    problem "$1: cyc-init --update failed: $(grep -v 'could not see' "$c/err")"
    return
  fi
  i=0
  for _ in $4; do
    head -c 16384 "$c/span$i.db" > "$c/span$i.hdr"
    i=$((i + 1))
  done
  # The stripes whose directory ATS cleared (Cache::open: made at this
  # start or on a span cleared) are those cyc-init and cyclone-d cleared.
  sed -n "s|.*clearing cache directory '.*/\(span[0-9]*\)\.db \([0-9]*:[0-9]*\)'.*|\1 \2|p" "$a/ts2.log" | sort > "$a/cleared"
  awk -F'\t' '$4 == "new, cleared" { n = $1; sub(/.*\//, "", n); sub(/\.db$/, "", n); print n, $2 }' "$c/out" | sort > "$c/cleared"
  sed -n 's|^cyclone-d: layout: .*/\(span[0-9]*\)\.db \([0-9]*:[0-9]*\) volume .*: new, directory cleared$|\1 \2|p' "$d/log" | sort > "$d/cleared"
  if ! cmp -s "$a/cleared" "$c/cleared"; then problem "$1: ATS cleared [$(tr '\n' ' ' < "$a/cleared")], cyc-init --update [$(tr '\n' ' ' < "$c/cleared")]"; fi
  if ! cmp -s "$a/cleared" "$d/cleared"; then problem "$1: ATS cleared [$(tr '\n' ' ' < "$a/cleared")], cyclone-d [$(tr '\n' ' ' < "$d/cleared")]"; fi
  run_ats "$c" "$c/storage.yaml" "$c/ts.log"
  if grep -q "clearing the disk" "$c/ts.log"; then problem "$1: ATS cleared a span cyc-init --update wrote"; fi
  if grep -q "clearing cache directory" "$c/ts.log"; then problem "$1: ATS cleared a directory after cyc-init --update: $(grep "clearing cache directory" "$c/ts.log" | head -1)"; fi
  args=$(layout "$r" "$4" "$5")
  "$bin/cyc-init" --replace $args > /dev/null 2>&1 || true
  i=0
  differ=0
  for _ in $4; do
    head -c 16384 "$c/span$i.db" > "$c/span$i.after"
    if ! cmp -s "$c/span$i.hdr" "$c/span$i.after"; then problem "$1 span$i: ATS changed the header cyc-init --update wrote"; fi
    same_bytes "$1 span$i (--update: $(grep -c kept "$c/out") of $(wc -l < "$c/out") stripes kept)" "$a/span$i.db" "$c/span$i.db"
    head -c 16384 "$a/span$i.db" > "$a/span$i.hdr"
    head -c 16384 "$r/span$i.db" > "$r/span$i.hdr"
    if ! cmp -s "$a/span$i.hdr" "$r/span$i.hdr"; then differ=$((differ + 1)); fi
    i=$((i + 1))
  done
  if [ "$6" = differ ] && [ "$differ" = 0 ]; then
    problem "$1: control: --replace lays out ATS's header too; the case shows nothing"
  elif [ "$6" = differ ]; then
    echo "$1: control: --replace differs from ATS in $differ span header(s)"
  fi
  rm -rf "$a" "$c" "$r" "$d"
}
update u_del "600M" "1=50% 2=50%" "600M" "1=50%" differ
update u_new "600M" "1=50% 2=50%" "600M" "1=50% 3=25%" differ
update u_keep "600M" "1=25% 2=75%" "600M" "1=50% 2=50%" differ
update u_novol "600M" "1=100%" "600M" "" same
update u_vol0 "600M" "" "600M" "1=100%" same
update u_span "300M" "1=100%" "300M 300M" "1=50% 2=50%" differ
update u_excl "300M 500M" "1=30% 2=70%" "300M 500M" "1=30% 2@span1" differ
update u_exnew "300M" "1=100%" "300M 500M" "1=100% 2@span1" same

# A span made exclusive to a volume while another has a stripe on it: ATS
# clears it for the one, the other keeps its old record of it, and ATS
# master crashes at start (build_vol_hash_table), after writing the span
# headers. cyc-init --update refuses and writes nothing.
mkdir -p "$tmp/u.crash.a" "$tmp/u.crash.c"
layout "$tmp/u.crash.a" "300M 500M" "1=50% 2=50%" > /dev/null
run_ats "$tmp/u.crash.a" "$tmp/u.crash.a/storage.yaml" "$tmp/u.crash.a/ts1.log"
cp --sparse=always "$tmp/u.crash.a/span0.db" "$tmp/u.crash.a/span1.db" "$tmp/u.crash.c/"
cp --sparse=always "$tmp/u.crash.a/span1.db" "$tmp/u.crash.c/span1.orig"
layout "$tmp/u.crash.a" "300M 500M" "1@span1 2=100%" > /dev/null
run_ats "$tmp/u.crash.a" "$tmp/u.crash.a/storage.yaml" "$tmp/u.crash.a/ts2.log" crash
args=$(layout "$tmp/u.crash.c" "300M 500M" "1@span1 2=100%")
if ! grep -q "Segmentation fault" "$tmp/u.crash.a/ts2.log"; then
  problem "u_crash: ATS did not crash: $(grep -c total_cache_bytes "$tmp/u.crash.a/ts2.log") initializations"
elif "$bin/cyc-init" --update $args > /dev/null 2> "$tmp/u.crash.c/err"; then
  problem "u_crash: cyc-init --update wrote a layout ATS crashes on"
elif ! cmp -s "$tmp/u.crash.c/span1.db" "$tmp/u.crash.c/span1.orig"; then
  problem "u_crash: cyc-init --update refused but wrote"
elif "$bin/cyclone-d" --storage "$tmp/u.crash.c/storage.yaml" --writable --listen "127.0.0.1:$d_port" > "$tmp/u.crash.c/d.log" 2>&1; then
  problem "u_crash: cyclone-d --writable --storage started on a layout ATS crashes on"
elif ! cmp -s "$tmp/u.crash.c/span1.db" "$tmp/u.crash.c/span1.orig"; then
  problem "u_crash: cyclone-d --writable --storage refused but wrote"
else
  echo "u_crash: ATS crashes at start (build_vol_hash_table); cyc-init --update and cyclone-d --writable --storage refuse, nothing written"
fi
rm -rf "$tmp/u.crash.a" "$tmp/u.crash.c"
update u_size "600M" "1=100%" "400M" "1=100%" same
# Two entries, then one: ATS writes the buffer it read, the stale second
# entry past num_diskvol_blks kept (--replace zeroes it, the control).
update u_clear "600M" "1=50% 2=50%" "600M" "" differ
update u_shrink "600M" "1=50% 2=50%" "400M" "1=100%" differ
# A volume made where a deleted one was, its place and size: ATS clears its
# directory all the same (q->new_block), stale and valid as it is.
update u_same "600M" "1=50% 2=50%" "600M" "1=50% 3=50%" same

# A layout that does not fit: ATS creates no volume ("not enough space"),
# cyc-init writes nothing.
mkdir -p "$tmp/a.big" "$tmp/c.big"
layout "$tmp/a.big" "600M" "1=256M 2=100%" > /dev/null
run_ats "$tmp/a.big" "$tmp/a.big/storage.yaml" "$tmp/a.big/ts.log"
grep -q "not enough space to create volume" "$tmp/a.big/ts.log" || problem "big: ATS did not log 'not enough space'"
args=$(layout "$tmp/c.big" "600M" "1=256M 2=100%")
if "$bin/cyc-init" $args > /dev/null 2> "$tmp/c.big/err"; then
  problem "big: cyc-init laid out what ATS cannot"
elif ! cmp -s -n 629145600 "$tmp/c.big/span0.db" /dev/zero; then
  problem "big: cyc-init refused but wrote"
else
  echo "big: refused as ATS creates no volume ($(grep -o 'not enough space[^]]*\]' "$tmp/c.big/err" | head -1)), nothing written"
fi

# 2. Clearing the wrapped fixture.
for n in ats clear replace; do copy "$tmp/x.$n"; done
cat > "$tmp/x.yaml" <<EOF
cache:
  spans:
    - name: span0
      path: $tmp/x.ats/span0.db
      size: 160M
      hash_seed: $fix/spans/span0.db
  volumes:
    - id: 1
      size: 100%
EOF
run_ats "$tmp/x.ats" "$tmp/x.yaml" "$tmp/x.ats.log" clear
grep -q "clearing cache directory" "$tmp/x.ats.log" || problem "-C clear: ATS logged no directory cleared"
"$bin/cyc-init" --clear --span "$tmp/x.clear/span0.db" > /dev/null 2>&1 || problem "cyc-init --clear failed"
"$bin/cyc-init" --replace --span "$tmp/x.replace/span0.db" --volume 1=100% > /dev/null 2>&1 || problem "cyc-init --replace failed"
same_bytes "--clear, against -C clear" "$tmp/x.ats/span0.db" "$tmp/x.clear/span0.db"
same_bytes "--replace, against -C clear" "$tmp/x.ats/span0.db" "$tmp/x.replace/span0.db"

# 2b. A layout change over objects: the wrapped fixture's volume 1 replaced
#     by a volume 2 of the same place and size. ATS clears the stripe made
#     (Cache::open), and so must cyc-init --update and cyclone-d --writable
#     --storage: nothing found after. The control: the new span header alone
#     over the old directory finds the objects again.
for n in ats upd d hdr; do
  copy "$tmp/o.$n"
  printf 'cache:\n  spans:\n    - name: span0\n      path: %s/span0.db\n      size: 160M\n      hash_seed: %s\n  volumes:\n    - id: 2\n      size: 100%%\n' \
    "$tmp/o.$n" "$fix/spans/span0.db" > "$tmp/o.$n/storage.yaml"
done
found() { "$bin/cyc-lookup" --storage "$1/storage.yaml" - < "$tmp/all" 2>/dev/null | awk -F'\t' '$3 == "hit"' | wc -l; }
before=$("$bin/cyc-lookup" $(spans_of "$tmp/o.hdr") - < "$tmp/all" 2>/dev/null | awk -F'\t' '$3 == "hit"' | wc -l)
run_ats "$tmp/o.ats" "$tmp/o.ats/storage.yaml" "$tmp/o.ats/ts.log"
grep -q "clearing cache directory" "$tmp/o.ats/ts.log" || problem "objects: ATS cleared no directory"
"$bin/cyc-init" --update --storage "$tmp/o.upd/storage.yaml" > "$tmp/o.upd/out" 2>&1 || problem "objects: cyc-init --update failed: $(tail -1 "$tmp/o.upd/out")"
"$bin/cyclone-d" --storage "$tmp/o.d/storage.yaml" --writable --listen "127.0.0.1:$d_port" > "$tmp/o.d/log" 2>&1 &
d_pid=$!
for _ in $(seq 100); do
  curl -s -o /dev/null "http://127.0.0.1:$d_port/v1/stripes" && break
  kill -0 "$d_pid" 2> /dev/null || break
  sleep 0.1
done
kill -TERM "$d_pid" 2> /dev/null || true
wait "$d_pid" || problem "objects: cyclone-d --writable --storage exited with an error: $(tail -2 "$tmp/o.d/log")"
d_pid=
# The control: cyc-init --update's span header over the untouched copy.
dd if="$tmp/o.upd/span0.db" of="$tmp/o.hdr/span0.db" bs=8192 count=2 conv=notrunc status=none
n_ats=$(found "$tmp/o.ats")
n_upd=$(found "$tmp/o.upd")
n_d=$(found "$tmp/o.d")
n_hdr=$(found "$tmp/o.hdr")
if [ "$before" = 0 ]; then
  problem "objects: the fixture has no hits to begin with"
elif [ "$n_ats" != 0 ] || [ "$n_upd" != 0 ] || [ "$n_d" != 0 ]; then
  problem "objects: found after the change: ATS $n_ats, cyc-init --update $n_upd, cyclone-d $n_d (of $before)"
elif [ "$n_hdr" = 0 ]; then
  problem "objects: control: the span header alone finds nothing either; the case shows nothing"
else
  echo "objects: $before found before; after ATS, cyc-init --update and cyclone-d --writable --storage, none; the span header alone over the old directory: $n_hdr (control)"
fi
same_bytes "objects, cyc-init --update" "$tmp/o.ats/span0.db" "$tmp/o.upd/span0.db"
same_bytes "objects, cyclone-d --writable --storage" "$tmp/o.ats/span0.db" "$tmp/o.d/span0.db"
rm -rf "$tmp"/o.*

# 2c. A storage.yaml written by hand, with what ATS's parser reads beyond
#     the plain form: comments, quotes, an unknown key, sequences at their
#     key's column, a byte size with junk after it (100Mx), one under 1 MB
#     (no size: the only entry for a span, so the span is the volume's
#     alone), avg_obj_size with a suffix, an octal id (010: volume 8).
#     cyc-init --storage must lay out what ATS lays out.
for n in a c; do
  mkdir -p "$tmp/h.$n"
  truncate -s 600M "$tmp/h.$n/span0.db"
  truncate -s 300M "$tmp/h.$n/span1.db"
  {
    echo '# written by hand'
    echo 'cache:'
    echo '  spans:'
    echo '  - name: "first span"   # quoted'
    echo "    path: '$tmp/h.$n/span0.db'"
    echo '    size: 600M'
    echo '    unknown_key: ignored'
    echo '  - name: second'
    echo "    path: \"$tmp/h.$n/span1.db\""
    echo '  volumes:'
    echo '  - id: 010'
    echo '    size: 134217728'
    echo '    avg_obj_size: 16K'
    echo '  - id: 2'
    echo '    size: 100Mx'
    echo '    spans:'
    echo '    - use: second'
    echo '      size: 512K'
    echo '  - id: 3'
    echo '    size: 30%'
  } > "$tmp/h.$n/storage.yaml"
done
run_ats "$tmp/h.a" "$tmp/h.a/storage.yaml" "$tmp/h.a/ts.log"
if "$bin/cyc-init" --storage "$tmp/h.c/storage.yaml" > "$tmp/h.c/out" 2> "$tmp/h.c/err"; then
  for i in 0 1; do
    same_bytes "hand-written storage.yaml span$i ($(wc -l < "$tmp/h.c/out") stripes; $(awk -F'\t' '{print $3}' "$tmp/h.c/out" | sort -u | tr '\n' ' '))" "$tmp/h.a/span$i.db" "$tmp/h.c/span$i.db"
  done
else
  problem "hand-written storage.yaml: cyc-init failed: $(grep -v 'could not see' "$tmp/h.c/err" | head -2)"
fi
rm -rf "$tmp"/h.*

# 3. ATS on what cyc-init wrote. The cleared copy: nothing found.
"$bin/cyc-lookup" $(spans_of "$tmp/x.clear") - < "$tmp/all" > "$tmp/x.lookup" 2>/dev/null || true
hits=$(awk -F'\t' '$3 != "miss"' "$tmp/x.lookup" | wc -l)
if [ "$hits" != 0 ] || [ ! -s "$tmp/x.lookup" ]; then problem "cleared: cyc-lookup found $hits of $(wc -l < "$tmp/all")"; fi
predict "$tmp/x.clear" cleared
ats "$tmp/x.clear" cleared
: > "$tmp/none"
compare "cleared, ATS" "$tmp/none" "$tmp/cleared.got" || true
# A directory cleared was never synced (sync_serial 0): recovery clears
# nothing and logs nothing; cyclone with --recover serves what ATS served.
case $(cat "$tmp/cleared.pred") in
  *"never synced"*) ;;
  *) problem "cleared: cyclone predicts recovery $(cat "$tmp/cleared.pred")" ;;
esac
[ -s "$tmp/cleared.ts.recovery" ] && problem "cleared: ATS's recovery logged $(cat "$tmp/cleared.ts.recovery")"
out=$(same "$tmp/cleared.rec" "$tmp/cleared.got")
if [ -n "$out" ]; then problem "cleared: cyclone with --recover and ATS differ: $out"; else echo "cleared: never synced, as cyclone predicts: no recovery logged, nothing served by either"; fi

# A new span: objects cached through ATS, found by cyclone, served by ATS
# again after a restart.
python3 -I "$here/origin.py" $origin_port > /dev/null 2>&1 &
origin_pid=$!
for _ in $(seq 100); do
  curl -s -o /dev/null "$origin/" && break
  sleep 0.02
done
mkdir -p "$tmp/n"
truncate -s 160M "$tmp/n/span0.db"
"$bin/cyc-init" --span "$tmp/n/span0.db" --volume 1=100% > /dev/null 2>&1 || problem "cyc-init on a new span failed"
start_ats "$tmp/n" "$tmp/n1.ts"
: > "$tmp/n.want"
for p in /small/1 /small/2 /large/1; do
  curl -s -o "$tmp/body" -H "Host: origin.test" "http://127.0.0.1:$proxy_port$p" || problem "GET $p through ATS failed"
  printf '%s%s\t%s\n' "$origin" "$p" "$(sha256sum < "$tmp/body" | cut -d' ' -f1)" >> "$tmp/n.want"
done
settle
stop_ats "$tmp/n1.ts"
cut -f1 "$tmp/n.want" > "$tmp/n.urls"
found=$("$bin/cyc-lookup" $(spans_of "$tmp/n") - < "$tmp/n.urls" 2>/dev/null | awk -F'\t' '$3 != "miss"' | wc -l)
[ "$found" = 3 ] || problem "new span: cyc-lookup found $found of the 3 objects ATS cached"
cp "$tmp/all" "$tmp/all.keep"
cp "$tmp/n.urls" "$tmp/all"
ats "$tmp/n" n2
cp "$tmp/all.keep" "$tmp/all"
compare "new span, ATS restarted" "$tmp/n.want" "$tmp/n2.got" || true

# 4. Negative controls.
mkdir -p "$tmp/neg"
cp --sparse=always "$tmp/c.one/span0.db" "$tmp/neg/span0.db"
printf '\001' | dd of="$tmp/neg/span0.db" bs=1 seek=$((16384 + 100)) conv=notrunc 2>/dev/null
case $(diff_bytes "$tmp/a.one/span0.db" "$tmp/neg/span0.db") in
  same*) problem "negative control: a byte changed is not seen" ;;
  *) echo "negative control: a byte changed is seen" ;;
esac
neg() { # NAME OFFSET BYTE WANT: cyc-init's new span with a byte changed
  mkdir -p "$tmp/neg.$1"
  cp --sparse=always "$tmp/c.one/span0.db" "$tmp/neg.$1/span0.db"
  printf "$3" | dd of="$tmp/neg.$1/span0.db" bs=1 seek="$2" conv=notrunc 2>/dev/null
  start_ats "$tmp/neg.$1" "$tmp/neg.$1.ts"
  stop_ats "$tmp/neg.$1.ts" cleared
  if cat "$tmp/neg.$1.ts" "$logdir/diags.log" 2>/dev/null | grep -q "$4"; then
    echo "negative control $1: ATS logged '$4'"
  else
    problem "negative control $1: ATS did not log '$4'"
  fi
}
neg num_blocks $((8192 + 24)) '\001' "clearing the disk"
neg stripe_magic 16384 '\000' "clearing cache directory"

# 5. Refusals.
cp --sparse=always "$tmp/n/span0.db" "$tmp/n.before"
if "$bin/cyc-init" --span "$tmp/n/span0.db" --volume 1=100% > /dev/null 2>&1; then
  problem "cyc-init laid out a span with a header without --replace"
fi
sleep 600 < "$tmp/n/span0.db" &
holder_pid=$!
if "$bin/cyc-init" --clear --span "$tmp/n/span0.db" > /dev/null 2> "$tmp/held.err"; then
  problem "cyc-init cleared a span another process has open"
fi
kill $holder_pid 2>/dev/null || true
{ wait $holder_pid; } 2>/dev/null || true
holder_pid=
grep -q "is open in process" "$tmp/held.err" || problem "open span: $(cat "$tmp/held.err")"
"$bin/cyc-init" --clear --span "$tmp/n/span0.db" --dry-run > /dev/null 2>&1 || problem "--dry-run failed"
if cmp -s "$tmp/n/span0.db" "$tmp/n.before"; then
  echo "refused: a span with a header, a span open elsewhere; --dry-run wrote nothing"
else
  problem "a refusal or --dry-run changed the span"
fi

echo "$problems problems"
