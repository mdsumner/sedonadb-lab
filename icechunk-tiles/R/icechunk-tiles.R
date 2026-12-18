# icechunk-tiles: an Icechunk store's chunk references, read as tables with
# tabularberg, handed to SedonaDB as tile rows, plus the other R readers of
# the same chunks for comparison.
#
# Needs tabularberg, nanoarrow, jsonlite, and ../../tilerows/R/tilerows.R
# (sourced by the scripts). SedonaDB, gdalraster, pizzarr and icechunk-r are
# only needed by compare.R.

# ------------------------------------------------------------ store ----

bran_store <- function(variable = "mld") {
  tabularberg::ic_storage_s3(
    "ausantarctic", sprintf("ausantarctic-scratch/bluelink/bluelink-daily-%s/icechunk", variable),
    region = "us-west-2", endpoint_url = "https://data.source.coop", anonymous = TRUE)
}

ic_json <- function(s, key) {
  jsonlite::fromJSON(rawToChar(tabularberg::ic_get(s, key)), simplifyVector = FALSE)
}

# zstd for coordinate chunks: base R from 4.5, otherwise a Python fallback
# (the VM and the gdal-r-ci images have a new enough R)
unzstd <- function(b) {
  tryCatch(memDecompress(b, "zstd"), error = function(e) {
    py <- Sys.getenv("TILES_PYTHON", "python3")
    f <- tempfile(); g <- tempfile(); writeBin(b, f)
    code <- sprintf(paste0("import zstandard; open('%s','wb').write(",
                           "zstandard.ZstdDecompressor().decompressobj().decompress(open('%s','rb').read()))"), g, f)
    if (system2(py, c("-c", shQuote(code))) != 0) stop("no zstd decoder: need R >= 4.5 or Python zstandard")
    readBin(g, "raw", file.size(g))
  })
}

# A 1-D coordinate array (one chunk, float64), as stored
read_axis <- function(s, name) {
  m <- ic_json(s, paste0(name, "/zarr.json"))
  b <- tabularberg::ic_get(s, paste0(name, "/c/0"))
  if (any(vapply(m$codecs, function(c) grepl("zstd", c$name), TRUE))) b <- unzstd(b)
  if (m$data_type != "float64") stop("axis ", name, " is ", m$data_type)
  list(values = readBin(b, "double", m$shape[[1]], size = 8, endian = "little"), attrs = m$attributes)
}

# The axis as a declaration when it is regular: start, step, n (and units)
axis_table <- function(name, ax) {
  v <- ax$values; d <- diff(v)
  regular <- length(v) > 1 && isTRUE(all.equal(d, rep(d[1], length(d)), tolerance = 1e-9))
  data.frame(axis = name, n = length(v), start = v[1], step = if (regular) d[1] else NA_real_,
             regular = regular, units = ax$attrs$units %||% NA_character_)
}
`%||%` <- function(a, b) if (is.null(a)) b else a

# ------------------------------------------------- refs to tile rows ----

# One self-describing SedonaDB tile row per chunk reference of a 3-D
# (time, y, x) array whose y and x axes are regular. The time index rides
# along as an extra column; the raster itself is the (y, x) chunk.
icechunk_tile_rows <- function(refs, meta, y, x, crs = "OGC:CRS84") {
  shp <- unlist(meta$shape); cs <- unlist(meta$chunk_grid$configuration$chunk_shape)
  if (length(shp) != 3 || cs[1] != 1) stop("expects (time, y, x) with one time step per chunk")
  if (!(y$regular && x$regular)) stop("y and x must be regular for an affine transform")
  ch <- cs[2]; cw <- cs[3]
  yoff <- refs$dim_1 * ch; xoff <- refs$dim_2 * cw
  h <- pmin(ch, shp[2] - yoff); w <- pmin(cw, shp[3] - xoff)
  # cell edges from cell centres; y here increases with row (south to north)
  x0 <- x$start - x$step / 2; y0 <- y$start - y$step / 2
  dtype <- switch(meta$data_type, float32 = "Float32", float64 = "Float64", int16 = "Int16",
                  stop("data type ", meta$data_type))
  codecs <- as.character(jsonlite::toJSON(meta$codecs, auto_unbox = TRUE))
  fill <- as.numeric(meta$fill_value)
  present <- refs$present == 1L
  data.frame(
    tile = seq_len(nrow(refs)), crs = crs,
    t0 = x0 + xoff * x$step, t1 = x$step, t2 = 0,
    t3 = y0 + yoff * y$step, t4 = 0, t5 = y$step,
    width = w, height = h, band = 1L, name = meta$name %||% "band_1",
    gdal_type = dtype, data_type = .dtype(dtype)$sedona,
    src_h = ch, src_w = cw, nodata = fill, fill = fill,
    codecs = codecs,
    uri = ifelse(present, as.character(refs$path), NA_character_),
    offset = ifelse(present, as.numeric(refs$offset), NA_real_),
    size = ifelse(present, as.numeric(refs$size), NA_real_),
    time_index = refs$dim_0, chunk_y = refs$dim_1, chunk_x = refs$dim_2,
    stringsAsFactors = FALSE
  )
}

