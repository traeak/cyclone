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
#    no volumes, cyc-init refuses and writes nothing.
#    Spans laid out already, storage.yaml then changed (cplist_update):
#    ATS started with the new one changes the layout; cyc-init --update on
#    a copy must write the span headers ATS writes (ATS started on them
#    afterwards leaves them as they are), and after ATS ran on both, the
#    spans must be the same. Cases: a volume deleted; a volume deleted and
#    another created in its space; volumes whose percentages changed (kept
#    as they are); volumes to none and none to volumes; a span added; a
#    span made exclusive to a volume; a span whose size changed. Negative
#    control: --replace with the new storage.yaml (laid out anew) differs
#    in the cases where what ATS keeps matters.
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
origin_port=18081
origin=http://127.0.0.1:$origin_port
tmp=$(mktemp -d)
ts_pid=
origin_pid=
holder_pid=
problems=0
cleanup() {
  for p in $ts_pid $origin_pid $holder_pid; do kill "$p" 2>/dev/null || true; done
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
fresh() { # NAME "SIZES" "VOLUMES"
  mkdir -p "$tmp/a.$1" "$tmp/c.$1"
  layout "$tmp/a.$1" "$2" "$3" > /dev/null
  run_ats "$tmp/a.$1" "$tmp/a.$1/storage.yaml" "$tmp/a.$1/ts.log"
  args=$(layout "$tmp/c.$1" "$2" "$3")
  if ! "$bin/cyc-init" $args > "$tmp/c.$1/out" 2> "$tmp/c.$1/err"; then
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
  case $3 in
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

# update NAME "SIZES" "VOLUMES" "NEW_SIZES" "NEW_VOLUMES" differ|same: ATS
# lays out the first, then starts with the second; cyc-init --update with
# the second on a copy of the first. The last argument: whether --replace
# with the second must lay out another header than ATS's (the control).
update() {
  a=$tmp/u.$1.a
  c=$tmp/u.$1.c
  r=$tmp/u.$1.r
  mkdir -p "$a" "$c" "$r"
  layout "$a" "$2" "$3" > /dev/null
  run_ats "$a" "$a/storage.yaml" "$a/ts1.log"
  for f in "$a"/span*.db; do
    cp --sparse=always "$f" "$c/"
    cp --sparse=always "$f" "$r/"
  done
  layout "$a" "$4" "$5" > /dev/null
  run_ats "$a" "$a/storage.yaml" "$a/ts2.log"
  args=$(layout "$c" "$4" "$5")
  if ! "$bin/cyc-init" --update $args > "$c/out" 2> "$c/err"; then
    problem "$1: cyc-init --update failed: $(grep -v 'could not see' "$c/err")"
    return
  fi
  i=0
  for _ in $4; do
    head -c 16384 "$c/span$i.db" > "$c/span$i.hdr"
    i=$((i + 1))
  done
  run_ats "$c" "$c/storage.yaml" "$c/ts.log"
  if grep -q "clearing the disk" "$c/ts.log"; then problem "$1: ATS cleared a span cyc-init --update wrote"; fi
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
  rm -rf "$a" "$c" "$r"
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
else
  echo "u_crash: ATS crashes at start (build_vol_hash_table); cyc-init --update refuses, nothing written"
fi
rm -rf "$tmp/u.crash.a" "$tmp/u.crash.c"
update u_size "600M" "1=100%" "400M" "1=100%" same
# Two entries, then one: ATS writes the buffer it read, the stale second
# entry past num_diskvol_blks kept (--replace zeroes it, the control).
update u_clear "600M" "1=50% 2=50%" "600M" "" differ
update u_shrink "600M" "1=50% 2=50%" "400M" "1=100%" differ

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
