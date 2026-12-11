# cyclone

Read the Apache Traffic Server disk cache without Traffic Server.

cyclone is a Zig library, a set of command-line tools and a small HTTP service
that understand the on-disk cache of ATS master: spans, stripes, directories,
Docs, the marshalled alternate vector, and whole objects split over many
fragments. It finds an object the way ATS would (cache key, stripe
assignment, directory bucket), chooses an alternate the way ATS would
(`SelectFromAlternates`, Vary), and reads its body, a range of it, or answers
a conditional request, without running Traffic Server.

Everything is **offline**: ATS must not be running on the spans while
cyclone uses them. Everything is also **read-only**, except `cyc-delete`,
which removes objects by changing stripe directories as ATS's own remove
does, `cyc-insert`, which writes objects as ATS's own writer does,
`cyc-init`, which creates or clears a cache as ATS does, and
`cyclone-d --writable`, which stores objects the same way while it serves.

## Status

| | |
|---|---|
| ATS version | master only. Stripes of the versions master reads (21 to 24.3) are accepted; only caches written by master itself have been checked |
| Cache keys | MD5 (the non-FIPS build). SHA-256 keys can be made, but the FIPS `Doc` layout is refused, as nothing has checked it yet |
| Platform | Linux (`cyclone-d` uses `signalfd`); the tools are portable Zig |
| Service | HTTP/1.1 over unix sockets and TCP; no HTTP/2 |

## Building

Needs Zig 0.17.

```
zig build                          # debug build into zig-out/bin
zig build -Doptimize=ReleaseFast   # for real caches and the service
zig build test                     # unit tests, including the ATS golden data
```

| program | |
|---|---|
| `cyc-key` | make a cache key from a cache-key URL |
| `cyc-lookup` | find where a key lives: stripe, bucket, matching directory entries |
| `cyc-doc` | read whole objects, and inspect spans, stripes, directories and single Docs |
| `cyc-delete` | remove objects (writes to the spans) |
| `cyc-insert` | write objects from saved responses (writes to the spans) |
| `cyc-init` | create a cache on new spans, or clear one (writes to the spans) |
| `cyclone-d` | serve lookups, objects and bodies over HTTP/1.1 |

`zig build cyc-key -- ARGS` builds and runs one tool. Each has `--help`.

## Describing the cache

cyclone reads ATS's storage.yaml, or is told the layout instead:

```
--storage FILE                             storage.yaml: spans, hash_seed, volumes
--span PATH [--seed TEXT] [--skip BYTES]   or each span, in storage.yaml order
--avg-obj-size [VOL=]N                     what sized the directories (default 8000)
--volumes N,M,...                          the volumes a host record uses
--hash md5|sha256                          not recorded on disk (default md5)
```

**Span order and naming matter.** ATS assigns keys to stripes with a hash
seeded by each span's name: its storage.yaml `hash_seed`, or else the path
exactly as ATS was configured with it. Give the spans in storage.yaml order,
and when `PATH` is not the string ATS used (a relative path, a different
symlink), pass that string with `--seed`. Otherwise lookups go to the wrong
stripes and every object misses. `--storage` takes all of that from
storage.yaml itself, read as ATS master reads it (`StorageParser`), with the
volumes' `avg_obj_size`; its span paths must be absolute, since ATS resolves
a relative one against its install prefix. Only the YAML form is read, not
the legacy storage.config, and only the block style ATS's own files use
(flow collections, anchors and multi-line scalars are refused).