# --------------------------------------------------- the raw decode ----

# numcodecs.shuffle undone for elementsize bytes: the encoded stream holds
# every element's byte 0, then every byte 1, and so on
unshuffle <- function(b, elementsize) {
  n <- length(b) %/% elementsize
  as.vector(t(matrix(b, nrow = n, ncol = elementsize)))
}

# One chunk's bytes (fetched however) decoded by the store's own codec chain:
# bytes(little) -> numcodecs.shuffle -> numcodecs.zlib, as BRAN uses
decode_bran_chunk <- function(enc, meta) {
  names <- vapply(meta$codecs, function(c) c$name, "")
  if (!identical(names, c("bytes", "numcodecs.shuffle", "numcodecs.zlib"))) {
    stop("raw decode written for bytes/shuffle/zlib, got: ", paste(names, collapse = ", "))
  }
  b <- memDecompress(enc, type = "gzip")  # handles zlib streams
  b <- unshuffle(b, meta$codecs[[2]]$configuration$elementsize)
  cs <- unlist(meta$chunk_grid$configuration$chunk_shape)
  v <- readBin(b, "double", prod(cs), size = 4, endian = "little")
  matrix(v, nrow = cs[3])  # [x, y] (C order, x fastest)
}

# Byte ranges fetched concurrently with curl's multi interface; returns the
# bodies in input order. multiplex = FALSE gives each request its own
# connection: by default curl puts them all on one HTTP/2 connection, which
# against NCI THREDDS is held to roughly one connection's throughput.
fetch_ranges <- function(urls, offsets, sizes, connections = 8L) {
  pool <- curl::new_pool(total_con = connections, host_con = connections, multiplex = FALSE)
  out <- vector("list", length(urls))
  for (k in seq_along(urls)) local({
    kk <- k
    h <- curl::new_handle(url = urls[kk])
    curl::handle_setheaders(h, Range = sprintf("bytes=%.0f-%.0f", offsets[kk], offsets[kk] + sizes[kk] - 1))
    curl::multi_add(h, pool = pool,
                    done = function(res) {
                      if (!res$status_code %in% c(200L, 206L)) stop("HTTP ", res$status_code, " for ", urls[kk])
                      out[[kk]] <<- res$content
                    },
                    fail = function(msg) stop(msg))
  })
  curl::multi_run(pool = pool)
  if (any(vapply(out, is.null, TRUE))) stop("some ranges were not fetched")
  out
}

# ------------------------------------------- SedonaDB object stores ----

# SedonaDB resolves a chunk uri through the session's object-store registry,
# and the R package has no call to register a store directly. Reading any
# path on a host registers that host's store first, so a deliberately failing
# read of a probe URL leaves the store registered for the chunk fetches.
# With apache/sedona-db#1771 the session makes the store on demand and this
# is no longer needed (it stays harmless).
sedona_register_https <- function(url) {
  res <- tryCatch(sedonadb::sd_read_parquet(url), error = function(e) e)
  invisible(res)
}
