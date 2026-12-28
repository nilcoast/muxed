use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let proto_dir = manifest_dir.join("../proto");

    let protos = [
        proto_dir.join("common_types.proto"),
        proto_dir.join("client_to_server.proto"),
        proto_dir.join("server_to_client.proto"),
    ];

    for proto in &protos {
        println!("cargo:rerun-if-changed={}", proto.display());
    }

    prost_build::Config::new()
        .compile_protos(&protos, &[&proto_dir])
        .expect("failed to compile zellij .proto files");
}
