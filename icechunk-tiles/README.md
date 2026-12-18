# icechunk-tiles: an Icechunk store read by SedonaDB through tables

Part of [sedonadb-lab](../README.md); builds on [tilerows](../tilerows/).

SedonaDB has no Icechunk reader, and does not need one. tabularberg reads
an Icechunk store's chunk references as tables; those join to SedonaDB tile
rows (one chunk per band, apache/sedona-db#1660); SedonaDB fetches and
decodes the bytes itself with the Zarr v3 codec chain the store records
(`decode_chunk()`, apache/sedona-db#1663). The time axis rides along as an
ordinary column, so a SQL filter on time picks rows before any bytes move.

The test store is BRAN (Bluelink) daily mixed-layer depth on source.coop:
`ausantarctic/ausantarctic-scratch/bluelink/bluelink-daily-mld/icechunk`. Its
chunks are virtual references into the NCI THREDDS netCDF files, and the
store concatenates two releases: BRAN2020 to 2009-12-31, BRAN2023 from
2010-01-01.

## Files

| file | runs where | what |
|---|---|---|
| `R/icechunk-tiles.R` | | store, axis and tile-row helpers; the R raw decoder (shuffle + zlib); SedonaDB https store registration |
| `harvest.R` | anywhere that reaches source.coop | axes (as declarations where regular), chunk refs for one spatial chunk across all time steps, which release each points into, tile rows with a time column; writes `out/mld-tiles.rds` |
| `check-local.R` | anywhere that reaches source.coop | SedonaDB decodes BRAN's codec chain (synthetic chunks, edges clipped, fill excluded) and fetches an https chunk (the store's native Time chunk on source.coop) |
| `to-parquet.R` | anywhere (sedonadb with #1767) | the harvested tile rows written as Parquet with the raster column as a plain struct, read back and queried; no chunk bytes read |
| `compare.R` | where NCI THREDDS is reachable | the same chunks through every available route, values and times compared |

## What harvest.R finds (19 Dec 2026)

```
     axis     n   start step regular                          units
     Time 12265 5114.50  1.0    TRUE days since 1979-01-01 00:00:00
 yt_ocean  1500  -74.95  0.1    TRUE                      degrees_N
 xt_ocean  3600    0.05  0.1    TRUE                      degrees_E
refs for chunk (y 0, x 0): 12265 rows in 1.4 s
  release days      first       last
 BRAN2020 6209 1993-01-01 2009-12-31
 BRAN2023 6056 2010-01-01 2026-07-31
checksums recorded: 0 of 12265 refs
```

All three axes are regular, so the tile transform is affine and a date maps
to a time index by arithmetic. Opening the store and reading the axes takes
about 3 s; every reference for one spatial chunk, about 1.4 s. No checksums
are recorded on the virtual references.

## What check-local.R shows

- SedonaDB decodes `bytes` + `numcodecs.shuffle` + `numcodecs.zlib`, BRAN's
  chain. Shuffle is not in the codec list SedonaDB documents, but zarrs
  compiles it in unconditionally. Edge chunks (BRAN's 661 x 1586 chunks
  over a 1500 x 3600 grid) are clipped by a view and the fill value is
  excluded: per-chunk counts and sums match the values written.
- An https chunk is fetched only once the host's object store is
  registered in the session. The R package has no call for that; reading
  any path on the host registers its store, so `sedona_register_https()`
  reads a probe URL and ignores the error. Before: `No suitable object
  store found for https://...`; after: the chunk decodes and its sum
  matches.

With #1771 (SedonaDB makes an object store on demand for a new host),
`check-local.R` reports the https chunk fetched with no registration, and
`sedona_register_https()` is no longer needed; it stays harmless for builds
without it.

## The chunk index as Parquet (#1767)

`to-parquet.R` writes the 12265 BRAN tile rows, with `time` and
`time_index` alongside, to one Parquet file of 0.2 MB, reads it back with
the raster column recognised, and queries it by year. Any Parquet reader
sees plain columns: pyarrow reads the `rast` column as an ordinary struct,
and row 6209 as

```
{'uri': 'https://thredds.nci.org.au/thredds/fileServer/gb6/BRAN/BRAN2023/daily/ocean_mld_2010_01.nc',
 'offset': 861696, 'size': 2410901, 'content_type': None, 'checksum': None, 'inline': None}
```

That is the store's chunk index for one spatial chunk as a table any engine
can read, and SedonaDB can decode from.

The script then reads pixels straight from that file: the query selects
15 July of 2004 to 2015 by a predicate on `time`, and SedonaDB fetches and
decodes only those twelve chunks from the source netCDF files on THREDDS,
crossing from BRAN2020 to BRAN2023 at 2010 with nothing but the `uri` column
changing. Its cells and checksum should match every route in `compare.R`.
Set `TILES_NO_FETCH=1` to skip this step where THREDDS is not reachable.

## compare.R routes

| route | how |
|---|---|
| tabularberg, raw | `ic_get()` fetches the virtual chunk; R undoes zlib and shuffle |
| tabularberg + pizzarr | pizzarr's R decoder over `ic_pizzarr_store()` |
| GDAL | GDAL's Icechunk driver through gdalraster |
| pizzarr zarrs | pizzarr's zarrs `IcechunkStore`, THREDDS authorized |
| icechunk-r | icechunk-r's store (virtual chunks may not be supported yet) |
| SedonaDB | all 12265 time steps as tile rows; `WHERE time_index IN (...)` in SQL; the engine fetches and decodes only those |
| byterefs + curl, parallel | the tile rows' references fetched as concurrent HTTP range requests and decoded in R, with no Icechunk client: the parallel baseline for SedonaDB |

The steps are 15 July of each year 2004 to 2015: six from BRAN2020, six
from BRAN2023. Each route reads chunk (y 0, x 0), 1586 x 661 cells per step.
R routes are compared cell by cell with the first route; SedonaDB by cell
count and sum per step. A route whose package is missing, or that fails, is
reported and skipped.

With THREDDS unreachable (as in the sandbox this was written in), every
route fails at the fetch, and SedonaDB's error names the first selected
step's file (`ocean_mld_2004_07.nc`), not 1993: the time filter is applied
before any bytes are requested.

`TILES_SEDONA_FIRST=1` runs SedonaDB before any R route has requested the
same byte ranges, to rule out a warm server cache favouring it.

## What compare.R found (19 Dec 2026, Nectar VM)

Native R with SedonaDB built from #1660, and the `gdal-r-icechunk:dev`
image, both reading chunk (y 0, x 0) at the 12 steps above:

| route | where | seconds | per step | cells | checksum |
|---|---|---|---|---|---|
| tabularberg, raw | VM | 9.0 | 0.75 | 9631284 | 1016630737 |
| tabularberg, raw | image | 7.8 | 0.65 | 9631284 | 1016630737 |
| GDAL (Icechunk driver) | VM | 21.7 | 1.81 | 9631284 | 1016630737 |
| GDAL (Icechunk driver) | image | 21.9 | 1.83 | 9631284 | 1016630737 |
| SedonaDB | VM | 0.75 (+ 2.0 to build 12265 rows) | 0.06 | 9631284 | 1016630737 |

Every route that read the chunks agrees exactly, across the BRAN2020 to
BRAN2023 switch. SedonaDB built all 12265 tile rows, SQL selected 12, and
only those were fetched.

### Where SedonaDB's speed comes from

Later runs on the VM separated the effects (seconds for the 12 chunks,
28.6 MB compressed):

| route | fetch | decode | total |
|---|---|---|---|
| tabularberg, raw (one chunk at a time) | | | 9.5 to 11.3 |
| GDAL (one chunk at a time) | | | 18.3 to 21.9 |
| byterefs + curl, 12 requests on one HTTP/2 connection | 5.8 | 0.6 (R) | 6.5 |
| byterefs + curl, 12 connections | 1.0 | 0.6 (R) | 1.7 |
| SedonaDB | | | 0.9 |

- **Not a warm cache.** SedonaDB takes 0.9 s whether it runs first
  (`TILES_SEDONA_FIRST=1`) or last.
- **Not decoding.** R decodes the 12 chunks in 0.6 s.
- **Connections.** THREDDS gives about 3 to 5 MB/s per connection. A reader
  that fetches one chunk at a time, or multiplexes its requests onto one
  HTTP/2 connection, is held to that, whatever its decoder. SedonaDB
  (through object_store) opens a connection per concurrent request, and so
  does curl with `multiplex = FALSE`; with that, R's fetch drops from 5.8 s
  to 1.0 s and the whole route is within a second of SedonaDB.

So the engine is not reading the bytes any faster; it is asking for more of
them at once. Any reader of virtual references into THREDDS gains the same
way by fetching concurrently over separate connections.

Routes that could not read the store, each a concrete gap:

| route | reason |
|---|---|
| tabularberg + pizzarr | pizzarr's codec layer has no `numcodecs.shuffle` (supports gzip, zstd, blosc, zlib, bz2, lzma) |
| pizzarr zarrs | same message: the zarrs store fetches, but decoding still goes through pizzarr's codec layer (on the VM, also built without the icechunk feature) |
| icechunk-r | "HTTP virtual chunks require a custom HTTP fetcher in this build": no virtual chunks over plain HTTP |

## Building SedonaDB with the open raster PRs

Until they merge, combine the PRs in a local branch (#1660 is included in
#1765 and #1767; #1764, MRF tiles, conflicts with #1765 and is left out):

```sh
cd ~/sedona-db
git fetch origin pull/1765/head:pr1765 pull/1767/head:pr1767 pull/1771/head:pr1771
git checkout -b combo pr1767
git merge --no-edit pr1765
git merge --no-edit pr1771
git submodule update --init --depth 1
cd r/sedonadb
Rscript bootstrap.R
R CMD INSTALL .
```

## Run on the VM

The gdal-r-icechunk image has tabularberg, pizzarr, icechunk-r and a
gdalraster with multidimensional support, but not SedonaDB; SedonaDB is
built from the band-layout branch as in [tilerows](../tilerows/README.md).
compare.R skips what is missing, so run it in both places; the first route,
tabularberg raw, is the same in both runs, so the tables line up.

```sh
cd ~/sedonadb-lab/icechunk-tiles
Rscript harvest.R
Rscript check-local.R                 # needs sedonadb
Rscript compare.R                     # tabularberg raw + SedonaDB

docker run --rm -v "$PWD/..:/lab" -w /lab/icechunk-tiles \
  ghcr.io/hypertidy/gdal-r-icechunk:dev \
  sh -c 'Rscript harvest.R && Rscript compare.R'   # the other R routes
```

Results go to `out/mld-compare-2004-2015.csv`.

## Next

- More spatial chunks, and the other BRAN variables (temp and salt add a
  depth axis: one more index column, one more extra column).
- A SedonaDB lane in the gdal-r-ci Icechunk report once #1660 merges.
- Upstream asks this surfaces: a way to register an object store from R
  (SedonaDB); shuffle listed among SedonaDB's supported codecs; a
  `numcodecs.shuffle` codec in pizzarr (the unshuffle is four lines, see
  `unshuffle()`); HTTP virtual chunks in icechunk-r.
