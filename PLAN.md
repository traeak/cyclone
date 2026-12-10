# cyclone — plan

A standalone Zig 0.17 toolkit for reading the Apache Traffic Server (ATS) disk cache,
done in three stages:

1. a library that understands the on-disk format
2. CLI tools built on it: `cyc-key` (makes cache keys), `cyc-doc` (reads whole objects), `cyc-lookup` (key → object)
3. a long-running service that offers the same operations over a unix domain socket or TCP

## Decisions

| Topic | Decision |
|---|---|
| ATS version | **master only** (`../trafficserver`). Accept the cache DB versions that master accepts. No 9.2 support. |
| Hash type | **Default MD5** (128-bit keys, non-FIPS `Doc` layout), because existing cache volumes use MD5. The cache does not record its hash type anywhere on disk (see below), so `--hash md5\|sha256` overrides the default. SHA-256 (FIPS) support is not required now, but key width and `Doc` layout are chosen at runtime from this setting so it can be added without restructuring. |
| Live cache | **Offline only.** ATS is stopped while the tools run, so there are no races and the on-disk directory is authoritative (as of the last sync, which happens at a clean shutdown). |
| Layout | **Given on the command line.** We do not parse `storage.yaml`, `volume.config` or `hosting.config`. |
| Lookup input | **A formed cache key.** `cyc-key` turns a cache-key URL string into the 128-bit key. Lookups take the hex key, or a URL that goes through the same code. |
| `cyc-doc` output | **Whole objects**: the alternate vector, then all fragments of the chosen alternate, reassembled. Single-fragment access stays available as a debug option. |

Everything is **read-only**, except `cyc-delete` (step 14), which writes stripe directories the way ATS's own sync does.

Reference source: `../trafficserver` (`src/iocore/cache`, `include/iocore/cache`, `src/proxy/hdrs/URL.cc`,
`src/proxy/hdrs/HTTP.cc` / `HdrHeap.cc`) and the existing C++ tool `src/traffic_cache_tool` as prior art.

---

## Terminology (as ATS uses it)

| Term | Meaning |
|---|---|
| **Span** | A raw device or file. It starts with a `DiskHeader` (magic `0xABCD1237`) that lists its stripe blocks. |
| **Stripe** | A contiguous region of a span. It holds two header/directory/footer copies (A and B) followed by the **content area**. The content area is the *cyclone buffer*: a circular log written at `write_pos`, with a `phase` bit that flips on every wrap. |
| **Volume** | A logical grouping of stripes. Keys are spread across a volume's stripes through the stripe-assignment hash table. |
| **Directory** | segments × buckets × `DIR_DEPTH`(4) entries of 10 bytes (`Dir`, 5 × u16). Each entry holds offset (40 bits), size/big, a 12-bit tag, phase, head, pinned, and `next` (the chain index). |
| **Doc** | A fragment in the content area. Header magic is `0x5F129B13`, with `len`, `total_len`, `first_key`, `key`, `hlen`, `doc_type`, version, serials, `pinned`, `checksum`. Then `hlen` bytes of marshalled header data, then body data. |
| **Cache key** | A 128-bit `CryptoHash`. Its 32-bit slices select the stripe, the segment/bucket, and the tag. |

### How a whole object is stored

```
URL key ──dir──► first Doc ("vector" Doc, key = first_key = URL key)
                   hlen region = CacheHTTPInfoVector: N alternates, each one
                   HTTPCacheAlt { request hdr, response hdr, m_object_key (earliest key),
                                  object size, frag offset table, ... }
alt.m_object_key ──dir──► earliest Doc (fragment 0 of that alternate's body)
next_CacheKey(k) ──dir──► fragment 1 ──► fragment 2 ...  until total_len is covered
```
A small single-alternate object can carry its body directly in the vector Doc. The earliest key is random (`rand_CacheKey`), so it can only be found by decoding `HTTPCacheAlt`. That makes **HTTPInfo decoding a core requirement, not an optional extra.**

---

## Command-line layout spec

Every tool takes the same layout arguments, which replace parsing ATS config files:

```
--span PATH[:SKIP_BYTES]     (repeatable, in the same order as storage.yaml; ORDER MATTERS for stripe assignment)
--volume N                   (which volume number to look in; default: all/only)
```
- The span's own `DiskHeader` already lists its stripes, with offsets, lengths and volume numbers. So the CLI only needs span paths and their order; stripes are discovered.
- The stripe-assignment table is rebuilt from each stripe's `hash_id`. Upstream seeds that from the span path string plus offset/length, so `--span` must use the **exact path string ATS was configured with**, or provide `--span PATH --as /dev/disk/by-id/...` to override the hash name. (To be confirmed in Phase 0.)
- Later, the same layout can be loaded from a small file of our own (`--layout layout.zon`).

---

## Phase 0 — Format spec and test fixtures

- [ ] `docs/format.md`: byte-exact layouts with endianness, alignment, and the master source line each one came from:
  - `DiskHeader` / `DiskStripeBlock` (span start offset, `STORE_BLOCK_SIZE` = 8192)
  - `StripeHeaderFooter` (magic `0xF1D0F00D`, version, `write_pos`, `agg_pos`, `phase`, `cycle`, serials, `dirty`, `sector_size`, `freelist[]`). Include the rules for choosing A vs B.
  - Stripe geometry: segments/buckets from stripe length and average object size, directory length, where the content area starts.
  - `Dir` bit layout, `dir_offset` → byte offset (`CACHE_BLOCK_SHIFT` = 9), `big`/`size` → approximate length
  - `Doc` header (non-FIPS)
  - Stripe `hash_id` seeding, `build_vol_hash_table`, and key → stripe / segment / bucket / tag
  - `next_CacheKey` / `CacheKey_next_table`
  - Marshalled `CacheHTTPInfoVector` / `HTTPCacheAlt` / `HdrHeap` (offset-swizzled pointers, string heaps)
  - Well-known header string table (`src/proxy/hdrs/HdrToken.cc`). Master's cache DB is version 24.3 (`include/iocore/cache/CacheVersion.h:40`), and 24.3 changed how stored objects refer to this table. Port that handling.
