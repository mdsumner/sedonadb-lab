# beacon: an SQL engine over Zarr and Icechunk, against virtual stores

[Beacon](https://github.com/maris-development/beacon) is a DataFusion-based
query engine that exposes NetCDF, Zarr, Parquet and other formats through
SQL. Its in-process engine is on PyPI as `beacondb`. This folder checks what
it does with Icechunk stores, and whether it can read a virtual store like
the BRAN index used in `icechunk-tiles/`.

```sh
python -m venv venv && . venv/bin/activate
pip install beacondb icechunk zarr pandas
python make-stores.py          # small local fixtures under ./stores
python probe.py                # Beacon against them, then against BRAN
```

## Results (beacondb 2.1.0, 30 Dec 2026)

| Store | Result |
| --- | --- |
| local, chunks in the store, `gzip` | reads: 48 cells, sum 1128 |
| local, chunks in the store, `numcodecs.zlib` | fails: `codec numcodecs.zlib is not supported` |
| local, virtual references to raw bytes, no codec | fails: the virtual chunk container is not authorised |
| local, `(time, y, x)` with 1D coordinates and CF time units | reads: one row per cell, `time` decoded to timestamps, `y`/`x` as columns, predicates on them work |
| BRAN `mld` on source.coop, `https://` | repository and snapshot open; listing arrays fails on `numcodecs.zlib` |

## Findings

- `read_icechunk` is documented with arguments location, branch, snapshot
  and dimensions
  ([table functions](https://docs.beacon-datalake.org/docs/2.1.0/sql/table-functions.html#read-icechunk)),
  and `CREATE EXTERNAL TABLE ... STORED AS ICECHUNK` registers a repository.
  It is not listed by `table_functions()`, and probing shows a fifth
  argument (skip groups that cannot broadcast). The page does not cover
  virtual chunks, credentials or codecs.
- Arrays become rows of cells, with 1D coordinate arrays as columns and CF
  time units decoded. This is the coordinate layer Zarr itself does not
  define, supplied by the reader, and it is the flat-cells level of the
  stream (one row per cell), where `tilerows/` and `icechunk-tiles/` keep
  one row per tile.
- Two gaps stop it reading BRAN, and any virtual store over netCDF4/HDF5:
  1. `numcodecs.zlib` is not among its Zarr codecs. Deflate-compressed
     netCDF4/HDF5 chunks need it (the Zarr v3 `gzip` codec is a different
     stream format).
  2. Virtual chunk containers are never authorised, so no virtual
     reference is followed, whatever its location. The engine is built on
     Icechunk 2.1.2, which supports them; the table function has no
     argument to pass the authorisation.
- With both, the BRAN store would be readable unchanged: metadata from
  source.coop, chunk bytes from NCI THREDDS by byte range.
