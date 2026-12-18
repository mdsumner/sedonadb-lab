# Checks that need no access to the BRAN source files (THREDDS):
#
# 1. BRAN's codec chain (bytes, numcodecs.shuffle, numcodecs.zlib) decodes in
#    SedonaDB: a synthetic (time, y, x) array with BRAN's chunk shape and
#    codecs, edge chunks included, written to local files, read back as tile
#    rows built by icechunk_tile_rows(), summed by SedonaDB and checked
#    against the values written. The R raw decoder is checked on the same
#    bytes.
# 2. An https chunk fetch through SedonaDB: the store's native Time
#    coordinate chunk on source.coop (zstd), read as a 1 x n raster, once
#    before and once after registering the host's object store.
#
#   Rscript check-local.R

here <- dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE)))
source(file.path(here, "..", "tilerows", "R", "tilerows.R"))
source(file.path(here, "R", "icechunk-tiles.R"))
library(sedonadb)
out_dir <- Sys.getenv("TILES_OUT", "out"); dir.create(out_dir, showWarnings = FALSE)
work <- normalizePath(file.path(out_dir, "synthetic"), mustWork = FALSE); dir.create(work, showWarnings = FALSE)

# ---- 1. BRAN's codec chain, edge chunks -------------------------------

shuffle <- function(b, elementsize) as.vector(t(matrix(b, nrow = elementsize)))
codecs <- list(list(name = "bytes", configuration = list(endian = "little")),
               list(name = "numcodecs.shuffle", configuration = list(elementsize = 4L)),
               list(name = "numcodecs.zlib", configuration = list(level = 1L)))
ny <- 900L; nx <- 2000L; ch <- 661L; cw <- 1586L; fill <- -1e20
meta <- list(name = "mld", shape = list(1L, ny, nx), data_type = "float32", fill_value = fill,
             codecs = codecs, chunk_grid = list(configuration = list(chunk_shape = list(1L, ch, cw))))
set.seed(1)
truth <- matrix(round(runif(ny * nx, 0, 500), 2), ny, nx)  # [y, x]
truth[1:50, 1:80] <- fill                                    # some land
grid <- expand.grid(dim_1 = 0:1, dim_2 = 0:1)
refs <- data.frame(dim_0 = 0L, dim_1 = grid$dim_1, dim_2 = grid$dim_2, present = 1L,
                   path = NA_character_, offset = 0, size = NA_real_)
for (k in seq_len(nrow(refs))) {
  yi <- refs$dim_1[k] * ch + seq_len(ch); xi <- refs$dim_2[k] * cw + seq_len(cw)
  blk <- matrix(fill, ch, cw)
  ok_y <- yi <= ny; ok_x <- xi <= nx
  blk[ok_y, ok_x] <- truth[yi[ok_y], xi[ok_x]]
  raw <- writeBin(as.vector(t(blk)), raw(), size = 4, endian = "little")  # C order, x fastest
  enc <- memCompress(shuffle(raw, 4L), type = "gzip")                     # a zlib stream
  f <- file.path(work, sprintf("chunk_%d_%d.bin", refs$dim_1[k], refs$dim_2[k]))
  writeBin(enc, f)
  refs$path[k] <- f; refs$size[k] <- length(enc)
  # the R raw decoder on the same bytes
  dec <- decode_bran_chunk(enc, meta)                                      # [x, y]
  stopifnot(isTRUE(all.equal(t(dec)[ok_y, ok_x], truth[yi[ok_y], xi[ok_x]], tolerance = 1e-6)))
}
cat("R raw decoder: 4 synthetic chunks round trip\n")
y_ax <- data.frame(start = -74.95, step = 0.1, regular = TRUE)
x_ax <- data.frame(start = 0.05, step = 0.1, regular = TRUE)
rows <- icechunk_tile_rows(refs, meta, y_ax, x_ax)
sd_to_view(as_sedonadb_dataframe(as_raster_stream(rows,
  extra = data.frame(chunk_y = rows$chunk_y, chunk_x = rows$chunk_x))), "synth", overwrite = TRUE)
got <- as.data.frame(sd_sql(
  "SELECT chunk_y, chunk_x, RS_Width(rast) AS w, RS_Height(rast) AS h,
          RS_SummaryStats(rast, 'count', 1, true) AS n, RS_SummaryStats(rast, 'sum', 1, true) AS s
   FROM synth ORDER BY chunk_y, chunk_x"))
want <- do.call(rbind, lapply(seq_len(nrow(refs)), function(k) {
  yi <- refs$dim_1[k] * ch + seq_len(ch); xi <- refs$dim_2[k] * cw + seq_len(cw)
  v <- truth[yi[yi <= ny], xi[xi <= nx]]; v <- v[v != fill]
  data.frame(chunk_y = refs$dim_1[k], chunk_x = refs$dim_2[k], n_want = length(v), s_want = sum(as.numeric(v)))
}))
cmp <- merge(got, want)
print(cmp)
stopifnot(all(cmp$n == cmp$n_want), isTRUE(all.equal(cmp$s, cmp$s_want, tolerance = 1e-6)))
cat("SedonaDB decodes bytes/shuffle/zlib chunks, edges clipped, fill excluded: sums match\n")

# ---- 2. an https chunk through SedonaDB --------------------------------

s <- tabularberg::ic_session_readonly(tabularberg::ic_repo_open(bran_store("mld")), branch = "main")
tm <- read_axis(s, "Time")$values
cr <- tabularberg::ic_chunk_refs(s, "/Time")
url <- paste0("https://data.source.coop/ausantarctic/ausantarctic-scratch/bluelink/bluelink-daily-mld/icechunk/",
              cr$location[1])
tmeta <- ic_json(s, "Time/zarr.json")
row <- data.frame(tile = 1L, crs = NA_character_, t0 = 0, t1 = 1, t2 = 0, t3 = 0, t4 = 0, t5 = 1,
                  width = length(tm), height = 1L, band = 1L, name = "Time", gdal_type = "Float64",
                  data_type = .dtype("Float64")$sedona, src_h = 1L, src_w = length(tm),
                  nodata = NA_real_, fill = 0, codecs = as.character(jsonlite::toJSON(tmeta$codecs, auto_unbox = TRUE)),
                  uri = url, offset = 0, size = as.numeric(cr$length[1]))
q <- "SELECT RS_SummaryStats(rast, 'sum', 1, false) AS s FROM t"
before <- tryCatch({ sd_to_view(as_sedonadb_dataframe(as_raster_stream(row)), "t", overwrite = TRUE)
                     as.data.frame(sd_sql(q))$s }, error = function(e) conditionMessage(e))
if (is.numeric(before)) {
  # apache/sedona-db#1771: the session makes the host's store on demand
  cat("https chunk fetched with no registration (this build makes stores on demand)\n")
  after <- before
} else {
  cat("https chunk before registering the host:\n  ", substr(paste(before), 1, 200), "\n")
  sedona_register_https("https://data.source.coop/ausantarctic/ausantarctic-scratch/README.md")
  sd_to_view(as_sedonadb_dataframe(as_raster_stream(row)), "t", overwrite = TRUE)
  after <- as.data.frame(sd_sql(q))$s
}
cat(sprintf("after: SedonaDB sum %.6f, R sum %.6f\n", after, sum(tm)))
stopifnot(isTRUE(all.equal(after, sum(tm))))
cat("SedonaDB fetched and decoded an https chunk (zstd)\n")