- [ ] **Fixture script**: build master ATS, run it with one or two small file-backed spans (e.g. 2 × 256 MB) and two volumes, and load a known URL set: tiny, multi-fragment (> `target_fragment_size`), multiple alternates (`Vary`), query strings, and a non-default port. Stop ATS cleanly and snapshot the span files and the URL list (`tests/fixtures/`, not committed if large).
- [ ] Golden outputs from `traffic_cache_tool` and from ATS debug tag `url_cachekey` (prints the exact string that gets hashed), used to cross-check `cyc-key`.

## Phase 1 — `cyclone` core library (Zig module)

Pure decoding, separated from I/O so it can be unit-tested on byte slices.

```
src/
  format/      span.zig  stripe.zig  dir.zig  doc.zig  http_info.zig  hdr_heap.zig  version.zig
  key.zig      CacheKey type, hex parse/format, next/prev, URL → key (port of url_CryptoHash_get_general)
  io/          span_reader.zig   (positional reads, aligned buffers, std.Io)
  layout.zig   CLI layout → spans → stripes → volumes; stripe hash table
  lookup.zig   key → stripe → bucket chain → Dir → Doc
  object.zig   vector Doc → alternates → fragment walk → body reader
```

- Decode with explicit little-endian reads (`std.mem.readInt`) instead of `extern struct` punning. The bit-fields in `Dir` and `Doc` are compiler-defined in C++, so decode them by hand, the same way the `dir_*` macros do.
- Validate everything: magic, version, bounds, checksum (when not `DOC_NO_CHECKSUM`), `key` matching what was requested, and `total_len` consistency across fragments.
- I/O goes through `std.Io` (0.17 ships `Threaded` and `Uring` backends).
- Unit tests: hand-built byte vectors plus fixture-driven tests (`zig build test`).

## Phase 2 — CLI tools

All three are executables in `build.zig` sharing the module. They can later merge into one `cyclone <subcommand>`.

### `cyc-key` — make a cache key (kept simple)
```
cyc-key 'http://example.com/path?q=1'            → 32-hex-digit key
cyc-key --ignore-query --generation 3 URL
cyc-key --explain URL                            → shows the canonical string + port bytes that were hashed
```
A port of `url_CryptoHash_get_general`: it lowercases and unescapes scheme and host, unescapes user and password, copies path and query verbatim, then adds the canonical port (u16, little-endian) and an optional generation (i64). The URL parser handles only what a cache-key URL needs.

### `cyc-doc` — read a whole object
```
cyc-doc object   --span cache.db KEY|URL [--alt N | --select [--req-header 'NAME: VALUE']...]
                 [--range SPEC] [--headers | --body > out.bin] [--json]
cyc-doc fragment --span cache.db --at SPAN:OFFSET [--headers | --data] [--json]   # one Doc, by location
```
- Default output: object summary, the list of alternates (request URL, status, content type, size, Vary), and fragment chain health.
- `--headers` prints the stored request/response headers. `--body` streams the reassembled body of the selected alternate.
- `fragment` reads only the Doc at one location (debug mode); `--data` writes its data bytes.
- Supporting debug subcommands: `span` (DiskHeader + stripes), `stripe` (A/B headers, geometry, write_pos/phase), `dir` (walk/dump entries, stats).

### `cyc-lookup` — key → location
```
cyc-lookup --span s0.db --span s1.db [--volume 1] (--key HEX | --url URL)
```
Prints the chosen stripe, segment/bucket, the chain walk (tag matches, phase/offset validity), and the matching Doc locations. It is the locating half of `cyc-doc --key`, exposed for debugging and scripting.

## Phase 3 — Service

A daemon (`cyclone-d`) that opens the spans once, keeps stripe headers and directories in memory, and answers requests.

- **Transport**: unix domain socket and TCP, both through `std.Io.net`.
- **Protocol**: put the operations behind a transport-independent request/response layer (`key`, `lookup`, `object_info`, `object_body` (streamed), `stripe_info`, `dir_scan`), then add transports:
  1. **HTTP/1.1 with keep-alive via `std.http.Server`** first. It is already in std, and `curl --unix-socket` can test it.
  2. **h2c** if benchmarks show that multiplexing per connection matters. Zig std has no HTTP/2, so this means our own framer/HPACK or binding nghttp2.
  3. **A compact length-prefixed binary protocol** for a controlled LAN.
- Offline-only still applies: the daemon assumes nothing else writes the spans.

---

## Still open

- ~~Is the hash type stored on disk?~~ **No.** `CryptoContext::Setting` is fixed at build time (`src/tscore/CryptoHash.cc:33-37`: MD5, or SHA-256 when `TS_ENABLE_FIPS`), and there is no runtime config. Neither `DiskHeader`, `StripeHeaderFooter` nor `Doc` records it, and the stripe version number is the same for both. Hence the default of MD5 plus `--hash`. Optional later: a `--check-hash` sanity probe that reads a few head Docs and checks that `len`/`hlen`/`first_key`↔dir-tag are consistent under the chosen layout (non-FIPS `Doc` header = 72 bytes, FIPS = 104), and warns on a mismatch.
- How exactly is the stripe `hash_id` seeded: which path string, and what to do when it is a device symlink? This decides whether a `--as` override is needed.
- ~~How should `cyc-doc` pick an alternate by default?~~ Index 0 (`--alt N`); `--select` with `--req-header` matches as ATS does.

