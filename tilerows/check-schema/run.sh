#!/bin/sh
# Compare the R-built storage type with SedonaDB's own, node by node.
#   sh check-schema/run.sh /path/to/sedona-db [path/to/raster-storage-schema.txt]
# The sedona-db checkout should be on the band-layout branch (#1660 or later).
set -e
here=$(cd "$(dirname "$0")" && pwd)
sedona=${1:?path to a sedona-db checkout}
r_dump=${2:-out/raster-storage-schema.txt}
cp "$sedona/rust/sedona-schema/src/raster.rs" "$here/src/raster.rs"
cargo run -q --release --manifest-path "$here/Cargo.toml" > "$here/rust-dump.txt"
if diff -u "$here/rust-dump.txt" "$r_dump"; then
  echo "schema matches SedonaDB's sedona.raster storage type"
else
  echo "schema differs (see diff above)"; exit 1
fi
