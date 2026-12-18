# tilerows: chunk references harvested in R, shaped as SedonaDB tile rows
# and as byterefs tables, handed over as an Arrow stream.
#
# Needs gdalraster and nanoarrow. Source this file; it defines functions only.
#
# Shapes, as in regular-in-what chapter "One row or many":
#   refs      byterefs/0.1-shaped tables: sources, arrays, chunks (rung 2 + 4)
#   rows      self-describing tile rows, one per (tile, band) here, one per
#             tile once bands are folded into the Arrow struct (rung 4)
#   logical   one whole-file row read through the sedona.gdal codec (rung 1-2)
# Levels: fetch_chunk() is level 1 -> 2, decode_chunk() is 2 -> 3,
# tile_cells() is 3 -> 4.

# ---------------------------------------------------------------- types ----

# GDAL data type name -> SedonaDB BandDataType code, numpy dtype, R reader
.dtypes <- data.frame(
  gdal   = c("Byte", "Int8", "UInt16", "Int16", "UInt32", "Int32", "Float32", "Float64"),
  sedona = c(1L, 10L, 2L, 3L, 4L, 5L, 6L, 7L),
  numpy  = c("|u1", "|i1", "<u2", "<i2", "<u4", "<i4", "<f4", "<f8"),
  size   = c(1L, 1L, 2L, 2L, 4L, 4L, 4L, 8L),
  what   = c("integer", "integer", "integer", "integer", "integer", "integer", "double", "double"),
  signed = c(FALSE, TRUE, FALSE, TRUE, FALSE, TRUE, TRUE, TRUE),
  stringsAsFactors = FALSE
)

.dtype <- function(gdal_name) {
  d <- .dtypes[.dtypes$gdal == gdal_name, ]
  if (nrow(d) != 1L) stop("data type not supported here: ", gdal_name)
  d
}

# One value as little-endian bytes of the band's type (nodata, fill_value)
encode_value <- function(x, gdal_name) {
  if (is.null(x) || is.na(x)) return(NULL)
  d <- .dtype(gdal_name)
  if (d$what == "double") return(writeBin(as.double(x), raw(), size = d$size, endian = "little"))
  if (d$size == 1L) return(as.raw(bitwAnd(as.integer(x), 255L)))
  writeBin(as.integer(x), raw(), size = d$size, endian = "little")
}

# --------------------------------------------------------------- codecs ----

# Zarr v3 codec chain (JSON) for a TIFF's compression, following the
# byterefs/0.1 codec mapping. The same string is byterefs arrays.codec and
# SedonaDB band.codecs.
tiff_codecs <- function(compression, predictor = "") {
  if (nzchar(predictor) && predictor != "1") {
    stop("TIFF PREDICTOR=", predictor, " has no codec in SedonaDB's standard set yet")
  }
  bytes <- '{"name":"bytes","configuration":{"endian":"little"}}'
  switch(toupper(if (nzchar(compression)) compression else "NONE"),
    NONE = sprintf("[%s]", bytes),
    DEFLATE = sprintf('[%s,{"name":"numcodecs.zlib","configuration":{"level":6}}]', bytes),
    ZSTD = sprintf('[%s,{"name":"zstd","configuration":{"level":0,"checksum":false}}]', bytes),
    stop("TIFF COMPRESSION=", compression, " is not expandable to standard codecs; ",
         "read it as a logical row (logical_row()) through the sedona.gdal codec")
  )
}

# The one spelling SedonaDB writes for a whole-file band read through GDAL
gdal_codecs <- function(band) sprintf('[{"name":"sedona.gdal","configuration":{"band":%d}}]', band)

# --------------------------------------------------------------- harvest ----

.crs_string <- function(ds) {
  wkt <- ds$getProjection()
  if (!nzchar(wkt)) return(NA_character_)
  epsg <- tryCatch(gdalraster::srs_find_epsg(wkt), error = function(e) NULL)
  if (length(epsg) == 1L && !is.na(epsg) && nzchar(epsg)) epsg else wkt
}

