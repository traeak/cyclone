# AGENTS.md

Guidance for coding agents working on cyclone. Read README.md first for what
the project is; PLAN.md records the decisions and the order things were built
in; docs/format.md is the on-disk format with ATS source references.

## Ground rules

- **Offline, and read-only except `cyc-delete`, `cyc-insert`, `cyc-init`
  and `cyclone-d --writable`.** The code may assume no other process uses the
  spans while it runs; do not add re-reading for a cache ATS is running
  on. Only three things write: `dir_edit.zig` writes directory copies, the
  way ATS's own sync writes them, `insert.zig` writes Docs past a
  stripe's `write_pos`, the way ATS's aggregation writes do, wrapping as
  `agg_wrap` does, and `init.zig` writes span headers and cleared
  directories, the way ATS writes them when it clears a span or a
  stripe or changes a layout (`cyc-init`, and `cyclone-d --writable` at
  start: span headers with `--storage`, `layout.zig`, and a stripe ATS
  would clear). Among those Docs, with `--permit-pinning 1`, are
  pinned objects read from ahead of `write_pos` and written again
  (`evacuate.zig`, ATS's `evac_range`), their entries moved or held in
  the lookaside until the object's fragments are all moved. In
  `cyclone-d --writable` a GET can write too: a read
  that finds no first fragment rewrites the vector, as ATS's does
  (`Store.readRewrite`), a read that meets a corrupt head or earliest
  Doc, or a later fragment gone, removes entries as ATS's read does
  (`Store.removeForRead`), and a read following a store under way writes
  the stripe's buffer early, before it is full (`Store.writeBufferFor`);
  `object` reads and reads with `alt` never write.
  Everything else opens spans read-only and must stay that way. A new kind of write needs the same standard: ATS itself
  started on cyclone's output must accept it (see `check-delete.sh`,
  `check-insert.sh`, `check-store.sh`), with a negative control showing the
  check would fail without the change.
