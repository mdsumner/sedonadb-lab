use arrow_schema::ffi::FFI_ArrowSchema;
use arrow_schema::{DataType, Field};

#[allow(dead_code)]
mod raster;

fn walk(s: &FFI_ArrowSchema, path: &str, out: &mut Vec<String>) {
    let here = if path.is_empty() { "<root>" } else { path };
    let nullable = s.flags().map(|f| f.contains(arrow_schema::ffi::Flags::NULLABLE)).unwrap_or(false);
    out.push(format!("{} {} {}", here, s.format(), if nullable { "null" } else { "notnull" }));
    for c in s.children() {
        let p = if path.is_empty() { c.name().unwrap_or("").to_string() } else { format!("{}.{}", path, c.name().unwrap_or("")) };
        walk(c, &p, out);
    }
}

fn main() {
    let storage = DataType::Struct(raster::RasterSchema::fields());
    // the storage type is carried by a non-nullable field, as in the R dump
    let field = Field::new("", storage, false);
    let ffi = FFI_ArrowSchema::try_from(&field).expect("export");
    let mut out = Vec::new();
    walk(&ffi, "", &mut out);
    println!("{}", out.join("\n"));
}