`--avg-obj-size` must be the value the directories were sized with
(records.yaml `min_average_object_size`, or a volume's `avg_obj_size`). If it
is wrong, `cyc-doc stripe` finds the footer elsewhere and reports the range of
sizes that would fit.

## Using the tools

```
$ cyc-key 'http://example.com/a.js'
$ cyc-key --explain 'http://example.com/a.js?v=1'      # the exact bytes hashed

$ cyc-lookup --span /dev/sdb --span /dev/sdc 'http://example.com/a.js'

$ cyc-doc span   --span /dev/sdb --span /dev/sdc
$ cyc-doc stripe --span /dev/sdb --span /dev/sdc --json
$ cyc-doc dir    --span /dev/sdb --span /dev/sdc --entries --docs

$ cyc-doc object --span /dev/sdb --span /dev/sdc 'http://example.com/a.js'
$ cyc-doc object --span /dev/sdb --span /dev/sdc 'http://example.com/a.js' \
      --select --req-header 'Accept-Encoding: gzip' --body > a.js.gz
$ cyc-doc object --span /dev/sdb --span /dev/sdc KEY --alt 1 --range bytes=0-1023 --body
```

`cyc-doc object` follows the fragment chain as ATS reads it and reports any
fragment that is missing or does not match; `--body` exits 1 if the object is
incomplete. Most commands take `--json`.

The tools read the directory as it is on disk. After an unclean stop, ATS
drops entries on its next start for the space written since the directory
was last saved. With `--recover`, `cyc-doc`, `cyc-lookup` and `cyclone-d`
read as ATS would after starting: they make the same change in memory
without writing the spans. `cyc-doc stripe --recover` prints the range
ATS will clear.

## Deleting objects

```
$ cyc-delete --span /dev/sdb --span /dev/sdc --dry-run 'http://example.com/a.js'
$ cyc-delete --span /dev/sdb --span /dev/sdc - < urls.txt
```

`cyc-delete` removes each object's head entry from its stripe's directory,
as ATS's remove does; the data stays on disk, unreachable, until the cache
overwrites it. Each changed stripe's directory is written to its other copy
with the next sync serial, as ATS's shutdown sync writes it, so the copy in
use stays intact until the new one is complete, and the result is read back
before it reports success.

**Stop ATS first.** `cyc-delete` refuses to write a span another process has
open (it looks through `/proc`; as a non-root user it cannot see other
users' processes). If ATS keeps its directories in shared memory
(`proxy.config.cache.shm.enabled`), remove the `/dev/shm/ats-*` segments
before starting it again, or it will restart from them and the deletions are
lost; `cyc-delete` warns when it sees them.

## Inserting objects

```
$ cyc-insert --span /dev/sdb --span /dev/sdc 'http://example.com/a.js' a.js.http
$ cyc-insert --span /dev/sdb --span /dev/sdc --replace --request-header 'Accept: */*' \
      'http://example.com/a.js' a.js.http 'http://example.com/b.css' b.css.http
```

Each file is a raw HTTP/1.x response (status line, fields, empty line,
body). `cyc-insert` stores it as the cached response to a GET of the URL,
laid out as ATS's writer lays it out: data fragments, the vector Doc, and
their directory entries, written after the stripe's write position, then the
directory to its other copy as `cyc-delete` writes it. Docs reach the device
before any directory points at them. A URL cached already gets a new
alternate, as ATS adds one: replacing the alternate the stored request
selects, or added at the end, the oldest evicted beyond `--max-alts`
(`--replace` removes the cached object first instead). With
`--headers-only`, the file is a response head alone: new headers for the
cached alternate the request selects, as ATS writes them after a
revalidation answered 304 (the body stays; merging the 304 into the cached
response is the caller's). It refuses more than a stripe holds less 20 MB
in one run. Like ATS, it writes over a stripe's oldest objects and wraps
at its end; the objects overwritten are lost, but pinned ones
(cache.config `pin-in-cache`): with `--permit-pinning 1` those are
evacuated ahead of the write as ATS evacuates them, with 0 written over as
ATS's are, and without the option a write that would reach one is
refused. The
same rules apply as for deleting: stop ATS first, and mind shared-memory
directories.

## Creating and clearing a cache

```
$ truncate -s 300M span0.db; truncate -s 500M span1.db
$ cyc-init --span /cache/span0.db --span /cache/span1.db --volume 1=30% --volume 2=70%
$ cyc-init --clear --span /cache/span0.db --span /cache/span1.db
$ cyc-init --update --storage /etc/trafficserver/storage.yaml
```

`cyc-init` lays out new spans as ATS does on first start: the span
headers, the volumes of storage.yaml (`--volume ID[=SIZE]`, in its order;
none for one volume 0) carved out as ATS carves them, and every stripe's
directory empty. A span that has a header already is refused without
`--replace`, which lays it out anew as `traffic_server -C clear` does.
`--clear` keeps the layout and empties every directory: the same as
`-C clear` with storage.yaml unchanged. `--update` changes the layout of
spans laid out already to a storage.yaml that changed, as ATS changes it
when it starts (volumes deleted and created, never resized): the span
headers, and the directories of the stripes made, which ATS clears;
`cyclone-d --writable --storage` does the same when it starts. Each takes the spans and volumes from `--storage`, or from
`--span`, `--size`, `--name`, `--volume` and `--use`. The objects in the content area
are not touched, only no longer reachable. A span may be a file or a block
device, its size and sector size taken as ATS takes them. Volumes may
be given spans (storage.yaml volume `spans:`: `--name` and `--use`), laid
out as ATS lays them out, quirks included (docs/format.md).

## The service

```
cyclone-d --span /dev/sdb --span /dev/sdc --unix /run/cyclone.sock --listen 127.0.0.1:8090
curl --unix-socket /run/cyclone.sock \
     'http://x/v1/body?url=http%3A%2F%2Fexample.com%2Fa.js' -H 'Accept-Encoding: gzip'
```

`cyclone-d` opens the spans once, keeps the stripe directories in memory (10
bytes per directory entry, as ATS does), and answers:

| route | |
|---|---|
| `/v1/key`, `/v1/lookup` | cache keys and directory probes |
| `/v1/object` | the object report, as `cyc-doc object --json` |
| `/v1/body` | the body, with the stored status and header fields; Range, If-Range and conditional requests as ATS answers them from the cache |
| `/v1/stripes`, `/v1/dir` | stripe headers, directory statistics, and a streamed directory scan |

The alternate is chosen from the request's own header fields, so a proxy can
pass its client's Accept-Encoding and the like through. It stops gracefully on
SIGTERM. With `--writable` it also stores objects: `PUT /v1/object?url=U`
with a whole HTTP/1.x response as the body, streamed to the span as it arrives (and `&req-header=NAME:VALUE`
for the stored request's fields), written as `cyc-insert` writes it, readable as soon as the `PUT` returns; `PATCH` with a response head alone writes new headers for a cached alternate (`cyc-insert --headers-only`); `DELETE /v1/object?url=U` (or `/v1/object/KEY`) removes an object as `cyc-delete` does; and the directories written back
every 60 seconds and on SIGTERM. Its reads hold the objects they read
as ATS's do, so that its stores evacuate them ahead of the space they
overwrite (and, with `--hit-evacuate-percent`, keep objects read just
ahead of it); a `GET` of an object still being stored follows the store
as ATS's read while writer does. See [docs/service.md](docs/service.md) for the options, every route,
and its limits.

## How it is checked

cyclone is checked against ATS itself rather than against a reading of its
source:

- **ATS's own code.** Small harnesses link ATS master's real functions and
  write golden data that the unit tests replay. This covers cache keys
  (`tools/ats-keygen`), the layout of the marshalled headers, alternate
  decoding, alternate selection, and conditional requests
  (`tools/ats-httpinfo`). For writing alternates the harness goes further:
  ATS unmarshals what cyclone encoded and must hold exactly what it holds
  after storing the same headers itself.
- **A live ATS.** `tools/fixture/make-fixture.sh` runs ATS master in a sandbox
  in front of a test origin, fills two small spans with known objects
  (several fragments, Vary alternates, ETags), records what ATS logged and
  served, and stops it cleanly. A second fixture has one stripe that has
  wrapped. `tools/fixture/check.sh` then runs 30 checks of
  the tools and `cyclone-d` against that fixture, comparing them with ATS's
  logs and responses and with the bodies the origin sent.
- **ATS reading what cyclone wrote.** For `cyc-delete`, the real ATS is
  started on a copy of the fixture that cyclone changed, and must miss
  exactly the deleted objects and serve everything else unchanged. For
  `cyc-insert`, an object ATS cached is inserted again from the same
  response and must get ATS's own layout; then ATS must serve inserted
  objects byte for byte, before and after a restart, still cache new ones,
  and refuse the inserts that negative controls break on purpose.
- **ATS's startup recovery.** Before each of those ATS starts, cyclone
  predicts what ATS's recovery will clear from the directory; ATS must log
  the same range, and cyclone reading with `--recover` must serve exactly
  what ATS then serves, including runs cut short that clear the whole
  directory.
- **ATS reading what `cyclone-d --writable` stored.** Objects stored over
  HTTP while other clients read, enough to wrap the stripe and force a
  sync, must each read back at once; after a stop, ATS must serve them all
  and exactly the recorded objects that must survive, and none when the
  directories are not written. Killed before a sync, after one, or in
  the middle of writing a directory, ATS and a restarted cyclone-d must
  serve the same, and exactly the stored objects that were synced. A
  read whose space a store overwrites while it reads is cut short, never
  sent the new bytes.

```
tools/fixture/make-fixture.sh ATS_PREFIX tests/fixtures/basic   # an installed ATS master
tools/fixture/make-fixture.sh ATS_PREFIX tests/fixtures/wrapped wrapped
zig build -Doptimize=ReleaseFast && tools/fixture/check.sh
ATS_PREFIX=/path/to/ats tools/fixture/check.sh                  # also runs ATS on cyc-delete's and cyc-insert's output
```

## Documentation

- [docs/format.md](docs/format.md): the on-disk format, byte by byte, with the
  ATS source each part comes from.
- [docs/service.md](docs/service.md): `cyclone-d`.
- [PLAN.md](PLAN.md): decisions, and what has been built in what order.

## Layout of the source

```
src/format/   pure decoders over byte slices: span, stripe, dir, doc, http (alternates)
src/          the library: key, url, assign, cache, stripe, dir, doc, object,
              select, conditional, report, recover (ATS's startup recovery);
              dir_edit, delete, insert, response, guard and offline for the
              tools that write; store (cyclone-d --writable), service and
              http_server
              for cyclone-d
src/bin/      the programs
src/testdata/ golden data written by the ATS harnesses
tools/        ATS harnesses (C++, built against an ATS checkout) and the fixture scripts
```

## License

Apache License 2.0; see [LICENSE](LICENSE). cyclone ports parts of Apache
Traffic Server, whose notice is carried in [NOTICE](NOTICE).