- **Locking is for `cyclone-d --writable` only.** There `store.zig` changes
  a stripe's directory while connections read it: readers hold the
  stripe's `Live.lock` while they walk a bucket or read the header
  (`Stripe.readLock`, `headerLocked`; `header()` takes it itself, so never
  call it under the lock), read Docs after, and check the entry again
  after every read (`dir.stillValid`, ATS's check in `handleReadDone`): a
  Doc read without that check may be the writer's new bytes. The writer
  takes the lock only to change the directory (`Writer.flush` moves
  `agg_pos` before writing, as ATS does); one exception: filing an
  evacuated earliest fragment reads its vector under the lock
  (`evacuate.Table.done`, ATS's `evacuateReadHead`). The stripe's
  preservation table (`Live.evac`) is used under the lock too, by the
  writer and by readers: a body read holds its earliest fragment there
  (`BodyReader.open`, `close`; ATS's `begin_read`, `close_read`), which
  finds an earliest fragment in its lookaside as well; the writer reads
  an evacuated Doc without the lock and finds its block again after. Each stripe has its
  own lock (`Owned.lock`) and `Writer`; a streamed store takes the lock
  only to add a fragment or its head, so stores run at once and their
  Docs share a stripe's buffer (`Piece.owner`, `Writer.dropOwned`); one
  store per URL key at a time (`Owned.writing`, changed under both the
  stripe's lock and `Owned.writers_lock`: a read looks for a store of its
  URL to follow under `writers_lock` alone, and takes the stripe's lock
  only to write the buffer holding a fragment it needs,
  `Store.writeBufferFor`). A sync copies the directory under the
  stripe's lock and writes the copy under `Store.sync_lock` (one for all
  stripes), taken after it and never waiting for one. The offline tools take no locks: with no writer, the
  lock is never used.
- **ATS master is the reference.** The source is at `../trafficserver`. When
  porting behaviour, port what ATS actually does, quirks included, and name
  the function and file it comes from in a comment (`SelectFromAlternates` in
  HttpTransactCache.cc, `url_CryptoHash_get_general`, ...). Do not "fix" a
  quirk without saying so in the docs.
- **Verify against ATS, not against your reading of it.** Anything that
  decides a result (keys, layout, decoding, selection, conditionals) is
  checked against ATS's own code (golden data from `tools/ats-*`) and against
  a live ATS (the fixture). New behaviour of that kind needs the same.
- Zig 0.17, std only; no dependencies.

## Commands

```
zig build                              # debug build
zig build -Doptimize=ReleaseFast       # what check.sh and benchmarks use
zig build test                         # unit tests, golden replays included
zig build dev                          # alt-encode, which tools/ats-httpinfo/build.sh runs
zig fmt src                            # before committing
tools/fixture/check.sh                 # 31 checks against the fixtures; needs a build first
ATS_PREFIX=/path/to/ats tools/fixture/check.sh   # checks 13, 14, 16 to 18 and 20 to 31 also start ATS on what cyclone wrote (18 and 20 to 31 need it; 31 a debug build)
ATS_RELEASE=/path/to/release-ats ATS_PREFIX=... tools/fixture/check.sh   # check 30 also runs its wrong-magic cases on a Release ATS (a debug one asserts on them); checks 25 and 31 run again on it (RELEASE=1: no log counts, which a Release ATS does not write; about 10 minutes more)
CYCLONE_DEVICES="/dev/loop0 /dev/loop1" ATS_PREFIX=... tools/fixture/check.sh   # check 29: block devices this user may overwrite (loop devices of 512- and 4096-byte sectors)
tools/fixture/remote-check.sh HOST     # check.sh on another machine over ssh: this working tree synced there, built, run detached against its own ATS builds and fixtures (see the script for what it needs there); --follow HOST picks up a run under way
```

`check.sh` needs `tests/fixtures/basic` (not committed). Making it needs an
installed ATS master:

```
tools/fixture/make-fixture.sh ATS_PREFIX tests/fixtures/basic
tools/fixture/make-fixture.sh ATS_PREFIX tests/fixtures/wrapped wrapped   # checks 15 to 22 and 24 to 31
tools/ats-httpinfo/build.sh ../trafficserver .ats-build tests/fixtures/basic   # alts_golden.txt for check 6
```

Without `alts_golden.txt` check 6 is skipped; without `select.tsv` check 9 is;
without `tests/fixtures/wrapped` checks 15 to 22 and 24 to 31 are; without
`CYCLONE_DEVICES` check 29 is.

## Where things are

| | |
|---|---|
| `src/format/` | pure decoders over byte slices, no I/O: span, stripe, dir, doc, http (alternate vector, header heaps); `marshal.zig` encodes alternates (the inverse of `http.zig`, with ATS's cooked Cache-Control values) |
| `src/alt_spec.zig` | the text form of alternates in `marshal_golden.txt`, shared by the tests and `alt-encode` |
| `src/key.zig`, `src/url.zig` | cache keys; URL → key |
| `src/assign.zig` | the stripe assignment table |
| `src/span.zig`, `src/stripe.zig`, `src/dir.zig`, `src/doc.zig` | reading those structures from a span |
| `src/cache.zig` | spans + table + stripes + probe; shared by tools and service |
| `src/object.zig` | head, alternates, fragment chain, `BodyReader` (with a writer, as ATS's reader: each Doc read whole, the earliest held), ranges |
| `src/select.zig`, `src/conditional.zig` | ATS's alternate selection and conditional requests |
| `src/dir_edit.zig`, `src/delete.zig`, `src/guard.zig`, `src/offline.zig` | changing directories (ATS's insert, remove and sync), deleting objects, the checks before writing and the directory write-back shared by the writing tools |
| `src/insert.zig` | writing objects: ATS's fragment split and Doc keys, aggregation writes at `write_pos`; a new alternate for a cached object (`planStore`, ATS's `updateVector`); new headers after a 304 (`planHeaders`); one alternate deleted (`planAltDelete`); the vector rewritten by a read that finds no first fragment (`planReadRewrite`) |
| `src/evacuate.zig` | ATS's preservation table: pinned objects evacuated ahead of the writes (`evac_range`), the lookaside, with `--permit-pinning 1`; in `cyclone-d`, readers' holds (`begin_read`) and hit evacuation |
| `src/follow.zig` | `cyclone-d --writable`: a read following a store under way (ATS's read while writer); `store.zig` finds the store and waits for it |
| `src/store.zig`, `src/response.zig` | `cyclone-d --writable`: recovery at start, stores (`PUT`), syncs, the stripe locks; saved responses as alternates (shared with `cyc-insert`) |
| `src/yaml.zig`, `src/storage.zig` | storage.yaml read as ATS reads it (`StorageParser`, `Store::read_config`), in the block-style YAML subset its files use; `--storage` in `cli.zig` |
| `src/layout.zig` | ATS's layout at start on spans laid out already (`CacheDisk::open`, then `init.layOut`), shared by `cyc-init --update` and `cyclone-d --writable --storage` |
| `src/init.zig` | creating, changing and clearing a cache, for `cyc-init`: the span header and the volumes laid out on cleared spans or changed on spans ATS keeps (`CacheDisk::open`, `cplist_reconfigure`, `cplist_update`, `create_volume`), directories cleared (`Stripe::_clear_init`, `_init_dir`) |
| `src/recover.zig` | ATS's startup recovery (`handle_recover_from_data`): what it clears; `--recover` applies it in memory |
| `src/report.zig` | the JSON reports, shared by the tools and `cyclone-d` |
| `src/service.zig` | `cyclone-d`'s operations, independent of transport; bodies are a pull `Source` |
| `src/http_server.zig`, `src/bin/cyclone_d.zig` | HTTP/1.1 transport, listeners, shutdown |
| `src/bin/` | the programs; `src/cli.zig` holds the shared options |
| `src/testdata/` | golden data from the ATS harnesses (regenerate, never hand-edit) |
| `tools/ats-keygen`, `tools/ats-httpinfo` | C++ harnesses linked against ATS's real functions; `alt_encode.zig` is the cyclone side of the encoder check |
| `tools/fixture/` | `origin.py`, `make-fixture.sh`, `check.sh`, `check-delete.sh`, `check-insert.sh`, `check-insert-wrapped.sh`, `check-store.sh`, `check-crash.sh`, `check-overwrite.sh`, `check-purge.sh`, `check-alternates.sh`, `check-revalidate.sh`, `check-stripes.sh`, `check-evacuate.sh`, `check-readers.sh`, `check-init.sh`, `check-dirload.sh`, `check-device.sh`, `check-readdrop.sh`, `check-rww.sh` (with `gate_origin.py`, an origin that holds bodies at a gate), `check-rwwhit.sh`, `ats-lib.sh` (their shared ATS helpers), `alts-lib.sh` (what checks 21 and 22 share: their scenarios run as parallel jobs, `JOBS` at a time, each with its own ATS port and runroot), `cut.py` (uploads cut off, stalled, head only or held at a gate, for checks 17 and 23), `remote-check.sh` (check.sh run on another machine), `bench.sh` (read throughput against ATS on the same cache; needs a Release ATS) and `wrapped.py` (which objects a wrapped stripe must still serve) |

## Golden data and the fixture

- `tools/ats-keygen/build.sh ../trafficserver` regenerates
  `src/testdata/key_golden.txt`; `tools/ats-httpinfo/build.sh ../trafficserver`
  regenerates `hdr_layout.txt`, `select_golden.txt` (the selection cases
  and the `cond` blocks for conditionals, from `gen-select-cases.py`) and
  `marshal_golden.txt` (from `gen-marshal-cases.py`), and fails unless ATS
  reads cyclone's encoded alternates exactly as it reads its own. Given the
  fixture as a third argument, it also re-encodes every fixture alternate.
- The harnesses build into `.ats-build/`. **If `../trafficserver` has moved
  (rebase, pull), rerun `build.sh`** before trusting a mismatch: a stale
  object there once produced 15 false conditional mismatches.
- The fixture's ATS install may be older than the checkout. Say which ATS
  revision golden data and fixture came from when it matters.
- New fixture data goes through `make-fixture.sh` (recorded from the live ATS,
  e.g. with `Cache-Control: only-if-cached`) and a check in `check.sh`.
- `check.sh` runs under `/bin/sh` with `set -eu`: no bashisms, and guard
  commands whose failure is expected (`wait $pid || true`). A function
  ending in `[ ... ] && cmd` returns 1 when the test is false and silently
  ends the script; end it with `if ...; fi`.

## Pitfalls

- **Span paths seed stripe assignment.** The fixture was written with absolute
  span paths; passing `tests/fixtures/basic/spans/...` relatively sends every
  lookup to the wrong stripe and everything misses. Use absolute paths (as
  `check.sh` does) or `--seed`.
- Do not use `pkill -f` / `pgrep -f` with a pattern that also appears in your
  own command line: it matches the shell running it. Use the PID from `$!`.
- Unix socket paths are limited to 107 bytes; long scratch directories fail.
- Copying spans elsewhere changes their path, and so their stripe hash: pass
  `--seed ORIGINAL_PATH` to cyclone and `hash_seed` in ATS's storage.yaml,
  as `check-delete.sh` does.
- **The fixture's objects go stale** a day after it was recorded (max-age
  86400). ATS then revalidates them with the origin instead of serving them
  (502 when it is not running, not the 504 of a miss). The checks that start
  ATS set `PROXY_CONFIG_HTTP_CACHE_WHEN_TO_REVALIDATE=3` (never stale).
- `traffic_layout init` copies the install's own logs into a new runroot;
  clear the log directory before grepping it for clearing messages.
- ATS logs `recovery clearing offsets` on every restart; it is not a sign of
  a damaged directory. `clearing cache directory` or `clearing the disk`
  are.
- Files in `/proc` report size 0: read them with `readerStreaming`, not by
  size.
- Zig 0.17 specifics met so far:
  - `std.log` is filtered out in ReleaseFast; the programs print with
    `std.debug.print`.
  - `zig fmt` rewrites `@intFromEnum` to `@backingInt`.
  - `std.http.Server`'s `BodyWriter.end` asserts every content-length byte
    was written, even for HEAD (eliding): write them with `splatByteAll`.
  - `respond` always sends a content-length, so 304 and 204 are written by
    `respondWithoutBody` in `http_server.zig`. `discardBody` is private; set
    `reader.state = .ready` instead.
  - `Io.Uring` (the evented backend) has no listen, accept or socket I/O yet,
    so `cyclone-d` runs on `Io.Threaded`: one OS thread per connection.

## Style

- Match the surrounding code: doc comments on public items, comments that say
  why or which ATS function, little else. Decode with explicit
  little-endian reads, not `extern struct` punning; ATS bit-fields are
  decoded by hand as its `dir_*` macros do.
- Docs (`docs/*.md`, help texts) are plain prose and tables; update them with
  the behaviour, and record finished steps in PLAN.md.
- Commits: an imperative subject line, then a body that says what changed and
  how it was verified. Commit only when asked.
