use std::fs;
use std::io::{Read, Write};
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;

use serde_json::{Value, json};

use super::{Bridge, HostServicePaths, serve};

#[test]
fn framed_hello_is_decoded_after_the_length_prefix() {
    // Use the shipping frame loop, but never run production path resolution.
    struct TestDir(PathBuf);
    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir(&self.0);
        }
    }
    let path = std::env::temp_dir().join(format!("observe-cli-{}", std::process::id()));
    fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
    let directory = TestDir(path);
    let bridge = Bridge::new(HostServicePaths {
        directory: directory.0.clone(),
        socket: directory.0.join("c"),
    });

    let id = "00000000-0000-4000-8000-000000000101";
    let request = serde_json::to_vec(&json!({
        "version": 1, "id": id, "issuedAt": 1, "operation": {"hello": {}},
    }))
    .unwrap();
    let (mut client, helper) = UnixStream::pair().unwrap();
    client
        .write_all(&(request.len() as u32).to_be_bytes())
        .unwrap();
    client.write_all(&request).unwrap();
    client.shutdown(Shutdown::Write).unwrap();
    serve(bridge, helper.as_raw_fd(), helper.as_raw_fd()).expect("handled framed failure");
    drop(helper);

    let mut frame = Vec::new();
    client.read_to_end(&mut frame).unwrap();
    let (header, body) = frame.split_at(4);
    assert_eq!(
        u32::from_be_bytes(header.try_into().unwrap()) as usize,
        body.len()
    );
    let response: Value = serde_json::from_slice(body).unwrap();
    assert_eq!(response["version"], json!(1));
    assert_eq!(response["id"], json!(id));
    assert_eq!(response["body"]["failure"]["code"], json!("requestExpired"));
    assert!(response.get("generation").is_none());
}
