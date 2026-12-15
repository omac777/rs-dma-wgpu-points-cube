// Builds the Slint UI. The path is anchored to CARGO_MANIFEST_DIR rather than the
// process working directory, because the manifest now sits at the project root while
// this script lives one level down in rust/.
fn main() {
    let manifest_dir =
        std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR is set for build scripts");
    let ui = std::path::Path::new(&manifest_dir).join("ui/scene.slint");
    slint_build::compile(&ui).unwrap_or_else(|e| panic!("failed to compile {}: {e}", ui.display()));
}