# Harvest a tiled GeoTIFF / COG into byterefs/0.1-shaped tables.
#   sources: source_id, source
#   arrays:  one row ("image"), dims band,y,x, shape, chunks, dtype, fill,
#            codec, attrs (geotransform and crs, which 0.1 keeps as coords)
#   chunks:  source_id, dim_0 (band), dim_1 (block row), dim_2 (block col),
#            present, offset, size
# Offsets and sizes come from the TIFF tile index through GDAL's TIFF
# metadata domain; no TIFF parser of our own.
cog_refs <- function(dsn) {
  ds <- new(gdalraster::GDALRaster, dsn)
  on.exit(ds$close())
  nx <- ds$getRasterXSize(); ny <- ds$getRasterYSize(); nb <- ds$getRasterCount()
  bs <- ds$getBlockSize(1L)
  bx <- bs[1]; by <- bs[2]
  if (by == 1L || by < ny && bx == nx) stop("not a tiled TIFF (strips): ", dsn)
  interleave <- ds$getMetadataItem(0L, "INTERLEAVE", "IMAGE_STRUCTURE")
  if (nb > 1L && identical(interleave, "PIXEL")) {
    stop("pixel-interleaved multiband TIFF: one tile holds every band ",
         "(an open question in apache/sedona-db#1598)")
  }
  types <- vapply(seq_len(nb), ds$getDataTypeName, "")
  if (length(unique(types)) != 1L) stop("bands differ in data type")
  gname <- types[1]
  codec <- tiff_codecs(ds$getMetadataItem(0L, "COMPRESSION", "IMAGE_STRUCTURE"),
                       ds$getMetadataItem(0L, "PREDICTOR", "IMAGE_STRUCTURE"))
  f <- new(gdalraster::VSIFile, dsn)
  magic <- rawToChar(f$read(2))
  f$close()
  if (magic != "II") stop("big-endian TIFF: bytes codec would need endian big")
  nodata <- ds$getNoDataValue(1L)
  nbx <- ceiling(nx / bx); nby <- ceiling(ny / by)
  grid <- expand.grid(dim_2 = seq_len(nbx) - 1L, dim_1 = seq_len(nby) - 1L,
                      dim_0 = seq_len(nb) - 1L)[, c("dim_0", "dim_1", "dim_2")]
  item <- function(band, key, j, i) ds$getMetadataItem(band, sprintf("%s_%d_%d", key, j, i), "TIFF")
  off <- character(nrow(grid)); siz <- character(nrow(grid))
  for (k in seq_len(nrow(grid))) {
    off[k] <- item(grid$dim_0[k] + 1L, "BLOCK_OFFSET", grid$dim_2[k], grid$dim_1[k])
    siz[k] <- item(grid$dim_0[k] + 1L, "BLOCK_SIZE", grid$dim_2[k], grid$dim_1[k])
  }
  present <- nzchar(off) & off != "0"
  chunks <- data.frame(source_id = 1L, grid, present = as.integer(present),
                       offset = ifelse(present, as.numeric(off), NA_real_),
                       size = ifelse(present, as.numeric(siz), NA_real_))
  gt <- ds$getGeoTransform()
  attrs <- sprintf('{"geotransform":[%s],"crs":%s}',
                   paste(format(gt, digits = 17), collapse = ","),
                   jsonlite_str(.crs_string(ds)))
  list(
    sources = data.frame(source_id = 1L, source = dsn),
    arrays = data.frame(array = "image", kind = "data", storage = "referenced",
                        dims = '["band","y","x"]',
                        shape = sprintf("[%d,%d,%d]", nb, ny, nx),
                        chunks = sprintf("[1,%d,%d]", by, bx),
                        dtype = .dtype(gname)$numpy,
                        fill = if (is.na(nodata)) "0" else format(nodata, digits = 17),
                        codec = codec, attrs = attrs,
                        gdal_type = gname, band_names = paste(sprintf("band_%d", seq_len(nb)), collapse = ",")),
    chunks = chunks
  )
}

# Minimal JSON string quoting (no jsonlite dependency)
jsonlite_str <- function(x) {
  if (is.na(x)) return("null")
  x <- gsub("\\\\", "\\\\\\\\", x); x <- gsub('"', '\\\\"', x); x <- gsub("\n", "\\\\n", x)
  paste0('"', x, '"')
}

