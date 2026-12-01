use serde_json::Value;

use crate::host_wire;
use crate::ssh_wire::{self, Operation, Request, Response};
use crate::test_support::{FIXED_ISSUED_AT, fixture, fixture_body, fixture_value, uuid};
use crate::uuid::WrappedUuid;

fn canonical<T: serde::Serialize>(value: &T) -> Vec<u8> {
    let value = serde_json::to_value(value).expect("serialize fixture value");
    serde_json::to_vec(&value).expect("canonical JSON")
}

#[test]
fn ssh_request_fixtures_round_trip_exactly() {
    let cases = [
        ("ssh/request-hello.json", Operation::Hello, None),
        (
            "ssh/request-list.json",
            Operation::List,
            Some(uuid("000000000110")),
        ),
        (
            "ssh/request-preview.json",
            Operation::Preview {
                session: WrappedUuid(uuid("000000000305")),
                lines: 10,
            },
            Some(uuid("000000000110")),
        ),
    ];
    for (name, operation, generation) in cases {
        let bytes = fixture(name);
        let request =
            Request::decode_body(&bytes).unwrap_or_else(|error| panic!("{name}: {error}"));
        assert_eq!(request.id, uuid("000000000101"), "{name} id");
        assert_eq!(request.generation, generation, "{name} generation");
        assert_eq!(request.issued_at, FIXED_ISSUED_AT, "{name} issuedAt");
        assert_eq!(request.operation, operation, "{name} operation");
        assert_eq!(canonical(&request), bytes, "{name} canonical bytes");
        assert_eq!(
            ssh_wire::encode_frame(&bytes).len(),
            bytes.len() + 4,
            "{name} frame length"
        );
    }
}

#[test]
fn ssh_response_fixtures_round_trip_exactly() {
    let names = [
        "ssh/response-hello.json",
        "ssh/response-hello-minimal.json",
        "ssh/response-sessions.json",
        "ssh/response-preview.json",
        "ssh/response-failure.json",
        "ssh/response-failure-no-generation.json",
        "ssh/response-failure-detail.json",
    ];
    for name in names {
        let bytes = fixture(name);
        let response = Response::decode(&bytes).unwrap_or_else(|error| panic!("{name}: {error}"));
        let expected: Value = serde_json::from_slice(&bytes).expect("fixture JSON");
        assert_eq!(response.to_value(), expected, "{name} parsed value");
        let frame = response.to_frame().expect("encode response");
        assert_eq!(
            u32::from_be_bytes(frame[..4].try_into().unwrap()) as usize,
            frame.len() - 4,
            "{name} header length"
        );
        assert_eq!(
            serde_json::from_slice::<Value>(&frame[4..]).unwrap(),
            expected,
            "{name} frame body"
        );
    }
}

#[test]
fn host_request_fixtures_match_exact_bytes() {
    let generation = uuid("000000001110");
    let cases = [
        (
            "host/request-hello.json",
            host_wire::Request::build(
                uuid("000000001101"),
                None,
                FIXED_ISSUED_AT,
                host_wire::Operation::Hello,
            ),
        ),
        (
            "host/request-list.json",
            host_wire::Request::build(
                uuid("000000001101"),
                Some(generation),
                FIXED_ISSUED_AT,
                host_wire::Operation::List,
            ),
        ),
        (
            "host/request-preview.json",
            host_wire::Request::build(
                uuid("000000001101"),
                Some(generation),
                FIXED_ISSUED_AT,
                host_wire::Operation::Preview {
                    session: WrappedUuid(uuid("000000001305")),
                    lines: 10,
                },
            ),
        ),
    ];
    for (name, request) in cases {
        let bytes = fixture(name);
        let frame = request.encode().expect("encode Host request");
        assert_eq!(&frame[4..], bytes.as_slice(), "{name} bytes");
        assert_eq!(
            u32::from_be_bytes(frame[..4].try_into().unwrap()) as usize,
            bytes.len(),
            "{name} header"
        );
    }
}

