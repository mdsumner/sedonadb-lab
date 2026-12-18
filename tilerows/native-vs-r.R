# The same tiled GeoTIFF expanded into tile rows two ways: by SedonaDB itself
# (sd_read(tile = TRUE), apache/sedona-db#1765) and by tilerows from R.
# Compares the references row by row and the pixels tile by tile, and writes
# both as Parquet with plain raster structs (#1767) to read back.
#
# Needs sedonadb built with #1660, #1765 and #1767. Run run-local.R first
# (it writes the synthetic GeoTIFF this reads).
#
#   Rscript native-vs-r.R [path-to-a-tiled-GeoTIFF]

here <- dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE)))
source(file.path(here, "R", "tilerows.R"))
library(sedonadb)

out_dir <- Sys.getenv("TILEROWS_OUT", "out")
args <- commandArgs(TRUE)
dsn <- normalizePath(if (length(args)) args[1] else file.path(out_dir, "synthetic-cog.tif"))
cat("source:", dsn, "\n")

# ---- SedonaDB's own expansion -------------------------------------------------
sd_to_view(sd_read(dsn, options = list(tile = "true")), "native", overwrite = TRUE)
# RS_AsStruct rejects a band with no chunk and no pixels in memory, which is
# how a sparse (absent) TIFF tile comes out; take those rows separately
corners <- "RS_UpperLeftX(raster) AS t0, RS_UpperLeftY(raster) AS t3,
            RS_Width(raster) AS width, RS_Height(raster) AS height"
sparse <- as.data.frame(sd_sql(sprintf(
  "SELECT %s FROM native WHERE RS_BandPath(raster, 1) IS NULL", corners)))
struct_err <- tryCatch({ as.data.frame(sd_sql("SELECT RS_AsStruct(raster) FROM native")); NA_character_ },
                       error = function(e) conditionMessage(e))
nat <- as.data.frame(sd_sql(sprintf(
  "SELECT %s, RS_AsStruct(raster) AS s FROM native WHERE RS_BandPath(raster, 1) IS NOT NULL", corners)))
band_fields <- function(s, k) {
  b <- s$bands[[k]]
  data.frame(band = seq_len(nrow(b)), uri = b$chunk$uri, offset = b$chunk$offset,
             size = b$chunk$size, codecs = b$codecs, stringsAsFactors = FALSE)
}
native <- do.call(rbind, lapply(seq_len(nrow(nat)), function(k) {
  cbind(nat[k, c("t0", "t3", "width", "height")], band_fields(nat$s, k), row.names = NULL)
}))
cat(sprintf("SedonaDB: %d tiles with references (%d band rows), %d sparse tiles with none\n",
            nrow(nat), nrow(native), nrow(sparse)))
if (!is.na(struct_err)) cat("  RS_AsStruct over every tile fails:", sub("^.*RS_AsStruct: ", "", struct_err), "\n")

# ---- tilerows' expansion from R ----------------------------------------------
rrows <- tile_rows(cog_refs(dsn))
key <- function(d) paste(round(d$t0, 6), round(d$t3, 6), d$band)
m <- match(key(rrows), key(native))
r_sparse <- unique(rrows[is.na(rrows$uri), c("t0", "t3")])
cat(sprintf("tilerows: %d band rows, %d matched to SedonaDB's by corner and band; sparse tiles agree: %s\n",
            nrow(rrows), sum(!is.na(m)),
            identical(sort(paste(r_sparse$t0, r_sparse$t3)), sort(paste(sparse$t0, sparse$t3)))))
keep <- !is.na(rrows$uri)
rrows_all <- rrows; rrows <- rrows[keep, ]; m <- m[keep]
same <- function(a, b) isTRUE(all.equal(a, b, check.attributes = FALSE))
# codec lists compared as JSON values: object keys in any order
sort_keys <- function(x) {
  if (is.list(x)) { if (!is.null(names(x))) x <- x[order(names(x))]; lapply(x, sort_keys) } else x
}
canon <- function(x) vapply(x, function(j) if (is.na(j)) NA_character_ else
  as.character(jsonlite::toJSON(sort_keys(jsonlite::fromJSON(j, simplifyVector = FALSE)), auto_unbox = TRUE)), "")
cmp <- data.frame(
  check = c("uri (same file)", "offset", "size", "width x height", "codecs"),
  agree = c(
    same(normalizePath(rrows$uri[!is.na(rrows$uri)]), normalizePath(sub("^file://", "", native$uri[m][!is.na(rrows$uri)]))),
    same(rrows$offset, native$offset[m]),
    same(rrows$size, native$size[m]),
    same(paste(rrows$width, rrows$height), paste(native$width[m], native$height[m])),
    same(canon(rrows$codecs[!is.na(rrows$uri)]), canon(native$codecs[m][!is.na(rrows$uri)]))))
print(cmp, row.names = FALSE)
if (!cmp$agree[5]) {
  cat("codecs, first differing row:\n  tilerows: ", rrows$codecs[1], "\n  SedonaDB: ", native$codecs[m][1], "\n")
}

# ---- pixels: both views summed by the engine ----------------------------------
nb <- max(rrows_all$band)
stats <- function(view, col) {
  q <- sprintf("SELECT RS_UpperLeftX(%1$s) AS t0, RS_UpperLeftY(%1$s) AS t3, %2$s FROM %3$s", col,
               paste(sprintf("RS_SummaryStats(%s, 'sum', %d, true) AS s%d", col, seq_len(nb), seq_len(nb)), collapse = ", "),
               view)
  d <- as.data.frame(sd_sql(q)); d[is.na(d)] <- 0; d[order(d$t0, d$t3), ]
}
# materialised (lazy = FALSE): the view is scanned more than once below
sd_to_view(as_sedonadb_dataframe(as_raster_stream(rrows_all), lazy = FALSE), "fromr", overwrite = TRUE)
a <- stats("native", "raster"); b <- stats("fromr", "rast")
cat(sprintf("pixel sums per tile and band: %s\n", if (same(a, b)) "identical" else "DIFFER"))

# ---- Parquet with plain structs (#1767) --------------------------------------
pq <- normalizePath(file.path(out_dir, "tile-rows.parquet"), mustWork = FALSE)
write_back <- function(where) {
  unlink(pq, recursive = TRUE)
  sd_write_parquet(sd_sql(sprintf("SELECT rast FROM fromr %s", where)), pq)
  sd_to_view(sd_read_parquet(pq), "back", overwrite = TRUE)
  stats("back", "rast")
}
all_rows <- tryCatch(write_back(""), error = function(e) e)
if (inherits(all_rows, "error")) {
  cat("writing every tile row to Parquet fails:", sub("^.*Execution error: ", "", conditionMessage(all_rows)), "\n")
  cb <- write_back("WHERE RS_BandPath(rast, 1) IS NOT NULL")
  bb <- b[paste(b$t0, b$t3) %in% paste(cb$t0, cb$t3), ]
  cat(sprintf("tile rows with references written to Parquet and read back: sums %s (%d tiles)\n",
              if (same(cb, bb)) "identical" else "DIFFER", nrow(cb)))
} else {
  cat(sprintf("tile rows written to Parquet as plain structs and read back: sums %s\n",
              if (same(all_rows, b)) "identical" else "DIFFER"))
}