.int_json <- function(s) as.integer(strsplit(gsub("[][ ]", "", s), ",")[[1]])
.attr_gt <- function(attrs) {
  as.numeric(strsplit(sub('.*"geotransform":\\[([^]]*)\\].*', "\\1", attrs), ",")[[1]])
}
.attr_crs <- function(attrs) {
  if (grepl('"crs":null', attrs, fixed = TRUE)) return(NA_character_)
  s <- sub('.*"crs":"(.*)"\\}$', "\\1", attrs)
  gsub('\\\\"', '"', gsub("\\\\n", "\n", s))
}

# ------------------------------------------------- the join: tile rows ----

# Join sources and arrays onto chunk rows: one self-describing row per
# (tile, band). Description columns repeat on every row; that is the point.
# Edge tiles keep the stored (padded) shape as source_shape and clip with
# a view, as SedonaDB's own Zarr tile rows do.
tile_rows <- function(refs) {
  a <- refs$arrays
  shape <- .int_json(a$shape); chunk <- .int_json(a$chunks)
  ny <- shape[2]; nx <- shape[3]; by <- chunk[2]; bx <- chunk[3]
  gt <- .attr_gt(a$attrs)
  ch <- merge(refs$chunks, refs$sources, by = "source_id", sort = FALSE)
  ch <- ch[order(ch$dim_1, ch$dim_2, ch$dim_0), ]
  xoff <- ch$dim_2 * bx; yoff <- ch$dim_1 * by
  w <- pmin(bx, nx - xoff); h <- pmin(by, ny - yoff)
  nodata <- if (a$fill == "0") NULL else as.numeric(a$fill)
  data.frame(
    tile = match(paste(ch$dim_1, ch$dim_2), unique(paste(ch$dim_1, ch$dim_2))),
    crs = .attr_crs(a$attrs),
    t0 = gt[1] + xoff * gt[2] + yoff * gt[3], t1 = gt[2], t2 = gt[3],
    t3 = gt[4] + xoff * gt[5] + yoff * gt[6], t4 = gt[5], t5 = gt[6],
    width = w, height = h,
    band = ch$dim_0 + 1L,
    name = strsplit(a$band_names, ",")[[1]][ch$dim_0 + 1L],
    gdal_type = a$gdal_type, data_type = .dtype(a$gdal_type)$sedona,
    src_h = by, src_w = bx,
    nodata = if (is.null(nodata)) NA_real_ else nodata,
    fill = as.numeric(a$fill),
    codecs = a$codec,
    uri = ifelse(ch$present == 1L, ch$source, NA_character_),
    offset = ch$offset, size = ch$size,
    stringsAsFactors = FALSE, row.names = NULL
  )
}

# ------------------------------------------------- the group: back to refs ----

# Group self-describing rows back to byterefs tables. The chunk key is not
# stored in a tile row; it is implied by the row's transform and shape
# against the shared description, and recovered here.
tile_rows_to_refs <- function(rows) {
  desc <- unique(rows[, c("crs", "t1", "t2", "t4", "t5", "gdal_type", "src_h", "src_w",
                          "nodata", "fill", "codecs")])
  if (nrow(desc) != 1L) stop("rows do not share one description")
  # the source's origin is the transform of the tile at the top-left
  x0 <- min(rows$t0); y0 <- if (desc$t5 < 0) max(rows$t3) else min(rows$t3)
  col <- as.integer(round((rows$t0 - x0) / desc$t1 / desc$src_w))
  row <- as.integer(round((rows$t3 - y0) / desc$t5 / desc$src_h))
  srcs <- unique(stats::na.omit(rows$uri))
  if (length(srcs) != 1L) stop("expected one source")
  chunks <- data.frame(source_id = 1L, dim_0 = rows$band - 1L, dim_1 = row, dim_2 = col,
                       present = as.integer(!is.na(rows$uri)),
                       offset = rows$offset, size = rows$size)
  chunks <- chunks[order(chunks$dim_0, chunks$dim_1, chunks$dim_2), ]
  rownames(chunks) <- NULL
  list(sources = data.frame(source_id = 1L, source = srcs), chunks = chunks)
}

# ---------------------------------------------------- logical (whole) row ----

