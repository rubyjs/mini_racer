fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        // See src/engine/fork.rs.
        println!("cargo:rustc-cdylib-link-arg=-Wl,--wrap=madvise,--wrap=pthread_create");
    }
}
