# Local check, no SedonaDB needed: harvest a COG, move it between the two
# table shapes, walk each chunk up the levels and compare with GDAL, and
# build the tile rows as Arrow streams (to-sedona.R hands them over).
#
#   Rscript run-local.R [path-or-/vsicurl/-url-of-a-COG]
#
# With no argument a synthetic tiled GeoTIFF is made: 3 bands, Int16, nodata -32768,
# 700 x 500 pixels in 256 x 256 tiles, so the right and bottom tiles are
# edge tiles, and one tile left sparse (absent) to exercise fill.

source(file.path(dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE))),
                 "R", "tilerows.R"))
library(gdalraster)
library(nanoarrow)

out_dir <- Sys.getenv("TILEROWS_OUT", "out")
dir.create(out_dir, showWarnings = FALSE)
args <- commandArgs(TRUE)

make_cog <- function(path) {
  src <- file.path(tempdir(), "src.tif")
  nx <- 700L; ny <- 500L; nb <- 3L
  create("GTiff", src, nx, ny, nb, "Int16", return_obj = FALSE)
  ds <- new(GDALRaster, src, read_only = FALSE)
  ds$setGeoTransform(c(-2e6, 1000, 0, 2e6, 0, -1000))
  ds$setProjection(srs_to_wkt("EPSG:3031"))
  for (b in seq_len(nb)) {
    ds$setNoDataValue(b, -32768)
    v <- outer(seq_len(ny) - 1L, seq_len(nx) - 1L, function(y, x) (x * 7L + y * 13L * b) %% 3000L)
    v[257:500, 1:256] <- -32768  # all nodata, so SPARSE_OK leaves tile (1, 0) absent
    ds$write(b, 0, 0, nx, ny, as.vector(t(v)))
  }
  ds$close()
  # a tiled, band-interleaved GeoTIFF (the COG driver interleaves pixels
  # before GDAL 3.11, which is the open multiband question upstream)
  translate(src, path, cl_arg = c("-of", "GTiff", "-co", "TILED=YES", "-co", "BLOCKXSIZE=256",
                                  "-co", "BLOCKYSIZE=256", "-co", "COMPRESS=DEFLATE",
                                  "-co", "INTERLEAVE=BAND", "-co", "SPARSE_OK=TRUE"),
            quiet = TRUE)
  path
}

dsn <- if (length(args)) args[1] else make_cog(normalizePath(file.path(out_dir, "synthetic-cog.tif"), mustWork = FALSE))
cat("source:", dsn, "\n")

# rung 2 + 4: byterefs-shaped tables
refs <- cog_refs(dsn)
cat(sprintf("chunks: %d rows, %d present, codec %s\n",
            nrow(refs$chunks), sum(refs$chunks$present), refs$arrays$codec))

# the join: self-describing tile rows
rows <- tile_rows(refs)
cat(sprintf("tile rows: %d tiles x %d bands, %d edge rows clipped by a view\n",
            length(unique(rows$tile)), length(unique(rows$band)),
            sum(rows$width < rows$src_w | rows$height < rows$src_h)))

# the group: back to byterefs, keys recovered from the transforms
back <- tile_rows_to_refs(rows)
same <- function(a, b) isTRUE(all.equal(a, b, check.attributes = FALSE))
stopifnot(same(back$chunks, refs$chunks[order(refs$chunks$dim_0, refs$chunks$dim_1, refs$chunks$dim_2), ]),
          same(back$sources, refs$sources))
cat("join and group round trip: identical chunk tables\n")

# levels 1 -> 2 -> 3 for every chunk, against a plain GDAL read
ds <- new(GDALRaster, dsn)
xoff_of <- function(r) round((r$t0 - min(rows$t0)) / r$t1)
yoff_of <- function(r) round((r$t3 - max(rows$t3)) / r$t5)
sums <- numeric(nrow(rows))
for (k in seq_len(nrow(rows))) {
  r <- rows[k, ]
  gdal <- matrix(ds$read(r$band, xoff_of(r), yoff_of(r), r$width, r$height, r$width, r$height),
                 nrow = r$height, byrow = TRUE)
  if (is.na(r$uri)) {
    m <- matrix(r$fill, r$height, r$width)                    # absent: fill
  } else {
    enc <- fetch_chunk(r$uri, r$offset, r$size)               # level 2
    m <- decode_chunk(enc, r$codecs, r$gdal_type, r$src_h, r$src_w)[
      seq_len(r$height), seq_len(r$width), drop = FALSE]      # level 3, view applied
  }
  gdal[is.na(gdal)] <- r$nodata
  stopifnot(identical(as.numeric(m), as.numeric(gdal)))
  sums[k] <- sum(m[m != r$nodata])
}
ds$close()
rows$sum_excluding_nodata <- sums
cat(sprintf("levels 1-3: all %d chunks decode to GDAL's pixels (%d absent read as fill)\n",
            nrow(rows), sum(is.na(rows$uri))))

# level 4 for one tile
r1 <- rows[1, ]
cells <- tile_cells(decode_chunk(fetch_chunk(r1$uri, r1$offset, r1$size), r1$codecs,
                                 r1$gdal_type, r1$src_h, r1$src_w), r1)
cat(sprintf("level 4: tile 1 band 1 as %d cell rows\n", nrow(cells)))

# hand over: build both streams (in-process; to-sedona.R hands them to
# SedonaDB), and record what SedonaDB needs to check the result
invisible(as_raster_stream(rows)$get_next())
invisible(as_raster_stream(logical_row(dsn))$get_next())
writeLines(schema_lines(raster_storage_schema()), file.path(out_dir, "raster-storage-schema.txt"))
write.csv(rows[, c("tile", "band", "width", "height", "uri", "offset", "size", "sum_excluding_nodata")],
          file.path(out_dir, "expected-sums.csv"), row.names = FALSE)
for (nm in names(refs)) write.csv(refs[[nm]], file.path(out_dir, paste0("byterefs-", nm, ".csv")), row.names = FALSE)
cat("streams build and validate; wrote raster-storage-schema.txt, expected-sums.csv, byterefs-*.csv to", out_dir, "\n")