# One row for the whole file, each band read through the sedona.gdal codec:
# the chunk is the whole object, no offset or size (rung 1-2).
logical_row <- function(dsn) {
  ds <- new(gdalraster::GDALRaster, dsn)
  on.exit(ds$close())
  nb <- ds$getRasterCount(); gt <- ds$getGeoTransform()
  gname <- ds$getDataTypeName(1L); nd <- ds$getNoDataValue(1L)
  data.frame(tile = 1L, crs = .crs_string(ds),
             t0 = gt[1], t1 = gt[2], t2 = gt[3], t3 = gt[4], t4 = gt[5], t5 = gt[6],
             width = ds$getRasterXSize(), height = ds$getRasterYSize(),
             band = seq_len(nb), name = sprintf("band_%d", seq_len(nb)),
             gdal_type = gname, data_type = .dtype(gname)$sedona,
             src_h = ds$getRasterYSize(), src_w = ds$getRasterXSize(),
             nodata = nd, fill = NA_real_,
             codecs = vapply(seq_len(nb), gdal_codecs, ""),
             uri = dsn, offset = NA_real_, size = NA_real_,
             stringsAsFactors = FALSE)
}

# ----------------------------------------------------------------- levels ----

# Level 1 -> 2: the encoded bytes of one chunk (works for /vsicurl/ too)
fetch_chunk <- function(uri, offset, size) {
  f <- new(gdalraster::VSIFile, uri)
  on.exit(f$close())
  f$seek(bit64::as.integer64(offset), "SEEK_SET")
  f$read(size)
}

# Level 2 -> 3: decode one chunk to an h x w matrix of the stored (padded)
# shape. Covers the codecs tiff_codecs() emits that base R can decode.
decode_chunk <- function(bytes, codecs, gdal_type, src_h, src_w) {
  if (grepl("numcodecs.zlib", codecs, fixed = TRUE)) {
    bytes <- memDecompress(bytes, type = "gzip")
  } else if (grepl('"zstd"', codecs, fixed = TRUE)) {
    stop("zstd decode in R needs a zstd binding; use DEFLATE for the local check")
  }
  d <- .dtype(gdal_type)
  v <- readBin(bytes, what = d$what, n = src_h * src_w, size = d$size,
               signed = if (d$what == "integer" && d$size < 4L) d$signed else TRUE,
               endian = "little")
  matrix(v, nrow = src_h, ncol = src_w, byrow = TRUE)
}

# Level 3 -> 4: one value per row, with its index in the source grid
tile_cells <- function(m, row) {
  m <- m[seq_len(row$height), seq_len(row$width), drop = FALSE]
  data.frame(band = row$band,
             y = rep(seq_len(row$height) - 1L, times = row$width),
             x = rep(seq_len(row$width) - 1L, each = row$height),
             value = as.vector(m))
}

# ---------------------------------------------- Arrow: SedonaDB RasterSchema ----

# The storage type of SedonaDB's sedona.raster extension, field for field
# (rust/sedona-schema/src/raster.rs on the band-layout branch,
# apache/sedona-db#1660). SedonaDB compares this type exactly, so names,
# order and nullability all matter.
raster_storage_schema <- function() {
  nn <- function(s) nanoarrow::nanoarrow_schema_modify(s, list(flags = 0L))
  lst <- function(item, child_name = "item") {
    s <- nanoarrow::na_list(item)
    nanoarrow::nanoarrow_schema_modify(s, list(children = stats::setNames(list(item), child_name)))
  }
  view_entry <- nanoarrow::na_struct(list(
    source_axis = nanoarrow::na_int64(nullable = FALSE), start = nanoarrow::na_int64(nullable = FALSE),
    step = nanoarrow::na_int64(nullable = FALSE), steps = nanoarrow::na_int64(nullable = FALSE)
  ), nullable = FALSE)
  chunk <- nanoarrow::na_struct(list(
    uri = nanoarrow::na_string_view(), offset = nanoarrow::na_int64(), size = nanoarrow::na_int64(),
    content_type = nanoarrow::na_string_view(), checksum = nanoarrow::na_string_view(),
    inline = nanoarrow::na_binary_view()
  ), nullable = TRUE)
  band <- nanoarrow::na_struct(list(
    name = nanoarrow::na_string(),
    dim_names = nn(lst(nanoarrow::na_string(nullable = FALSE))),
    source_shape = nn(lst(nanoarrow::na_int64(nullable = FALSE))),
    data_type = nanoarrow::na_uint32(nullable = FALSE),
    nodata = nanoarrow::na_binary(),
    view = lst(view_entry),
    codecs = nanoarrow::na_string_view(),
    chunk = chunk,
    fill_value = nanoarrow::na_binary(),
    data = nanoarrow::na_binary_view(nullable = FALSE)
  ), nullable = FALSE)
  nanoarrow::na_struct(list(
    crs = nanoarrow::na_string_view(),
    transform = nn(lst(nanoarrow::na_double(nullable = FALSE))),
    spatial_dims = nn(lst(nanoarrow::na_string_view(nullable = FALSE))),
    spatial_shape = nn(lst(nanoarrow::na_int64(nullable = FALSE))),
    bands = lst(band, "band")
  ))
}