## Immediate next steps

1. ~~`zig init` skeleton~~ done: module `cyclone` (`src/root.zig`), tools in `src/bin/`, `zig build test`, `zig build cyc-key -- ARGS`.
2. ~~`cyc-key`~~ done: `src/url.zig` ports `url_parse` + `url_CryptoHash_get_general` (and the 9.2 variant). Its output matches keys from ATS master's own code (`tools/ats-keygen`, golden data in `src/testdata/`) for 68 URLs × 4 option sets. SHA-256 output is not yet checked against a FIPS build.
3. `docs/format.md` + decoders for the span header, stripe header and `Dir`, then `cyc-doc span|stripe|dir` against a fixture.
   - ~~Span~~ done: `src/format/span.zig`, `src/span.zig`, `cyc-doc span`, matches ATS's own log for the fixture. Fixture: `tools/fixture/make-fixture.sh ATS_PREFIX tests/fixtures/basic`.
   - ~~Stripe~~ done: `src/format/stripe.zig`, `src/stripe.zig`, `cyc-doc stripe`. Geometry comes from `--avg-obj-size [VOL=]N`. If the footer is not where that puts it, a footer scan reports the matching `avg_obj_size` range (exact value still needed for bucket count).
   - ~~Directory~~ done: `src/format/dir.zig`, `src/dir.zig` (one segment at a time), `cyc-doc dir` (stats, `--entries`, `--segment`). Fixture: all 49 URL keys found at their predicted bucket and tag.
   - ~~Stripe assignment~~ done: `src/assign.zig`. `cyc-lookup` works up to directory candidates (`--volumes`, `--table`, batch via `-`). `tools/fixture/check.sh` compares the tools with ATS's own fixture log: key strings, directory sizes, table, and lookups.
   - ~~`Doc` header~~ done: `src/format/doc.zig` (MD5 and FIPS layouts, checksum), `src/doc.zig` (read, verdict against a key). `cyc-lookup` confirms each tag match against the Doc: hit, stale, collision. `cyc-doc dir --docs` shows each entry's Doc and which key it is filed under. The 5 extra heads in the fixture are the 3 large objects' earliest fragments and the 2 Vary objects' second alternates (check 5 in `check.sh`).
