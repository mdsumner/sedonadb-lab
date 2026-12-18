# Read the same BRAN chunks through every route available and compare
# values and times. Run harvest.R first. Needs a machine that reaches the
# BRAN source files on NCI THREDDS (the Nectar VM or Setonix).
#
#   Rscript compare.R [first_year] [last_year]          # default 2004 2015
#
# The window spans the switch from BRAN2020 to BRAN2023 (2010-01-01), so the
# routes read through the virtual concatenation in the store.
#
# Routes, each reading one spatial chunk at one time step:
#   tabularberg, raw       ic_get() fetches the virtual chunk; R decodes it
#   tabularberg + pizzarr  pizzarr's R decoder over tabularberg's store
#   GDAL                   GDAL's Icechunk driver through gdalraster
#   pizzarr zarrs          pizzarr's zarrs IcechunkStore
#   icechunk-r             icechunk-r's store (virtual chunks may be unsupported)
#   byterefs + curl        the tile rows' references fetched as concurrent
#                          HTTP ranges, decoded in R (no Icechunk client)
#   SedonaDB               tile rows for every time step, filtered in SQL,
#                          decoded by the engine
#
# TILES_SEDONA_FIRST=1 runs SedonaDB before the R routes.
# A route whose package is missing, or that fails, is recorded and skipped.

here <- dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE)))
source(file.path(here, "..", "tilerows", "R", "tilerows.R"))
source(file.path(here, "R", "icechunk-tiles.R"))
library(tabularberg)

args <- commandArgs(TRUE)
y1 <- if (length(args) >= 1) as.integer(args[1]) else 2004L
y2 <- if (length(args) >= 2) as.integer(args[2]) else 2015L
out_dir <- Sys.getenv("TILES_OUT", "out")
h <- readRDS(file.path(out_dir, "mld-tiles.rds"))
variable <- h$variable; meta <- h$meta; rows <- h$rows; cy <- h$chunk[1]; cx <- h$chunk[2]
fill <- as.numeric(meta$fill_value)

# the time steps: 15 July each year, from the regular axis (no search needed)
time_ax <- h$axes[1, ]
origin <- as.POSIXct(sub("^days since ", "", time_ax$units), tz = "UTC")
targets <- as.POSIXct(sprintf("%d-07-15 12:00", y1:y2), tz = "UTC")
its <- as.integer(round((as.numeric(targets - origin, units = "days") - time_ax$start) / time_ax$step)) + 1L
stopifnot(all(its >= 1 & its <= time_ax$n))
r0 <- rows[rows$time_index == its[1] - 1, ]
ch <- r0$src_h; cw <- r0$src_w; hh <- r0$height; ww <- r0$width
yoff <- cy * ch; xoff <- cx * cw
release <- sub(".*/BRAN/(BRAN[0-9]+)/.*", "\\1", rows$uri[match(its - 1, rows$time_index)])
cat(sprintf("%d steps, %s; chunk (y %d, x %d), %d x %d cells; releases: %s\n", length(its),
            paste(range(format(targets, "%Y-%m-%d")), collapse = " to "), cy, cx, ww, hh,
            paste(names(table(release)), table(release), sep = " x", collapse = ", ")))

fixfill <- function(m) { m[!is.finite(m) | abs(m) >= abs(fill) / 10] <- NA; m }  # [x, y]
run_series <- function(f, its) {
  sec <- system.time(data <- lapply(its, f))[["elapsed"]]
  list(sec = sec, steps = length(its), data = data)
}
try_route <- function(name, setup) {
  f <- tryCatch(setup(), error = function(e) e)
  if (inherits(f, "error")) { cat(sprintf("  %-26s skipped: %s\n", name, conditionMessage(f))); return(NULL) }
  r <- tryCatch(run_series(f, its), error = function(e) e)
  if (inherits(r, "error")) { cat(sprintf("  %-26s failed: %s\n", name, conditionMessage(r))); return(NULL) }
  cat(sprintf("  %-26s %.1f s\n", name, r$sec)); r
}

