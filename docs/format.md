# ATS cache on-disk format

Reference for ATS master (cache DB version 24.3, non-FIPS). All integers are
little-endian, laid out as GCC lays out the C++ structs on x86-64. Source
paths are relative to the trafficserver tree.

## Span

A span is a raw device or a file (`storage.yaml` `cache.spans`). ATS reads
it through `CacheDisk` (`src/iocore/cache/CacheDisk.cc`).

### Where the header is

```
skip = ROUND_TO_STORE_BLOCK(offset < START_POS ? START_POS + alignment : offset)
```
(`CacheProcessor::start_internal`, `src/iocore/cache/CacheProcessor.cc`)

| Constant | Value | Defined in |
|---|---|---|
| `STORE_BLOCK_SIZE` | 8192 | `include/iocore/cache/Store.h` |
| `START_POS` | 16 × 512 = 8192 | `src/iocore/cache/StripeSM.h` |
| `STRIPE_BLOCK_SIZE` (`MIN_STRIPE_SIZE`) | 128 MB | `src/iocore/cache/Stripe.h` |
| `DISK_HEADER_MAGIC` | `0xABCD1237` | `src/iocore/cache/P_CacheDisk.h` |

`offset` is 0 unless configured, and `alignment` comes from the device
geometry (0 for files), so the header is normally at byte 8192. cyclone
probes from 8192 up to 1 MB in store-block steps; `--skip` overrides that.

The span length ATS works with is `blocks = size / 8192 - skip / 8192`
store blocks. For a file, `size` is the file size. For a block device, it is
the device size (`BLKGETSIZE64`).

What `Span::init` (Store.cc) takes from a span, through
`ink_file_get_geometry` (ink_file.cc) for a device:

| | regular file | block or character device |
|---|---|---|
| size | the file's | `BLKGETSIZE64` |
| `hw_sector_size` | `f_bsize` of its file system (statvfs) | `BLKSSZGET`, the logical sector size |
| `alignment` | 0 | `BLKALIGNOFF` |

ATS refuses a device whose size or sector size it cannot read.
`CacheProcessor::start_internal` then makes the stripes' sector size: raised
to `proxy.config.cache.force_sector_size`, and 8192 when above that or when
`hw_sector_size` is not positive; and puts the header, with no offset
configured, at `ROUND_TO_STORE_BLOCK(START_POS + alignment)`. cyclone does
the same (`span.geometry`, `sectorSize`, `defaultSkip`). Checked on loop
devices of 512- and 4096-byte sectors (check 29): ATS writes 512 into a
stripe's `sector_size` on the first, where a file on the same file system
would give 4096.

### `DiskHeader` (32 bytes + entries)

| Offset | Type | Field | Meaning |
|---|---|---|---|
| 0 | u32 | `magic` | `0xABCD1237` |
| 4 | u32 | `num_volumes` | distinct volume numbers on this span |
| 8 | u32 | `num_free` | free stripe blocks |
| 12 | u32 | `num_used` | stripe blocks in use |
| 16 | u32 | `num_diskvol_blks` | entries in `vol_info[]` |
| 20 | — | padding | |
| 24 | u64 | `num_blocks` | span length in store blocks; must equal `blocks` |
| 32 | `DiskStripeBlock[]` | `vol_info` | `num_diskvol_blks` entries |

If `num_blocks` does not match, ATS clears the span, with one exception. A
header written by ATS 3.2 is off by exactly `skip - skip / 8192`, and ATS
accepts that (`CacheDisk::openStart`).

### `DiskStripeBlock` (24 bytes)

| Offset | Type | Field | Meaning |
|---|---|---|---|
| 0 | u64 | `offset` | byte offset of the stripe from the start of the device (not from `skip`) |
| 8 | u64 | `len` | stripe length in store blocks |
| 16 | i32 | `number` | volume number |
| 20 | u32 bits 0–2 | `type` | `CacheType`: 0 none, 1 HTTP, 2 RTSP |
| 20 | u32 bit 3 | `free` | 1 = unallocated |

### Header size and the first stripe

ATS reserves header space for the most stripe blocks the span could ever
hold, not for how many it has (`CacheDisk::open`):

```
start = skip
repeat 3 times:
    l = blocks * 8192 - (start - skip)
    header_len = l >= 128 MB ? 56 + (l / 128 MB - 1) * 24 : 56     # 56 = sizeof(DiskHeader)
    start = skip + header_len
start = skip + ROUND_TO_STORE_BLOCK(header_len)
```
The first stripe starts at `start` (16384 for any span under ~43 GB).
Stripes are allocated in 128 MB multiples.

### Stripes, volumes, and the stripe hash text

Each used `DiskStripeBlock` becomes one stripe (`Cache::open`). For each
volume, ATS takes spans in configuration order, and within a span takes
that volume's blocks in header order.

Each stripe is identified by its **hash text** (`Stripe::_init_hash_text`):

```
"<seed> <offset>:<len>"        e.g. "/var/cache/ats/disk0 16384:16384"
```
Here `seed` is the span's `hash_seed` from storage.yaml if set, otherwise
the span path exactly as configured. `offset` is the block's byte offset and
`len` is its length in store blocks. MD5 of this text is the stripe's
`hash_id`, which seeds the key-to-stripe assignment table. So a lookup must
use the same seed ATS used (`--seed`).

Verified against the fixture (`tools/fixture/make-fixture.sh`): ATS logged
`Stripe seed-span1 16384:16384` and `.../span0.db 134234112:32768`, and
`cyc-doc span` reports the same values.

### Laying out a cleared span (`cplist_reconfigure`, `create_volume`)

ATS clears a span whose header it does not accept (wrong magic, or
`num_blocks` not the span's length: "disk header different ... clearing
the disk"), and every span when started with `-C clear`. `CacheDisk::open`
sizes the header as above and `delete_all_volumes` leaves one free block
of all the span: `vol_info[0] = {start, num_usable_blocks, 0, NONE, free}`,
`num_free` and `num_diskvol_blks` 1, `num_blocks = len`. With
`-C clear` the header buffer is zeroed first; on a span ATS did not accept,
what was read from the disk stays in the bytes `delete_all_volumes` does
not set (cyclone writes them as zero; on a new, zero file both agree).

The volumes are then made, in storage.yaml order (`cplist_reconfigure`):

- **No volumes:** each span gets one volume 0 of all its free space, in
  `free_space * 8192 / 512 TB + 1` stripes (one, below 512 TB). Not rounded
  to 128 MB.
- **Volumes:** a volume without a size gets an equal share of the percent
  the others leave, in whole percent (`ConfigVolumes::complement`). The
  total is each span's usable blocks rounded down to 128 MB, summed. Each
  percentage in order becomes `(percent / percent_remaining) * total` (a
  double), in MB, rounded down to 128 MB; that much leaves the total, and
  its percent leaves `percent_remaining` unless it came to under 128 MB.
  An absolute size (bytes / 1 MB) takes nothing from the total, so a
  percentage after it is of everything. A volume under 128 MB is not
  created ("volume N is not created"). A percent above what remains, or a
  volume that does not fit ("not enough space to create volume"), and ATS
  creates no volume at all: it runs without a cache, its spans left as
  cleared (`cyc-init` refuses and writes nothing).
- **Placing a volume** (the static `create_volume`): 128 MB pieces dealt
  round the spans, continuing from the span after the previous volume's
  last, each span taking one while its free space holds what it has
  already taken plus 128 MB. Each span's share is cut from its free blocks
  by `CacheDisk::create_volume`: the first block big enough, else the
  largest, cut down to 128 MB multiples; what is left of the block, if
  128 MB or more, becomes a new free block at the end of `vol_info`, else
  it is lost and `num_free` drops.
- **Volumes given spans** (a volume's `spans:`, entries `use: NAME` and
  an optional `size`, naming storage.yaml spans by `name`). `complement`
  gives an entry without a size an equal share, in whole percent, of what
  the other entries for that span leave; a volume with spans takes no
  share of the volumes' percent. A span is the volume's alone
  ("exclusive", `forced_volume_num`, set in `start_internal`) when an
  entry for it comes to exactly 100%; with several such volumes, the last.
  Exclusive spans leave the total the percentages are taken of; a
  volume's percentage with exclusive spans is their space instead. After
  the sizes, each volume with exclusive spans fills them first, in
  storage.yaml order (`cplist_update`, `fillExclusiveDisks`): one stripe
  of all the span's usable blocks (`CacheDisk::create_volume` with
  `num_usable_blocks`, not rounded to 128 MB, below 512 TB). Quirks
  ported: a volume's size with spans and no size of its own is the sum of
  its entries' sizes in MB, and an entry's is only computed for an
  exclusive span (100%) or given in bytes; so an entry under 100% gives
  the volume nothing, silently, and an entry in bytes gives it that size
  placed by `create_volume` over every span with room, as a volume
  without spans, its span not preferred. A `use` that names no span is
  ignored (`cyc-init` notes it).

`CacheDisk::sync` then writes the header, `header_len` bytes, at `skip`.
Checked byte for byte against spans ATS master laid out (check 27): one
volume, none, two, absolute and shared sizes, two spans; and volumes
given spans: a span used whole (an entry complemented to 100%, or 100%
given; one volume with two), a volume with a percentage and an exclusive
span, an entry of 50% (the volume gets nothing), one of 256 MB (dealt
over both spans), two volumes sharing a span (neither gets anything).
Each of those differs from ATS's layout when cyc-init is given the same
volumes without their spans (negative control).

### Spans ATS keeps (`cplist_init`, `cplist_update`)

A span whose header ATS accepts keeps its layout, and ATS changes it to
its storage.yaml at every start. `update_header` rebuilds its view from
`vol_info`: the free blocks queued in that order, each volume's blocks in
that order (`DiskStripe`), and `cplist_init` the volumes across the spans,
in span order. Then `cplist_reconfigure`:

- **No volumes configured:** a span not holding volume 0 alone is cleared
  ("Clearing Disk") and given volume 0 as above; one that does is kept.