4. ~~Lookup~~ done.
5. ~~HTTPInfo decoding~~ done: `src/format/http.zig` decodes the alternate vector (alternates, both heaps, URL, fields, fragment offset table, both table formats). Layout offsets are checked against ATS's compiled structs (`tools/ats-httpinfo`, `src/testdata/hdr_layout.txt`), and every fixture alternate matches ATS's own `HTTPInfo::unmarshal` (check 6). `cyc-doc fragment --at S:OFFSET [--headers|--data]` shows one Doc. Not verified: the FIPS layout (refused), and pre-24.2 Docs (no sample).
6. ~~Whole objects~~ done: `src/cache.zig` (spans + assignment table + stripes + probe, shared by the tools and later the service), `src/object.zig` (head, alternates, fragment chain, body). `cyc-doc object KEY|URL [--alt N] [--headers | --body] [--json]` reports each fragment and any inconsistency, and `--body` streams the body (exit 1 if incomplete). `cyc-lookup --stripe S:B` finds a data-fragment key in its object's stripe. Check 7 compares every alternate's body with what the origin sent.
7. ~~Alternate selection and range reads~~ done: `src/select.zig` ports `SelectFromAlternates` (quality from Accept, Accept-Charset, Accept-Encoding, Accept-Language; Vary; age tie-break; Accept-Encoding normalization), checked against ATS's own functions on 808 generated cases (`tools/ats-httpinfo/selectq.cc`, `src/testdata/select_golden.txt`) and against what the live ATS served for 29 requests (check 9). `cyc-doc object --select [--req-header ...] [--record NAME=VALUE]`. Range reads (`--range`) seek with the fragment offset table as ATS does and read only the fragments needed (check 8).
8. ~~Service, HTTP/1.1~~ done: `cyclone-d` (`docs/service.md`). `src/service.zig` is the transport-independent layer (key, lookup, object report, body); bodies are pulled from `object.BodyReader`, so an HTTP/2 transport can pull per its flow-control window. `src/http_server.zig` is HTTP/1.1 on `std.http.Server` over unix sockets and TCP, one task per connection. JSON reports moved to `src/report.zig`, shared with the tools. Check 10 runs the daemon on the fixture. Rough numbers (ReleaseFast, warm page cache, unix socket, curl): ~20k small bodies/s on one keep-alive connection, ~110k/s over 8, ~2 GB/s for a 9 MB body.
9. ~~Directories in memory~~ done: `Stripe.loadDirectory`, `Cache.loadDirectories` (one task per stripe), `dir.BucketChain` walks a bucket from memory or the span. `cyclone-d` loads them at startup (`--disk-directories` to not). Reads per request from the spans: lookup 3 → 1, small body 5 → 2 (the head fragment is now read in one call, bounded by the entry's approximate size). End-to-end time on the fixture barely changes (~44 µs per request over curl, page cache warm): the saved reads were page-cache hits; it matters on a cold cache and under load.
10. ~~`stripe_info` and `dir_scan`~~ done: `/v1/stripes[/S:B]` (`&stats=1` for directory statistics) and `/v1/dir[/S:B]`, streamed as JSON lines with constant memory (`&segment`, `&docs`, `&heads`, `&valid`). Response bodies became a general pull `Source`. Stripe and directory-entry reports moved to `src/report.zig`, shared with `cyc-doc`.
11. ~~Graceful shutdown~~ done: SIGTERM/SIGINT (read from a signalfd) stop accepting, end idle keep-alive connections, let responses in flight finish (`connection: close`) for up to `--shutdown-timeout` seconds, remove the unix socket files and exit 0; a second signal stops at once. Check 11.
12. ~~Conditional requests~~ done: `src/conditional.zig` ports ATS's `match_response_to_request_conditionals` and `validate_ifrange_header_if_any` (If-None-Match, If-Modified-Since, If-Match, If-Unmodified-Since, If-Range), checked against ATS's own functions on 400 generated cases (`selectq.cc`, `select_golden.txt`) and against the live ATS for 27 conditional and range requests (`conditional.tsv`, check 10). 304s carry the fields ATS copies and no length; 412 as ATS. The fixture origin now sends ETags for /small/ and /large/.
13. Open: h2c if multiplexing proves to matter (see the transport list above). Evaluated httpx.zig (MIT, Zig 0.17) as an h2 dependency: not suitable as is (its server handles one stream at a time, truncates bodies beyond the flow-control window, takes whole in-memory bodies only), but its HPACK, Huffman and frame code (RFC 7541 vectors tested) and its sans-I/O `Session` are a usable starting point.
14. ~~Delete~~ done: `cyc-delete` removes objects offline as ATS's `Cache::remove` does: `src/dir_edit.zig` ports `Directory::remove` and `delete_entry` (free list, head shuffle) and writes the directory back as `StripeSM::shutdown` does (next `sync_serial`, the other copy; header and entries, sync, then footer), then reads it back. `src/delete.zig` removes every valid head entry whose Doc has the key as `first_key`; fragments keep their entries, as after ATS's remove. `src/guard.zig` refuses to write a span another process has open (`/proc`) and warns about ATS shm directories (`proxy.config.cache.shm.enabled`), which would undo the change. `tools/fixture/check-delete.sh` (check 13): on a copy of the fixture, only directory copies change, and ATS master started on it misses exactly the deleted objects, serves the other 51 recorded responses, clears nothing, and keeps them deleted through its own shutdown sync; a negative control (no deletion) fails it. Next, if wanted: inserting objects (needs marshalling the alternate vector).

---

## Phase 4 — storage backend for a proxy

Goal: cyclone-d as the cache store behind a proxy (likely a modified ATS). Decided 2026-10-13:

| Topic | Decision |
|---|---|
| Who talks to the parent | **The proxy.** It looks up and reads from cyclone-d, decides freshness, revalidates with the parent, then tells cyclone-d to update headers (304) or store a new object (200). cyclone-d stays storage: read, write, update headers, remove, as ATS's cache interface. |
| Format | **ATS's on-disk format**, so ATS can read what cyclone writes and stays a test oracle, and a deployment can go back to stock ATS. |
| Ownership | **One cyclone-d owns a set of spans** while it runs; the proxy's own cache is off. The "offline" assumption of Phases 1–3 ends here for cyclone-d (docs and code comments that rely on it change with step 3). |
| Bodies to the proxy | Decided 2026-12-08. **Read-only span descriptors, not bodies over the socket.** cyclone-d passes each proxy process a read-only descriptor per span once, when it connects (`SCM_RIGHTS`); a lookup returns the headers and the body's byte ranges, and the proxy reads them itself with `pread`. This removes the two extra copies of every body through the kernel, works for any number of proxy processes, and shares the page cache between them. Estimated, not yet measured. |
| Overwritten space | Decided 2026-12-08. **Readers check after reading (for now).** cyclone-d publishes each stripe's write position and lap count in a small shared page the proxies map read-only; a reader notes it, reads, checks again, and treats the read as a miss if the writer reached its range in between. Ports ATS's own in-phase check. Only matters once cyclone-d writes (step 3). Later, to explore: **leases**, where cyclone-d does not overwrite a range while a reader holds it (simpler for readers, but a message per read and leases left behind by a crashed proxy). |

Steps:

1. ~~**Marshal alternates**~~ done: `src/format/marshal.zig` encodes `HTTPCacheAlt` + request/response `HdrHeap`s from decoded headers (`encodeAlternate`, `encodeVector`), with a port of `recompute_cooked_stuff` (`cook`) and targeted Cache-Control headers as an option. The decoder now keeps what the encoder needs to round-trip: `Url.has_query`, `has_fragment`, `path_is_empty`, `Header.has_reason`. Checked against ATS (`tools/ats-httpinfo/build.sh`): ATS unmarshalling cyclone's bytes gives a dump identical to ATS unmarshalling its own for 266 generated cases (`marshalq.cc`, `gen-marshal-cases.py`, `src/testdata/marshal_golden.txt`), and the fixture's 60 alternates re-encode to the same headers. Negative controls (no COOKED flag, no trailing-junk rule, no duplicate chains, no empty-path flag) each fail both the ATS comparison and the unit tests. Not reproduced, by design: the original spacing of parsed fields (`n_v_raw_printable`), and empty slots left by deleted fields (docs/format.md, "Writing alternates"). Brought up to ATS master 5c9ba32006 (December 2026), which since the first golden data changed Cache-Control cooking (#13912: arguments of qualified and unknown directives are skipped; #13913: a malformed element keeps the no-cache, no-store and private it names) and `CalcVariability` (#14263: every Vary line counts, which `src/select.zig` now follows too). The generators gained cases for each (21 Cache-Control values, 5 multi-line Vary cases; 813 selection cases now), and negative controls for each change (argument skip, restrictive directives, unknown leading token, first Vary line only) fail the replay of ATS's output. The fixture predates all three changes, so no live ATS has served them yet.
2. ~~**Write Docs offline**~~ done: `cyc-insert` writes saved responses as ATS's writer would (`src/insert.zig`: ATS's fragment split and keys, Docs, aggregation writes at `write_pos` with the header advanced as `flush_aggregate_write_buffer` does; `Directory::insert` in `src/dir_edit.zig`; the directory written as `cyc-delete` writes it, after the Docs are synced). `--replace` removes a cached object first. Checked by `tools/fixture/check-insert.sh` (check 14) against ATS master (a build of 2026-12-08 in `/tmp/ats-dev`; golden data from 5c9ba32006): objects ATS cached, inserted again from the same responses, get ATS's layout but for the vector's length; ATS serves inserted objects byte for byte (one the largest single-fragment size, one in two aggregation writes) before and after a restart, serves every other recorded response, still caches new ones, serves the cache as it was after an insert cut short before its directory, and does not serve two broken inserts (negative controls: `write_pos` not advanced, Doc `write_serial` too high). Every check that refuses an object runs before anything changes, `--replace` and `--dry-run` included; a refused insert into a wrapped stripe leaves the spans byte-identical. Also found: the fixture's objects are now stale, so checks 13 and 14 run ATS with `when_to_revalidate` 3. Then wrapping: a second fixture whose stripe has wrapped (`make-fixture.sh ... wrapped`: one 128 MB stripe filled 1.6 times) showed that ATS reads an object's head and earliest fragment only past the aggregation window (`dir_agg_valid`); cyclone's reads follow, and agree with ATS on all 132 objects (check 15; negative control: without the rule one object differs). `cyc-insert` now writes over the previous lap and wraps as `agg_wrap` does (phase, cycle, `Directory::cleanup`), with `dir_clean_bucket` and `freelist_clean`'s first half ported; it refuses runs of more than a lap less 20 MB (recovery would clear their start, or the whole stripe) and writing over pinned entries (ATS would evacuate them; offline nothing else is in its preservation table). All removals for `--replace` now happen before any Doc is written. Checked by `check-insert-wrapped.sh` (check 16) against ATS master: which objects must survive is predicted from Doc offsets, the space written, the aggregation window and the range ATS's recovery logs, and ATS serves exactly those, on an untouched copy, after a wrapping insert, and after an insert cut short before its directory; ATS then caches 300 objects into the wrapped directory and serves them after a restart; the directory left holds only stale entries ATS leaves too; a run of 35 objects, a few MB short of the limit, passes as well. A wrap keeping phase and cycle makes ATS fail `doc->magic == DOC_MAGIC` (negative control). The earliest-fragment rule shows only in what ATS did while recording (it removed `/large/28`'s head after failing to read its earliest fragment in the window); the range rule is from the source. Still refused: pinned objects in the way (would need `evac_range`), full segments (ATS purges every tenth head).
3. **Writable cyclone-d**: per-stripe lock, mutable in-memory directory, aggregation buffer, one writer per URL, head Doc last, periodic and shutdown directory sync, a port of ATS's startup recovery; the shared page of write positions (see "Overwritten space"); crash tests. In slices (see "Step 3 design"):
   - A. ~~**Startup recovery**~~ done: `src/recover.zig` ports `handle_recover_from_data` (the walk from `last_write_pos`, the clear range, clearing the whole directory, the next `sync_serial`) and `Directory::clear_range`; `--recover` (`cyc-doc`, `cyc-lookup`, `cyclone-d`) applies it in memory and `cyc-doc stripe --recover` prints it. Checked in `check-insert-wrapped.sh` (check 16) against ATS master: before each ATS start on a copy cyclone changed, cyclone predicted the range ATS then logged, serials included, and its `--recover` reads matched what ATS served, URL by URL: untouched copy (75), after a wrapping insert (57), cut short before the directory (37), and runs cut short that `cyc-insert` refuses (new fault `long_run_no_directory`): 38 objects (5), 39 (the whole directory cleared) and 42 (past the old `write_pos`: the range matches; a debug ATS then aborts on a read into overwritten space, so reads are not compared). Negative control: without `--recover`, reads of the untouched copy differ from ATS's.
   - B. ~~**Writing core**~~ done: `cyclone-d --writable` (`src/store.zig`): at start ATS's recovery on every stripe, the recovered directory written back, stripes refused when recovery would clear them or another process has the span open; `PUT /v1/object?url=U` with a whole response (provisional: the body whole, at most `--max-put`), one store at a time, the old head entries removed, the Docs written through the aggregation buffer with wraps, the last buffer written before the answer, so a store reads back at once; entries filed only for written buffers (ATS also reads its buffer; cyclone does not); readers walk buckets under the stripe's lock (`Stripe.Live`) and read Docs after; a sync before the space since the last one would pass a lap less `run_margin`, and on SIGTERM; a failed write leaves its stripe to recovery. `cyc-insert`'s response parsing moved to `src/response.zig`. Checked by `tools/fixture/check-store.sh` (check 17) against ATS master on the wrapped fixture: started and stopped without stores, ATS serves the same 75; 40 objects of 3 MB stored four at a time while recorded objects were read 396 times (each answered 200 or 404; status only, bodies not compared) each read back at once, one store synced first, the stripe wrapped, a second `--writable` refused; after SIGTERM cyclone predicted ATS's recovery range and its `--recover` reads matched ATS, which served the 40 and exactly the 3 recorded objects that must survive. Negative control: directories not written (fault `no_directory`), ATS serves none of 5 stored. The shared ATS helpers of checks 16 and 17 are in `tools/fixture/ats-lib.sh`. Syncs skip a directory that is not dirty, as both of ATS's do (`dirty` now set by `Directory.insert` and `deleteEntry`, as by ATS's `insert` and `delete_entry`): without that, stopping on a stripe never written left serial 1 with `write_pos == last_write_pos`, which recovery cannot read, so cyclone-d did not start again on its own output (seen on a fresh span ATS made; now part of check 17: started and stopped twice, three stored, started again, ATS serves the three). Also checked: `--writable` refuses a copy whose recovery would clear the whole directory and leaves it byte-identical.
   - C. ~~**Periodic sync and crashes**~~ done: `--sync-interval` (default 60, as `proxy.config.cache.dir.sync_frequency`) writes each directory changed since it was last written, `dirty` cleared as `CacheSync` writes it. Checked by `tools/fixture/check-crash.sh` (check 18) against ATS master on the wrapped fixture: cyclone-d killed after ten stores and no sync, after a periodic sync and five more stores, and inside a sync after the copy's header and entries but before its footer (fault `crash_in_sync`); each time cyclone predicted ATS's recovery range and its `--recover` reads matched ATS (57, 62 and 65 served), ATS served exactly the stored objects synced (none, the first five, none), and cyclone-d restarted on another copy of the crashed span served exactly what ATS served. Negative control: without `--recover`, reads after the first crash differ from ATS's. Not covered: power loss (a killed process leaves the kernel's unwritten pages to be written). Then ~~**directories written outside the store lock**~~: a periodic sync copies the directory under the store lock (`dirty` cleared, serial raised, as `CacheSync` copies it) and writes the copy under its own `sync_lock` while stores go on; the sync before a lap and the shutdown sync still finish first. One copy buffer for all stripes, as ATS has. Checked by two more crash cases: a sync held after taking its copy (`CYCLONE_SYNC_PAUSE`) while five stores go through, then written, then SIGKILL: ATS and a restarted cyclone-d serve the five stored before the copy and not the five during it; and the same killed while the sync is held (Docs with the raised serial past the old directory): recovery as predicted, none survives. Negative control: with the sync writing the live directory (fault `sync_live_directory`), ATS serves the five stored during it.
   - D. Readers against the writer: note, read, check again, in-process first, then the shared page.
     - ~~**In-process**~~ done: `Writer.flush` moves `agg_pos` past a buffer before writing it, under the stripe's lock, and writes it without the lock ("set write limit", `flush_aggregate_write_buffer`); readers check each entry again after every read (`dir.stillValid`, ATS's `dir_valid` in `handleReadDone`): the probe after its Doc headers, `openHead` after the head fragment (else a miss), `BodyReader` after each read (else the connection is closed, the body cut short). Unlike ATS the check counts laps (`cycle`), since the phase bit repeats every two and a slow client can hold a body read that long. Checked by `tools/fixture/check-overwrite.sh` (check 19), on the body path: a body read paused (test hook `CYCLONE_READ_FAULT`) between its header check and its data read while stores pass the fragment is cut short with none of the new bytes sent, then a miss; and resumed while a store over the fragment is held between its write and `advance` (`CYCLONE_WRITE_PAUSE`), cut short too, which only the write limit can tell it. Negative controls: without the check after reading, and without the write limit (fault `no_write_limit`), other bytes are sent. The re-checks in the probe and in `openHead` got tests of their own later (item 9). Check 17's reads alongside stores now compare every 200 body, and every read cut short with the recorded body's first bytes.
     - ~~The shared page~~ dropped (decided 2026-12-09): burrow will not read a cache cyclone-d writes. It gets a disk tier of its own, written in-process, in a format that is not ATS's (full keys, its own metadata, checkpoint plus journal, contiguous bodies), forked into burrow's tree (`../burrow/docs/disk.md`). This ATS-compatible cyclone is frozen as it is.
   - Left open when frozen: ~~ATS's `freelist_clean`~~ and ~~ATS's alternate vector update~~ (both done after, below); ~~tests of their own for the re-checks in the probe and after the head fragment's read~~ (done after, item 9); a buffer shared by concurrent stores; streamed `PUT` bodies.
