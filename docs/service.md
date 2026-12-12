# cyclone-d

`cyclone-d` serves lookups and objects from an ATS cache over HTTP/1.1, on
unix domain sockets and TCP. Like the tools, it reads the cache as it is on
disk: nothing else may write the spans while it runs. With `--writable` it
also stores objects (see "Storing objects").

```
cyclone-d --span /dev/sdb --span /dev/sdc --unix /run/cyclone.sock --listen 127.0.0.1:8090
curl --unix-socket /run/cyclone.sock 'http://x/v1/body?url=http%3A%2F%2Forigin.test%2Fa.js' -H 'Accept-Encoding: gzip'
```

It takes the same span options as the tools (`--span`, `--seed`, `--skip`,
`--avg-obj-size`, `--hash`, `--volumes`), plus:

| option | |
|---|---|
| `--unix PATH` | listen on a unix socket (repeatable); a stale socket file is removed first |
| `--listen HOST:PORT` | listen on TCP (repeatable); `[::1]:PORT` for IPv6 |
| `--max-connections N` | connections served at once (default 256); beyond that, accepting waits |
| `--backlog N` | connections the kernel holds waiting to be accepted, per listener (default and limit: `net.core.somaxconn`) |
| `--record NAME=VALUE` | a records.yaml setting alternate selection follows (`normalize_ae`, `ignore_accept_*_mismatch`, `global_user_agent_header`) |
| `--disk-directories` | read directories from the spans for each lookup instead of loading them at startup |
| `--shutdown-timeout S` | on SIGTERM or SIGINT, how long requests in flight may take to finish (default 10) |
| `--access-log` | one line per request on stderr: method, target, status, bytes, time |
| `--storage FILE` | ATS's storage.yaml in place of `--span`: its spans (path, `hash_seed`) and volumes' `avg_obj_size`, read as ATS reads it; with `--writable`, also its volumes, laid out at start (see "Storing objects") |
| `--writable` | store objects (`PUT`), new headers (`PATCH`) and deletes (`DELETE`); see "Storing objects" |
| `--max-put BYTES` | the longest `PUT` body taken; longer gets 413 (default 0: no limit but the stripe's, a store over a lap less 20 MB refused with 409) |
| `--body-timeout S` | a `PUT` body read waiting longer for the client ends the store with 400 (default 30; 0: never) |
| `--permit-pinning 0\|1` | with `--writable`, `proxy.config.cache.permit.pinning` of the ATS that runs on the cache: with 1, pinned objects (cache.config `pin-in-cache`) in the space a store overwrites are evacuated ahead of it, as ATS evacuates them; with 0, written over, as ATS's are; not given, a store that would reach one is refused (409). See docs/format.md, "Evacuating pinned objects" |
| `--hit-evacuate-percent N` | with `--writable`, `proxy.config.cache.hit_evacuate_percent` (default 0): a read of an object whose body starts within N% of the stripe ahead of the write position has the object evacuated ahead of the writes when it ends, as ATS's hit evacuation does |
| `--hit-evacuate-size-limit BYTES` | with `--writable`, `proxy.config.cache.hit_evacuate_size_limit` (default 0: none): larger objects are not hit-evacuated |
| `--read-while-writer 0\|1` | with `--writable`, `proxy.config.cache.enable_read_while_writer` (default 1): a `GET` of an object being stored follows the store (see "Reads while storing"); with 0, it is 404 `busy` |
| `--read-while-writer-retries N` | `proxy.config.cache.read_while_writer.max_retries` (default 10): how many times a read waits for a store's first fragment before it is 404 `busy` |
| `--read-while-writer-delay MS` | `proxy.config.cache.read_while_writer_retry.delay` (default 50): the wait, doubled from the third |
| `--max-alts N` | with `--writable`, `proxy.config.cache.limits.http.max_alts` (default 5): alternates a URL keeps before the oldest is evicted |
| `--alt-rewrite-max-size BYTES` | with `--writable`, `proxy.config.cache.alt_rewrite_max_size` (default 4096) |
| `--sync-interval S` | with `--writable`, write the directories changed every S seconds, as ATS's `proxy.config.cache.dir.sync_frequency` (default 60; 0: only on stopping, or when needed) |
| `--shm-prefix P` | with `--writable`, the ATS shared-memory directories to warn about (default `ats`) |
| `--recover` | read as ATS would after starting on the spans (its startup recovery applied in memory); not with `--writable`, which runs it for real |

All stripes are opened at startup, and their directories (the copy ATS would
use) are read into memory, one task per stripe so stripes on different disks
load at once. That takes 10 bytes per directory entry, the same as ATS
itself: the directory size `cyc-doc stripe` shows, about `cache size /
avg_obj_size × 10` bytes (1.25 GB for 1 TB at the default 8000).

What a request reads from the spans, with directories in memory:

| request | reads |
|---|---|
| lookup | the Doc header of each entry whose tag matches (usually one) |
| object or body, data in the head Doc, the Doc up to 64 KB | that Doc header, then the head fragment in one read |
| body, data in a head Doc larger than 64 KB | that Doc header, then its header (the alternates); the data read as it is sent, 32 KB at a time, each read checked again |
| body of N more fragments | for each, its Doc header when the chain is followed, the header again and the data when it is read |

Without `--writable`, body data on a span is not read into cyclone-d at all:
it goes from the page cache to the socket by `sendfile`, a fragment at a
time (bytes in a head fragment already read are written as they are).
With `--writable` it is read 32 KB at a time and each read checked again,
since a store may overwrite it meanwhile; bytes `sendfile` sent could not
be checked before the client has them. Client connections get
`TCP_NODELAY`, as ATS sets it by default (`proxy.config.net.sock_option_flag_in`).

With `--disk-directories`, each lookup also reads the bucket's entries, 10
bytes at a time (usually two reads).

## Connections

Up to `--max-connections` connections are served at once, each by its own
task. Beyond that, the accept loop serves one more itself, and new
connections wait in the kernel's listen queue, `--backlog` long. When that is
full, a unix socket refuses a connection at once (`EAGAIN` to a non-blocking
client; a blocking one waits), while TCP drops it and the client retries
later. The default is the kernel's limit, `net.core.somaxconn` (4096 on
current Linux); raise that with sysctl for a longer queue.

