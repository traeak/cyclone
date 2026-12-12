#!/bin/sh
# Runs check.sh on another machine: copies this working tree there
# (uncommitted changes included), builds, and runs the suite against the
# ATS builds and fixtures made there, following its output.
#
# usage: tools/fixture/remote-check.sh HOST           sync, build, run, follow
#        tools/fixture/remote-check.sh --follow HOST  follow a run under way (exit 5: none)
#
# HOST is an ssh destination (an alias from ~/.ssh/config). The remote needs,
# under its home: zig on ~/.local/bin, the tree at $CYCLONE_REMOTE_DIR
# (default master/cyclone) with tests/fixtures/{basic,wrapped} made by
# make-fixture.sh there, ATS master at the same revision as $ATS_SRC (default
# ../trafficserver) checked out beside it, installed in
# ~/.cache/cyclone-ats/debug and ~/.cache/cyclone-ats/release. CYCLONE_DEVICES
# and JOBS, when set here, are passed to check.sh there.
#
# The suite runs detached (setsid, nice 10), so a dropped connection leaves it
# running; --follow picks it up again. One run at a time per host: a lock
# (~/.cache/cyclone-remote.lock) is taken before the sync, since copying
# check scripts sh is still reading, or rebuilding zig-out under a running
# suite, would break that run. Exits with check.sh's status; the log is
# copied to ~/.cache/cyclone-remote/HOST.log here and kept at
# ~/.cache/cyclone-remote/suite.log there.
set -eu

follow_only=
if [ "${1:-}" = --follow ]; then
  follow_only=1
  shift
fi
host=${1:?usage: remote-check.sh [--follow] HOST}
dir=${CYCLONE_REMOTE_DIR:-master/cyclone}
top=$(cd "$(dirname "$0")/../.." && pwd)
ats_src=${ATS_SRC:-$top/../trafficserver}
local_log=$HOME/.cache/cyclone-remote/$host.log

# No agent forwarding to a machine others may use, and never a password prompt.
rsh() { ssh -a -o BatchMode=yes "$host" "$@"; }

follow() {
  # tail ends when the run's process does; the status file says how it ended.
  s=0
  rsh sh -s <<'EOF' || s=$?
r=$HOME/.cache/cyclone-remote
[ -f "$r/pid" ] || { echo "remote-check: no run on this host" >&2; exit 5; }
tail -n +1 --pid="$(cat "$r/pid")" -f "$r/suite.log"
EOF
  if [ "$s" = 5 ]; then
    exit 5
  elif [ "$s" != 0 ]; then
    echo "remote-check: lost $host's run; it may go on there: follow it with --follow $host" >&2
    exit 2
  fi
  status=$(rsh 'cat "$HOME/.cache/cyclone-remote/status" 2>/dev/null' || true)
  mkdir -p "$(dirname "$local_log")"
  rsh 'cat "$HOME/.cache/cyclone-remote/suite.log"' > "$local_log" || true
  if [ -z "$status" ]; then
    echo "remote-check: the run ended without a status (killed?); log in $local_log" >&2
    exit 2
  fi
  echo "remote-check: check.sh exited $status on $host; log in $local_log"
  exit "$status"
}

if [ -n "$follow_only" ]; then
  follow
fi

ats_rev=$(git -C "$ats_src" rev-parse HEAD)

# Take the lock. It stays held until the detached run ends; until then a
# failure here gives it back.
rsh sh -s <<'EOF'
r=$HOME/.cache/cyclone-remote
mkdir -p "$r"
if ! mkdir "$r.lock" 2>/dev/null; then
  echo "remote-check: a run holds $r.lock on this host (pid $(cat "$r/pid" 2>/dev/null))." >&2
  echo "  Follow it with --follow; if no suite runs, rmdir the lock." >&2
  exit 3
fi
EOF
locked=1
unlock() {
  if [ -n "$locked" ]; then
    rsh 'rmdir "$HOME/.cache/cyclone-remote.lock"' || true
  fi
}
trap unlock EXIT
trap 'exit 130' INT TERM

# The working tree as it is. Excluded paths survive --delete: the remote's own
# build, fixtures and harness objects stay (never add --delete-excluded).
rsync -az --delete \
  --exclude=/.git/ --exclude=/.zig-cache/ --exclude=/zig-out/ \
  --exclude=/tests/fixtures/ --exclude=/.ats-build/ --exclude=__pycache__/ \
  --exclude=/run.sh \
  -e 'ssh -a -o BatchMode=yes' "$top/" "$host:$dir/"

# Check, build and start the run. The detached shell removes the lock when
# check.sh ends.
# ssh joins its arguments into one command line: quote them for the remote
# shell, or empty ones vanish.
rsh "sh -s -- '$dir' '$ats_rev' '${CYCLONE_DEVICES:-}' '${JOBS:-}'" <<'EOF'
set -eu
dir=$1 ats_rev=$2 devices=$3 jobs=$4
r=$HOME/.cache/cyclone-remote
ats=$HOME/.cache/cyclone-ats
export PATH=$HOME/.local/bin:$PATH
cd "$HOME/$dir"
problem=
for f in basic wrapped; do
  if [ ! -d "tests/fixtures/$f" ]; then
    echo "remote-check: no tests/fixtures/$f; make it there: tools/fixture/make-fixture.sh $ats/debug tests/fixtures/$f $f" >&2
    problem=1
  fi
done
for b in debug release; do
  if [ ! -x "$ats/$b/bin/traffic_server" ]; then
    echo "remote-check: no ATS installed in $ats/$b" >&2
    problem=1
  fi
done
have=$(git -C ../trafficserver rev-parse HEAD 2>/dev/null || echo none)
if [ "$have" != "$ats_rev" ]; then
  echo "remote-check: ATS there is at $have, here at $ats_rev; check it out and rebuild both installs there" >&2
  problem=1
fi
if [ -n "$problem" ]; then
  exit 4
fi
nice -n 10 zig build -Doptimize=ReleaseFast
mkdir -p "$HOME/.cache/cyclone-tmp"
rm -f "$r/status" "$r/pid"
: > "$r/suite.log"
export TMPDIR="$HOME/.cache/cyclone-tmp" ATS_PREFIX="$ats/debug" ATS_RELEASE="$ats/release"
if [ -n "$devices" ]; then export CYCLONE_DEVICES="$devices"; fi
if [ -n "$jobs" ]; then export JOBS="$jobs"; fi
setsid nohup sh -c 'nice -n 10 sh tools/fixture/check.sh; s=$?; echo $s > "$1/status"; rmdir "$1.lock"; exit $s' \
  remote-check "$r" > "$r/suite.log" 2>&1 < /dev/null &
echo $! > "$r/pid"
EOF
locked=
follow