4. **Write API and proxy side**: span descriptors and byte ranges for reads (see "Bodies to the proxy"), PUT object (streamed), header update after 304, DELETE; an ATS plugin or modified cache layer.

5. ~~**Full directory segments (`freelist_clean`)**~~ done, after the freeze (resumed 2026-12-09 for ATS compatibility): `Directory.insert`, finding the free list empty, cleans the segment and, if that frees nothing, purges every tenth head as `freelist_clean` does, then starts over (`goto Lagain`); `cyc-insert` and `cyclone-d --writable` (whose stores share the writer) report it as ATS warns. Refused still: a full segment with no head (ATS would loop for ever) and a bad free list (ATS reinitializes the segment). After a clean or purge the insert starts over, as ATS's does: an emptied bucket head takes it, or the next pass purges again. Checked by unit tests (which heads, heads only, clean before purge, an emptied head taken, a purge repeated; controls: no purge, and refusing after one pass, which fails the emptied-head case) and by `tools/fixture/check-purge.sh` (check 20) against ATS master (the build of 2026-12-07 in `/tmp/ats-dev`, 11.0.0): on the wrapped fixture's segment filled by `cyc-insert`, ATS's purge, `cyc-insert`'s and `cyclone-d --writable`'s (a `PUT`) leave directory copies identical byte for byte but the new entry (1659 heads each); ATS serves exactly what cyclone kept and caches into its directory after. Filling needed ATS's startup recovery applied between rounds (`cyclone-d --writable`, started and stopped): it clears the entries just past `write_pos` at every start, which would free some. Negative control: a purge shifted by one head differs from ATS's directory.

