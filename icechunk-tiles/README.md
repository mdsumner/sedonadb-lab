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

## compare.R routes

| route | how |
|---|---|
| tabularberg, raw | `ic_get()` fetches the virtual chunk; R undoes zlib and shuffle |
| tabularberg + pizzarr | pizzarr's R decoder over `ic_pizzarr_store()` |
| GDAL | GDAL's Icechunk driver through gdalraster |
| pizzarr zarrs | pizzarr's zarrs `IcechunkStore`, THREDDS authorized |
| icechunk-r | icechunk-r's store (virtual chunks may not be supported yet) |
| SedonaDB | all 12265 time steps as tile rows; `WHERE time_index IN (...)` in SQL; the engine fetches and decodes only those |

The steps are 15 July of each year 2004 to 2015: six from BRAN2020, six
from BRAN2023. Each route reads chunk (y 0, x 0), 1586 x 661 cells per step.
R routes are compared cell by cell with the first route; SedonaDB by cell
count and sum per step. A route whose package is missing, or that fails, is
reported and skipped.

With THREDDS unreachable (as in the sandbox this was written in), every
route fails at the fetch, and SedonaDB's error names the first selected
step's file (`ocean_mld_2004_07.nc`), not 1993: the time filter is applied
before any bytes are requested.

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
- Upstream asks this surfaces: a way to register an object store from R;
  shuffle listed among the supported codecs.