- **Volumes configured:** a span holding volume 0 alone is cleared. The
  sizes are worked out as above, of every span's space whether used or
  not. A volume no longer configured is deleted from its spans
  (`delete_volume`): its blocks become free where they are, not merged
  with free neighbours, queued after the free blocks there were. Spans
  exclusive to a volume are filled (`fillExclusiveDisks`), a span holding
  other volumes cleared first. Then only a configured volume with no
  stripe yet is created (`create_volume`, in the free space); one that
  has stripes is left as it is whatever its size now: ATS never grows or
  shrinks a volume. Its grow path is reached only by a volume of 128 MB
  or more with no stripe, which a volume whose spans of its own have no
  usable blocks (a span of 16 KB: skip and header) is after
  `fillExclusiveDisks` (its size a percentage of the other spans, bytes,
  or its `spans:` entries' sizes); ATS then reads the largest of the
  volume's stripes, of which there is none, and crashes at every start
  (Debug: the assertion `cp->disk_stripes[sorted_vols[gndisks - 1]]`;
  Release: SIGSEGV in `cplist_reconfigure`; ATS master at 2bae2ed8a7,
  both builds). `cyc-init` and `cyclone-d
  --writable --storage` refuse that layout; under 128 MB the volume is
  made nothing and ATS goes on, as they do. Checked by check 27 on new
  spans and on spans laid out already.
- **The header written** (`CacheDisk::sync`, at every start, unless no
  volume could be made) is the buffer read from the span with the fields
  and the used `vol_info` entries set: bytes past them stay as they were.
- **The directories cleared.** `Cache::open` clears the directory of every
  stripe made at this start (`q->new_block`, set by
  `CacheDisk::create_volume`) and of every stripe on a span cleared
  (`d->cleared`), as `clear_dir_aio` does, whatever the region held: a
  valid directory left by a deleted stripe of the same place and size
  included. A stripe kept is opened as at any start (its directory read,
  recovered, or cleared if unusable).
- **A crash.** A span made exclusive to a volume while other volumes have
  stripes on it is cleared for that volume, but the others keep their
  `DiskStripe` for it, whose blocks are now the exclusive volume's; ATS
  master (5c9ba32006 and 2bae2ed8a7, Debug and Release) writes the headers and then
  crashes in `build_vol_hash_table` (SIGSEGV), at every start. `cyc-init
  --update` refuses any layout leaving a volume such a record.

`cyc-init --update` does this offline, and `cyclone-d --writable
--storage` when it starts (`layout.zig`): the span headers ATS writes,
then the directories ATS clears; the stripes kept are left as they are.
Both refuse the change ATS crashes on, and write nothing when ATS would
make no volume (ATS has then already written the cleared header of a span
it did not accept). Checked by check 27 against ATS master: ATS lays out
one storage.yaml, then starts with another; on copies, `cyc-init
--update` writes the headers ATS wrote (ATS started on them afterwards
leaves them, and clears no directory), `cyclone-d` started and stopped
leaves the spans as ATS left them, and the stripes each cleared are those
ATS logs clearing; after ATS ran on `cyc-init`'s copy too, the spans are
the same, byte for byte but `create_time`. The cases: a volume deleted;
one deleted and another created in its space; one made in a deleted
one's place and size; percentages changed (kept as they were); volumes
to none and none to volumes; a span added; a span made exclusive to the
volume already on it, and a new span made exclusive; a span whose size
changed (cleared); two volumes to none, and two volumes on a span whose
size changed, where the header written keeps a stale second entry past
the used one. And the wrapped fixture, its volume 1 replaced by a volume
2 of the same place and size: its 77 objects are found by none of the
three after the change, while the new span header alone over the old
directory (what an earlier `cyc-init --update` wrote, headers only)
finds all 77 (the control). Negative control for the headers:
`--replace` with the new storage.yaml (laid out anew, its buffer zero)
gives other headers in seven cases. The crash case: ATS master crashes,
`cyc-init --update` and `cyclone-d` refuse and write nothing.

### storage.yaml (`StorageParser`, `Store::read_config`)

`--storage FILE` reads storage.yaml as ATS master reads it
(src/config/storage.cc): a top-level `cache` with `spans` (each `name`
and `path` required, `size` and `hash_seed` optional) and `volumes` (`id`
1 to 255 and unique, `scheme` only `http`, `size` as `N%` to 100 or
bytes, `ram_cache`, `ram_cache_size`, `ram_cache_cutoff`, `avg_obj_size`,
`fragment_size`, and `spans` of `use` and `size`). Byte sizes are read by
`ink_atoi64`: decimal or `0x` hex, one K, M, G or T suffix (powers of
1024), anything after ignored (`100Mx` is 100 MB). An `id` is read as
yaml-cpp reads an int, its stream's base unset: `0x` hex, a leading `0`
octal (`010` is volume 8). A volume's size in
bytes is kept in MB, and 0 MB is no size (`Size::is_empty`). Percentages
over 100 in all are an error, as are a duplicate id and a missing
`cache`; unknown keys are notes, and the file is read all the same. An
empty file has no spans. The spans keep their order (`Store::sort` groups
only entries of the same file or device); a span's name is what volumes'
`spans:` use, `hash_seed` seeds its stripe hashes in place of its path,
and a volume's `avg_obj_size`, if above 0, sizes its stripes'
directories. ATS reads a relative path against its install prefix, which
cyclone does not know: it refuses one. A file whose name does not end in
`.yaml` ATS reads as the legacy storage.config; that is not ported. The
YAML is the block style ATS's own files use; flow collections other than
`[]` and `{}`, block scalars, anchors, tags and plain scalars over several
lines are refused, never read otherwise. A volume's `fragment_size` is
read but the writing tools refuse it (ATS's writer takes it per stripe,
cyclone's from `--target-fragment-size`).

Checked by ATS's own parser tests (test_storage.cc), ported as unit tests;
by check 27, where `cyc-init --storage` and `cyclone-d --storage` read the
storage.yaml ATS starts with in every case, `cyc-init --dry-run` plans
the same stripes from it as from the flags, and one written by hand
(comments, quotes, an unknown key, sequences at their key's column,
`100Mx`, a size under 1 MB, `16K`, `id: 010`) lays out as ATS lays it
out; and by check 4, where
lookups with the fixture's storage.yaml (a `hash_seed` included) are the
lookups of `--span` and `--seed`, and without its `hash_seed` are not.

## Stripe

One used `DiskStripeBlock` = one stripe (`src/iocore/cache/Stripe.{h,cc}`,
`StripeSM.cc`). The stripe's `skip` is the block's `offset`, and its `len`
is `block.len * 8192` bytes.

### Layout

```
skip ──► copy A:  header   StripeHeaderFooter + u16 freelist[segments]   rounded to 8 KB  (headerlen)
                  entries  segments × buckets × 4 × 10-byte Dir           rounded to 8 KB
                  footer   StripeHeaderFooter                             rounded to 8 KB
         copy B:  same, at skip + dirlen
start ─► content area (the cyclone buffer), to skip + len
```
`dirlen = headerlen + entries + footer` and `start = skip + 2 * dirlen`.

### Geometry (`Stripe::_init_data`)

The directory is sized from the stripe length and the volume's
`avg_obj_size`. That is storage.yaml `volumes[].avg_obj_size` if set,
otherwise `proxy.config.cache.min_average_object_size` (default 8000). Each
pass sizes the directory from the space the previous pass left for content:

```
start = skip
repeat 3 times:
    total_entries = (len - (start - skip)) / avg_obj_size
    total_buckets = total_entries / 4
    segments      = ceil(total_buckets / 16384)        # a segment holds at most 16384 buckets
    buckets       = ceil(total_buckets / segments)     # buckets per segment
    start         = skip + 2 * dirlen
```
`avg_obj_size` is not stored on disk, so `--avg-obj-size [VOL=]N` supplies it.
If the footer is not where that value puts it, `cyc-doc stripe` scans for
copy A's footer (a block matching header A's magic, sync serial and create
time) and reports which `avg_obj_size` values give that directory length.
Many values give the same length but different bucket counts, and lookups
need the exact bucket count, so the configured value is still required.

Verified against the fixture: ATS logged 188416 directory bytes for a
128 MB stripe and 352256 for a 256 MB one, which matches the computed
`dirlen` (1 × 4182 and 1 × 8366 buckets).

### `StripeHeaderFooter` (72 bytes + freelist)

| Offset | Type | Field | Meaning |
|---|---|---|---|
| 0 | u32 | `magic` | `0xF1D0F00D` |
| 4 | u16, u16 | `version` | major, minor; master writes 24.3 and reads majors 21–24 |
| 8 | i64 | `create_time` | unix time the stripe was initialized |
| 16 | i64 | `write_pos` | next write position, byte offset in the span |
| 24 | i64 | `last_write_pos` | |
| 32 | i64 | `agg_pos` | |
| 40 | u32 | `generation` | commented "token generation, cannot be 0", but master never sets it (0) |
| 44 | u32 | `phase` | flips each time `write_pos` wraps |
| 48 | u32 | `cycle` | number of wraps |
| 52 | u32 | `sync_serial` | bumped on each directory sync |
| 56 | u32 | `write_serial` | |
| 60 | u32 | `dirty` | the periodic sync clears it before writing; the shutdown sync writes it set |
| 64 | u32 | `sector_size` | |
| 68 | u32 | unused | |
| 72 | u16[segments] | `freelist` | header only: head entry index of each segment's free list |

### Choosing a copy (`StripeSM::handle_header_read`)

With A header/footer serials `ha`/`fa` and B serials `hb`/`fb`:

```
if ha == fa and (ha >= hb or hb != fb):  use A
elif hb == fb:                            use B
else:                                     no usable copy (ATS clears the stripe)
```
The chosen copy must then have the magic in header and footer, a major
version in 21–24, and `write_pos`, `last_write_pos` and `agg_pos` all in
`[start, skip + len]` (`_dir_header_is_valid`; "write position outside the
stripe"). Otherwise ATS clears the directory. cyclone then uses no copy:
lookups in the stripe fail, as for any stripe ATS clears, and writers
refuse it.

### Segments cleared at load (`_clear_corrupt_dir_segments`)

Before recovery, ATS clears (`init_segment`, which sets `dirty`) every
segment of the loaded directory that `Directory::clear_corrupt_segments`
finds corrupt, and warns "cleared N of M cache directory segments with
corrupt links or offsets". A segment is corrupt when:

- **links** (`segment_links_valid`): following `next` from each bucket's
  head, and then the free list from `freelist[s]`, reaches an entry that is
  past the segment, in row 0 (a bucket head), or was reached before, in
  any chain or the free list;
- **offsets** (`segment_offsets_valid`): any entry, used or not, has an
  offset above `offset_to_vol_offset(skip + len - 1)`, `(skip + len - 1 -
  start + 512) / 512`.

cyclone does the same wherever it reads a directory: a directory loaded
into memory (`Stripe.loadDirectory`), copies read to be changed
(`Directory.read`: `cyc-delete`, `cyc-insert`, `cyclone-d --writable`, which
so write the cleared segments back, as ATS's recovery does), and a lookup
reading a bucket from the span, which checks its segment once
(`Stripe.segmentCleared`). `cyc-doc stripe` reports such segments. Checked
against ATS master (check 28): a free list through a bucket head, a free
list loop, an offset past the stripe, `write_pos` past the stripe.

### Clearing a directory (`Stripe::_clear_init`, `clear_dir_aio`)

A stripe on a cleared span, one whose directory ATS cannot use ("clearing
cache directory"), and every stripe under `-C clear` is cleared: the
directory zeroed, then each segment's entries in rows 1 to 3 pushed on its
free list bucket by bucket, row by row (`_init_dir`, `free_entry`: each on
the front, so the list starts at the last bucket's row 3, `4 * buckets -
1`). The header gets the magic, version 24.3, `create_time` now,
`write_pos = last_write_pos = agg_pos = start`, `sector_size` the span's
(above: `f_bsize` of a file's file system, a device's logical sector
size), and the rest 0, `sync_serial`
included. The footer is `*footer = *header`: the members only, so
`freelist[0]` is copied and the padding after it, where the header's
`freelist[1]` lies, is not (0 in the footer of a stripe of several
segments).

`clear_dir_aio` writes copy A whole, then only copy B's first 8 KB (its
header block, copy A's first 8 KB again). Copy B's footer and entries keep
what they had, so copy B is not whole unless its footer happens to say
sync serial 0, and with both serials 0, A wins anyway. The content area
is not touched. Checked byte for byte against ATS (check 27), for new
spans and for `-C clear` on the wrapped fixture.

## Directory

The entries region of the chosen copy is `segments` consecutive segments
of `buckets × 4` entries (`Directory::get_segment`). Entry `i` of segment
`s` is at `entries_offset + (s * buckets * 4 + i) * 10`.

### `Dir` entry (10 bytes = 5 × u16)

Bit fields as the `dir_*` macros in `P_CacheDir.h` read them:

| Word | Bits | Field | Meaning |
|---|---|---|---|
| w[0] | 0–15 | offset bits 0–15 | |
| w[1] | 0–7 | offset bits 16–23 | |
| w[1] | 8–9 | `big` | size unit is `512 << (3 * big)`: 512 B, 4 KB, 32 KB, 256 KB |
| w[1] | 10–15 | `size` | approximate size = `(size + 1)` units, an upper bound |
| w[2] | 0–11 | `tag` | `key.slice32(2) & 0xfff` |
| w[2] | 12 | `phase` | the stripe phase when the fragment was written |
| w[2] | 13 | `head` | first Doc of an object (the one holding the alternate vector) |
| w[2] | 14 | `pinned` | |
| w[3] | 0–15 | `next` | next entry in the chain, as an index in the segment; 0 = end |
| w[4] | 0–15 | offset bits 24–39 | |

`offset` (40 bits) counts 512-byte blocks from the content start, plus one,
and 0 means empty. The fragment is at span byte
`start + (offset - 1) * 512` (`Stripe::vol_offset`).

Free entries reuse w[2] as `prev`, the back link of the segment's doubly
linked free list, so their tag and flag bits are meaningless.

### Buckets, chains and the free list

- `slice32(i)` is the i-th little-endian u32 of the 16-byte key.
- A key's segment is `slice32(0) % segments` and its bucket is
  `slice32(1) % buckets`. Its tag is `slice32(2) & 0xfff`
  (`Directory::probe`).
- Row 0 of each bucket (entry `bucket * 4`) is the chain head. An empty head
  (offset 0) means an empty bucket, and its `next` must be 0
  (`check_segment`).
- Rows 1–3 of every bucket form a pool shared by the whole segment.
  Entries in the pool are either chain links for any bucket or on the free
  list. The free list starts at the header's `freelist[segment]`; a fresh
  segment chains all rows 1–3 there (`init_segment`).
- A probe walks the bucket's chain and compares tags. Every tag match is a
  candidate, which the Doc's full key must then confirm.

### Validity (`Stripe::dir_valid`)

With `blk = offset - 1` and the header's `phase`, `write_pos` and `agg_pos`:

```
entry phase == header phase:  valid if blk <  (write_pos - start) / 512    # written this lap
entry phase != header phase:  valid if blk >= (agg_pos  - start) / 512     # last lap, not yet overwritten
```
ATS also counts its in-memory write buffer, which is empty offline. On
startup, ATS runs recovery (`handle_recover_from_data`) and may drop
entries near `write_pos` that were written after the last directory sync.
cyclone reports the directory as it is on disk, or with `--recover` as
recovery leaves it (see "Startup recovery" below).

An object's head and its earliest data fragment must also pass
`Stripe::dir_agg_valid`, which ATS checks after reading them
(`openReadStartHead`, `openReadStartEarliest`; the comment says so that an
object can still be evacuated as it is read): an entry of the previous
phase must be at least `AGG_SIZE` (4 MB) past `agg_pos`. Otherwise ATS
skips it and probes on, so the object misses, though its entry is valid.
Later fragments need only `dir_valid`. A range read needs the earliest
fragment too, since ATS reads it before seeking. `cyc-lookup` reports such
a head as `stale` and marks the entry `AGG-WINDOW`.

Verified on the wrapped fixture (`make-fixture.sh ... wrapped`, check 15):
ATS master, just before it stopped, served 77 of its 132 objects and missed
55; cyclone reads the same 77, with the same bodies, and misses the same
55. The head rule is seen directly: without it, cyclone also reads
`/small/27`, whose head is 2.3 MB past `agg_pos`. The earliest-fragment
rule is seen in what ATS did: `/large/28`'s earliest fragment is 2.2 MB
past `agg_pos` and its other Docs beyond the window, and ATS removed its
head entry, as `openReadStartEarliest` does when it cannot read the
earliest fragment of an object's only alternate (so the fixture has no
head left to test cyclone's rule on). The range rule is ported from the
source: `openReadStartHead` always continues with `openReadStartEarliest`
(`Learliest`), and only `openReadMain` then seeks (`seek_to`). After a
restart none of this shows: recovery clears the entries of the 8 MB after
`write_pos`, the window included.

Verified against the fixture: every distinct cache key has a head entry at
the bucket and tag its key predicts. In each stripe, the approximate
entry sizes add up exactly to how far `write_pos` advanced.

### Removing an entry (`Directory::remove`, `delete_entry`)

`cyc-delete` changes the directory as ATS's own remove does
(`CacheVC::removeEvent`): probe the key's bucket, and remove the valid entry
whose Doc has the key as its `first_key`. `Directory::remove` takes the
first entry in the chain with the key's tag at that offset, and
`delete_entry` unlinks it:

- **Not the head:** the predecessor's `next` skips it, the entry is cleared
  and pushed on the front of the segment's free list (its `next` is the old
  list head, whose `prev` now points back at it), and
  `freelist[segment]` is the entry.
- **The head, with a successor:** a bucket's head cannot move, so the
  successor is copied into the head (`next` included) and the successor is
  deleted as above.
- **The head, alone:** it is cleared. Bucket heads never go on the free
  list.

Every deletion sets the header's `dirty`. Only the head entry goes: the
object's other fragments keep their entries, unreachable without the head,
until the cyclone buffer overwrites them. The Docs themselves are not
touched.

### Inserting an entry (`Directory::insert`)

`cyc-insert` files entries as ATS does: the key's bucket head if it is
empty; else the first empty row (1–3) of the bucket, unlinked from the
segment's free list; else the free list's head. A row or free entry is
linked at the chain's tail, so a probe that resumes after a collision cannot
miss it. The entry gets the Doc's offset, its approximate size, the key's
tag, the header's phase, `head` as below, and `pinned` clear.

When the free list is empty, `freelist_pop` calls `freelist_clean` and
`insert` starts over: the segment is cleaned of entries no longer valid
(`clean_segment`), and if that frees nothing, every tenth head entry is
deleted, counting heads in the order of the segment's entries (bucket by
bucket, row by row; the first, the eleventh, ...), whatever their age, and
the segment cleaned again. The purged objects' other fragments stay filed,
unreachable. ATS logs "cache directory overflow on '<span>' segment <s>,
purging...". cyclone does the same (`Directory.freelistClean`) and prints a
warning. Two cases it refuses: a full segment with no head to purge, where
ATS would start over for ever, and a bad free list, which ATS
reinitializes (`init_segment`, losing the segment).

### Writing a directory back (`StripeSM::shutdown`)

On shutdown ATS bumps `sync_serial` in the header, copies it to the footer,
and writes the whole copy at A when the new serial is even, B when it is
odd: the other copy from the one in use, which stays valid until the new
one is whole (`chooseCopy` above). The periodic sync (`CacheSync`) writes
the same way, header first and footer last. `cyc-delete` writes header and
entries, syncs, then writes the footer, and refuses when the copy in use is
the one the next serial would land on.

At the next start ATS reads the copy with the higher serial and runs its
usual recovery from `last_write_pos`, which is unchanged: it logs
`recovery clearing offsets` for the area just past `write_pos`, as on every
restart, and drops nothing else. With
`proxy.config.cache.shm.enabled`, ATS instead attaches its directories from
shared memory (`/dev/shm/<prefix>-*`) and never reads the disk copy, so an
offline change is lost unless those segments are removed first.

Verified by `tools/fixture/check-delete.sh`: deleting four objects (one
with three alternates, one of several fragments) on a copy of the fixture
changes bytes only in the two directory copies written, and ATS master
started on the copy misses exactly those objects (504 for
`only-if-cached`), serves the other 51 recorded responses unchanged, clears
nothing, and still misses them after its own shutdown sync.

### Startup recovery (`StripeSM::handle_recover_from_data`)

The directory on disk is the last one synced; Docs written since are past
its `write_pos`, and entries for what they overwrote are still in it. On
every start, before using a stripe, ATS walks the Docs written since and
clears the entries in that space. `src/recover.zig` ports it; `--recover`
(`cyc-doc`, `cyc-lookup`, `cyclone-d`) applies it in memory, so cyclone
reads as ATS would after starting, and `cyc-doc stripe --recover` prints
what it clears. The walk, reading 8 MB (`RECOVERY_SIZE`) at a time:

1. Start at the header's `last_write_pos` (the stripe's start if that is at
   the end). The Docs from there to `write_pos` (the last aggregation write
   before the sync) must each have the Doc magic and a `write_serial` no
   higher than the header's; if not, the whole directory is cleared ("no
   valid directory found while recovering").
2. Walk on over Docs whose `sync_serial` equals the last one accepted, or
   rises to at most the header's plus one (a sync began meanwhile). At the
   first other Doc, or bytes that are not a Doc, stop; but within
   `AGG_SIZE` of the stripe's end go on from the start instead, since the
   writer may have wrapped early. After a wrap, a first Doc at the start
   that is not a Doc or has a lower `write_serial` ends the walk at the
   end less `EVACUATION_SIZE`.
3. Add `EVACUATION_SIZE` (8 MB) to where the walk stopped. If that is still
   before `write_pos` but within 8 MB of it, recovery has lapped the stripe:
   the whole directory is cleared. If it came back to `write_pos` exactly
   after wrapping, nothing is. Otherwise every entry whose Doc starts in
   `[write_pos, that point)` is emptied, whatever its phase, wrapping past
   the end (`Directory::clear_range`, then `cleanup`), and ATS logs
   "recovery clearing offsets of Stripe ... : [write_pos, point]". The
   directory is written back with a new `sync_serial`, one more than the
   highest seen, of the other parity; `write_pos` is not moved.

Quirks kept: the first piece sets the serial to follow from the last Doc
before `write_pos` (ATS compares with `last_write_serial`, still 0); the
highest serial counts only Docs of the piece the walk ended in; a point
past the stripe's end has the stripe's end subtracted, not its length.
Where a debug ATS would fail an assertion (`write_pos` not after
`last_write_pos` by less than the 8 MB piece, or the first Docs not ending
at `write_pos`) cyclone reports an error; a Doc whose length rounds to 0,
on which ATS would loop, too. A directory synced when nothing was ever
written (serial above 0, `write_pos == last_write_pos`) is one such case,
which is why syncs skip a directory that is not dirty, as ATS's do. Another,
not yet met: a sync right after a flush that ended exactly at the stripe's
end.

Writing most of a lap without a sync defeats the walk. A run ending
between 16 and 8 MB short of the old `write_pos` loses the whole
directory; one ending closer, or past it, stops the walk there and clears
only the 8 MB after `write_pos`, so entries the run overwrote stay in the
directory.
Their Docs no longer carry their keys, so reads miss them, but a debug
build of ATS aborts on the first such read (`doc->magic == DOC_MAGIC` in
`CacheVC::handleReadDone`). That is why `cyc-insert` limits a run to a lap
less 20 MB (`run_margin`).

Verified by `check-insert-wrapped.sh` (check 16) against ATS master on the
wrapped fixture: before each ATS start on a copy cyclone changed,
`cyc-doc stripe --recover` predicted the range ATS then logged, serials
included, and cyclone reading with `--recover` served exactly what ATS
served: the untouched copy (cleared `[85196800, 93585408]`, 75 served),
after a wrapping insert (57), after an insert cut short before its
directory (37), and after cut-short runs longer than `cyc-insert` allows
(fault `long_run_no_directory`): 38 objects of 3 MB (a range ending
before the old `write_pos`, 5 served), 39 (the whole directory cleared,
nothing served) and 42 (past the old `write_pos`; ATS logged the
predicted `[85196800, 87269376]`, then aborted on a read, as above).
Without `--recover`, cyclone serves two objects ATS's recovery dropped on
the untouched copy (negative control).

## Key → stripe

A key is stored in exactly one stripe, chosen through a 32707-slot table
(`build_vol_hash_table` in `CacheProcessor.cc`, `Cache::key_to_stripe` in
`Cache.cc`).

### Which stripes, in which order

The table belongs to a *host record*:

- **Generic record** (no `hosting.config` entries): every HTTP volume, in
  `cp_list` order. On a cache that already exists, `cplist_init` builds that
  order by walking spans in configuration order, and each span's stripe
  blocks in header order, adding each volume number the first time it
  appears.
- **`hosting.config` line or `@volume=` remap directive**: the listed
  volumes, in the order listed (`CacheHostRecord::Init`).
- **`proxy.config.cache.default_volumes`**: likewise a list of volumes.

Within a volume, stripes come in span order, and within a span in header
order (`Cache::open`). cyclone takes the list with `--volumes N,M,...`;
the default is the generic record.

### Building the table

```
for each stripe i:   requested[i] = 32707 * blocks_i / total_blocks     (+ remainder spread round-robin; informational)
                     points: len_i / 8 MB values of the LCG
                             x = x * 1103515145 + 12345 (u32), seeded with (u32) fold(hash_id_i)
sort all (value, stripe) points by value
width = 2^32 / 32707                                   # 131316
for slot j:          pos = width / 2 + j * width
                     advance to the first point with value >= pos (or the last point)
                     table[j] = that point's stripe
```
- `hash_id` is MD5 of the stripe's hash text (`"<seed> <offset>:<len>"`;
  see Span), or SHA-256 in FIPS builds.
- `fold()` XORs its 64-bit words; the low 32 bits seed the LCG.
- ATS sorts with `qsort`, which is not guaranteed stable. Equal values from
  two stripes are possible but vanishingly rare.

### Using it

```
slot   = (key.slice32(2) >> 12) % 32707
stripe = record.stripes[table[slot]]
```
Then the stripe's directory is probed as described under Directory.

Verified against the fixture (`tools/fixture/check.sh`): ATS logged
"requested 6542/6542/13082/6541, got 6780/6976/11036/7915", and
`cyc-lookup --table` reproduces it. Every URL resolves to exactly one valid
head entry. With the wrong span seed, 20–28 of the 49 URLs the fixture had
then resolved to the wrong stripe and missed, so `--seed` must match what
ATS hashed.

## Doc (fragment header)

Every fragment in a stripe's content area starts with a `Doc`
(`src/iocore/cache/P_CacheDoc.h`), then `hlen` bytes of header, then data:
`len` bytes in all. The directory entry's approximate size is `len` rounded
up (`Stripe::round_to_approx_size`), so `len <= dir_approx_size`.

### Layout (72 bytes; 104 in FIPS builds)

| off | type | field | notes |
|---:|---|---|---|
| 0 | u32 | `magic` | `0x5F129B13` (`DOC_CORRUPT` `0xDEADBABE` is set in memory on a failed read) |
| 4 | u32 | `len` | this fragment, Doc included, unrounded |
| 8 | u64 | `total_len` | object length (see below) |
| 16 | key | `first_key` | the object's key; for HTTP the cache key of the URL |
| 32 | key | `key` | this fragment's key |
| 48 | u32 | `hlen` | header bytes after the Doc |
| 52 | u8 | `doc_type` | `CacheFragType`: 3 = HTTP |
| 53 | u8 | `v_major` | `CACHE_DB_MAJOR_VERSION` (24) |
| 54 | u8 | `v_minor` | `CACHE_DB_MINOR_VERSION` (3) |
| 55 | u8 | `unused` | 0 |
| 56 | u32 | `sync_serial` | |
| 60 | u32 | `write_serial` | |
| 64 | u32 | `pinned` | pinned-until time, 0 if not pinned |
| 68 | u32 | `checksum` | `DOC_NO_CHECKSUM` `0xA0B0C0D0` unless `proxy.config.cache.enable_checksum` |

Keys are `CryptoHash`: 16 bytes with MD5. In FIPS builds they are 32 bytes
(SHA-256), `first_key` stays at 16, and `key` moves to the end (offset 72),
so the fixed fields start at 48.

- `data_len = len - sizeof(Doc) - hlen` (0 if negative).
- The checksum is the sum, as C `char`, of the bytes from the end of the Doc
  to `len`: signed on x86, unsigned on ARM.
- A Doc newer than the running cache version is treated as corrupt
  (`CacheVC::handleReadDone`).
- The aggregator writes a *sync marker* when it flushes with nothing queued:
  a Doc with zero keys, no header or data, and `len` of one approximate unit.

### Which key an entry is filed under

`init_document` / `update_document_key` in `StripeSM.cc`:

- The **first write of an object** (`use_first_key`) is filed under
  `first_key`, marked head. For HTTP it carries the alternate vector in its
  header (`hlen > 0`). If the object fits, its data rides along and
  `data_len == total_len` (a *single-fragment* object). Its `key` is
  derived from the earliest key (`prev_CacheKey`), or random if it has no data.
- **Data fragments** are filed under their own `key`. Fragment 0 (the
  *earliest* fragment) is marked head too (`dir_set_head(!vc->fragment)`).
  Their `first_key` is still the object's key.
- When an **alternate** is added (Vary), the vector is rewritten under
  `first_key` with all alternates, carrying the new alternate's data if it
  fits (its `key` is then that alternate's earliest key). The earlier
  single-fragment Doc stays where it is, filed under its alternate's earliest
  key, and still serves that alternate's data. Its header still holds the
  old one-alternate vector.
- All of an object's Docs live in the stripe its `first_key` picks, whatever
  their own keys would pick (the read keeps the head's stripe). So a data
  fragment can only be looked up in its head's stripe.

So a lookup by a URL's key confirms a hit when the entry's Doc has
`first_key == key`, which is what `CacheVC::openReadStartHead` checks; a
mismatch is a tag collision and the probe goes on.

In the fixture, there are 59 head entries for 51 URLs: 51 vectors (each
filed under its URL's key), 4 earliest fragments of the 4 multi-fragment
objects, and 4 older Docs of the Vary objects that still hold an
alternate's body: one each for the two 2-alternate objects, two for the
3-alternate one (`tools/fixture/check.sh`, check 5). Each time an alternate
is added, the previous Doc stays, filed under the key of the alternate whose
body it holds. Each multi-fragment object is a 2.4 KB
vector Doc plus 1 MiB data fragments.

### Writing an object (`cyc-insert`)

What ATS writes for an HTTP object, checked against the fixture's objects
(`tools/fixture/check-insert.sh`, part 1):

- **Keys.** `earliest_key` is random, redrawn while its tag equals the URL
  key's (`Cache::open_write`); data fragment *i* has key
  `next_CacheKey` applied *i* times. The alternate's `object_key` is
  `earliest_key`.
- **Split.** With `frag = target_fragment_size - sizeof(Doc)` (1048504 by
  default), ATS writes a fragment of `frag` bytes whenever more than
  `frag + frag/4` bytes are still to come, and the rest at close
  (`openWriteMain`, `openWriteClose`). If no fragment was written by then,
  the whole body rides in the vector Doc (a single-fragment object). What
  ATS writes depends on how the body arrived; cyclone uses a fixed rule
  that reproduces all four multi-fragment objects in the fixture: a full
  fragment while more than `frag + frag/4` bytes remain, then the rest (in
  pieces of at most `MAX_FRAG_SIZE`). `frag_offsets` lists where fragments
  1, 2, ... start.
- **Docs.** Data fragments first, `hlen` 0, each filed under its own key,
  fragment 0's entry marked head. Then the vector Doc, filed under the URL
  key, head: alone, with `key = prev_CacheKey(earliest_key)`, or with the
  body, with `key = earliest_key`. `total_len` is the body length in the
  vector Doc; in a data fragment ATS writes the bytes received so far
  (1085157 in `/large/1`'s first 1048504-byte fragment), cyclone the bytes
  through that fragment. `sync_serial` is the header's; `write_serial` the
  header's at the aggregation write; checksum `DOC_NO_CHECKSUM` unless
  enabled.
- **Space.** A Doc takes `round_to_approx_size(len)`: the directory's
  approximate-size rounding (512 B units up to 32 KB, then 4 KB, 32 KB,
  256 KB units), then the stripe header's `sector_size` (4096 in the
  fixture). The padding is zeros (ATS leaves whatever its buffer held).
- **Aggregation writes.** Docs are packed into buffers of at most
  `AGG_SIZE` (4 MB) and written at `write_pos`; each write sets `agg_pos`
  and `write_pos` past it, `last_write_pos` to where it began, and bumps
  `write_serial` (`flush_aggregate_write_buffer`). Entries are inserted
  after their buffer is written. On the next start, ATS's recovery reads
  `[last_write_pos, write_pos)` as whole Docs whose `write_serial` is no
  higher than the header's, and clears entries in the 8 MB past
  `write_pos`; so the last write must stay under `RECOVERY_SIZE`, which
  `AGG_SIZE` guarantees. Docs written past `write_pos` without moving it are
  cleared by that recovery, which is also what happens to a `cyc-insert` cut
  short before its directory is written. A buffer is written when the
  next Doc would not fit; `cyclone-d --writable` also writes it early for
  a read following a store under way, which needs a fragment in it (ATS
  reads it from the buffer instead, `load_from_aggregation_buffer`;
  docs/service.md, "Reads while storing"): for a store that completes,
  the same bytes at the same offsets, in more writes; a store cut off
  after that leaves on the span the Docs a full buffer would have
  dropped.
- **Overwriting.** On a stripe that has wrapped, the space after
  `write_pos` holds the previous lap's oldest objects. ATS writes over
  them without touching their entries: once `agg_pos` passes an entry of
  the other phase, it fails `dir_valid`, and stays in the directory until
  something cleans it (`dir_clean_bucket`, at a wrap or when a segment's
  free list runs out). So does cyclone.
- **Wrapping** (`agg_wrap`). A Doc that would not fit before the stripe's
  end is not split: the buffer is written as it is, then `write_pos` and
  `agg_pos` go back to the content start, `phase` flips, `cycle` goes up,
  and `Directory::cleanup` cleans every segment, which drops the entries of
  the gap left at the end (they are now of the current phase and past
  `write_pos`). `Directory::insert` with an empty free list cleans the
  segment and starts over (`freelist_clean`, `goto Lagain`).
- **Evacuation.** Before writing, ATS copies forward the Docs in its
  preservation table that lie in the space to be written plus
  `EVACUATION_SIZE` (`evac_range`). Offline that table is empty but for
  pinned heads (`scan_for_pinned_documents`, with
  `proxy.config.cache.permit.pinning`); objects being read, the other
  source, do not exist. cyclone evacuates them as ATS does when told
  pinning is permitted (see "Evacuating pinned objects" below).
- **How much at once.** A run that comes back near where it began breaks
  recovery: an interrupted run's Docs are accepted as far as they go, and
  entries cleared from there to `EVACUATION_SIZE` further, and if that end
  lands less than `EVACUATION_SIZE` behind the `write_pos` on disk, ATS
  clears the whole stripe (`Ldone`). cyclone refuses a run that covers more
  than a lap less `2 * EVACUATION_SIZE + AGG_SIZE` (20 MB).
- **Cut short.** Before its directory is written, a run on a wrapped
  stripe has already overwritten old Docs that the old directory still
  points at. ATS's recovery walks over the new Docs (their `sync_serial` is
  the header's), around the end if they went around, and clears entries
  from the old `write_pos` to `EVACUATION_SIZE` past the last of them. The
  objects there are lost, as after an ATS crash; the rest are served.

Not reproduced: the vector's bytes (see "Writing alternates"), random keys,
how Docs fell into aggregation writes, and padding contents.

Verified by `tools/fixture/check-purge.sh` (check 20) against ATS master:
the wrapped fixture's one segment filled by `cyc-insert` (with ATS's startup
recovery applied between rounds, through `cyclone-d --writable`, since it
frees the entries just past `write_pos`), ATS asked for an object whose
bucket is in use logs the overflow and purges 1659 heads; `cyc-insert`
storing the same response into the same full directory purges the same
1659, and `cyclone-d --writable` storing it with a `PUT` too: each
directory copy in use is ATS's byte for byte (free list head, entries,
chain links), but for the new object's entry. ATS on cyclone's copy
serves the new object and the objects cyclone kept (a sample of 373),
none of the 1653 it purged, and caches more objects into that directory
and serves them after a restart. Negative control: a purge shifted by
one head (`CYCLONE_INSERT_FAULT=purge_shifted`) differs in about 4160
lines.

Verified by `tools/fixture/check-insert.sh`: `/small/1` and `/large/1`,
inserted again from the responses ATS cached (with its earliest key and
times), have ATS's head Doc fields but `hlen`, ATS's alternates, fragments
and directory entries. ATS master, started on a copy with a small object,
one of six Docs in two aggregation writes, a 1.3 MB single-fragment object
and a replaced object inserted, serves them byte for byte before and after
a restart, serves the 56 other recorded responses, logs no clearing, and
caches a new object from the origin in between. After an insert cut short
between its Docs and its directory, it serves the cache as it was. It does
not serve an insert whose `write_pos` was not advanced, nor one whose Docs
have a `write_serial` above the header's.

Verified by `tools/fixture/check-insert-wrapped.sh` on the wrapped fixture
(write position 81 MB into a 128 MB stripe, phase 1): 20 objects of 3 MB
inserted wrap it (phase 0, cycle 2). Which objects must still be served is
worked out from where their Docs start (`wrapped.py`): not in the space
written, not a head or earliest fragment in the 4 MB after the new
`agg_pos`, not in the range ATS's recovery logs that it clears. cyclone
reads the 20 and exactly the 41 recorded objects that must survive. ATS
master on an untouched copy serves exactly the 75 its recovery leaves; on
the inserted copy, the 20 byte for byte and exactly the 37 recorded objects
that must survive (36 were overwritten, 4 more cleared by its recovery). On
a copy where the insert stopped before its directory, it serves exactly the
37 its recovery leaves, and none of the 20. Cached into by ATS (300 new
objects) and restarted, it serves those and the 20. In the directory
cyclone leaves, every entry no longer trusted is one ATS leaves too (the
other phase, behind `agg_pos`), and bytes change only in the directory
copies and the space written. With 35 objects, a few MB short of the
longest run accepted, the same holds. Negative control: after a wrap that
keeps phase and cycle, ATS reads a Doc through an entry the wrap should
have invalidated and fails `doc->magic == DOC_MAGIC` (CacheVC.cc, an
assertion of the debug build used). A run of more than a lap, and inserts
over a pinned entry (one with `--replace`) without `--permit-pinning`,
are refused and change nothing.

### Evacuating pinned objects (`evac_range`)

An object written with `pin-in-cache` (cache.config) has the pinned bit
in every one of its entries, and its Docs' `pinned` field holds the time
the pin ends (`Doc::pin`). With `proxy.config.cache.permit.pinning` 1 ATS
keeps such objects alive as its write position comes round to them: it
reads their Docs and writes them again ahead of the next ones. With 0 (the
default) it writes over them like any other. The preservation table it
keeps for this lives in memory only (`PreservationTable`).

- **Scan** (`scan_for_pinned_documents`). Every pinned head entry (an
  object's vector, and a data object's earliest fragment, whose entry is
  marked head too) from `AGG_SIZE` past the write position to `2 *
  EVACUATION_SIZE` and a sixteenth of the stripe past it, of the other
  phase; entries of the current phase only where that range passes the
  stripe's end, for its part from the stripe's start. Validity is not
  checked. Entries within `AGG_SIZE` of the write position are not
  scanned: "we can't evacuate anything between write_pos and write_pos +
  AGG_SIZE". The scans run when the stripe is opened, after recovery
  (`handle_recover_write_dir`, `scan_pos` set to the write position), after
  a buffer is written once the write position is within `EVACUATION_SIZE`
  of `scan_pos` (`aggWriteDone`; each scan moves `scan_pos` a sixteenth of
  the stripe on), and at a wrap. Each scan first drops the blocks already
  evacuated that the write position has passed (`cleanup`).
- **Range** (`evac_range`). Before each aggregation write, and after
  each Doc copied into the buffer (`aggWrite` runs again), the blocks
  whose Docs start between the write position and `EVACUATION_SIZE` past
  the buffer's end: the other phase, and past the stripe's end, the
  current phase from its start. One at a time, by the table's 16 MB
  buckets, the lowest offset first in a bucket; the entry's approximate
  size is read (cut at the stripe's end), and the Doc copied ahead of the
  writers waiting (`evacuateWrite`), which widens the range by its size.
  The buffer is written only once no block is left in it.
- **What is written again** (`evacuateDocReadDone`). Not a Doc without
  `DOC_MAGIC` (ATS asserts), nor a pinned head whose pin has expired
  (`doc->pinned` before now). A head whose tag is its Doc's `first_key`'s
  is a vector: written again alone. Any other head is an earliest
  fragment: it puts every valid entry of the next key but heads in the
  table (`evacuate_fragments`), and each of those does the same for the
  one after it when it is evacuated, so a fragmented object follows its
  earliest fragment fragment by fragment. A Doc keeps its bytes but its
  serials, set as in any aggregation write; it takes
  `round_to_approx_size(len)` in the buffer. Its entry is the old one,
  size, tag, head and pinned bits kept, at the new offset in the current
  phase (`_copy_evacuator_to_aggregation`).
- **Filing** (`evacuateDocDone`). A vector's entry is overwritten in
  place (`Directory::overwrite`, the old entry must be there), and a writer
  holding the old one (`od->first_dir`) is pointed at the new one. A
  fragment's entry likewise. An earliest fragment's new entry goes to the
  lookaside instead (`dir_lookaside_insert`), once its vector is found and
  read (`evacuateReadHead`), and replaces the old entry, or is added if
  that is gone, only when the data of the fragments evacuated adds up to
  the alternate's size (`dir_lookaside_fixup`). Readers look for an
  earliest fragment there when the directory has none (`openReadStartHead`,
  `dir_lookaside_probe`). The lookaside is not written with the directory:
  an ATS stopped before an object's last fragment was evacuated is left
  with its old earliest entry, which the writes passing it invalidate, and
  the object is lost. Without its vector, or with no alternate whose
  object key is the earliest key, the earliest fragment's new copy is
  filed nowhere (`dir_lookaside_remove`).

cyclone does what ATS does with `--permit-pinning 1` (`cyc-insert`,
`cyc-delete --alternate` and `--read`, `cyclone-d --writable`;
`src/evacuate.zig`, called by the writer in `insert.zig`), and writes
over them with `--permit-pinning 0`. Each run of an offline tool is an ATS
started on the spans: a scan when a stripe is first written. Without the
option, a write that would reach a valid pinned entry, or the
`EVACUATION_SIZE` after it, is refused, as before. Where ATS writes the
evacuated Docs among the others depends on when each write and read
completes; cyclone copies them in the order above, so the layout differs,
not which Docs are evacuated. The run-length limit counts, ahead of the
write, every pinned entry in the space the run covers and
`EVACUATION_SIZE` after it, and the space they add, as written:
evacuation can take no more. With fragments about 1 MB apart, as ATS
writes them, evacuating an earliest fragment widens the range past the
next one, so a run takes a whole object at once, and the case of an
object left in the lookaside is from the source and the unit tests only.

Verified by `tools/fixture/check-evacuate.sh` (check 24) against ATS
master, on a copy of the wrapped fixture where ATS (pinning 1, a
cache.config pinning "keep" URLs for a day and "brief" ones for a second)
cached four small pinned objects (each body in its vector Doc), one of
seven fragments and two pinned for a second, then wrapped and stopped 18
MB short of them; and on a second copy, the same objects cached just after
a wrap, at the stripe's start, and the write position taken on to 18 MB
short of its end, so that the writes cross it (the scan's current-phase
part, the second `evac_range`, the scans at a wrap). On each, ATS caching
12 objects of about 4 MB on a copy, past them, evacuates 12 Docs (14 read: the two expired pins are not written
again), and serves the "keep" objects and the 12, not the "brief" ones;
with pinning 0, none of the pinned ones. `cyc-insert` writing the same 12
responses on copies evacuates the same 12 Docs and skips the same two
with `--permit-pinning 1`, refiles the fragmented object's earliest
fragment from the lookaside, leaves the same valid pinned entries as ATS
(bucket, size, tag, head and pinned bits; not where they are, nor so the
phase: one fragment ATS evacuated just after the wrap cyclone evacuated
just before it), and ATS serves what it served after its own writes;
with 0 also. ATS serves every recorded object as cyclone reads it
after ATS's startup recovery, which cyclone predicts. Without the option,
the 10 objects whose writes would reach a pinned one are refused (this,
`cyclone-d` and the negative control on the first copy only).
`cyclone-d --writable --permit-pinning 1` storing the 12 with `PUT`s
serves the pinned objects meanwhile, and ATS after it stops; without the
option, those 10 `PUT`s are 409. Negative control: pinning permitted and
nothing evacuated (`CYCLONE_INSERT_FAULT=no_evacuate`): ATS serves no
"keep" object. Not reached by the check: an evacuation the writes pass
before an object's last fragment (unit tests), a writer whose object's
head is moved meanwhile (unit tests, from the source), a reader finding
an earliest fragment in `cyclone-d`'s lookaside, a pinned head within
`AGG_SIZE` of the write position at a scan (not evacuated, as in ATS).
Readers' blocks and hit evacuation: below.

### Readers (`begin_read`) and hit evacuation

The preservation table has a second source, whatever the pinning: ATS's
reads. A read of an object whose body is not in its vector (for HTTP,
`f.single_fragment` is set only for a body in the vector, or an empty
one) reads the earliest fragment whole before it answers
(`openReadStartEarliest`), then holds it in the table
(`StripeSM::begin_read`, `PreservationTable::acquire`: a block of the
earliest entry with one reader and the earliest key; a block there
already gains a reader only if readers hold it) until the read is closed
(`close_read`, `release`: the last reader's block is freed, evacuated or
not). Each later fragment's entry is probed when the read gets there
(`openReadMain`), its Doc read whole.

When the writer's range reaches such a block (`evac_range`), its Doc is
read and written again like any other, but `evacuateDocReadDone` and
`evacuateDocDone` treat it as neither a vector nor an earliest fragment to
refile (no `evacuate_head`): the copy is written and filed nowhere, since
the reader has the Doc already. Its next fragment goes into the table
(`evacuate_fragments` with `force` off, the block having readers), with
no earliest key, and each of those, evacuated in turn, adds the one after
it (now with `force`): moved and filed over their old entries. So the
reader finds each fragment where it went, and finishes; the object itself
is lost once the writer passes its earliest fragment and its vector.
The evacuator finds its block again by offset after the read ("nasty
beeping race condition"): one a reader released meanwhile is not
evacuated. A pin is checked only on a block no reader holds
(`b->f.pinned && !b->readers`), and a scan or force takes a reader's block
over (`readers = 0`).

Hit evacuation (`proxy.config.cache.hit_evacuate_percent`, 0 by default;
`hit_evacuate_size_limit`, 0: no limit) adds to that: a read whose earliest
fragment lies within that share of the stripe's data blocks past
`write_pos + AGG_SIZE` (`within_hit_evacuate_window`, from the stripe's
start once that passes its end) and whose alternate is no larger than the
limit sets `f.hit_evacuate`; when it is closed, if its vector's and
earliest fragment's entries are still valid, both are forced into the
table (`force_evacuate_head` with each entry's pinned bit), before its own
block is released. They are then evacuated as a pinned object's are: the
vector filed over its entry, the earliest fragment through the lookaside
once its fragments add up to the alternate's size. Only a read closed
without an error counts (`closed > 0`): HttpSM closes a cache read with
`EHTTP_ERROR` (`closed = -1` in `CacheVC::do_io_close`) when it fails
(`tunnel_handler_cache_read`) or its client goes while the cache still
produces (`chain_abort_all`), and through `HttpCacheSM::close_read`
otherwise, after the body or when none was sent; a 304 or 412 answered
from the cache is a read too (`build_response_from_cache`:
`INTERNAL_CACHE_NOOP`, the cache read never tunnelled and closed by
`kill_this`'s `end_both`, so with `closed > 0`).

cyclone-d --writable does both (`object.BodyReader`: `open`, `close`;
`evacuate.Table.acquire`, `release`, `hitEvacuates`;
`--hit-evacuate-percent`, `--hit-evacuate-size-limit`): the table is the
stripe's from its start, readers change it under the stripe's lock. A
reader reads each Doc whole before sending any of it, as ATS's does. Where
cyclone differs: the 304 or 412 read is opened only with hit evacuation
on (without it, opening and closing changes nothing); a read counts
unless reading failed or the body was not all taken, so a client gone
after the last bytes were written to its socket counts where ATS, still
producing into its buffers, might not, and so does one gone before any
of the body was pulled; the entries are checked valid
before forcing with laps counted (`dir.stillValid`), stricter than
`dir_valid`; an unsatisfiable
range is answered without reading the earliest fragment (see "A read that
finds no first fragment"), the alternate then read again without the
range for hit evacuation (`touchUnranged`); the run since the last sync is checked again
before each buffer is written, since readers can add to what evacuation
writes after a store was checked.

Verified by `tools/fixture/check-readers.sh` (check 25) against ATS master
on copies of the wrapped fixture. ATS, with flow control on so that it
reads as the client takes the body, serves `/large/31` (four fragments,
its earliest 12 MB ahead of the write position) at 60 KB/s while it caches
eight objects of about 4 MB past it: the read gets the whole body; ATS
evacuates its four Docs, the earliest written again but left (its key a
miss after), the three others moved (hits); a later read misses (504).
`cyclone-d --writable` reading the same object, paused before its second
fragment while the eight are stored, sends the whole body, evacuates four
Docs with one held, leaves the same four keys as hit or miss as ATS did,
and ATS on its copy serves the object and the eight as after its own
writes, and every recorded object as cyclone predicts after its recovery.
Negative control: readers holding nothing (`CYCLONE_READ_FAULT=unheld`),
the read is cut short. With hit evacuation at 10%, ATS reading the object
at full speed then caching the eight evacuates its five Docs (the
earliest refiled from the lookaside) and serves it after; cyclone-d does
the same (five evacuated, one refiled, the same keys, ATS on its copy
serving it). With a size limit of 3000000 bytes (the object has 3272797),
neither evacuates anything, and both miss; with the read given up by its
client after 3 s at 60 KB/s, the same (negative control, done by hand:
forced whatever the close, cyclone-d evacuates five Docs and serves the
object). On a Release ATS (`ATS_RELEASE`, the script's `RELEASE=1`) the
counts are not compared, as it logs none; the reads, fragment keys,
what is served after and ATS on cyclone-d's copy are. Ranges read by cyclone-d --writable inside the first fragment,
in the second, across their boundary and at the end are the object's
bytes. A 416 (a range past the end), a 304 (If-Modified-Since) and a
412 (If-Match) answered from the cache, with hit evacuation at 10%: ATS answers them
from its read (only-if-cached, so not from the origin) and evacuates the
same five Docs, one refiled, and serves the object after; cyclone-d the
same (negative control: before `touchUnranged`, the 416 evacuated
nothing and the object was lost). Unit tests: a reader's block
evacuated and left, its fragments moved; released while its Doc is read;
taken over by a scan; the hit window around the stripe's end. Not reached
by a check: several readers of one
object.

### Adding an alternate to a cached object (`CacheVC::updateVector`)

When ATS writes a response for a URL it has cached already, it reads the
object's vector first (`openWriteStartDone`: the first valid entry whose
Doc has `first_key` equal to the URL key; a Doc for another key is a
collision and the probe goes on; a head that does not decode fails the
write). Then, with the new alternate's data fragments written as for a
new object:

- **Which alternate.** After revalidating an alternate and getting a 200,
  ATS replaces that alternate where it is in the vector (`f.update`,
  `update_key`, found by object key). Otherwise the new alternate goes at
  the end; first, if the vector holds `max_alts` already
  (`proxy.config.cache.limits.http.max_alts`, 5, and only when over 1),
  alternate 0 is removed (`write_vector->remove(0)`). The other alternates
  stay as they were, their bodies where they were.
- **The old head's body.** If the old head Doc held a body
  (`single_fragment`, `data_len == total_len`), its alternate
  (`single_doc_key`, the Doc's `key`) still reads it there: the new head
  overwrites the URL key's entry, so ATS files an entry under
  `single_doc_key` pointing at the old head, a copy of the old head's
  entry (head flag, phase and size kept) with that key's tag
  (`move_resident_alt`), if it is still valid then. Not when that
  alternate was the one replaced or evicted. And not when its body is
  under `proxy.config.cache.alt_rewrite_max_size` (4096) and the new
  alternate's body went to data fragments: then that body is copied into
  the new head, which takes its key and its length as `total_len`
  (`rewrite_resident_alt`).
- **The new head.** The whole vector, with the new body when it fits (key
  `earliest_key`), or alone (`prev_CacheKey(earliest_key)`), or with the
  rewritten resident body. Its entry replaces the old head's in place
  (`Directory::overwrite`: the entry in the bucket with the key's tag and
  the old entry's offset and phase), or is inserted if that is gone. The
  moved entry is inserted after.

cyclone stores a response for a cached URL the same way (`planStore` in
`src/insert.zig`). The alternate replaced is the one ATS would select for
the stored request (`SelectFromAlternates`), as when ATS revalidates it;
with none selected, the response is added. ATS would not write at all
while the selected alternate is fresh; a store always does. The stored
request's Accept-Encoding is normalized first, as ATS normalizes the
client's request before the cache sees it (`normalize_ae`, 1 by default):
ATS stores that request, so in the fixture `/vary/1`'s `br` and
`identity` requests share one alternate, stored without Accept-Encoding.
The kept alternates are encoded again (see "Writing alternates"), not
copied. Header-only updates after a 304 and alternate deletes are below.
The vector rewrite a read does when an alternate's body is missing
(`openReadStartEarliest`) is below ("A read that finds no first
fragment").

From the source only, not reached by a check: the moved entry skipped
when the old head is no longer valid (a wrap overwrote it during the
run), `overwrite` falling back to an insert when the old head's entry was
cleaned or purged meanwhile, a tag collision passed over while looking
for the cached head, a head that does not decode (refused, as ATS fails
the write). (An old head with `total_len` 0, left by a 304 update, counts
as holding a body; check 22 reaches it.) One difference: `cyc-insert` reads every
cached vector before it writes anything, so in a run of several objects,
one whose old head an earlier object of the same run overwrites keeps
its other alternates, where ATS, reading the vector only when it starts
that write, would find the object gone and write it fresh. Those whose
bodies were overwritten too fail when read, and ATS drops them from the
vector as it does any alternate it cannot read.

Verified by `tools/fixture/check-alternates.sh` (check 21) against ATS
master: on copies of the wrapped fixture, ATS caches `/alts/N` for some
languages, then one more on one copy, while `cyc-insert` stores the same
response (with ATS's earliest key, times and request fields) on the other,
after the startup recovery ATS applies. In seven cases (a small resident
body moved, a small one rewritten into the new head, a large one moved;
alternate 0 evicted at `max_alts` 2, resident or not; an alternate
revalidated and replaced, resident or not) the head Doc's fields but its
length, every alternate, where each body is read, and every directory
entry of the object, offsets included, are ATS's; but data fragments'
`total_len`, as for any insert. ATS on cyclone's copy serves every
alternate kept, byte for byte, with the origin refusing, and no evicted
one; it caches a third alternate into one of them and serves all three
after a restart. `cyclone-d --writable` storing the same response with a
`PUT` gives a copy ATS serves too. Negative controls: without the moved
entry, the object differs and ATS no longer serves that alternate; with
`--max-alts 5` against ATS's 2, the object differs.

### New headers after a 304 (header-only update)

When ATS revalidates an alternate and the origin answers 304, the
transaction merges the 304's fields into the cached response
(`HttpTransact::merge_and_update_headers_for_cache_update`: the stored
request becomes the one sent to the origin, Age, ETag and Expires are
dropped unless the 304 has them, the 304's fields replace or join the
cached ones but Content-Length, Transfer-Encoding, Set-Cookie,
Content-Type, Warning, hop-by-hop fields and those its Connection field
names, and a 304 without a Date gets the request time). Then `HttpSM::issue_cache_update` hands the
cache the merged alternate (`set_http_info`) and closes the write with no
data: `updateVector` with `f.update` set and `total_len` 0.

- **The alternate.** It takes the place of the one the client's request
  read (`update_key`, found by object key, so nothing is evicted at
  `max_alts`), with the new headers and times, the old object key and
  size (`set_http_info`) and the old fragment offsets
  (`copy_frag_offsets_from`). No data is written.
- **A resident body.** `move_resident_alt` is not cleared, even when the
  updated alternate is the one whose body the old head holds (`total_len`
  is 0). That body is copied into the new head when under
  `alt_rewrite_max_size` (`rewrite_resident_alt`, allowed for a
  header-only update as for a body in fragments), else its entry moves to
  its own key, as above.
- **The new head.** The whole vector, with the rewritten body, or alone:
  keyed `prev_CacheKey(earliest_key)`, with `total_len` 0. Such a head
  satisfies `single_fragment`, so the next update treats it as holding an
  empty body: copied (it is under 4096), or, when the next write is a new
  alternate small enough to ride in its own head, its entry moved.
- **Empty objects.** New headers saying the body is empty (Content-Length
  0, or not a number, or a 204) set `f.allow_empty_doc`; for an empty
  alternate (an empty object revalidated) see "Empty objects" below.
  Such headers for an alternate that has a body, which ATS would empty
  (its fragment offsets dropped), are refused: no check reaches them.

cyclone takes the merged head, not the 304: the merge is the
transaction's, and a proxy in front of `cyclone-d` does it (PLAN.md,
Phase 4). `cyc-insert --headers-only` and `cyclone-d`'s `PATCH
/v1/object` take a response head alone and update the alternate the
stored request selects (`planHeaders` in `src/insert.zig`); a URL not
cached, or no alternate selected, is refused, as ATS would not have
opened the update.

ATS's vector after the update is longer than cyclone's encoding of the
same headers: 272 bytes in check 22's first case, with every field of
both alternates decoding the same. `HdrHeap::marshal` copies a heap as it
is, dead objects included (see "Writing alternates"), and the merge
leaves some (replaced values, the request set anew); which ones make up
those bytes was not traced. When the difference crosses a size unit,
ATS's head entry records a larger approximate size than cyclone's; each
is right for its own Doc. If it ever moved a later Doc in a multi-step
case, offsets would differ from there on: not a fault of either side.

Verified by `tools/fixture/check-revalidate.sh` (check 22) against ATS
master: on copies of the wrapped fixture, ATS caches `/rev/N` (as `/alts/N`,
with an ETag the origin answers 304 to and an `X-Rev` field it counts
up), then revalidates on one copy while `cyc-insert --headers-only` stores
ATS's merged head (with its times, request fields and head key) on the
other, step after step. In four cases (a small resident body rewritten; a
large one moved, then updated again over the vector-only head; a body in
fragments, then a new alternate over that head; another alternate's
resident body kept at `max_alts` 2) the object is ATS's after every step,
as check 21 compares it, but a head entry's approximate size, compared
with its own Doc's. ATS's own copy shows a header-only update each time
(the head moved; the alternate's key, size and offsets kept; a new
`X-Rev`), `cyc-doc` reads every alternate of it whole, and ATS serves
cyclone's copy as its own (status, body, `X-Rev`) with the origin
refusing. `cyclone-d`'s `PATCH` gives a copy ATS serves too. A URL not
cached, a request selecting no alternate, headers emptying an alternate
that has a body and bytes after the head are refused, by `PATCH` (404, 404, 409, 400) and by `cyc-insert`
(the span unchanged byte for byte). Negative controls: without the moved entry, and with the 304 stored as a whole
response (its fragments written again), the object differs.

### Empty objects (`f.allow_empty_doc`)

ATS master caches a response with an empty body (Content-Length 0, a 204,
or no length and no bytes; `CacheVC::set_http_info`, `do_io_write` with
0 bytes, `do_io_close`), since "Cache empty chunked responses" (#13410).
`openWriteClose` sends such a write, with `total_len` 0, to `updateVector`
instead of aborting it, and the head Doc carries no data:

- **A new object, or a new alternate.** The head Doc is keyed with
  `earliest_key`, as one holding its body (`update_document_key`: `doc->
  data_len() || f.allow_empty_doc`), with `total_len` 0; the alternate's
  object key is `earliest_key` and its size 0, no fragment offsets. A
  resident body of the old head is refiled under its key, never copied
  (no fragment was written).
- **An empty body replacing an alternate** (`f.update`). The alternate
  keeps its object key: `set_http_info` gives it `update_key`, and only a
  write of data turns it into `earliest_key` (`CacheVC::die`: `f.update &&
  total_len`). So the head Doc's key (`earliest_key`) is not the
  alternate's. If that alternate's body was the head's, it is neither
  copied nor moved (`update_key == od->single_doc_key`); another resident
  body under `alt_rewrite_max_size` is copied into the head
  (`rewrite_resident_alt`: `f.update && !total_len`), which then takes
  its key.
- **New headers for an empty alternate** (a 304 for an empty object):
  the same, the head Doc keyed with `earliest_key`, not the key before it.
- **Reading.** An alternate of size 0 is read from the head alone, its
  first fragment never looked for (`openReadStartHead`: `doc_len == 0`),
  so it is never dropped from the vector by a read.

cyclone does the same in `cyc-insert`, `cyclone-d`'s `PUT` and `PATCH`
(`dataPieces`, `planUpdateBody`, `planHeaderUpdate` in
`src/insert.zig`). Verified against ATS master by check 21 (an empty
object alone; after `s`, `l`; before `s`; replacing an empty alternate,
the head's own and not; `cyclone-d`'s `PUT`, again as a replacement, and
`PATCH`, each read back live, and ATS serving the copy) and check 22 (a
304 for an empty alternate in three layouts; another alternate's update
and delete with the empty one resident; the empty one deleted last; an
alternate with a body replaced by an empty 200, `X-Empty` to the origin:
the head's own, a fragmented one with a small body copied in, and one
with a larger body's entry moved): the objects and directory copies as
ATS's, and ATS serving cyclone's copies alike, the empty alternates as
200s with no body. Negative controls: the replacement keyed with the new
earliest key (`empty_new_key`), and the head keyed as a vector alone
(`empty_prev_key`, for a store and for a 304). Unrefereed: a 204, and a
body-less response with no length (the origin sends neither).

### Deleting one alternate

When ATS revalidates an alternate and the origin's answer may not be
cached (a 200 with `no-store`, say; or a cacheable one to a HEAD), the
transaction's cache action is `CacheAction_t::DELETE`
(`handle_cache_operation_on_forward_server_response`), and
`HttpSM::perform_cache_write_action` closes the write it opened for the
update with no alternate set (`close_write`). `updateVector` then runs
with `f.update` and `!alternate.valid()`:

- **The vector.** The alternate the client's request read (`update_key`,
  found by object key) is removed. If none is left, the head's entry
  (`od->first_dir`) is removed (`directory.remove`) and nothing is
  written. If the alternate is no longer there, nothing changes.
- **Eviction.** `alternate_index` is then `CACHE_ALT_REMOVED` (-2), below
  0, so the `max_alts` test that runs before every vector write still
  evicts alternate 0 when `max_alts` or more are left: a vector cached at
  a higher `max_alts` loses two alternates to one delete.
- **A resident body.** When it is the deleted alternate's own
  (`update_key == single_doc_key` with `!vec`), `move_resident_alt` is
  cleared: it is neither copied nor moved, and goes with the old head.
  Another alternate's is copied into the new head under
  `alt_rewrite_max_size`, else its entry moved, as for a header-only
  update.
- **The new head.** The rest of the vector, keyed as a header-only update
  keys it.
- **The deleted alternate's fragments** keep their entries, unreachable,
  until the writer passes them.

`HttpSM` also removes the object's legacy key when
`proxy.config.http.cache.try_compat_key_read` is on (0 by default;
`do_cache_delete_compat_alts`); that is not ported.

`cyc-delete --alternate` and `cyclone-d`'s `DELETE
/v1/object?url=U&alternate=1` delete the alternate a GET with the given
request fields selects (`planAltDelete` in `src/insert.zig`); a URL not
cached, or no alternate selected, is refused. In `cyclone-d` it is a
write, as in ATS (`open_write`): refused (409) while the URL is being
stored, where a whole-object `DELETE` (`Cache::remove`) goes through.

Verified by check 22 against ATS master, with the origin answering
`no-store` to a request carrying `X-No-Store`: ATS deletes on one copy and
`cyc-delete --alternate` on the other, and the object, its directory
entries and the directory copy are ATS's after the step in five cases:
the resident alternate deleted (a vector-only head); a fragmented one,
the small resident body copied; a fragmented one, a resident body over
4096 bytes moved; the last one (the head entry removed); and one of three
cached at `max_alts` 5 deleted at `max_alts` 2 (alternate 0 evicted too,
in ATS as here). ATS's own copy shows the alternate gone and the others'
keys kept, and ATS serves cyclone's copy as its own, the deleted
alternates as misses. `cyclone-d`'s `DELETE` gives a copy ATS serves;
misspelt or misplaced parameters are refused (400) with nothing removed,
and a delete during an upload of the URL is 409. Negative controls: the
whole object removed instead, no moved entry, and the deleted
alternate's resident body kept: each differs from ATS.

### A read that finds no first fragment

ATS's read of an alternate whose body is not in the head Doc reads its
first data fragment before answering (`openReadStartHead` goes to
`openReadStartEarliest`). When no entry for that fragment's key passes
`dir_agg_valid` (gone; overwritten, the write position past it; or less
than `AGG_SIZE`, 4 MB, ahead of `agg_pos`, where a running ATS's next
writes go), the read "rewrites the vector", unless another writer has
the object (`open_write` fails, and the read just misses):

- **The vector.** The alternate the read selected is removed, by its
  index. If none is left, the head's entry is removed and nothing
  written; the read misses.
- **No `updateVector`.** The head Doc is written straight away
  (`do_write_call`, then `openReadVecWrite`): nothing is evicted at
  `max_alts`, and no resident body is copied into the new head
  (`write_len` 0). Its `total_len` is 0, and its key is random:
  `earliest_key` is cleared, so `update_document_key` draws one whose
  tag differs from `first_key`'s.
- **The old head's entry** is copied to the old head Doc's own key
  (`move_resident_alt`) when that Doc's `total_len` is above 0, the test
  here, where a writer tests `single_fragment()`. So it is copied for a
  head holding a resident body, and also for a vector-only head written
  with a fragmented alternate, whose `total_len` is that alternate's
  size: an entry under a key no alternate has, pointing at a Doc with no
  body. It is not copied for a head left by a header-only update
  (`total_len` 0). The entry copied is the read's `dir`: the last one the
  probe for the first fragment returned, or the head's when it returned
  none; and it is filed without the validity check a writer makes. The
  probe returns a tag collision, and the fragment's own entry when it is
  within the 4 MB ahead of `agg_pos`: the old head's key then points at
  that fragment, so the alternate refiled there is lost too.
- **Filing.** The new head goes over the old one only if that entry is
  still there (`overwrite` with `must_overwrite`); a writer would insert
  it anyway.
- **Then** ATS selects again from what is left (`SelectFromAlternates`)
  and, if one fits, reads from the start, which may rewrite the vector
  again; if none fits, the read misses (`ECACHE_ALT_MISS`).

`cyc-delete --read` does this offline for the alternate a GET with the
given request fields selects (`planReadRewrite` in `src/insert.zig`; one
rewrite per run, nothing when the alternate has its first fragment), and
`cyclone-d --writable` on a `body` read that chooses its alternate,
again until one is whole or none fits, a read whose range is
unsatisfiable included (ATS opens the read, the earliest fragment's
probe included, before it looks at the range).

The rewrite's place in ATS's aggregation queue is not ported, and could
not be checked. ATS pushes the rewriting CacheVC on the front of the
stripe's pending writers (`add_writer` with `f.evac_vector`), where other
writers are appended and evacuators go after the evacuators at the front
(`evacuateWrite`). A writer only waits in that queue while the stripe's
`io` is busy: `handleWrite` calls `aggWrite` at once otherwise, which
copies the queue into the buffer until a writer does not fit, and
`aggWriteDone` calls it again when anything waits. So the front only
matters for a rewrite that arrives during an aggregation write or an
evacuation read with other writers, or an evacuator that did not fit,
already waiting: the vector is copied ahead of them. Alone, it goes where
any writer would. In cyclone that sole-writer case is what happens:
`Writer.add` returns only once its evacuators are copied, so none waits
between writes, and the rewrite's Docs land where ATS's do (check 22
compares them). Writers waiting during a write are, in cyclone-d, stores
waiting for the stripe's lock while it is held across the write. A real
port would need ATS's queue, with the write done outside the lock. Even
then nothing could check it: ATS logs a writer only when it is copied
(`agg_read` "copying"), not when it joins the queue, so ATS's order
cannot be told from arrival order. What it changes is the order of Docs
in the buffer and how long the read waits; `openReadVecWrite` files the
new head and a moved resident alternate either way, so nothing is lost.
(ATS master 5c9ba32006 and 2bae2ed8a7, `StripeSM.cc` and
`CacheWrite.cc`.)

### Entries a read removes

ATS's read removes directory entries in three more places, all ported to
`cyclone-d --writable` reads that choose their alternate (`body`, not
`object`, not with `alt`):

| where | what ATS's read finds | what it removes |
|---|---|---|
| `openReadStartHead` | a head candidate passing `dir_agg_valid` whose Doc is not `DOC_MAGIC` | that entry; the probe starts again |
| `openReadStartEarliest` | the same for the earliest fragment | that entry; the probe starts again (and with none left, the vector rewrite above) |
| `openReadReadDone` | a later fragment missing (no writer), or the first valid candidate's Doc not `DOC_MAGIC` before one with the key | the earliest fragment's entry ("Document ... truncated .. clearing"); the read fails |

A Doc is not `DOC_MAGIC` for the reader when its magic is wrong, or when
`handleReadDone` sets `DOC_CORRUPT`: a future version, or a length that
does not fit what was read when the Doc has the key as `first_key` or
`key` (another's stays a collision) (`Candidate.corrupt`,
`Probe.corruptAhead`, `Probe.corruptFirst`). Checksums
(`enable_checksum`, off by default) are not checked. A debug build of
ATS asserts on a wrong magic in `handleReadDone` before any of this.

The head and earliest removals change nothing that is served: cyclone's
probe goes on past such a Doc as ATS's does after removing it. The later
fragment's applies to a GET whose answer reads the body (200 or 206),
not a HEAD or a 304: ATS reads no body for those, and removes it when its
read reaches the fragment, not before. ATS answers such a read as a hit
(it opened the read: the head and the earliest fragment), sends the body
up to the failing fragment and closes the connection; so does cyclone-d,
with or without `--writable` (`Chain.cutAt`; the entry removed only with
it, through `BodyReader.on_truncated`). Every read (cyc-doc and the tools too) now
stops at a later fragment whose first valid candidate is corrupt, where
it went on to a later candidate before, as ATS's read does.

Verified by `tools/fixture/check-readdrop.sh` (check 30) against ATS
master on the wrapped fixture's /large/31 (four fragments): a head Doc
of a future version, a head Doc too long for its entry, an earliest
fragment of a future version, a later fragment of a future version or
with another key (two reads: the earliest entry, then the head), and
an unsatisfiable range with the earliest fragment lost, a range inside
the damaged fragment (the earliest's entry removed) and one before it
(nothing removed), and a later fragment changed while cyclone-d's read is
paused before reaching it (the body cut short there, as ATS's is, and the
same entries removed). The answers are compared too: the status, and for
a hit the body bytes that arrived before the connection closed (2097008
of 3272797 when fragment 2 fails, then the connection closed, with
Content-Length 3272797; a 206 for the range inside it with no bytes; the
200 of the HEADs), the same from cyclone-d without `--writable`; and a
304 and a 412 for conditional GETs of the damaged object, nothing
removed. With a Release ATS (`ATS_RELEASE`), a head's and a
later fragment's magic wrong, too. After ATS's
read and cyclone-d's, the directory copies they write are equal (free
list head and every entry); each differs from the one cyclone-d writes
with no read, which a cyclone that removed nothing would leave. Two
HEADs remove nothing past the head, in both.

Verified by check 22 against ATS master. `cyc-insert` laps the stripe
until a 16 MB alternate's first fragment is lost to a read while the head
and the other alternates' first fragments are not: the write position
past the fragment, or (two more cases) short of it by less than the 8 MB
ATS's startup recovery clears past the write position. ATS reads it
(only-if-cached: 504 after the rewrite) on one copy and `cyc-delete
--read` rewrites the other with ATS's head key, and the object, its
entries and the directory copy are ATS's in six cases: a resident body
in the head (refiled), a vector-only head with a fragmented alternate's
`total_len` (refiled all the same), each both ways; a head after a
header-only update (nothing refiled); and the last alternate (the head
entry removed). ATS serves cyclone's copies as its own. `cyclone-d`'s GET of the lapped
copy drops the alternate (`X-Cyclone-Dropped`) and misses, the rest read
back live and served by ATS; during an upload of the URL it drops
nothing. Negative controls: no refiled entry (`no_move`), and refiling
by `single_fragment()` (`read_move_single`): each differs from ATS. Two
paths have no fixture case. The fragment's own entry refiled (the
fragment within 4 MB ahead of `agg_pos`) arises only in a running
process: across a restart, recovery has cleared that entry. And the
selection again that serves another alternate after a rewrite needs two
alternates one request fits, where with `Vary` a stored request must
match exactly.

## Alternates (`HTTPInfo`)

An HTTP head Doc's header (`hlen` bytes) is a `CacheHTTPInfoVector`: one
marshalled alternate after another until the header ends
(`CacheVC::unmarshal_http_info`). Each is a C++ struct copied byte for byte
(x86-64), with pointers turned into offsets. The offsets below are checked
against the compiled structs: `tools/ats-httpinfo/build.sh` writes
`src/testdata/hdr_layout.txt`, and a unit test compares
`src/format/http.zig` with it.

```
HTTPCacheAlt                 248 bytes (HTTP_ALT_MARSHAL_SIZE)
fragment offset table        u64 × count, only if count > 4
request HdrHeap              rounded up to 8
response HdrHeap             rounded up to 8
well-known-string identity   u64, only with magic MARSHALED_WKS
```

### `HTTPCacheAlt` (248 bytes, MD5 build)

| off | type | field | notes |
|---:|---|---|---|
| 0 | u32 | `m_magic` | `0xdcbadeee` MARSHALED_WKS (24.3+), `0xdcbadeed` MARSHALED (older) |
| 4 | i32 | `m_writeable` | 0 |
| 12 | i32 | `m_id` | |
| 16 | i32 | `m_rid` | |
| 20 | key | `m_object_key` | the alternate's earliest key: its first data fragment |
| 36 | i64 | `m_object_size` | as two i32 halves, low first |
| 48 | ptr | `m_request_hdr.m_heap` | offset of the request heap from the alternate, 0 if none |
| 112 | ptr | `m_response_hdr.m_heap` | same for the response |
| 176 | i64 | `m_request_sent_time` | Unix seconds |
| 184 | i64 | `m_response_received_time` | |
| 192 | i32 | `m_frag_offset_count` | number of fragments − 1 |
| 200 | ptr | `m_frag_offsets` | offset of the external table, used if count > 4 |
| 208 | u64×4 | `m_integral_frag_offsets` | used if count ≤ 4 |

Fragment offset *i* is the body offset where fragment *i+1* starts. In the
fixture every fragment holds 1048504 bytes of data (1 MiB less the Doc).

Before cache version 24.2 (`CACHE_DB_FRAG_OFFSET_TABLE_VERSION`), the external
table held only the offsets past the first 4, and the first 4 stayed in the
integral slots (`HTTPInfo::unmarshal_v24_1`). Those Docs also predate
MARSHALED_WKS. The offsets for a FIPS build (32-byte keys) are not verified, so
cyclone refuses to decode alternates with `--hash sha256`.

The bytes each part takes are summed the way ATS does: 248, plus the
external table, plus each heap rounded up to 8, plus the identity. The parts'
positions come from their offsets.

### `HdrHeap` (marshalled)

| off | type | field | notes |
|---:|---|---|---|
| 0 | u32 | `m_magic` | `0xdcbafeed` MARSHALED |
| 16 | ptr | `m_data_start` | 136, the end of this header |
| 24 | u32 | `m_size` | end of the object area |
| 28 | u8 | `m_writeable` | 0 |
| 40 | u32 | `m_free_size` | 0 |
| 64 | ptr | `m_ronly_heap[0].m_heap_start` | == `m_size`: the strings follow the objects |
| 72 | i32 | `m_ronly_heap[0].m_heap_len` | |

The heap is `m_size + m_heap_len` bytes. ATS checks it as above
(`HdrHeap::check_marshalled`). Every pointer inside it, to an object or a
string, is an offset from the heap's start. All strings are copied into the
heap; well-known strings are stored as strings too, so decoding needs no
token table. 24.3 objects carry the writer's table identity only so ATS can
rebuild its well-known-string indexes.

Objects follow each other from `m_data_start`, each starting with a u32
`HdrHeapObjImpl`: type in bits 0–7 (1 raw, 2 URL, 3 HTTP header, 4 MIME
header, 5 field block), length in bits 8–27. The first HTTP header object is
the header.

| object | field offsets |
|---|---|
| `HTTPHdrImpl` (48) | polarity i32 @4 (1 request, 2 response); version u8 major, u8 minor @8; request: URL ptr @16, method ptr @24, len u16 @32; response: reason ptr @16, len u16 @24, status i16 @26; fields (MIME header) ptr @40 |
| `URLImpl` (112) | u16 lengths @4.. and pointers @24.. for scheme, user, password, host, port, path, params, query, fragment |
| `MIMEHdrImpl` (592) | first field block inline @64 |
| `MIMEFieldBlockImpl` (528) | freetop u32 @4; next block ptr @8; 16 slots of 32 bytes @16 |
| `MIMEField` (32) | name ptr @0; value ptr @8; name len u16 @26; u32 @28: value len bits 0–23, readiness bits 28–29 (2 = live) |

The fields of a header are the live slots below `freetop` in each block of
the chain, in order. Deleted fields stay in their slots; ATS added `Via` to
the stored request and then deleted it, so it is in the string heap but not
in the header.

Verified on the fixture: `tools/ats-httpinfo/build.sh ATS_SRC BUILD FIXTURE`
decodes every head Doc with ATS's own `HTTPInfo::unmarshal`
(`alts_golden.txt`), and check 6 of `tools/fixture/check.sh` compares all 54
alternates field by field with `cyc-doc fragment`. That includes a 9-fragment
object, whose 8 offsets need the external table.

Field names are stored as the origin sent them (`ETag`). ATS's
`MIMEField::name_get()` gives its own spelling for a well-known name
(`Etag`), so names compare without case against ATS's decoding (check 6).

### Writing alternates (`src/format/marshal.zig`)

cyclone encodes an alternate from decoded headers so that ATS master's
`HTTPInfo::unmarshal` reads back the same headers, with the same derived
state, as if ATS had parsed and stored them itself. The bytes differ from
ATS's: `HdrHeap::marshal` copies a header's heaps as they are, dead objects
and abandoned strings included, so ATS's output depends on how the header
was built. cyclone writes each heap compactly: the 136-byte header,
`HTTPHdrImpl`, `URLImpl` (requests), `MIMEHdrImpl` with its inline field
block, the other field blocks, then every string once, in that order.

| part | what cyclone writes |
|---|---|
| `HTTPCacheAlt` | magic `MARSHALED`, so no identity follows; `m_unmarshal_len` −1; the rest of each `HTTPHdr` (cached host, port, URL) zero, as newly constructed; the fragment table in full after the alternate when count > 4, and the first 4 offsets in the integral slots too |
| `HdrHeap` | only the fields `check_marshalled` reads, the rest zero |
| well-known-string indexes | −1 (method, scheme, each field), presence bits 0, accelerators all ones. With magic `MARSHALED` the reader rebuilds them all from the strings (`recompute_alt_wks_indices`) |
| duplicate fields | chained in slot order through `m_next_dup`, the first one flagged `DUP_HEAD` (1); names compared ASCII case-insensitively (`mime_hdr_field_attach`) |
| `COOKED` flag (2) | on every `Cache-Control` and `Pragma` field (`mime_field_name_set`) |
| cooked values | computed as below (`MIMEHdrImpl::recompute_cooked_stuff`); `m_free_slot` −1 |
| URL | `m_port` from the port's leading digits, and a port beyond 65535 dropped (`URLImpl::set_port`); `m_url_type` 0 without a scheme, 2 for `https` and `wss` in any case or exactly `https+unix`, else 1 (`URLImpl::set_scheme`); `m_clean` 1; `m_path_is_empty` as given; no printed string |
| field slots | `n_v_raw_printable` 0, readiness live, no empty slots |

ATS distinguishes a missing string (null pointer) from an empty one, and
cyclone keeps the difference where its parser makes one: a query or fragment
after a bare `?` or `#`, a status line with a reason that is empty
(`HTTP/1.1 204 `) rather than absent (`HTTP/1.1 304`), and field values,
which are never null. Every other empty string is a null pointer.

**Cooked values.** `MIMEHdrImpl` keeps a digest of `Cache-Control` and
`Pragma` that ATS reads when it decides freshness, and that is not rebuilt
on reading. Cache-Control is read from the first of the targeted headers
present (`proxy.config.http.cache.targeted_cache_control_headers`, which
HttpSM applies to the server response; cyclone's `Options`), else from
`Cache-Control`, including all its duplicates:

- A single field whose value is exactly `public` or `private,no-cache`
  (any case) sets those bits and nothing else.
- Otherwise values are split on commas outside double quotes, trimmed of
  spaces and tabs, a leading and a trailing quote dropped, empty values
  skipped (`HdrCsvIter`). Each value's leading token is matched, without
  case, against the 13 directives (`max-age` 1<<0, `no-cache`, `no-store`,
  `no-transform`, `max-stale`, `min-fresh`, `only-if-cached`, `public`,
  `private`, `must-revalidate`, `proxy-revalidate`, `s-maxage` 1<<11,
  `need-revalidate-once` 1<<12); anything else sets nothing. An argument
  after a directive that takes no number, or after an unknown one, is
  skipped: `=` and a token or a quoted-string (`private="Set-Cookie"`,
  `public=1`; ATS master since #13912, November 2026).
- `max-age`, `s-maxage`, `max-stale` and `min-fresh` need `=` right after
  the name and a digit or `-` right after it, read as an int32 and clamped
  (`mime_parse_integer`). Otherwise the directive's bit is cleared, also
  if an earlier value set it. A valueless `max-stale` means any age
  (INT_MAX).
- Anything else but spaces and tabs after the directive or its argument
  makes the value malformed: it clears the bits that value set, though a
  number it stored stays (`max-age=60 x` leaves mask 0 and max-age 60),
  and then sets `no-cache`, `no-store` and `private` for every token
  anywhere in the value that names one (`max-age=600; private` sets
  `private` and max-age 600; `restrictive_cc_directives_in`, since
  #13913).

Pragma `no-cache` is set by a single field whose value is exactly
`no-cache`, or by any value whose leading token is `no-cache`.

What ATS does and cyclone does not reproduce: the original spacing between
a field's name and value (ATS's parser sets `n_v_raw_printable` to reprint
it; cyclone's fields print as `Name: value`), and the empty slots and stale
accelerators that deleted fields leave behind.

Verified against ATS (`tools/ats-httpinfo/build.sh`, ATS master at
2bae2ed8a7, December 2026; at 5c9ba32006 before, the output the same): `marshalq.cc` parses
266 generated cases (`gen-marshal-cases.py`: field blocks, duplicates,
about 130 Cache-Control and Pragma cases, 6 with targeted headers, 41 URLs,
status lines, fragment tables, 60 random mixes; 3 more URLs ATS's parser
rejects) with ATS's own parser, marshals and unmarshals them, and
dumps everything ATS then holds, including the indexes it rebuilt, the
header printed and copied. ATS unmarshalling cyclone's encoding of the same
input must give an identical dump, and does. Every alternate in the fixture
is re-encoded too, and ATS reads the same headers from both. The golden
dumps (`src/testdata/marshal_golden.txt`) are replayed by the unit tests
without ATS.

## Whole objects

How ATS reads an object (`CacheVC::openReadStartHead`,
`openReadStartEarliest`, `openReadReadDone` in `CacheRead.cc`), and how
`src/object.zig` follows it:

1. Find the head: probe the key's stripe and bucket; the first entry that is
   valid and whose Doc has `first_key == key` (a mismatch is a collision and
   the probe goes on).
2. Decode the alternates and pick one (ATS: `SelectFromAlternates` on the
   request, or 0 when `select_alternate` is off; cyclone: `--alt N`, default
   0, or `--select` as below).
   ATS refuses the alternate if its response `Content-Length` differs from
   `object_size`.
3. `key = alternate.object_key`. If that is the head Doc's own `key`, the
   body is the head's data (a single-fragment object, `doc_pos = prefix_len`).
4. Otherwise probe for `key` **in the head's stripe**: the first valid entry
   whose Doc has `key == key`. Its data (after `prefix_len`) is the next part
   of the body. Then `key = next_CacheKey(key)` and repeat until
   `object_size` bytes are read. A missing fragment truncates the object
   (ATS logs "Document ... truncated" and deletes the earliest entry).
5. An object of size 0 reads no fragments.

`next_CacheKey` maps byte 0 through a 256-entry permutation table and each
later byte *i* through the table at `(next[i-1] + key[i]) & 0xff`
(`CacheKey_next_table`, `CacheDir.cc`); `prev_CacheKey` is its inverse. A
vector Doc written alone has `key = prev_CacheKey(earliest key)`.

The alternate's fragment offset table gives where each fragment after the
first starts in the body. ATS uses it to start a range read at the right
fragment; for a whole read it is a consistency check. In the fixture every
fragment but the last holds 1048504 bytes (1 MiB less the Doc); the last
holds the rest, here up to 1053251.

Verified on the fixture (`tools/fixture/check.sh`, check 7): for every
URL, every alternate is complete and its body is byte for byte one the
origin sent for that URL, and every body sent is in some alternate. That
covers single-fragment objects, bodies in the head Doc, Vary alternates whose
body is in the original Doc, and 3- and 9-fragment objects.

### Range reads

To read from body offset `start`, ATS (`CacheVC::openReadMain`, seek_to)
takes the fragment whose start is the last one in the offset table at or
before `start` (fragment 0 if none), steps the key that many times with
`next_CacheKey`, and reads from `start - fragment start` in its data. With
no table the object is one fragment. cyclone does the same
(`object.chain` with a `RangeSpec`), probes only the fragments that hold the
range, and reads only the bytes it needs from each.

Verified on the fixture (check 8): for every alternate, ranges at and around
each fragment boundary, suffixes and open ends give the bytes of the whole
body, and the fragments read are exactly those the table puts the range in.

## Choosing an alternate

`HttpTransactCache::SelectFromAlternates` (HttpTransactCache.cc), ported in
`src/select.zig`:

- The request it matches is the client request after remap, with
  Accept-Encoding normalized (`proxy.config.http.normalize_ae`, default 1:
  `gzip` if the header accepts gzip with q > 0, else the header is removed).
  So with the defaults, `br` and `identity` requests share one alternate.
- Each alternate with a non-zero `object_key` gets a quality: the product of
  Accept (against the stored response's Content-Type), Accept-Charset (its
  charset; utf-8 if none), Accept-Encoding (Content-Encoding) and
  Accept-Language (Content-Language). Any of them below 0 makes it -1. Each
  check is skipped (1.0) per `proxy.config.http.cache.ignore_accept_*_mismatch`;
  the default 2 skips them unless the stored response has Vary. When neither
  request has the header, or both have it byte for byte, the factor is
  1.001.
- Then Vary: every header it names, on any of its field lines (ATS master
  since #14263, December 2026; before, only the first line), must be in
  both requests with equal comma-separated values (case and white space
  aside), or in neither; `Vary: *` never matches.
- The highest quality wins; a tie goes to the smaller document age
  (RFC 2616 13.2.3 from the stored times, Age and Date), and among equal
  ages to the later alternate. Nothing is chosen unless the best quality is
  above 0, and then ATS goes to the origin.

The header parsing follows ATS's own quirks, which decide edge cases:
q values are read by `sscanf("%f")` from at most 7 bytes; a gzip request
against an identity alternate whose stored request had no Accept-Encoding is
a mismatch ("always try to fetch gzip"); `image/webp` needs an explicit
Accept match; and in a Vary comparison, a list ending in an empty item (`a, ,`
or a duplicate field `""`) has an extra zero-length value.

Verified two ways. `tools/ats-httpinfo/selectq.cc` runs ATS's own
`calculate_quality_of_match`, the four `calculate_quality_of_*_match`
functions, `CalcVariability`, `match_content_encoding` and
`mime_parse_date` on the cases from `gen-select-cases.py`; the unit tests
replay its output (`src/testdata/select_golden.txt`, 813 cases and 27 dates,
from ATS master at 2bae2ed8a7, as at 5c9ba32006).
40,000 further random cases also matched. And `make-fixture.sh` asks the live
ATS for 29 variants of three objects with `Cache-Control: only-if-cached`;
check 9 confirms `cyc-doc object --select` picks the alternate whose body
ATS served, and nothing where ATS answered 504.