6. ~~**The alternate vector update (`updateVector`)**~~ done, after the freeze (2026-12-09): a store into a URL cached already (`cyc-insert` without `--replace`, which used to refuse it, and `cyclone-d`'s `PUT`, which used to remove the object) reads the cached vector as `openWriteStartDone` does and adds the new alternate as `CacheVC::updateVector` and `openWriteCloseHeadDone` do: replacing the alternate the stored request selects (ATS's revalidation, `f.update`), or appended with alternate 0 evicted at `max_alts` (5 by default, `--max-alts`); the head Doc rewritten with the whole vector (kept alternates re-encoded), its entry overwritten in place (`Directory::overwrite`, ported); an old resident body's entry moved to its own key (`move_resident_alt`) or the body copied into the new head (`rewrite_resident_alt`, under `alt_rewrite_max_size`). `PUT` takes the stored request's fields as `req-header` parameters; `cyc-insert` gains `--response-time` (ATS's two times differ for a slow body). The stored request's Accept-Encoding is now normalized as ATS normalizes the client's (`normalize_ae`), for new objects too: ATS stores the normalized request (the fixture's `/vary/1`), and an unnormalized one could never be selected (case 8). Checked by unit tests (`overwrite`; each branch of the planner) and by `tools/fixture/check-alternates.sh` (check 21) against ATS master (the 2026-12-07 build in `/tmp/ats-dev`): eight cases where cyclone's object equals ATS's, offsets and every directory entry included, and the directory copy in use is ATS's byte for byte, ATS serves exactly the kept alternates from cyclone's copy with the origin stopped, caches a third into it and serves all after a restart, and serves a `PUT`'s copy too. Negative controls: no moved entry (ATS then fails that alternate), and the wrong `max_alts`. Found on the way: `stop_ats` (ats-lib.sh) sets `bad`, which had silently emptied the check's own result. Not ported: 304 header-only updates and alternate deletes. The test origin gains `/alts/N` (Vary: Accept-Language, the language picking the body size).