raster_schema <- function() {
  nanoarrow::na_extension(raster_storage_schema(), "sedona.raster", "")
}

# ---- small array builders (nanoarrow builds list<struct> only via arrow) ----

.validity <- function(valid) {
  if (all(valid)) return(NULL)
  nanoarrow::as_nanoarrow_array(valid, schema = nanoarrow::na_bool())$buffers[[2]]
}

# A list array from its flattened child and per-element lengths (NA = null)
.na_list <- function(child, lengths, schema) {
  valid <- !is.na(lengths)
  lengths[!valid] <- 0L
  offsets <- c(0L, cumsum(as.integer(lengths)))
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(schema),
    list(length = length(lengths), null_count = sum(!valid), offset = 0L,
         buffers = list(.validity(valid), nanoarrow::as_nanoarrow_buffer(offsets)),
         children = list(child)),
    validate = FALSE
  )
}

# A struct array from named child arrays (NA in `valid` = null element)
.na_struct <- function(children, schema, valid = NULL) {
  n <- children[[1]]$length
  if (is.null(valid)) valid <- rep(TRUE, n)
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(schema),
    list(length = n, null_count = sum(!valid), offset = 0L,
         buffers = list(.validity(valid)), children = children),
    validate = FALSE
  )
}

.leaf <- function(x, schema) {
  # nanoarrow converts R integers to uint32 only through arrow; build int32
  # (same buffer layout, values here are small and positive) and relabel
  if (identical(schema$format, "I")) {
    a <- nanoarrow::as_nanoarrow_array(as.integer(x), schema = nanoarrow::na_int32())
    nanoarrow::nanoarrow_array_set_schema(a, schema)
    return(a)
  }
  nanoarrow::as_nanoarrow_array(x, schema = schema)
}

