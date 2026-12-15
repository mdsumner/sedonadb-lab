# Hand the tile rows to SedonaDB and check its pixels against GDAL's.
# Run run-local.R first; this reads only what it wrote to out/.
#
#   Rscript to-sedona.R
#
# Needs sedonadb built from the band-layout branch (apache/sedona-db#1660 or
# later; see README.md). The rows are rebuilt from the byterefs tables, so
# this also shows the stored tables are enough to drive the engine.

source(file.path(dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE))),
                 "R", "tilerows.R"))
library(sedonadb)

out_dir <- Sys.getenv("TILEROWS_OUT", "out")
rd <- function(nm) read.csv(file.path(out_dir, paste0("byterefs-", nm, ".csv")), stringsAsFactors = FALSE)
refs <- list(sources = rd("sources"), arrays = rd("arrays"), chunks = rd("chunks"))
expected <- read.csv(file.path(out_dir, "expected-sums.csv"))
dsn <- refs$sources$source[1]

# level 1 in: self-describing tile rows, as an Arrow stream, in process
rows <- tile_rows(refs)
nb <- length(unique(rows$band))
sd_to_view(as_sedonadb_dataframe(as_raster_stream(rows)), "tiles", overwrite = TRUE)

stats_sql <- paste(sprintf("RS_SummaryStats(rast, 'sum', %d, true) AS sum_%d", seq_len(nb), seq_len(nb)),
                   collapse = ", ")
got <- as.data.frame(sd_sql(sprintf(
  "SELECT RS_UpperLeftX(rast) AS ulx, RS_UpperLeftY(rast) AS uly,
          RS_Width(rast) AS width, RS_Height(rast) AS height, %s
   FROM tiles", stats_sql)))
print(utils::head(got))

# match engine rows to tile rows by their upper-left corner
tiles <- rows[!duplicated(rows$tile), c("tile", "t0", "t3", "width", "height")]
key <- match(paste(got$ulx, got$uly), paste(tiles$t0, tiles$t3))
stopifnot(!anyNA(key), all(got$width == tiles$width[key]), all(got$height == tiles$height[key]))
for (b in seq_len(nb)) {
  want <- expected$sum_excluding_nodata[expected$band == b][match(tiles$tile[key], expected$tile[expected$band == b])]
  have <- got[[paste0("sum_", b)]]
  have[is.na(have)] <- 0  # a tile of nodata only (absent chunk, read as fill)
  stopifnot(isTRUE(all.equal(have, want)))
}
cat(sprintf("SedonaDB decoded %d tiles x %d bands from R-harvested references: sums match GDAL\n",
            nrow(got), nb))

# the logical row: the whole file through the sedona.gdal codec
sd_to_view(as_sedonadb_dataframe(as_raster_stream(logical_row(dsn))), "scene", overwrite = TRUE)
whole <- as.data.frame(sd_sql(sprintf("SELECT %s FROM scene", stats_sql)))
for (b in seq_len(nb)) {
  stopifnot(isTRUE(all.equal(whole[[paste0("sum_", b)]],
                             sum(expected$sum_excluding_nodata[expected$band == b]))))
}
cat("whole-file row through sedona.gdal agrees with the sum over tile rows\n")