7. ~~**Reads at 64 connections**~~ done (2026-12-09): `tools/fixture/bench.sh` (cyclone-d against a Release ATS on the same cache) showed cyclone-d's 256 KB reads falling from 98k requests a second at 16 connections to 27k at 64. Measured (user-space `perf`, `perf stat`, `strace -c`): the same instructions, cache misses and syscalls per request, but 7 times the cycles; no `mmap` per request. The cause was the working set: each connection held the whole head Doc (the 256 KB body) in its arena and copied it again into a 64 KB body buffer, about 350 KB a connection, past the 32 MB L3 at 64. Now `openHead` reads a head Doc over 64 KB without its data (whole when the checksum is on, which covers it), and `BodyReader` reads that data from the span into the body buffer, checked again after each read as data fragments are; the body buffer is 32 KB. 256 KB reads: 103k a second at 16 connections, 112k at 32, 82k at 64, 39k at 128 (from 98k, 85k, 27k, 19k); a 16 KB buffer stays flat to 128 but loses 30% at 16. Check 19 gains a head Doc read overwritten by a lap of stores, with its `unchecked` control; with every head read whole it reports the check shows nothing.

8. ~~**Large bodies by `sendfile`**~~ done (2026-12-09): profiling 4 MB reads against ATS showed both about 95% kernel time, two copies a byte (page cache to process, process to socket), and ATS's RAM cache making no difference. Without `--writable` cyclone-d now sends span data by `sendfile` (`BodyReader.next` says where the bytes are; `sendExtents` in http_server.zig), so it never enters the process; with `--writable` the 32 KB reads, each checked again, stay. Client connections get `TCP_NODELAY` (ATS's default): a 16 KB output buffer had stalled 4 MB responses at 26 a second. Verified by check.sh (21 checks, ATS master), and negatively: the `sendfile` offset off by one fails check 10's bodies and ranges. bench.sh, cyclone-d against Release ATS: 4 MB at 1, 16, 64 connections 1.8k, 10.2k, 9.9k requests a second (ATS 1.1k, 2.4k, 1.3k), 0.14 to 0.23 CPU seconds per 1000 (ATS 0.79 to 8.1); 256 KB 26k, 159k, 179k (ATS 12k, 21k, 71k). On loopback, where the client's copy is the only one left.

9. ~~**Tests for the re-checks before the body**~~ done (2026-12-09): `CYCLONE_READ_FAULT` takes a point (`KIND@POINT:PATH`: `body`, `probe`, `head`, `head_read`; the hook moved to `cache.zig`) and pauses only a read that finds the pause file, so lookups made while picking a target pass. Check 19 pauses, for the recorded object whose head Doc is nearest ahead of `write_pos`, while stores pass that Doc: a lookup after its Doc headers are read (stale, not a hit), a GET before the head fragment's read (a miss), an object report after it (not found). Negative controls, each check skipped: a hit, a 500, found. A GET could not show the last: the object's data fragments, written before its head, are overwritten too, so it misses anyway.

### Step 3 design

- **Slices, each with ATS as the oracle and a negative control**, in the order above: recovery first (every crash test depends on it), then the writer, then crashes, then readers.
- **Run length becomes sync distance.** A daemon has no run to refuse: bytes written since the last directory sync must stay under a lap less `run_margin`, so cyclone-d syncs before that. Negative control: a crash past it, which recovery turns into a cleared stripe or into entries left on overwritten space (both seen in slice A).
- **Refusals per object.** A pinned object in the way is refused before anything changes, failing that store only. A full segment shows only while a buffer's entries are filed, after its Docs are written; it is now purged as ATS purges it (`freelist_clean`, below), and fails the stripe only when it holds no head to purge.
- **Sync ordering.** A periodic sync racing a flush must not write a header ahead of synced Docs: Docs flushed and synced, then the directory, under the stripe lock, as `cyc-insert` does offline.
- **Ground rule.** The "no locking" rule in AGENTS.md ends for cyclone-d with slice B; the offline tools stay lock-free.