A unix socket path is at most 107 bytes (`sun_path`).

## Stopping

On SIGTERM or SIGINT, cyclone-d stops accepting connections and shuts the
receiving side of every open one: a connection waiting for its next request
ends at once, and a request being answered is finished (its response says
`connection: close`). Once every connection has ended, or after
`--shutdown-timeout` seconds when the rest are cut off, it removes its unix
socket files and exits 0. A second signal stops it at once.

The signals are read from a `signalfd` (Linux), with SIGTERM and SIGINT
blocked in every thread, so the shutdown runs as ordinary code rather than in
a signal handler.

## Requests

GET or HEAD. KEY is a cache key in hex (as `cyc-key` prints it); U is a
cache-key URL, percent-encoded (`+` is not a space).

| route | answer |
|---|---|
| `/v1/key?url=U` | `{"input", "key"}` |
| `/v1/lookup/KEY`, `/v1/lookup?url=U` | the directory probe, as `cyc-lookup --json` |
| `/v1/object/KEY`, `?url=U` | the object report, as `cyc-doc object --json`; `&alt=N`, `&range=SPEC` |
| `/v1/body/KEY`, `?url=U` | the body; `&alt=N` |
| `/v1/stripes`, `/v1/stripes/S:B` | stripe headers, geometry and the copy in use, as `cyc-doc stripe --json` (an array, or the one stripe); `&stats=1` adds `dir_stats`, as `cyc-doc dir` counts them |
| `/v1/dir`, `/v1/dir/S:B` | directory entries in use, one JSON object per line (`application/x-ndjson`, chunked), as `cyc-doc dir --entries --json` lists them; `&segment=N`, `&docs=1` (read each entry's Doc), `&heads=1`, `&valid=1` |

The JSON reports always answer 200 (a miss is in the report); a bad key or
parameter is 400, an unknown path or a stripe or segment that does not exist
404, a method other than GET or HEAD 405. S:B is a stripe as `/v1/stripes`
lists it: span index and block index, both from 0.

### Directory scans

`/v1/dir` streams: each line is written as the scan reaches its entry, from
the directory in memory (or a segment at a time from the span with
`--disk-directories`), with nothing held per entry, so a scan of a large
cache uses constant memory. Lines carry `span_index` and `block_index`, so a
scan of every stripe can be told apart. With `docs=1` each entry costs one
read of its Doc header, and says which key the entry is filed under.

### Choosing the alternate

Without `alt`, `object` and `body` choose the alternate as ATS would for a GET
with **this request's own header fields** (see "Choosing an alternate" in
`format.md`): a proxy can pass its client's Accept-Encoding, Accept-Language
and so on through. With `alt=N`, that alternate is read.

### Bodies

A body answer has the stored response's status, reason and header fields,
less hop-by-hop fields and Content-Length (set from the body), plus:

| field | |
|---|---|
| `X-Cyclone-Cache` | `hit`; or why there is no body: `miss`, `no-match` (no alternate fits the request; ATS would go to the origin), `no-such-alternate`, `incomplete` (a fragment ATS reads before it answers is missing, the earliest one, or the alternate is one ATS refuses), `busy` (with `--writable`: the object is being stored and has no fragment yet; ATS would go to the origin), `error` |
| `X-Cyclone-Key` | the key |
| `X-Cyclone-Alternate` | the alternate read |
| `X-Cyclone-Dropped` | with `--writable`: the alternates this read dropped from the vector, by the index each had then (see below) |
| `X-Cyclone-Cut` | the body offset where the body stops, a later fragment being missing or corrupt: the connection is closed there, as ATS closes it (see below) |
| `X-Cyclone-Writer` | `following`: the body is read as a store under way writes it (see "Reads while storing") |

