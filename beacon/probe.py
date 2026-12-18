# Beacon (maris-development/beacon, in-process engine `beacondb`) against
# Icechunk stores: the local fixtures from make-stores.py, then the public
# BRAN mixed-layer-depth store on source.coop (virtual references into the
# BRAN netCDF files on NCI THREDDS).
#
#   python make-stores.py && python probe.py [storedir]
#
# read_icechunk is documented at
# https://docs.beacon-datalake.org/docs/2.1.0/sql/table-functions.html#read-icechunk
# (location, branch, snapshot, dimensions) but not listed by table_functions().
# Probing shows a fifth argument too: skip groups that cannot broadcast (bool).

import os
import sys

# quieten icechunk's log lines
os.environ.setdefault("ICECHUNK_LOG", "error")
os.environ.setdefault("RUST_LOG", "error")

import beacondb

base = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "stores")
bran = "https://data.source.coop/ausantarctic/ausantarctic-scratch/bluelink/bluelink-daily-mld/icechunk"
con = beacondb.connect()
print("beacondb", beacondb.engine_version())
print("read_icechunk listed in table_functions():", "read_icechunk" in con.table_functions())


def short(e, n=160):
    s = " ".join(str(e).split())
    for key in ("codec ", "a virtual chunk", "lacked the necessary privileges", "no Icechunk repository"):
        i = s.find(key)
        if i >= 0:
            return s[i:i + n]
    return s[-n:]


def probe(label, path, sql):
    try:
        got = con.sql(sql.format(p=path)).fetchall()
        print(f"  {label:<28} OK    {got}")
    except Exception as e:
        print(f"  {label:<28} FAIL  {short(e)}")


print(f"\nlocal fixtures (expected count 48, sum 1128):")
for name in ["native-gzip", "native-zlib", "virtual-raw"]:
    probe(name, f"{base}/{name}", "SELECT count(*), sum(v) FROM read_icechunk('{p}')")

print("\ncoordinates and CF time as columns (coords store):")
p = f"{base}/coords"
print(con.sql(f"SELECT * FROM read_icechunk_schema('{p}')").df().to_string(index=False))
print(con.sql(f"""SELECT time, y, x, mld FROM read_icechunk('{p}')
                  WHERE y > -74.8 AND x < 0.2 AND time < TIMESTAMP '1993-01-02'
                  ORDER BY y, x""").df().to_string(index=False))

print("\nBRAN mld on source.coop:")
probe("https, schema", bran, "SELECT * FROM read_icechunk_schema('{p}')")
# The s3:// form of the same store is left out: anonymous s3 access to
# source.coop gave different errors from different networks (a refused
# signed request from one, a 404 from another), so it says more about the
# route than about the reader.
