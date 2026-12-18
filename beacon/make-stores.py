# Small local Icechunk stores that separate what a reader supports:
#
#   native-gzip   chunks held in the store, core Zarr v3 gzip codec
#   native-zlib   the same, with numcodecs.zlib (what netCDF4/HDF5 deflate
#                 chunks need when referenced virtually)
#   virtual-raw   virtual references into a local file of raw float32 bytes,
#                 no compression: tests only whether virtual chunks are followed
#   coords        a (time, y, x) array with 1D coordinate arrays and CF time
#                 units, laid out like BRAN
#
#   python make-stores.py [outdir]     (default: stores)

import os
import shutil
import sys

os.environ.setdefault("ICECHUNK_LOG", "error")

import icechunk
import numpy as np
import zarr
from zarr.codecs import GzipCodec
from zarr.codecs.numcodecs import Zlib

base = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "stores")
shutil.rmtree(base, ignore_errors=True)
os.makedirs(base)
data = np.arange(6 * 8, dtype="float32").reshape(6, 8)


def new_repo(name, **kw):
    return icechunk.Repository.create(icechunk.local_filesystem_storage(f"{base}/{name}"), **kw)


def write_plain(name, compressors):
    s = new_repo(name).writable_session("main")
    a = zarr.group(s.store).create_array(
        "v", shape=(6, 8), chunks=(3, 4), dtype="float32",
        dimension_names=["y", "x"], compressors=compressors)
    a[:] = data
    s.commit(name)


write_plain("native-gzip", GzipCodec(level=1))
write_plain("native-zlib", Zlib(level=1))

# virtual: raw chunk bytes laid end to end in one local file
raw = f"{base}/raw.bin"
refs = {}
with open(raw, "wb") as f:
    for i in range(2):
        for j in range(2):
            b = np.ascontiguousarray(data[i * 3:(i + 1) * 3, j * 4:(j + 1) * 4]).tobytes()
            refs[(i, j)] = (f.tell(), len(b))
            f.write(b)
prefix = f"file://{base}/"
cfg = icechunk.RepositoryConfig.default()
cfg.set_virtual_chunk_container(icechunk.VirtualChunkContainer(prefix, icechunk.local_filesystem_store(base)))
repo = new_repo("virtual-raw", config=cfg,
                authorize_virtual_chunk_access={prefix: icechunk.credentials.LocalFileSystemAccess})
s = repo.writable_session("main")
zarr.group(s.store).create_array(
    "v", shape=(6, 8), chunks=(3, 4), dtype="float32",
    dimension_names=["y", "x"], compressors=None, fill_value=-1.0)
for (i, j), (off, n) in refs.items():
    s.store.set_virtual_ref(f"v/c/{i}/{j}", f"file://{raw}", offset=off, length=n)
s.commit("virtual")
got = zarr.open_group(repo.readonly_session("main").store, mode="r")["v"][:]
assert got.sum() == data.sum(), "virtual store does not read back with icechunk itself"

# coords: BRAN-like layout, small
s = new_repo("coords").writable_session("main")
g = zarr.group(s.store)
t = g.create_array("time", shape=(3,), chunks=(3,), dtype="float64", dimension_names=["time"])
t[:] = [5114.5, 5115.5, 5116.5]
t.attrs["units"] = "days since 1979-01-01 00:00:00"
t.attrs["calendar"] = "gregorian"
y = g.create_array("y", shape=(4,), chunks=(4,), dtype="float64", dimension_names=["y"])
y[:] = -74.95 + 0.1 * np.arange(4)
x = g.create_array("x", shape=(5,), chunks=(5,), dtype="float64", dimension_names=["x"])
x[:] = 0.05 + 0.1 * np.arange(5)
v = g.create_array("mld", shape=(3, 4, 5), chunks=(1, 4, 5), dtype="float32",
                   dimension_names=["time", "y", "x"], compressors=GzipCodec(level=1), fill_value=-1e20)
v[:] = np.arange(60, dtype="float32").reshape(3, 4, 5)
s.commit("coords")

print(f"wrote native-gzip, native-zlib, virtual-raw, coords under {base}")