With `--writable`, a `body` read that chooses its alternate (no `alt`)
does what ATS's read does when that alternate has lost its first data
fragment (`openReadStartEarliest`; docs/format.md, "A read that finds no
first fragment"): the alternate is dropped from the vector, the rest
written in a new head Doc (or, for the last one, the head entry
removed), and the alternate chosen again from what is left, which may
drop another, also when the request's range is unsatisfiable (ATS opens
the read before it looks at the range). Such a read also removes the
entries ATS's read removes (docs/format.md, "Entries a read removes"): a
head or earliest fragment whose Doc is corrupt, met before the hit, and,
for a GET that reads the body, the earliest fragment's entry when a
later fragment is missing or corrupt, when reading reaches it; each logged as
ATS warns. Nothing is dropped while the URL is being stored (ATS's
`open_write` fails; the read just misses), and `object` reads, and reads
with `alt`, never write.

Without a body to send, the answer is 404 (500 for `error`) with the object
report as JSON, which says what was found.

A `Range` header with one range (`bytes=A-B`, `A-`, `-N`) on a stored 200
gives 206 with `Content-Range`, reading only the fragments that hold it; a
range starting past the end gives 416 with `Content-Range: bytes */SIZE`. A
Range that cannot be served as one range (several ranges, bad syntax) is
ignored and the whole body sent, as RFC 9110 allows. `If-Range` lets the
range through only when it equals the stored strong ETag or Last-Modified.

### Reads while storing

With `--writable`, a `GET` (or `HEAD`) of a URL whose streamed `PUT` is
under way goes as ATS's read while writer does (`openReadFromWriter`,
`openReadChooseWriter` in CacheRead.cc):

- The alternate is chosen among those the store found cached, with the
  store's own where it goes (over the one it replaces, or after the
  others). If the store's is not chosen, the read is an ordinary one, of
  what the directory holds.
- Once the store has added its first data fragment, the read follows it:
  the stored response's status and fields, the length the `PUT`
  announced, and the body read fragment by fragment from the store's
  earliest key (`openReadStartEarliest`, the earliest fragment held as
  any read holds it); a fragment the store has not added yet is waited
  for every 50 ms (`openReadMain`), however long the store takes. A
  fragment the store has added but whose buffer is not written yet is
  written to the span for the read (the buffer written early: a store
  that completes has its Docs at the same offsets; one cut off afterwards
  leaves its Docs written there, where they would have been dropped from
  the buffer, so what follows lies further on): ATS reads it from its aggregation buffer
  (`load_from_aggregation_buffer`), which cyclone never does. The
  conditionals and a range are evaluated on the stored response; a range
  is reached by reading the body from its start, as ATS's range transform
  reads from a writer. If the store is cut off or fails, the body is cut
  short.
