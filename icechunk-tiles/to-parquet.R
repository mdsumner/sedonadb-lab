# The harvested BRAN tile rows written as a Parquet table, raster column as a
# plain struct (apache/sedona-db#1767), then read back and queried. No chunk
# bytes are read: the table is the store's chunk index for one spatial chunk,
# in a form any Parquet reader sees as ordinary columns.
#
# Needs sedonadb built with #1660 and #1767. Run harvest.R first.
#
#   Rscript to-parquet.R

here <- dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE)))
source(file.path(here, "..", "tilerows", "R", "tilerows.R"))
source(file.path(here, "R", "icechunk-tiles.R"))
library(sedonadb)

out_dir <- Sys.getenv("TILES_OUT", "out")
h <- readRDS(file.path(out_dir, sprintf("%s-tiles.rds", "mld")))
rows <- h$rows
pq <- normalizePath(file.path(out_dir, "mld-tiles.parquet"), mustWork = FALSE)
unlink(pq, recursive = TRUE)

stream <- as_raster_stream(rows[, setdiff(names(rows), "time")],
  extra = data.frame(time = rows$time, time_index = rows$time_index))
t_write <- system.time({
  sd_write_parquet(as_sedonadb_dataframe(stream), pq)
})[["elapsed"]]
size_mb <- sum(file.size(list.files(pq, full.names = TRUE, recursive = TRUE)), file.size(pq), na.rm = TRUE) / 1e6
cat(sprintf("wrote %d tile rows to %s (%.1f MB) in %.1f s\n", nrow(rows), basename(pq), size_mb, t_write))

sd_to_view(sd_read_parquet(pq), "bran", overwrite = TRUE)
# read back as rasters: the plain struct is recognised as a raster column
by_year <- as.data.frame(sd_sql(
  "SELECT date_part('year', time) AS year, count(*) AS tiles,
          min(RS_Width(rast)) AS width, min(RS_Height(rast)) AS height
   FROM bran GROUP BY 1 ORDER BY 1"))
print(utils::head(by_year, 3)); cat("...\n"); print(utils::tail(by_year, 2))
one <- as.data.frame(sd_sql(
  "SELECT time_index, RS_BandPath(rast, 1) AS uri FROM bran WHERE time_index = 6209"))
cat(sprintf("time_index 6209 (2010-01-01) points into: %s\n", basename(one$uri)))
stopifnot(sum(by_year$tiles) == nrow(rows), one$uri == rows$uri[rows$time_index == 6209])
cat("read back: every row, recognised as rasters, references unchanged\n")

# Pixels straight from the Parquet file: the query picks time steps by date,
# and SedonaDB fetches and decodes only those rows' chunks from the source
# netCDF files (byte ranges over https), with no R harvest in this step.
# Same steps as compare.R (15 July, 2004 to 2015); its routes all give
# 9631284 cells and checksum 1016630737.
if (!identical(Sys.getenv("TILES_NO_FETCH"), "1")) {
  q <- "SELECT time, RS_BandPath(rast, 1) AS uri,
               RS_SummaryStats(rast, 'count', 1, true) AS n,
               RS_SummaryStats(rast, 'sum', 1, true) AS s
        FROM bran
        WHERE date_part('month', time) = 7 AND date_part('day', time) = 15
          AND date_part('year', time) BETWEEN 2004 AND 2015
        ORDER BY time"
  sec <- system.time(got <- as.data.frame(sd_sql(q)))[["elapsed"]]
  got$release <- sub(".*/BRAN/(BRAN[0-9]+)/.*", "\\1", got$uri)
  cat(sprintf("\npixels from the Parquet index: %d steps (%s) in %.1f s\n", nrow(got),
              paste(names(table(got$release)), table(got$release), sep = " x", collapse = ", "), sec))
  print(data.frame(date = format(got$time, "%Y-%m-%d"), release = got$release,
                   cells = got$n, sum = sprintf("%.0f", got$s)), row.names = FALSE)
  cat(sprintf("cells %.0f, checksum %.0f (compare.R: 9631284, 1016630737)\n", sum(got$n), sum(got$s)))
}
