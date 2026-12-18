# tilerows: R-harvested chunk references as SedonaDB tile rows

Part of [sedonadb-lab](../README.md). Background:
[apache/sedona-db#1598](https://github.com/apache/sedona-db/issues/1598)
and the chapter "One row or many" in
[regular-in-what](https://hypertidy.github.io/regular-in-what/).

The idea, built end to end at the smallest size that proves it:

1. **Harvest in R.** Chunk byte ranges of a tiled GeoTIFF come from the
   TIFF tile index, through GDAL's `TIFF` metadata domain (gdalraster). They
   land as byterefs/0.1-shaped tables: `sources`, `arrays`, and a chunk
   table keyed by `(source_id, dim_0, dim_1, dim_2)`.
2. **Join to tile rows.** Sources and arrays are joined onto the chunk rows
   to give SedonaDB's self-describing tile rows (band-layout branch,
   apache/sedona-db#1660): one chunk per band, edge tiles clipped by a
   view, absent tiles as a null chunk with a `fill_value`.
3. **Group back.** The tile rows are grouped back to the chunk table, with
   each chunk's key recovered from the row's transform. The round trip is
   exact.
4. **Walk the levels.** Each chunk is fetched (level 1 to 2), decoded (2
   to 3) and compared with a plain GDAL read; one tile is flattened to
   cells (3 to 4).
5. **Hand over.** The rows become an Arrow stream whose column is
   SedonaDB's `sedona.raster` extension type, built with nanoarrow alone.
   SedonaDB decodes the pixels itself and the sums are checked against
   GDAL's.

## Files

| file | what |
|---|---|
| `R/tilerows.R` | functions: `cog_refs()`, `tile_rows()`, `tile_rows_to_refs()`, `logical_row()`, `fetch_chunk()`, `decode_chunk()`, `tile_cells()`, `as_raster_stream()`, `schema_lines()` |
| `run-local.R` | steps 1 to 4 plus building the streams; no SedonaDB needed. Writes `out/` |
| `to-sedona.R` | step 5: rebuilds the rows from `out/byterefs-*.csv`, hands them to SedonaDB, checks the pixel sums, and checks the whole-file row (read with the `sedona.gdal` codec) against the tiles |
| `native-vs-r.R` | the same GeoTIFF expanded by SedonaDB itself (`sd_read(tile = TRUE)`, apache/sedona-db#1765) and by tilerows, compared row by row and pixel by pixel; then written to Parquet with plain raster structs (#1767) and read back |
| `check-schema/` | a tiny Rust program that prints SedonaDB's own `sedona.raster` storage type through the C data interface and diffs it with the R-built one |

## Run

On any machine with R, GDAL and the gdalraster, nanoarrow and bit64
packages:

```sh
cd tilerows
Rscript run-local.R                       # synthetic fixture
Rscript run-local.R /vsicurl/https://...  # or any tiled, band-interleaved GeoTIFF
sh check-schema/run.sh /path/to/sedona-db # needs cargo; sedona-db on the #1660 branch
```

The synthetic fixture is 3 bands of Int16, 700 x 500 pixels in 256 x 256
DEFLATE tiles, so 12 of the 18 band chunks are edge tiles and 3 are absent
(an all-nodata tile left out by `SPARSE_OK`).

For step 5, build sedonadb from the band-layout branch. On the Nectar VM
(Ubuntu; needs a Rust toolchain):

```sh
sudo apt-get install -y libgeos-dev libgdal-dev libproj-dev cmake pkg-config curl
git clone https://github.com/apache/sedona-db.git
cd sedona-db
git fetch origin pull/1660/head:pr1660
git checkout pr1660
git submodule update --init --depth 1
cd r/sedonadb
Rscript bootstrap.R
R CMD INSTALL .
cd ~/sedonadb-lab/tilerows
Rscript run-local.R
Rscript to-sedona.R
```

Verified on 15 Dec 2026 against the #1660 branch (head 2660a99): SedonaDB
decodes all 6 tiles x 3 bands from the R-harvested rows, and its per-tile
sums (`RS_SummaryStats(rast, 'sum', b, true)`) match GDAL's, including
the edge tiles and the absent tile (all fill, sum 0). The whole-file row
through `sedona.gdal` agrees with the sum over the tile rows.

If the default build cannot download abseil (it fetches it through vcpkg),
build abseil 20250814.1 or later from source, install it, and set
`SEDONADB_USE_VCPKG=false` before `R CMD INSTALL`. Ubuntu 24.04's packaged
abseil is too old for s2geometry.

## SedonaDB's own expansion (#1765) against tilerows

With SedonaDB built from #1660, #1765, #1767 and #1771 together (29 Dec 2026),
`native-vs-r.R` on the synthetic fixture gives:

```
SedonaDB: 5 tiles with references (15 band rows), 1 sparse tiles with none
tilerows: 18 band rows, 15 matched to SedonaDB's by corner and band; sparse tiles agree: TRUE
           check agree
 uri (same file)  TRUE
          offset  TRUE
            size  TRUE
  width x height  TRUE
          codecs  TRUE
pixel sums per tile and band: identical
writing every tile row to Parquet fails: RS_AsStruct: a band has neither pixels in memory nor a chunk to read them from
tile rows with references written to Parquet and read back: sums identical (5 tiles)
```

- The engine's TIFF expansion and the R harvest produce the same references:
  the same byte ranges, edge shapes and codec lists (equal as JSON values;
  the engine writes the keys in a different order). Both represent the sparse
  tile the same way, as a band with no chunk that loads as its fill value.
- Parquet round trip (#1767) works for tiles with references. A sparse tile
  stops it: `RS_AsStruct` rejects a band with no chunk and no pixels in
  memory, though that is how the layout represents an absent chunk and how
  #1765 itself emits sparse TIFF tiles. Worth raising on #1767.

## Field mapping

The two shapes hold the same references; this is the join, column by
column.

| byterefs/0.1 | SedonaDB tile row (band) | note |
|---|---|---|
| `sources.source` | `chunk.uri` | verbatim; a remap target would apply here |
| chunk `offset`, `size` | `chunk.offset`, `chunk.size` | BIGINT / Int64 in both |
| chunk `present = 0` | `chunk` null, `fill_value` set | absent chunk reads as fill |
| chunk `data` (inline) | `chunk.inline` | level 2 in the row |
| `sources.etag` | `chunk.checksum` (`ETAG:...`) | not harvested here |
| `arrays.codec` | `codecs` | the same Zarr v3 chain string |
| `arrays.dtype` (`<i2`) | `data_type` (enum, 3 = Int16) | |
| `arrays.fill` | `fill_value`, `nodata` | text vs one little-endian pixel |
| `arrays.chunks` | `source_shape` | the stored (padded) chunk shape |
| `arrays.shape` + key | `spatial_shape`, `view` | clipped at the far edges |
| key `dim_1`, `dim_2` | `transform` | implied, not stored; recovered on group |
| key `dim_0` (band) | position in `bands` | |
| `arrays.attrs` geotransform, crs | `transform`, `crs` | 0.1 keeps these as coordinate arrays |

## Limits, on purpose

- Tiled, band-interleaved GeoTIFF only. Pixel-interleaved multiband is an
  open question upstream; strips and LZW/JPEG are left to the whole-file
  row and its `sedona.gdal` codec.
- No TIFF predictor: SedonaDB's standard codec set does not have one yet.
- Little-endian files only.
- The R decode covers DEFLATE and no compression (base R); ZSTD rows are
  built correctly but not checked locally.
- nanoarrow's IPC writer does not support the view types SedonaDB uses
  (`Utf8View`, `BinaryView`), so the streams are handed over in process.

## Next

- A netCDF/HDF5 source through `GDALMDArray::GetRawBlockInfo()`
  (firelab/gdalraster#1043): the same tables with more index columns.
- Bluelink (BRAN) and GHRSST as virtual Zarr, through both shapes, side by
  side: the chunk table as storage, tile rows as the engine's view.
