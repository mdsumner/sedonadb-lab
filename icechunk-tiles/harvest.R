# Harvest one BRAN (Bluelink) array from its Icechunk store as tables: the
# axes (as declarations where regular), the chunk references for one spatial
# chunk across every time step, and the SedonaDB tile rows they join to.
# No chunk bytes are read; this runs anywhere that reaches source.coop.
#
#   Rscript harvest.R [variable] [chunk_y] [chunk_x]     # default mld 0 0

here <- dirname(sub("--file=", "", grep("--file=", commandArgs(FALSE), value = TRUE)))
source(file.path(here, "..", "tilerows", "R", "tilerows.R"))
source(file.path(here, "R", "icechunk-tiles.R"))
library(tabularberg)

args <- commandArgs(TRUE)
variable <- if (length(args) >= 1) args[1] else "mld"
cy <- if (length(args) >= 2) as.integer(args[2]) else 0L
cx <- if (length(args) >= 3) as.integer(args[3]) else 0L
out_dir <- Sys.getenv("TILES_OUT", "out"); dir.create(out_dir, showWarnings = FALSE)

t0 <- Sys.time()
repo <- ic_repo_open(bran_store(variable), authorize = "https://thredds.nci.org.au/")
s <- ic_session_readonly(repo, branch = "main")
meta <- ic_json(s, paste0(variable, "/zarr.json"))
meta$name <- variable
dims <- unlist(meta$dimension_names)
axes <- lapply(dims, function(d) read_axis(s, d)); names(axes) <- dims
ax <- do.call(rbind, Map(axis_table, dims, axes))
cat(sprintf("opened store and read %d axes in %.1f s\n", length(dims), as.numeric(Sys.time() - t0, units = "secs")))
print(ax, row.names = FALSE)

# chunk references for one spatial chunk, every time step: a slab of the
# chunk grid, so only the manifests covering it are read
t1 <- Sys.time()
nt <- meta$shape[[1]]
slab <- list(dim_0 = c(0, nt), dim_1 = c(cy, cy + 1), dim_2 = c(cx, cx + 1))
# checksum columns need a tabularberg with ic_refs_arrow(checksums =)
has_checksums <- "checksums" %in% names(formals(ic_refs_arrow))
refs <- nanoarrow::convert_array_stream(
  if (has_checksums) ic_refs_arrow(s, variable, chunks = slab, checksums = TRUE)
  else ic_refs_arrow(s, variable, chunks = slab))
cat(sprintf("refs for chunk (y %d, x %d): %d rows in %.1f s\n", cy, cx, nrow(refs),
            as.numeric(Sys.time() - t1, units = "secs")))

# the virtual concatenation: which BRAN release each reference points into
time_origin <- as.POSIXct(sub("^days since ", "", ax$units[1]), tz = "UTC")
when <- time_origin + axes[[1]]$values[refs$dim_0 + 1] * 86400
release <- sub(".*/BRAN/(BRAN[0-9]+)/.*", "\\1", as.character(refs$path))
by_release <- aggregate(list(days = when), list(release = release), function(t) length(t))
by_release$first <- tapply(when, release, min)[by_release$release]
by_release$last <- tapply(when, release, max)[by_release$release]
by_release$first <- format(as.POSIXct(by_release$first, origin = "1970-01-01", tz = "UTC"), "%Y-%m-%d")
by_release$last <- format(as.POSIXct(by_release$last, origin = "1970-01-01", tz = "UTC"), "%Y-%m-%d")
print(by_release, row.names = FALSE)
if (has_checksums) {
  cat(sprintf("checksums recorded: %d of %d refs\n", sum(!is.na(refs$etag) | !is.na(refs$mtime)), nrow(refs)))
}

# the join: self-describing tile rows, the time stamp alongside
rows <- icechunk_tile_rows(refs, meta, ax[2, ], ax[3, ])
rows$time <- when
stream <- as_raster_stream(rows[, setdiff(names(rows), "time")],
                           extra = data.frame(time = rows$time, time_index = rows$time_index,
                                              chunk_y = rows$chunk_y, chunk_x = rows$chunk_x))
batch <- stream$get_next()
cat(sprintf("tile rows: %d, stream columns: %s\n", batch$length, paste(names(batch$children), collapse = ", ")))

saveRDS(list(variable = variable, meta = meta, axes = ax, rows = rows, chunk = c(cy, cx)), file.path(out_dir, sprintf("%s-tiles.rds", variable)))
write.csv(ax, file.path(out_dir, sprintf("%s-axes.csv", variable)), row.names = FALSE)
cat("wrote", file.path(out_dir, sprintf("%s-tiles.rds", variable)), "\n")