# Build one sedona.raster array from rows (one row per tile and band, as
# from tile_rows() or logical_row()); bands are folded into each tile.
as_raster_array <- function(rows) {
  s <- raster_storage_schema()
  ch <- function(x, nm) x$children[[nm]]
  rows <- rows[order(rows$tile, rows$band), ]
  tiles <- rows[!duplicated(rows$tile), ]
  nt <- nrow(tiles); nbr <- nrow(rows)
  bs <- ch(s, "bands")$children[["band"]]

  # band children
  vs <- ch(bs, "view")
  clipped <- rows$height < rows$src_h | rows$width < rows$src_w
  view_entries <- .na_struct(list(
    source_axis = .leaf(rep(c(0, 1), sum(clipped)), ch(vs$children[["item"]], "source_axis")),
    start = .leaf(rep(0, 2 * sum(clipped)), ch(vs$children[["item"]], "start")),
    step = .leaf(rep(1, 2 * sum(clipped)), ch(vs$children[["item"]], "step")),
    steps = .leaf(as.vector(rbind(rows$height, rows$width)[, clipped, drop = FALSE]),
                  ch(vs$children[["item"]], "steps"))
  ), vs$children[["item"]])
  view <- .na_list(view_entries, ifelse(clipped, 2L, NA_integer_), vs)

  bin <- function(xs) lapply(xs, function(v) if (is.null(v)) NULL else v)
  nodata <- bin(Map(encode_value, rows$nodata, rows$gdal_type))
  fillv <- bin(Map(encode_value, rows$fill, rows$gdal_type))
  cs <- ch(bs, "chunk")
  has_chunk <- !is.na(rows$uri)
  chunk <- .na_struct(list(
    uri = .leaf(rows$uri, ch(cs, "uri")),
    offset = .leaf(rows$offset, ch(cs, "offset")),
    size = .leaf(rows$size, ch(cs, "size")),
    content_type = .leaf(rep(NA_character_, nbr), ch(cs, "content_type")),
    checksum = .leaf(rep(NA_character_, nbr), ch(cs, "checksum")),
    inline = .leaf(rep(list(NULL), nbr), ch(cs, "inline"))
  ), cs, has_chunk)
  dn <- ch(bs, "dim_names"); ss <- ch(bs, "source_shape")
  band <- .na_struct(list(
    name = .leaf(rows$name, ch(bs, "name")),
    dim_names = .na_list(.leaf(rep(c("y", "x"), nbr), dn$children[["item"]]), rep(2L, nbr), dn),
    source_shape = .na_list(.leaf(as.vector(rbind(rows$src_h, rows$src_w)), ss$children[["item"]]),
                            rep(2L, nbr), ss),
    data_type = .leaf(rows$data_type, ch(bs, "data_type")),
    nodata = .leaf(nodata, ch(bs, "nodata")),
    view = view,
    codecs = .leaf(rows$codecs, ch(bs, "codecs")),
    chunk = chunk,
    fill_value = .leaf(fillv, ch(bs, "fill_value")),
    data = .leaf(rep(list(raw(0)), nbr), ch(bs, "data"))
  ), bs)

  # raster children
  tr <- ch(s, "transform"); sd <- ch(s, "spatial_dims"); sh <- ch(s, "spatial_shape")
  storage <- .na_struct(list(
    crs = .leaf(tiles$crs, ch(s, "crs")),
    transform = .na_list(.leaf(as.vector(t(as.matrix(tiles[, paste0("t", 0:5)]))), tr$children[["item"]]),
                         rep(6L, nt), tr),
    spatial_dims = .na_list(.leaf(rep(c("x", "y"), nt), sd$children[["item"]]), rep(2L, nt), sd),
    spatial_shape = .na_list(.leaf(as.vector(rbind(tiles$width, tiles$height)), sh$children[["item"]]),
                             rep(2L, nt), sh),
    bands = .na_list(band, as.integer(table(factor(rows$tile, levels = tiles$tile))), ch(s, "bands"))
  ), s)
  nanoarrow::nanoarrow_array_set_schema(storage, raster_schema(), validate = TRUE)
  storage
}

# A one-column table stream ("rast") ready for SedonaDB, DuckDB or IPC
# `extra`: optional data.frame with one row per tile (in tile order), whose
# columns travel alongside the raster, e.g. a time stamp or chunk indices,
# so SQL can filter on them before any pixels are fetched.
as_raster_stream <- function(rows, column = "rast", extra = NULL) {
  rast <- as_raster_array(rows)
  children <- stats::setNames(list(rast), column)
  schemas <- stats::setNames(list(raster_schema()), column)
  if (!is.null(extra)) {
    if (nrow(extra) != rast$length) stop("extra needs one row per tile")
    for (nm in names(extra)) {
      a <- nanoarrow::as_nanoarrow_array(extra[[nm]])
      children[[nm]] <- a
      schemas[[nm]] <- nanoarrow::infer_nanoarrow_schema(a)
    }
  }
  tbl_schema <- nanoarrow::na_struct(schemas)
  tbl <- .na_struct(children, tbl_schema)
  nanoarrow::nanoarrow_array_set_schema(tbl, tbl_schema, validate = TRUE)
  nanoarrow::basic_array_stream(list(tbl), schema = tbl_schema)
}

# One line per schema node: path, format, nullable. The same walk over the
# Rust type exported through the C data interface (check-schema/) must give
# identical lines, since that interface is how SedonaDB receives a stream.
schema_lines <- function(schema, path = "") {
  here <- if (nzchar(path)) path else "<root>"
  nullable <- bitwAnd(schema$flags, 2L) != 0L
  out <- sprintf("%s %s %s", here, schema$format, if (nullable) "null" else "notnull")
  for (nm in names(schema$children)) {
    out <- c(out, schema_lines(schema$children[[nm]], paste0(if (nzchar(path)) paste0(path, ".") else "", nm)))
  }
  out
}