repo <- ic_repo_open(bran_store(variable), authorize = "https://thredds.nci.org.au/")
s <- ic_session_readonly(repo, branch = "main")
key <- function(it) sprintf("%s/c/%d/%d/%d", variable, it - 1, cy, cx)
store_url <- sprintf("https://data.source.coop/ausantarctic/ausantarctic-scratch/bluelink/bluelink-daily-%s/icechunk", variable)

# TILES_SEDONA_FIRST=1 runs SedonaDB before any R route has requested the
# same byte ranges, to rule out a warm server cache favouring it
sedona_first <- identical(Sys.getenv("TILES_SEDONA_FIRST"), "1")
# SedonaDB: every time step as a tile row; SQL picks the steps, and only
# those rows' chunks are fetched and decoded (concurrently, under the
# session's I/O budget)
run_sedona <- function() tryCatch({
  library(sedonadb)
  sedona_register_https("https://thredds.nci.org.au/thredds/fileServer/gb6/BRAN/README.parquet")
  build <- system.time({
    stream <- as_raster_stream(rows[, setdiff(names(rows), "time")],
      extra = data.frame(time = rows$time, time_index = rows$time_index))
    sd_to_view(as_sedonadb_dataframe(stream), "bran", overwrite = TRUE)
  })[["elapsed"]]
  q <- sprintf("SELECT time_index, RS_SummaryStats(rast, 'count', 1, true) AS n,
                       RS_SummaryStats(rast, 'sum', 1, true) AS s
                FROM bran WHERE time_index IN (%s) ORDER BY time_index", paste(its - 1, collapse = ", "))
  sec <- system.time(got <- as.data.frame(sd_sql(q)))[["elapsed"]]
  cat(sprintf("  %-26s %.1f s (+ %.1f s to build %d tile rows)\n", "SedonaDB", sec, build, nrow(rows)))
  list(sec = sec, build = build, got = got)
}, error = function(e) { cat(sprintf("  %-26s failed: %s\n", "SedonaDB", conditionMessage(e))); NULL })

if (sedona_first) sedona <- run_sedona()

res <- list()
res[["tabularberg, raw"]] <- try_route("tabularberg, raw", function() {
  function(it) fixfill(decode_bran_chunk(ic_get(s, key(it)), meta)[seq_len(ww), seq_len(hh)])
})
sel <- function(it) list(pizzarr::slice(it, it), pizzarr::slice(yoff + 1, yoff + hh),
                         pizzarr::slice(xoff + 1, xoff + ww))
res[["tabularberg + pizzarr"]] <- try_route("tabularberg + pizzarr", function() {
  a <- pizzarr::zarr_open_array(ic_pizzarr_store(s), path = variable, mode = "r")
  function(it) fixfill(t(drop(a$get_item(sel(it))$data)))
})
res[["GDAL"]] <- try_route("GDAL", function() {
  dsn <- paste0("ICECHUNK:/vsicurl/", store_url, "/repo")
  ds <- new(gdalraster::GDALMultiDimRaster, dsn)
  arr <- ds$openMDArray(paste0("/", variable))
  function(it) fixfill(matrix(arr$read(c(it - 1, yoff, xoff), c(1, hh, ww), NULL), nrow = ww))
})
res[["pizzarr zarrs"]] <- try_route("pizzarr zarrs", function() {
  if (!"icechunk" %in% pizzarr::pizzarr_compiled_features()) stop("pizzarr built without the icechunk feature")
  a <- pizzarr::zarr_open_array(
    pizzarr::IcechunkStore$new(store_url, branch = "main",
                               virtual_chunk_containers = list("https://thredds.nci.org.au/" = list())),
    path = variable, mode = "r")
  function(it) fixfill(t(drop(a$get_item(sel(it))$data)))
})
res[["icechunk-r"]] <- try_route("icechunk-r", function() {
  st <- icechunk::open_repository(icechunk::s3_storage(
    bucket = "ausantarctic", prefix = sub("^.*ausantarctic/", "", store_url),
    endpoint_url = "https://data.source.coop", region = "us-west-2", anonymous = TRUE, force_path_style = TRUE))
  store <- st$readonly_session(branch = "main")$store
  function(it) fixfill(decode_bran_chunk(store$get(key(it)), meta)[seq_len(ww), seq_len(hh)])
})

# byterefs + curl: the same references straight from the tile rows, fetched
# as concurrent HTTP range requests and decoded in R; no Icechunk client at
# all. The parallel baseline for SedonaDB's concurrent loading.
res[["byterefs + curl, parallel"]] <- (function() {
  if (!requireNamespace("curl", quietly = TRUE)) { cat(sprintf("  %-26s skipped: no curl package\n", "byterefs + curl, parallel")); return(NULL) }
  sel_rows <- rows[match(its - 1, rows$time_index), ]
  r <- tryCatch({
    fetch_sec <- system.time(
      enc <- fetch_ranges(sel_rows$uri, sel_rows$offset, sel_rows$size, connections = length(its)))[["elapsed"]]
    decode_sec <- system.time(
      data <- lapply(enc, function(b) fixfill(decode_bran_chunk(b, meta)[seq_len(ww), seq_len(hh)])))[["elapsed"]]
    list(sec = fetch_sec + decode_sec, fetch_sec = fetch_sec, decode_sec = decode_sec,
         mb = sum(lengths(enc)) / 1e6, steps = length(its), data = data)
  }, error = function(e) e)
  if (inherits(r, "error")) { cat(sprintf("  %-26s failed: %s\n", "byterefs + curl, parallel", conditionMessage(r))); return(NULL) }
  cat(sprintf("  %-26s %.1f s (fetch %.1f s for %.1f MB, decode in R %.1f s)\n", "byterefs + curl, parallel",
              r$sec, r$fetch_sec, r$mb, r$decode_sec)); r
})()

if (!sedona_first) sedona <- run_sedona()

# ---- compare --------------------------------------------------------------

res <- Filter(Negate(is.null), res)
if (length(res) == 0) stop("no R route read the chunks; is THREDDS reachable from here?")
ref <- res[[1]]$data
ref_n <- vapply(ref, function(m) sum(!is.na(m)), 0)
ref_s <- vapply(ref, function(m) sum(as.numeric(m), na.rm = TRUE), 0)
tab <- do.call(rbind, lapply(names(res), function(nm) {
  r <- res[[nm]]
  data.frame(route = nm, steps = r$steps, seconds = round(r$sec, 2), seconds_per_step = round(r$sec / r$steps, 2),
             same_as_first = isTRUE(all.equal(r$data, ref, tolerance = 0)),
             cells = sum(vapply(r$data, function(m) sum(!is.na(m)), 0)),
             checksum = sum(vapply(r$data, function(m) sum(as.numeric(m), na.rm = TRUE), 0)))
}))
if (!is.null(sedona)) {
  g <- sedona$got[match(its - 1, sedona$got$time_index), ]
  tab <- rbind(tab, data.frame(route = "SedonaDB", steps = nrow(g), seconds = round(sedona$sec, 2),
    seconds_per_step = round(sedona$sec / nrow(g), 2),
    same_as_first = isTRUE(all(g$n == ref_n)) && isTRUE(all.equal(g$s, ref_s, tolerance = 1e-9)),
    cells = sum(g$n), checksum = sum(g$s)))
}
print(tab, row.names = FALSE)
cat(sprintf("\nfirst route: %s; SedonaDB is compared by cell count and sum per step\n", names(res)[1]))
write.csv(tab, file.path(out_dir, sprintf("%s-compare-%d-%d.csv", variable, y1, y2)), row.names = FALSE)