- Until then, the read waits `--read-while-writer-retries` times
  (`read_while_writer.max_retries`, 10: 50, 50, then 100 ms, about 0.9 s),
  then answers 404 `busy` (ATS's `ECACHE_DOC_BUSY`, after which ATS goes
  to the origin). A store whose body rides in its head Doc (up to a
  fragment and a quarter, about 1.3 MB) adds no fragment before it ends, so such a read is busy unless the
  store ends within that time; it then reads the object stored. With
  `--read-while-writer 0`, it is busy at once, even with an older object
  cached (ATS's test comes before the alternate is chosen).
- A store that ends while the read waits for its first fragment leaves an
  ordinary read; a later store of the URL is not followed (`writer_done`).
- Hit evacuation (`--hit-evacuate-percent`) for such a read is ATS's,
  quirk included. ATS's read from a writer never sets `first_dir`
  (`Cache::open_read` goes to `Lwriter` before it does), so it is the
  cleared `Dir` every new CacheVC has, and `openReadClose` forces
  anything only while `dir_valid(&first_dir)`, which a cleared `Dir`
  passes in phase 0 and fails in phase 1. So a read following a store,
  marked as any read is (its earliest fragment in the window, the size
  limit against the writer's length), has its earliest fragment
  evacuated ahead of the writes when the stripe is in phase 0 as it
  closes, and nothing in phase 1; never the vector, so the object is lost
  all the same once the writes pass its head. A 304, 412 or 416
  answered from such a read does the same: ATS opens the read (waiting
  for the first fragment, then reading the earliest Doc) before it
  evaluates the conditionals or the range, and closes it unread.
  cyclone-d opens that read only with hit evacuation on (without it,
  opening and closing changes nothing), and answers the 304, 412 or 416
  even when the open fails. (ATS also forces the cleared `Dir` itself, a
  block at offset 0 that `evac_range` never takes: left out.) Checked by
  `tools/fixture/check-rwwhit.sh` (check 31) against a debug ATS master,
  below.
- Not ported: a header update (`PATCH`) or alternate delete
  under way (they are written whole under the stripe's lock, so a read
  never meets one);
  reading the body of a store that ended from its buffers (cyclone files
  the store before it ends). `/v1/object`, lookups and reads with `alt`
  read the directory alone.

Checked by `tools/fixture/check-rww.sh` (check 26) against ATS master on
copies of the wrapped fixture: ATS fetching 3000000-byte objects from an
origin that holds the rest of the body at a gate (`gate_origin.py`), a
second client 1.5 s after the first. After 1500000 bytes, the second
follows the writer and gets the whole body, the origin asked once; after
500000 (no fragment yet), it waits about 0.9 s and goes to the origin; with
the origin cutting the body off, it is cut short after the fragment
written; a range in the written fragment is 206 at once, one across its
end 206 once the second fragment is written; with
`enable_read_while_writer 0`, the origin is asked again at once. For an
object cached already and stale, fetched again: after a fragment, the
second client follows the new writer; before one, or with
`enable_read_while_writer 0`, it goes to the origin. cyclone-d with
uploads held the same way (`cut.py`), and a stored URL stored again,
gives the same, with 404 `busy` (0.9 s, or at once with 0) where ATS goes
to the origin. ATS on cyclone-d's copy serves the six objects stored
whole and not the one cut off, and every recorded object as cyclone
predicts after the recovery; objects stored with a read following them
lie at the same offsets as stored with none. `--read-while-writer 0` is
ATS's own setting, not a control for the early buffer write. Not reached
by a check: conditionals on a store under way other than
If-Modified-Since (304) and If-Match (412), which check 31 sends (with a
range past the end, 416), a read choosing an older
alternate while a store adds another, several reads of one store, a read
waiting at SIGTERM; the window in which a store ends between a read's
lookup and its wait (the read looks once more) is from the source.

Check 31 (`tools/fixture/check-rwwhit.sh`) runs ATS with
`hit_evacuate_percent` 100 on copies of the wrapped fixture: a
3000000-byte object held at a gate, a second GET following the writer,
then 34 objects of 4 MB that lap the 128 MB stripe. With the stripe in
phase 1 (the fixture as it is), ATS marks the read (`cache_hit_evac`) and
evacuates nothing; in phase 0 (13 objects first) it evacuates 3 Docs,
the earliest fragment and those after it, one earliest fragment filed
from the lookaside; the same with the second GET answered 304
(If-Modified-Since), 412 (If-Match) or 416 (a range past the end, the
origin asked once); with no second GET, nothing
(the control). Its object is lost after the lap in each. cyclone-d with
the same stores as PUTs evacuates as many Docs in each case, as many held
by a reader and refiled, and loses the object too. Negative controls by hand: forcing in both phases (phase 1:
3 Docs, ATS 0) and never forcing (phase 0: 0, ATS 3) each fail the
check, and so does leaving out the read for a 304, 412 or 416 (0 Docs,
ATS 3 in each). The entries left for the object after the lap (its Docs
carry its length) are compared too: one in phase 0 and for the 304, 412
and 416 (its last fragment, refiled, at the same offset after ATS's
writes and cyclone-d's), none in phase 1 or with no second GET.

A Release ATS logs none of the lines counted (`DDbg` is compiled out
without `DEBUG`), so with `ATS_RELEASE` checks 25 and 31 also run on it
with `RELEASE=1`, comparing what a Release build shows: the answers,
what is served or lost after the writes, the fragment keys and ATS on
cyclone-d's copy (check 25), and the entries left (check 31). That shows
whether ATS evacuated, not how many Docs.

### Conditional requests

As ATS answers them from the cache (`match_response_to_request_conditionals`,
`build_response_from_cache`), before any range:

| request | answer |
|---|---|
| If-None-Match, when the stored response has an ETag | 304 on a weak match (or `*`), else the response; If-Modified-Since is then not looked at |
| If-Modified-Since | 304 unless Last-Modified (else Date, else the time ATS received the response) is newer |
| If-Match | 412 unless it strongly matches the ETag; a weak or missing ETag matches only `*` |
| If-Unmodified-Since | 412 when Last-Modified is newer, or missing |

A 304 carries a new Date and the stored ETag, Content-Location, Expires,
Cache-Control and Vary (duplicates joined), and no length. A 412 carries a
Date and no body (Content-Length 0), as ATS's (`build_base_response`).
A Range is then honoured only on a stored 200, and only when
`If-Range` is valid: a strong ETag match, or exactly the Last-Modified date
(`validate_ifrange_header_if_any`); otherwise the whole body is sent. As
elsewhere, only the first field of each name counts, and dates parse as
ATS's `mime_parse_date` does. An object whose earliest fragment is not
there gets 404 (`incomplete`) whatever the conditions; one missing only a
later fragment is answered as a hit, 304 and 412 included.

The fragment chain is followed and checked before the header is sent. When
the earliest fragment is missing, or the chain is wrong otherwise, the
answer is 404 (`incomplete`), as ATS, which reads the earliest fragment
before it answers, does not answer from the cache. When only a later
fragment is missing or corrupt, ATS finds it only when its body read
reaches it: it answers as a hit, sends the body up to that fragment and
closes the connection (`openReadReadDone`, `tunnel_handler_cache_read`).
cyclone-d does the same, the offset given in `X-Cyclone-Cut`; a HEAD, a
304, or a range that ends before the fragment is answered whole. The body is
then pulled fragment by fragment into the connection's buffer
(`object.BodyReader`); each fragment's Doc is checked again when reading
reaches it, and if it no longer matches, the connection is closed mid-body.
With `--writable`, each Doc is read whole first, as ATS reads it (see
"Storing objects").

## Storing objects

With `--writable`, cyclone-d owns the spans: it refuses to start while
another process has one open (a second cyclone-d included), and it warns
about ATS shared-memory directories, which ATS would restart from instead.
With `--storage`, it first does what ATS does to the spans at start with
that storage.yaml (docs/format.md, "Spans ATS keeps"): a span whose header
ATS would not accept is cleared, the volumes are changed to storage.yaml's
(deleted, created, never resized), the span headers that changed are
written, and the directories ATS clears when it opens the cache are
cleared: those of the stripes made and of every stripe on a span cleared,
whatever their region held, with a line for each ("cyclone-d: layout:
... new, directory cleared"). It refuses, writing
nothing, where ATS would make no volume, where ATS master crashes, and
where a volume sets `fragment_size` (`cyc-insert` refuses that too: the
writer uses `--target-fragment-size` for every stripe). Without
`--storage`, the layout is what the span headers say.
At startup it runs ATS's startup recovery on every stripe and writes the
recovered directory back, as ATS does before using a stripe (docs/format.md,
"Startup recovery"). A stripe ATS would clear at start is cleared as ATS
clears it (`clear_dir_aio`: copy A written whole, copy B's header block,
no recovery after), with a line "clearing cache directory of stripe ...
(why)": no usable copy (no whole copy, the magic or version wrong, write
positions outside the stripe) or recovery finding no valid directory
(`no_valid_directory`, `read_error`, `stuck`: each a `goto Lclear` in
`handle_recover_from_data`). Checked against ATS: no whole copy, write
positions outside the stripe, and `no_valid_directory`; `read_error` and
`stuck` follow the source only. One exception: a stripe
with a header's magic but no footer where `--avg-obj-size` puts one is
refused, not cleared, since a wrong `--avg-obj-size` is the likelier
cause (ATS knows its own setting and would clear it), unless the stripe
was made at this start (below). A wrong
`--avg-obj-size` can also give the same directory length with fewer
buckets: then every segment would look corrupt and be cleared. So before
writing anything, `cyclone-d --writable`, `cyc-insert` and `cyc-delete`
read the Docs of up to 32 entries ATS would trust whose Doc keys give
the entry's tag, and refuse unless most of those keys also give the
entry's segment and bucket (`dir.geometryConfirmed`; not an ATS check).
A stripe is cleared with the sector size ATS gives it: a device's logical
sector size, or its file system's block size for a file
(docs/format.md; `--force-sector-size` is ATS's
`proxy.config.cache.force_sector_size`).

```
curl -X PUT --data-binary @a.js.http \
  'http://127.0.0.1:8090/v1/object?url=http%3A%2F%2Fexample.com%2Fa.js&req-header=Accept-Encoding%3Agzip'
```

The body is a whole HTTP/1.x response, as `cyc-insert` takes it: status
line, header fields, empty line, body (not chunked). It is stored as the
cached response to a GET of U whose fields, after Host, are the
`req-header` parameters (`NAME:VALUE`, percent-encoded, repeatable), laid
out as ATS's writer lays it out (`cyc-insert` in the README;
docs/format.md, "Writing an object"). A URL cached already gets it as an
alternate, as ATS adds one (docs/format.md, "Adding an alternate to a
cached object"): replacing the alternate those fields select, or added,
alternate 0 evicted beyond `--max-alts`. The answer is 201 with the key,
the stripe, the Docs and bytes written, the new alternate's index and how
many the object has (`alternate`, `alternates`), the alternate it
replaced (`replaced`, or null), whether alternate 0 was evicted, what
became of the old head's body (`resident`: `refiled`, `rewritten` or
null), and whether the stripe was synced first; 400 for a response or URL
it cannot store; 409 for one refused without any change (a pinned object
in the way without `--permit-pinning`, a Doc over 4 MB, more than a lap, a cached head whose vector
does not decode); 503 once a write to the stripe has failed; 405 without
`--writable`. A store is readable as soon as its `PUT` returns.

`PATCH /v1/object` with the same parameters takes a response head alone
(status line, fields, empty line; bytes after it are refused, 400): new
headers for the cached alternate the `req-header` fields select, written
as ATS writes them after a revalidation answered 304 (docs/format.md, "New
headers after a 304"): the body stays where it is, a small one riding in
the old head is copied into the new head, a larger one keeps its entry
under its own key. The head given is the merged one; merging the 304 into
the cached response is the caller's, as it is ATS's transaction's. The
answer is 200 with the same fields as a `PUT`'s; 404 when the URL is not
cached or no alternate is selected; 409 for headers that say the body is
empty (Content-Length 0, or a 204) for an alternate that has one (ATS
would empty it; no check reaches that). An empty response (Content-Length
0) is stored with a `PUT` like any other, as ATS caches it: a head Doc
with no data (docs/format.md, "Empty objects").

```
curl -X DELETE 'http://127.0.0.1:8090/v1/object?url=http%3A%2F%2Fexample.com%2Fa.js'
curl -X DELETE http://127.0.0.1:8090/v1/object/KEY
```

`DELETE /v1/object` removes an object, every alternate, as ATS's
`Cache::remove` does and as `cyc-delete` does offline: the entries of its
head Doc leave the directory, its Docs stay where they are until the
writer passes them. It is a miss as soon as the `DELETE` returns; a read
already under way goes on to its end, as in ATS. The answer is 200 with
the key, the stripe, how many entries were removed and their offsets, and
how many ATS no longer trusts (`stale`, left as they are); 404 when
nothing was cached; 409 for a bucket chain that loops; 503 once a write
to the stripe has failed; 405 without `--writable`. The directory is
marked dirty, so the next sync writes it (every `--sync-interval`
seconds, and on SIGTERM); until then a crash brings the object back, as
in ATS.

```
curl -X DELETE 'http://127.0.0.1:8090/v1/object?url=http%3A%2F%2Fexample.com%2Fa.js&alternate=1&req-header=Accept-Language%3Ade'
```

With `alternate=1` (and `?url=U`), only the alternate that a GET with the
`req-header` fields selects is deleted, as ATS deletes the one it read
when a revalidation's answer may not be cached (docs/format.md, "Deleting
one alternate"): a new head with the rest is written, or, for the last
one, the head entry removed. The answer is 200 with the alternate's old
index, how many are `left`, `head_removed`, `evicted` (alternate 0 too,
at `max_alts`) and what became of a `resident` body; 404 when the URL is
not cached or no alternate is selected; 409 while the URL is being
stored (it is a write, as in ATS). A `DELETE`'s parameters are checked
strictly: one unknown, misspelt or out of place is 400, so a typo never
removes the whole object.

How it writes (`src/store.zig`):

- One store at a time. Its Docs go through the stripe's aggregation buffer
  at `write_pos`, wrapping at the stripe's end as ATS does, and the last
  buffer is written before the `PUT` returns. Directory entries are filed
  only once their buffer is written: unlike ATS, nothing is read from the
  buffer.
- Readers walk a bucket under the stripe's lock and read Docs after. The
  writer takes the lock only to change the directory: before writing a
  buffer it moves `agg_pos` past it (ATS's "set write limit",
  `flush_aggregate_write_buffer`), writes it without the lock, then
  advances `write_pos` and files the buffer's entries.
- Readers check again after every read, as ATS's `handleReadDone` checks
  `dir_valid` once a read is done: the entry, against the header now
  (`dir.stillValid`). A Doc the writer reached in between fails: a head
  read becomes a miss; a body read already answered is cut short and the
  connection closed, so a client never gets other bytes than the object's.
  Unlike ATS, the check also counts laps (`cycle`): the phase bit repeats
  every two, and a slow client can hold a body read that long.
- A body read goes as ATS's does (docs/format.md, "Readers"): the object's
  earliest fragment is read whole before the answer (a miss if the writer
  reached it), and held in the stripe's preservation table until the read
  ends, so the writer evacuates the object's fragments ahead of the space
  it overwrites; each later fragment's entry is looked up again when the
  read gets there, and its Doc read whole and checked before any of it is
  sent. A body read takes a buffer as large as one Doc (about 1 MB with
  the default fragment size, at most 4 MB) for as long as it is sent. A
  slow client's read finishes while stores pass its object; the object
  itself is then lost, as in ATS, unless hit evacuation keeps it
  (`--hit-evacuate-percent`; a read counts if its body was all sent, or
  none was asked for, as ATS counts only reads closed without an error).
  A 304 or 412 answered from the cache opens and closes such a read too
  when hit evacuation is on (ATS's cache read does), so it counts as a
  hit.
- The directory is written to disk (after the Docs are synced, to the copy
  not in use, as ATS's sync does) when something changed since it was last
  written (`dirty`): every `--sync-interval` seconds (with `dirty`
  cleared, as ATS's periodic `CacheSync` writes it), on SIGTERM or SIGINT
  once requests have ended, and before a store would take the space written since the last
  write past a lap less 20 MB, beyond which ATS's recovery could no longer
  account for it. After a crash, recovery drops what was stored since the
  last sync. A periodic sync copies the directory under the stripe's lock
  and writes the copy while stores go on, as ATS's `CacheSync` does
  (those stores are in no directory on disk until the next sync); the
  sync before a lap and the one on stopping are written before anything
  goes on.
- A full directory segment is purged as ATS purges it (every tenth head,
  `freelist_clean`; docs/format.md, "Inserting an entry"); only one with
  no head to purge fails the stripe.
- A write that fails part way leaves its stripe failed: it takes no more
  stores and its directory is not written, so the next start recovers it
  as after a crash.
- Bodies are streamed: the response head is read first (at most 64 KB),
  the store planned and checked (a refusal answers with the body unread),
  then each data fragment is read from the connection into a buffer of
  the store's own (one fragment, 1 MB by default, at most 4 MB) and added
  to the stripe's aggregation buffer (4 MB, one per stripe). A store holds
  one fragment in memory, not the body: an 80 MB store keeps cyclone-d's
  peak memory under 10 MB. A body small enough to ride in the
  head Doc (no data fragments; at most 4 MB) is read whole first. A
  `PATCH` (a head alone) is read whole, at most 64 KB.
- A body that ends early (the client gone, or silent for
  `--body-timeout`) drops that store alone, 400: its Docs still in the
  buffer are written with it but filed under nothing, and if its earliest
  fragment was already filed,
  that entry is removed, as ATS's `openWriteCloseDir` removes it for a
  write closed with an error. Fragments filed after it stay, unreachable,
  as after ATS's aborted write. The stripe goes on.
- Stores run at once, as ATS's writers do. Each stripe has its own lock
  and aggregation buffer; a streamed store takes its stripe's lock only
  to add a fragment (read first into a buffer of its own) and at the end
  to add its head, so its Docs share the buffer with other stores'. A
  slow upload holds up no other store; `--body-timeout` only ends it.
  Directory copies are written one at a time, whatever the stripe. On
  SIGTERM, uploads under way are cut off (their side of the connection
  shut down) and dropped.
- One store per URL at a time: a `PUT` or `PATCH` of a URL being stored
  is 409, as ATS refuses a second writer (`ECACHE_DOC_BUSY`). A `DELETE`
  of it goes through, and the store under way then files no head
  (`dont_update_directory`) and answers 409. A `GET` of it reads from the
  store (below).
- What a store alone must pass (size, a pinned object in the way without
  `--permit-pinning`) is checked before its body is read; each fragment is
  checked again as it is added, against where the stripe is then. A
  pinned object met there drops that store alone (409). With
  `--permit-pinning 1`, pinned objects are evacuated as each Doc is added
  (docs/format.md, "Evacuating pinned objects"); the preservation table is
  the stripe's, from its start, as ATS's is, and readers find an earliest
  fragment waiting in its lookaside, as ATS's do. Filing an evacuated
  earliest fragment reads its vector with the stripe's lock held, so
  readers of that stripe wait for that read. The run since the last
  sync is checked again before each buffer is written, with what
  evacuation added to it (which readers can change while a store goes
  on), and the directory synced first if it would pass a lap less 20 MB. A store whose first fragment other stores
  overwrite before it is done (more than a lap written meanwhile) files
  no head and answers 409, where ATS would file it and fail the reads.
  (Checked by lap, not by position alone: an entry's phase bit repeats
  every two laps.) An old head's resident body is moved, at the end, if
  its entry is still valid by position, as ATS checks it
  (`dir_valid(single_doc_dir)` at close); with laps between a store's
  start and end that check can be fooled, in ATS too.
- From the source only, not reached by a check: a pinned object met
  part way through a streamed store without `--permit-pinning`; a reader
  finding an earliest fragment in the lookaside.
- Readers in other processes are not planned: the
  shared page they would have checked was dropped (PLAN.md, Step 3 D).

Verified by `tools/fixture/check-store.sh` (check 17) against ATS master on
a copy of the wrapped fixture, and on a fresh span ATS made: there,
cyclone-d starts and stops twice without writing (a sync skips a directory
that is not dirty, as ATS's do), stores three objects, starts again on what
it wrote, and ATS serves the three. On the fixture: where recovery would clear the whole directory, the stripe
cleared with the same bytes (but `create_time`) as ATS clears it, ATS then
serving none of the recorded objects, and refused with `--avg-obj-size`
wrong, the span unchanged (check 28 does the same for a stripe with no
usable copy); started and
stopped without storing, ATS
then serves the same 75 objects as on the untouched copy; 40 objects of
3 MB stored four at a time while other clients read every recorded object
three times (each read answered 200 or 404; only statuses are compared) are
each read back, body included, as soon
as their `PUT` returns, one store synced first, and the stores wrapped the
stripe; a second `--writable` cyclone-d is refused; after SIGTERM, cyclone
predicts the range ATS's recovery logs, reads with `--recover` exactly what
ATS serves, and ATS serves all 40 and exactly the 3 recorded objects that
must survive. Negative control: with the directories not written on
shutdown (fault `no_directory`), ATS serves none of five stored.

Overwritten reads are checked by `tools/fixture/check-overwrite.sh` (check
19, no ATS): on a copy of the wrapped fixture, a body read of the recorded
object whose second fragment is nearest ahead of `write_pos` pauses (test
hook `CYCLONE_READ_FAULT=pause:PATH`) after that fragment's entry is looked
up and before its Doc is read, while stores pass it. The read is cut short
with none of the overwritten bytes sent; a fresh GET is then a miss, and
the stores read back as stored. Then the read resumes while a store over
the fragment is held after writing its buffer and before `write_pos`
moves (`CYCLONE_WRITE_PAUSE=PATH`), with the Doc's own check skipped
(`unverified`), so only `agg_pos`, moved first, tells the reader: cut
short again. A read paused before its earliest fragment is read
(`pause@earliest`), before the answer, is a miss with nothing sent.
Negative controls: with the checks after reading skipped
(`unchecked:PATH`), and with `agg_pos` not moved first
(`CYCLONE_INSERT_FAULT=no_write_limit`), the client is sent bytes other
than the object's; for the earliest fragment, answered 200 with them. The same for a body held in its head Doc
and larger than 64 KB, read from the span as it is sent: the fixture has
none, so the check stores one (500000 bytes) and stores a whole lap over
it while its read is paused; cut short, then a miss, and the same
`unchecked` control. The checks before the body are paused the same way
(`CYCLONE_READ_FAULT=KIND@POINT:PATH`) for the recorded object whose head
Doc is nearest ahead of `write_pos`, while stores pass that Doc: a lookup
paused after reading its Doc headers (`probe`) reports the object stale,
not a hit; a GET paused before the head fragment's read (`head`) is a
miss; an object report paused after that read (`head_read`) does not find
it. Negative controls, each check skipped (`unchecked@POINT`): a hit, a
500 (the writer's bytes read as a Doc), and found. Check 17's reads alongside its stores also compare every
200 body with the recorded one, and every read cut short with the
recorded body's first bytes.

Crashes are checked by `tools/fixture/check-crash.sh` (check 18): cyclone-d
killed after ten stores with no sync, after a periodic sync and five more
stores, and inside a sync once the copy's header and entries are written
but not its footer (fault `crash_in_sync`). Each time, cyclone predicts
the range ATS's recovery logs and reads with `--recover` what ATS serves;
ATS serves exactly the stored objects that were synced (none, the first
five, none: the half-written copy is not used); and cyclone-d restarted on
another copy of the crashed span serves exactly what ATS serves. A fourth
case holds a periodic sync after it took its copy (test hook
`CYCLONE_SYNC_PAUSE=PATH`) while five more stores go through, lets it
write, and kills cyclone-d: the five stored before the copy survive and
the five during it do not. A fifth kills it while the sync is still held,
its Docs carrying the raised `sync_serial` past a directory on disk with
the old one: none survives. A sixth syncs before every buffer is written
(`CYCLONE_INSERT_FAULT=sync_before_write`, the sync a store makes before
a lap, made every time) and kills cyclone-d after ten stores: the nine
stored before the last one's first buffer survive. Negative controls: after the first crash,
cyclone reading without `--recover` serves objects ATS's recovery
dropped; with the sync writing the live directory instead of the copy
taken (`CYCLONE_INSERT_FAULT=sync_live_directory`), ATS serves the five
stored during the sync. A crash here ends the process; what the
kernel had not yet written to the device survives it, so power loss is
not covered.

## Design

- `src/service.zig`: the operations, independent of the transport. A
  `Request` (operation, target, alternate, the caller's header fields, range)
  gets a `Response` whose body is bytes or a `BodyReader` to pull from.
- `src/http_server.zig`: HTTP/1.1 on `std.http.Server`, keep-alive, HEAD
  without reading the body.
- `src/report.zig`: the JSON reports, shared with `cyc-doc` and `cyc-lookup`.
- Response bodies are a `service.Source` the transport pulls from: an
  object's `BodyReader`, or the directory scan.
- `src/bin/cyclone_d.zig`: options, listeners, one task per connection
  (`std.Io.Group.concurrent`) up to `--max-connections`.
- `src/store.zig`: storing objects with `--writable`; each stripe's
  directory then lives in a `Stripe.Live`, which readers lock.
- `Stripe.loadDirectory` / `Cache.loadDirectories`: the directories in
  memory; `dir.BucketChain` walks a bucket from memory or from the span.

The `BodyReader` is pulled, not pushed: HTTP/1.1 pulls as fast as the socket
takes it; an HTTP/2 transport would pull as far as a stream's flow-control
window allows, without changing the service.

Verified by `tools/fixture/check.sh` (check 10): every alternate's body and
status, HEAD lengths, ranges with and without If-Range, conditional and
range requests as live ATS answered them (`conditional.tsv`: 304, 412, 206,
416 and their interplay), 416, ignored multiple
ranges, `object` and `lookup` JSON equal to the tools', selection by the
request's own fields as live ATS served it (`select.tsv`), `/v1/stripes`
and `/v1/dir` against `cyc-doc stripe` and `cyc-doc dir --entries --docs`
(with each filter and per segment), errors, and 32
connections reading every large body at once; all over one keep-alive
connection plus the 32. It runs twice: with directories in memory over TCP,
and with `--disk-directories` over a unix socket. Check 12 fills the
connection slots and the listen queue, to see `--backlog` applied.