#[test]
fn host_response_fixtures_decode_with_expected_shapes() {
    let hello = host_wire::decode_response(&fixture("host/response-hello.json")).expect("hello");
    assert_eq!(hello.id, uuid("000000001102"));
    assert_eq!(hello.generation, uuid("000000001110"));
    match hello.body {
        host_wire::Body::Hello(hello) => {
            assert_eq!(hello.version, 1);
            assert_eq!(hello.host_id, uuid("000000001120"));
            assert_eq!(hello.generation, uuid("000000001110"));
            let build = hello.build_identity.expect("build identity");
            assert_eq!(build.version, "0.1.15");
            assert_eq!(build.build, "70");
            assert_eq!(build.status_revision, 5);
        }
        other => panic!("unexpected hello body {other:?}"),
    }

    let minimal =
        host_wire::decode_response(&fixture("host/response-hello-minimal.json")).expect("minimal");
    match minimal.body {
        host_wire::Body::Hello(hello) => assert!(hello.build_identity.is_none()),
        other => panic!("unexpected minimal hello {other:?}"),
    }

    let sessions =
        host_wire::decode_response(&fixture("host/response-sessions.json")).expect("sessions");
    match sessions.body {
        host_wire::Body::Sessions { sessions } => {
            assert_eq!(sessions.len(), 2);
            assert_eq!(sessions[0].id, WrappedUuid(uuid("000000001201")));
            assert!(sessions[0].process.is_live());
            assert_eq!(
                sessions[0].recovery_harness,
                Some(ssh_wire::HarnessKind::OpenCode)
            );
            assert_eq!(sessions[1].id, WrappedUuid(uuid("000000001202")));
            assert!(!sessions[1].process.is_live());
        }
        other => panic!("unexpected sessions body {other:?}"),
    }

    let preview =
        host_wire::decode_response(&fixture("host/response-preview.json")).expect("preview");
    match preview.body {
        host_wire::Body::Preview(lines) => assert_eq!(
            lines,
            ["synthetic output line one", "synthetic output line two"]
        ),
        other => panic!("unexpected preview body {other:?}"),
    }

    for name in [
        "host/response-failure-hello-incompatible.json",
        "host/response-failure-list-generation-changed.json",
        "host/response-failure-not-running.json",
        "host/response-failure-preview-unknown-terminal.json",
    ] {
        let response = host_wire::decode_response(&fixture(name))
            .unwrap_or_else(|error| panic!("{name}: {error}"));
        assert!(
            matches!(response.body, host_wire::Body::Failure),
            "{name} is a failure"
        );
    }
}

#[test]
fn fixtures_cover_all_twenty_one_files() {
    let names = [
        "host/request-hello.json",
        "host/request-list.json",
        "host/request-preview.json",
        "host/response-failure-hello-incompatible.json",
        "host/response-failure-list-generation-changed.json",
        "host/response-failure-not-running.json",
        "host/response-failure-preview-unknown-terminal.json",
        "host/response-hello-minimal.json",
        "host/response-hello.json",
        "host/response-preview.json",
        "host/response-sessions.json",
        "ssh/request-hello.json",
        "ssh/request-list.json",
        "ssh/request-preview.json",
        "ssh/response-failure-detail.json",
        "ssh/response-failure-no-generation.json",
        "ssh/response-failure.json",
        "ssh/response-hello-minimal.json",
        "ssh/response-hello.json",
        "ssh/response-preview.json",
        "ssh/response-sessions.json",
    ];
    for name in names {
        let value: Value = fixture_value(name);
        assert!(value.is_object(), "{name} is JSON");
    }
    assert_eq!(names.len(), 21);
}

#[test]
fn failure_details_are_sanitized_and_bounded() {
    let failure = ssh_wire::Failure::new(
        ssh_wire::FailureCode::HostRejected,
        Some("\u{0007}  padded\u{200B} text  "),
    );
    assert_eq!(failure.detail.as_deref(), Some("padded text"));
    let long = "a".repeat(500);
    let failure = ssh_wire::Failure::new(ssh_wire::FailureCode::HostRejected, Some(&long));
    assert_eq!(failure.detail.as_deref().unwrap().chars().count(), 200);
    let failure = ssh_wire::Failure::new(ssh_wire::FailureCode::HostRejected, Some("\u{0007}"));
    assert!(failure.detail.is_none());
}

#[test]
fn host_fixture_bodies_are_reusable() {
    let hello = fixture_body("host/response-hello.json");
    assert!(hello.get("hello").is_some());
    let sessions = fixture_body("host/response-sessions.json");
    assert_eq!(sessions["sessions"]["_1"], Value::Bool(true));
}
