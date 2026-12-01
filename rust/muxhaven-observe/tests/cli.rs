use std::process::Command;

#[test]
fn arguments_are_rejected_before_runtime_resolution() {
    let output = Command::new(env!("CARGO_BIN_EXE_muxhaven-observe"))
        .arg("--namespace")
        .output()
        .expect("run helper");
    assert!(output.status.success(), "handled exits return normally");
    assert!(output.stdout.is_empty(), "no stdout diagnostics");
    assert_eq!(
        String::from_utf8(output.stderr).unwrap(),
        "muxhaven-observe: observation unavailable\n"
    );
}