### Step 1 design

- **Not byte-identical to ATS.** `HdrHeap::marshal` copies a header's heaps as they are (dead objects and lost string space included), so ATS's bytes depend on the header's history. cyclone writes a compact heap: header, `HTTPHdrImpl`, `URLImpl` (requests), `MIMEHdrImpl` with its inline field block, further field blocks, then one string area.
- **Well-known-string indexes are left to the reader.** With magic `MARSHALED` (or an identity that differs from the reader's), ATS master's `HTTPInfo::unmarshal` calls `recompute_wks_indices`: method and scheme indexes, every field's `m_wks_idx`, presence bits and slot accelerators are rebuilt from the strings (HTTP.cc, `recompute_alt_wks_indices`). So no token table is needed for those.
- **What cyclone must still compute**, because nothing rebuilds it: the duplicate chains (`m_next_dup`, `DUP_HEAD`, slot order), the `COOKED` flag (Cache-Control and Pragma fields), the cooked values (`recompute_cooked_stuff`: the Cache-Control mask and max-age / s-maxage / max-stale / min-fresh, Pragma no-cache, including `targeted_cache_control_headers`), `HTTPHdrImpl.m_version`, and the URL's `m_port`, `m_url_type`, `m_path_is_empty`.
- **Verification**: an ATS harness parses each test case with ATS's own parser, marshals and unmarshals it, and dumps everything ATS's accessors and derived fields hold; the same dump of ATS unmarshalling cyclone's bytes must be identical. Cases: generated (many fields, duplicates, Cache-Control and Pragma variants, URLs) plus every alternate in the fixture, decoded and re-encoded. The golden dumps also feed a Zig unit test.

### Step 2 design (`cyc-insert`)

What ATS does when it writes an object, and so what cyc-insert writes (StripeSM.cc `_copy_writer_to_aggregation`, `init_document`, `update_document_key`; CacheWrite.cc `openWriteMain`, `openWriteClose*`; CacheDir.cc `Directory::insert`; Stripe.cc `flush_aggregate_write_buffer`):

- **Layout, from the fixture** (`/large/1`, written by ATS): data fragments first, each a Doc with `hlen` 0 filed under its own key, `earliest_key` (random, its tag different from the URL key's) then `next_CacheKey` of it; fragment 0's entry is marked head. Then the vector Doc filed under the URL key, head, with no data and `key = prev_CacheKey(earliest_key)`. A body that fits one fragment goes in the vector Doc instead (`key = earliest_key`, single fragment). Fragment size is `target_fragment_size - sizeof(Doc)` (1048504 by default); `/large/1` (3149827 bytes) has fragments of 1048504, 1048504 and 1052819: ATS's split depends on how the body arrived; cyclone uses a fixed rule that reproduces all four of the fixture's multi-fragment objects: a full fragment while more than 1.25 fragments remain, then the rest. The alternate's `frag_offsets` are where fragments 1.. start; `object_key` is `earliest_key`.
- **Not reproducible, by design**: a data fragment's `total_len` (ATS writes the bytes received so far, 1085157 for `/large/1`'s first 1048504-byte fragment; cyclone writes the body length through that fragment), random keys, and how Docs fell into aggregation writes.
- **Docs**: magic, `len` unrounded, `doc_type` 3, version 24.3, `sync_serial` = header's, `write_serial` = header's at that aggregation write, `pinned` 0, checksum `DOC_NO_CHECKSUM` (or computed with `--checksum`). Each takes `round_to_approx_size(len)`: the directory's approximate-size rounding, then the stripe's `sector_size` (4096 in the fixture).
- **Aggregation writes** at `write_pos`, at most `AGG_SIZE` (4 MB) each, as `flush_aggregate_write_buffer`: `agg_pos = write_pos + n`, `last_write_pos = write_pos`, `write_pos += n`, `write_serial++`. ATS's recovery then reads `[last_write_pos, write_pos)` as whole Docs with `write_serial <= header`, which requires the last write to be under `RECOVERY_SIZE` (8 MB), only an `ink_assert` in ATS.
- **Directory**: a port of `Directory::insert` (bucket head if empty, else an empty row of the bucket, else the segment free list; appended at the chain's tail), entries with offset, approximate size, tag, phase, head and pinned as `_copy_writer_to_aggregation` and `update_document_key` set them. Then the directory is written as `cyc-delete` writes it (next `sync_serial`, the other copy).
- **Order**: Docs, fsync, then the directory, then read back. Cut short before the directory, the Docs lie past `write_pos` in the old directory, and ATS's recovery clears that range, as for any write it had not synced.
- **Refused in v1**: a key with a valid head already (unless `--replace`, which removes it first as `cyc-delete` does); an empty body (ATS aborts such a write); a write that would reach the end of the stripe (no wrap) or overwrite the previous lap's data (no fixture covers it); a full segment free list (ATS purges entries there). On a first lap nothing earlier is overwritten, so pinned objects need no evacuation. (Wrapping came after; see step 2 above.)
- **Verification** (`check-insert.sh`): the layout of an origin response inserted by cyclone compared field by field with ATS's own for the same URL; then ATS master on a copy serves inserted objects byte for byte (one single-fragment, one over 4 MB), serves every recorded response unchanged, logs no clearing, caches a new object from the origin, and still serves everything after a restart; bytes change only in the directory copies and `[old write_pos, new write_pos)`. Negative controls: positions not advanced, and a Doc `write_serial` above the header's.
