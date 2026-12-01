use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use unicode_segmentation::UnicodeSegmentation;

use crate::bridge::Bridge;
use crate::endpoint::HostServicePaths;
use crate::ssh_wire::{Operation, Request};
use crate::test_support::{
    FIXED_NOW, FakeHost, FakeReply, TestDir, failure_code, failure_detail, fixed_now, fixture_body,
    response_body, session_body, uuid,
};
use crate::uuid::WrappedUuid;

fn request(id: &str, generation: Option<crate::uuid::Uuid>, operation: Operation) -> Request {
    Request {
        id: uuid(id),
        generation,
        issued_at: FIXED_NOW,
        operation,
    }
}

fn hello_request(id: &str) -> Request {
    request(id, None, Operation::Hello)
}

fn list_request(id: &str, generation: crate::uuid::Uuid) -> Request {
    request(id, Some(generation), Operation::List)
}

fn preview_request(id: &str, generation: crate::uuid::Uuid, session: &str) -> Request {
    request(
        id,
        Some(generation),
        Operation::Preview {
            session: WrappedUuid(uuid(session)),
            lines: 10,
        },
    )
}

fn fixture_generation() -> crate::uuid::Uuid {
    let hello = fixture_body("host/response-hello.json");
    crate::uuid::Uuid::parse(hello["hello"]["_0"]["generation"].as_str().unwrap()).unwrap()
}

fn normal_hello_body() -> Value {
    fixture_body("host/response-hello.json")
}

fn failure(response: &crate::ssh_wire::Response, code: &str, detail: Option<&str>) {
    let body = response_body(response);
    assert_eq!(failure_code(&body), Some(code), "{body}");
    assert_eq!(failure_detail(&body), detail, "{body}");
}

#[test]
fn fixture_flow_matches_shared_wire_fixtures() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let host_id = hello_body["hello"]["_0"]["hostID"].clone();
    let sessions_body = fixture_body("host/response-sessions.json");
    let preview_body = fixture_body("host/response-preview.json");
    let fake = FakeHost::start(Box::new(move |request, _| {
        let body = match request.operation.as_str() {
            "hello" => hello_body.clone(),
            "list" => sessions_body.clone(),
            "preview" => preview_body.clone(),
            other => panic!("unexpected Host operation {other}"),
        };
        vec![FakeReply::new(generation, body)]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);

    let hello = hello_request("000000000101");
    let hello_response = bridge.respond(&hello);
    assert_eq!(hello_response.generation, Some(generation));
    let mut expected_hello = fixture_body("ssh/response-hello.json");
    expected_hello["hello"]["hostID"] = host_id;
    assert_eq!(response_body(&hello_response), expected_hello);

    let list = list_request("000000000102", generation);
    let list_response = bridge.respond(&list);
    assert_eq!(list_response.generation, Some(generation));
    let actual_sessions = response_body(&list_response);
    let mut expected_sessions = fixture_body("ssh/response-sessions.json");
    let host_sessions = fixture_body("host/response-sessions.json");
    expected_sessions["sessions"][0]["id"] = host_sessions["sessions"]["_0"][0]["id"].clone();
    expected_sessions["sessions"][1]["id"] = host_sessions["sessions"]["_0"][1]["id"].clone();
    assert_eq!(actual_sessions, expected_sessions);
    for forbidden in [
        "openCodeResume",
        "recordID",
        "openCodeConfiguration",
        "metadata",
        "harnessSessionID",
        "openCodeNativeTabs",
        "openCodeConversationTabs",
        "openCodeConversationSelected",
        "surface",
        "retentionReason",
        "retentionWarning",
    ] {
        assert!(
            actual_sessions["sessions"][0].get(forbidden).is_none(),
            "projection leaked {forbidden}"
        );
    }

    let preview = preview_request("000000000103", generation, "000000001201");
    let preview_response = bridge.respond(&preview);
    assert_eq!(
        response_body(&preview_response),
        fixture_body("ssh/response-preview.json")
    );

    let seen = fake.seen();
    let operations: Vec<&str> = seen
        .iter()
        .map(|request| request.operation.as_str())
        .collect();
    assert_eq!(operations, ["hello", "list", "preview"]);
    assert_eq!(seen[0].generation, None);
    assert_eq!(seen[0].issued_at, FIXED_NOW);
    assert_ne!(seen[0].id, hello.id);
    assert_eq!(seen[1].generation, Some(generation));
    assert_eq!(seen[2].generation, Some(generation));
    assert_ne!(seen[1].id, list.id);
    assert_ne!(seen[2].id, preview.id);
    assert_eq!(seen[0].raw["operation"], json!({"hello": {"_0": 1}}));
    assert_eq!(seen[1].raw["operation"], json!({"list": {}}));
    assert_eq!(
        seen[2].raw["operation"],
        json!({"preview": {
            "_0": {"rawValue": "00000000-0000-4000-8000-000000001201"},
            "_1": 10
        }})
    );
    bridge.close();
}

#[test]
fn minimal_hello_preserves_absent_build_identity() {
    let hello_body = fixture_body("host/response-hello-minimal.json");
    let generation =
        crate::uuid::Uuid::parse(hello_body["hello"]["_0"]["generation"].as_str().unwrap())
            .unwrap();
    let fake = FakeHost::start(Box::new(move |request, _| {
        assert_eq!(request.operation, "hello");
        vec![FakeReply::new(generation, hello_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    let mut expected = fixture_body("ssh/response-hello-minimal.json");
    expected["hello"]["hostID"] =
        fixture_body("host/response-hello-minimal.json")["hello"]["_0"]["hostID"].clone();
    assert_eq!(response_body(&response), expected);
    assert!(
        response_body(&response)["hello"]
            .get("hostVersion")
            .is_none()
    );
    assert!(response_body(&response)["hello"].get("hostBuild").is_none());
    assert!(
        response_body(&response)["hello"]
            .get("statusRevision")
            .is_none()
    );
    bridge.close();
}

#[test]
fn cached_hello_does_not_send_another_host_request() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let fake = FakeHost::start(Box::new(move |request, _| {
        assert_eq!(request.operation, "hello");
        vec![FakeReply::new(generation, hello_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let first = bridge.respond(&hello_request("000000000101"));
    let second = bridge.respond(&hello_request("000000000102"));
    assert_eq!(response_body(&first), response_body(&second));
    assert_eq!(first.generation, Some(generation));
    assert_eq!(second.generation, Some(generation));
    assert_eq!(fake.seen().len(), 1);
    bridge.close();
}

#[test]
fn cached_hello_is_not_returned_after_the_connection_closes() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![FakeReply::new(generation, hello_body.clone()).close_after()]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    std::thread::sleep(Duration::from_millis(20));
    let second = bridge.respond(&hello_request("000000000102"));
    failure(&second, "hostUnavailable", None);
    assert_eq!(second.generation, Some(generation));
    assert_eq!(fake.seen().len(), 1);
    bridge.close();
}

#[test]
fn unsupported_host_wire_version_is_typed() {
    let generation = fixture_generation();
    let mut hello_body = normal_hello_body();
    hello_body["hello"]["_0"]["version"] = json!(2);
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![FakeReply::new(generation, hello_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    failure(
        &response,
        "unsupportedVersion",
        Some("The Host wire version is not supported"),
    );
    assert_eq!(response.generation, None);
    bridge.close();
}

#[test]
fn hello_generation_mismatch_is_typed() {
    let other = uuid("000000009999");
    let hello_body = normal_hello_body();
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![FakeReply::new(other, hello_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    failure(&response, "generationChanged", None);
    assert_eq!(response.generation, None);
    bridge.close();
}

#[test]
fn decoded_non_hello_reply_is_a_protocol_violation() {
    let generation = fixture_generation();
    let sessions_body = fixture_body("host/response-sessions.json");
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![FakeReply::new(generation, sessions_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    failure(
        &response,
        "protocolViolation",
        Some("The Host hello was not compatible"),
    );
    bridge.close();
}

#[test]
fn decoded_wrong_list_variant_is_a_protocol_violation() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let fake = FakeHost::start(Box::new(move |request, _| {
        let body = match request.operation.as_str() {
            "hello" => hello_body.clone(),
            "list" => hello_body.clone(),
            other => panic!("unexpected {other}"),
        };
        vec![FakeReply::new(generation, body)]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    assert_eq!(
        response_body(&bridge.respond(&hello_request("000000000101")))["hello"]["hostWireVersion"],
        json!(1)
    );
    let response = bridge.respond(&list_request("000000000102", generation));
    failure(&response, "protocolViolation", None);
    assert_eq!(response.generation, Some(generation));
    bridge.close();
}

#[test]
fn undecodable_host_sessions_are_host_unavailable() {
    for body in [
        json!({"sessions": {"_0": 5, "_1": true}}),
        json!({"attach": {}}),
        json!({"failure": "not-an-enum"}),
    ] {
        let generation = fixture_generation();
        let hello_body = normal_hello_body();
        let reply_body = body.clone();
        let fake = FakeHost::start(Box::new(move |request, _| {
            let body = match request.operation.as_str() {
                "hello" => hello_body.clone(),
                _ => reply_body.clone(),
            };
            vec![FakeReply::new(generation, body)]
        }));
        let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
        assert!(matches!(
            bridge.respond(&hello_request("000000000101")).body,
            crate::ssh_wire::Body::Hello(_)
        ));
        let response = bridge.respond(&list_request("000000000102", generation));
        failure(&response, "hostUnavailable", None);
        bridge.close();
    }
}

#[test]
fn generation_mismatch_precedes_a_failure_body() {
    let generation = fixture_generation();
    let other = uuid("000000009999");
    let hello_body = normal_hello_body();
    let failure_body = fixture_body("host/response-failure-list-generation-changed.json");
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(other, failure_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&list_request("000000000102", generation));
    failure(&response, "generationChanged", None);
    bridge.close();
}

#[test]
fn host_failure_text_is_not_copied() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let failure_body = fixture_body("host/response-failure-hello-incompatible.json");
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, failure_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&list_request("000000000102", generation));
    failure(&response, "hostRejected", None);
    bridge.close();
}

#[test]
fn request_generation_mismatch_never_reaches_the_host() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![FakeReply::new(generation, hello_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&list_request("000000000102", uuid("000000009999")));
    failure(&response, "generationChanged", None);
    assert_eq!(fake.operations(), ["hello"]);
    bridge.close();
}

#[test]
fn wrong_host_id_is_discarded_then_the_matching_reply_is_used() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let sessions_body = fixture_body("host/response-sessions.json");
    let wrong = uuid("000000009999");
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![
                FakeReply::new(generation, sessions_body.clone()).with_id(wrong),
                FakeReply::new(generation, sessions_body.clone()),
            ],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&list_request("000000000102", generation));
    assert_eq!(
        response_body(&response)["sessions"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(fake.operations(), ["hello", "list"]);
    bridge.close();
}

#[test]
fn wrong_host_id_alone_times_out() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let sessions_body = fixture_body("host/response-sessions.json");
    let wrong = uuid("000000009999");
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, sessions_body.clone()).with_id(wrong)],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_millis(200), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let start = Instant::now();
    let response = bridge.respond(&list_request("000000000102", generation));
    failure(
        &response,
        "hostUnavailable",
        Some("The read-only Host request timed out"),
    );
    assert!(start.elapsed() < Duration::from_secs(2));
    bridge.close();
}

#[test]
fn unlisted_preview_is_rejected_without_sending() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let session_a = uuid("00000000a001");
    let list_body = json!({"sessions": {"_0": [session_body(session_a)], "_1": false}});
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, list_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&preview_request("000000000102", generation, "00000000b002"));
    failure(&response, "unknownSession", None);
    assert_eq!(fake.operations(), ["hello"]);
    bridge.close();
}

#[test]
fn preview_allowlist_is_replaced_by_the_latest_successful_list() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let session_a = uuid("00000000a001");
    let session_b = uuid("00000000b002");
    let list_count = Arc::new(AtomicUsize::new(0));
    let counter = Arc::clone(&list_count);
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => {
                let selected = if counter.fetch_add(1, Ordering::SeqCst) == 0 {
                    session_a
                } else {
                    session_b
                };
                let body = json!({"sessions": {"_0": [session_body(selected)], "_1": false}});
                vec![FakeReply::new(generation, body)]
            }
            "preview" => vec![FakeReply::new(
                generation,
                json!({"preview": {"_0": ["line"]}}),
            )],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let _ = bridge.respond(&list_request("000000000102", generation));
    let preview_a = bridge.respond(&preview_request("000000000103", generation, "00000000a001"));
    assert!(matches!(preview_a.body, crate::ssh_wire::Body::Preview(_)));
    let _ = bridge.respond(&list_request("000000000104", generation));
    let stale = bridge.respond(&preview_request("000000000105", generation, "00000000a001"));
    failure(&stale, "unknownSession", None);
    let current = bridge.respond(&preview_request("000000000106", generation, "00000000b002"));
    assert!(matches!(current.body, crate::ssh_wire::Body::Preview(_)));
    assert_eq!(
        fake.operations(),
        ["hello", "list", "preview", "list", "preview"]
    );
    bridge.close();
}

#[test]
fn overlong_preview_is_a_protocol_violation() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let session = uuid("00000000a001");
    let list_body = json!({"sessions": {"_0": [session_body(session)], "_1": false}});
    let lines: Vec<String> = (0..11).map(|index| format!("line {index}")).collect();
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, list_body.clone())],
            "preview" => vec![FakeReply::new(
                generation,
                json!({"preview": {"_0": lines}}),
            )],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let _ = bridge.respond(&list_request("000000000102", generation));
    let response = bridge.respond(&preview_request("000000000103", generation, "00000000a001"));
    failure(&response, "protocolViolation", None);
    bridge.close();
}

#[test]
fn empty_preview_is_valid() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let session = uuid("00000000a001");
    let list_body = json!({"sessions": {"_0": [session_body(session)], "_1": false}});
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, list_body.clone())],
            "preview" => vec![FakeReply::new(generation, json!({"preview": {"_0": []}}))],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let _ = bridge.respond(&list_request("000000000102", generation));
    let response = bridge.respond(&preview_request("000000000103", generation, "00000000a001"));
    assert_eq!(response_body(&response), json!({"preview": {"lines": []}}));
    bridge.close();
}

#[test]
fn preview_sanitizes_and_caps_grapheme_clusters() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let session = uuid("00000000a001");
    let list_body = json!({"sessions": {"_0": [session_body(session)], "_1": false}});
    let long_ascii = "a".repeat(1_100);
    let long_emoji = "👨‍👩‍👧‍👦".repeat(1_100);
    let lines = json!(["\u{0007}a\u{200B}b\u{00AD}c", long_ascii, long_emoji,]);
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, list_body.clone())],
            "preview" => vec![FakeReply::new(
                generation,
                json!({"preview": {"_0": lines}}),
            )],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let _ = bridge.respond(&list_request("000000000102", generation));
    let response = bridge.respond(&preview_request("000000000103", generation, "00000000a001"));
    let text = response_body(&response)["preview"]["lines"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(text[0], json!("abc"));
    assert_eq!(text[1].as_str().unwrap().len(), 1_024);
    assert_eq!(
        UnicodeSegmentation::graphemes(text[2].as_str().unwrap(), true).count(),
        1_024
    );
    bridge.close();
}

#[test]
fn no_host_socket_is_host_unavailable() {
    let directory = TestDir::new();
    let paths = HostServicePaths::for_test(directory.path().to_path_buf());
    let mut bridge = Bridge::for_test(paths, Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    failure(&response, "hostUnavailable", None);
    assert_eq!(response.generation, None);
}

#[test]
fn expired_request_is_rejected_before_the_host() {
    let directory = TestDir::new();
    let paths = HostServicePaths::for_test(directory.path().to_path_buf());
    let mut bridge = Bridge::for_test(paths, Duration::from_secs(2), fixed_now);
    let request = Request {
        id: uuid("000000000101"),
        generation: None,
        issued_at: FIXED_NOW - 1_000.0,
        operation: Operation::Hello,
    };
    let response = bridge.respond(&request);
    failure(&response, "requestExpired", None);
}

#[test]
fn list_before_hello_is_host_unavailable() {
    let directory = TestDir::new();
    let paths = HostServicePaths::for_test(directory.path().to_path_buf());
    let mut bridge = Bridge::for_test(paths, Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&list_request("000000000101", uuid("000000009999")));
    failure(&response, "hostUnavailable", None);
    assert_eq!(response.generation, None);
}

#[test]
fn hello_carrying_a_generation_is_a_malformed_request() {
    let directory = TestDir::new();
    let paths = HostServicePaths::for_test(directory.path().to_path_buf());
    let mut bridge = Bridge::for_test(paths, Duration::from_secs(2), fixed_now);
    let request = request("000000000101", Some(uuid("000000009999")), Operation::Hello);
    let response = bridge.respond(&request);
    failure(&response, "malformedRequest", None);
    assert_eq!(response.generation, None);
}

#[test]
fn preview_wrong_variant_is_a_protocol_violation() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let sessions_body = fixture_body("host/response-sessions.json");
    let session = uuid("00000000a001");
    let list_body = json!({"sessions": {"_0": [session_body(session)], "_1": false}});
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, list_body.clone())],
            "preview" => vec![FakeReply::new(generation, sessions_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let _ = bridge.respond(&list_request("000000000102", generation));
    let response = bridge.respond(&preview_request("000000000103", generation, "00000000a001"));
    failure(&response, "protocolViolation", None);
    assert_eq!(response.generation, Some(generation));
    bridge.close();
}

#[test]
fn preview_generation_mismatch_precedes_a_failure_body() {
    let generation = fixture_generation();
    let other = uuid("000000009999");
    let hello_body = normal_hello_body();
    let failure_body = fixture_body("host/response-failure-preview-unknown-terminal.json");
    let session = uuid("00000000a001");
    let list_body = json!({"sessions": {"_0": [session_body(session)], "_1": false}});
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, list_body.clone())],
            "preview" => vec![FakeReply::new(other, failure_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let _ = bridge.respond(&list_request("000000000102", generation));
    let response = bridge.respond(&preview_request("000000000103", generation, "00000000a001"));
    failure(&response, "generationChanged", None);
    bridge.close();
}

#[test]
fn nested_activity_and_process_are_reencoded_without_unknown_members() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let mut sessions_body = fixture_body("host/response-sessions.json");
    let session = &mut sessions_body["sessions"]["_0"][0];
    session["process"]["running"]["rawSecret"] = json!("leak");
    session["activity"]["rawSecret"] = json!("leak");
    session["activity"]["status"]["rawSecret"] = json!("leak");
    session["activity"]["status"]["evidence"]["rawSecret"] = json!("leak");
    session["activity"]["status"]["lastTurnResult"]["rawSecret"] = json!("leak");
    session["metadata"]["rawSecret"] = json!("leak");
    session["openCodeAttention"]["rawSecret"] = json!("leak");
    let host_id = sessions_body["sessions"]["_0"][0]["id"].clone();
    let second_host_id = sessions_body["sessions"]["_0"][1]["id"].clone();
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, sessions_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&list_request("000000000102", generation));
    let actual = response_body(&response);
    let mut expected = fixture_body("ssh/response-sessions.json");
    expected["sessions"][0]["id"] = host_id;
    expected["sessions"][1]["id"] = second_host_id;
    assert_eq!(actual, expected);
    assert!(!actual.to_string().contains("rawSecret"));
    bridge.close();
}

#[test]
fn missing_required_activity_status_is_host_unavailable() {
    let generation = fixture_generation();
    let hello_body = normal_hello_body();
    let mut sessions_body = fixture_body("host/response-sessions.json");
    sessions_body["sessions"]["_0"][0]["activity"]
        .as_object_mut()
        .unwrap()
        .remove("status");
    let fake = FakeHost::start(Box::new(move |request, _| {
        match request.operation.as_str() {
            "hello" => vec![FakeReply::new(generation, hello_body.clone())],
            "list" => vec![FakeReply::new(generation, sessions_body.clone())],
            other => panic!("unexpected {other}"),
        }
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let _ = bridge.respond(&hello_request("000000000101"));
    let response = bridge.respond(&list_request("000000000102", generation));
    failure(&response, "hostUnavailable", None);
    bridge.close();
}

#[test]
fn known_non_observation_replies_are_protocol_violations() {
    let generation = fixture_generation();
    let id = uuid("00000000a001").to_text();
    let terminal = json!({"host": {"hostID": id, "generation": generation.to_text()}, "terminalID": {"rawValue": id}});
    let context = json!({
        "recordID": {"rawValue": id}, "metadata": {"pinned": false, "read": {"readAttentionSequence": 0}},
        "restoration": {"shell": {"directory": "/synthetic"}}, "sourceRevision": 1,
    });
    let worktree = json!({"path": "/synthetic", "isBare": false, "isDetached": false, "isLocked": false, "isPrunable": false});
    let sessions = fixture_body("host/response-sessions.json");
    for body in [
        json!({"ok": {}}),
        json!({"endAndForgetReview": {}}),
        json!({"endAndForgetReview": {"_0": null}}),
        end_and_forget_review_body(),
        json!({"session": {"_0": sessions["sessions"]["_0"][0]}}),
        json!({"attachment": {"_0": id, "_1": true}}),
        json!({"update": {"_0": {"bytes": {"_0": "dGVzdA=="}}}}),
        json!({"worktree": {"_0": worktree}}),
        json!({"worktrees": {"_0": [worktree]}}),
        json!({"repositorySnapshot": {"_0": {"worktreeRoot": "/synthetic", "commonDirectory": "/synthetic/.git",
            "gitDirectory": "/synthetic/.git", "observedAt": 1, "changes": []}}}),
        json!({"repositoryDiff": {"_0": {"text": "synthetic diff", "isBinary": false, "isTruncated": false}}}),
        json!({"repositoryFailure": {"_0": {"gitFailed": {"exitCode": 1}}}}),
        json!({"conversation": {"_0": {"textDelta": {"sequence": 1, "entryID": "row", "delta": "synthetic text"}}}}),
        json!({"conversationToolDetail": {"_0": {"input": "synthetic", "content": [], "locallyLimited": false,
            "providerCompleteness": {"unknown": {}}}}}),
        json!({"conversationFiles": {"_0": ["/synthetic"]}}),
        json!({"recreateContext": {"_0": context}}),
        json!({"sourceEndReceipt": {"_0": {"operationID": id, "source": terminal, "context": context}}}),
        json!({"upgradeStatus": {"_0": {"id": id, "phase": "prepared", "source": terminal}}}),
        json!({"retirementReceipt": {"_0": {"host": terminal["host"], "directoryRevision": 1}}}),
        json!({"maintenanceEffectStatus": {"_0": {"identity": {"reviewID": id, "effectID": id,
            "recordID": {"rawValue": id}, "terminal": terminal}, "admission": "admitted", "pty": "ended",
            "cleanup": {"confirmed": {}}, "issues": [], "evidenceRevision": 1}}}),
    ] {
        let hello_body = normal_hello_body();
        let reply_body = body.clone();
        let fake = FakeHost::start(Box::new(move |request, _| {
            match request.operation.as_str() {
                "hello" => vec![FakeReply::new(generation, hello_body.clone())],
                "list" => vec![FakeReply::new(generation, reply_body.clone())],
                other => panic!("unexpected {other}"),
            }
        }));
        let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
        let _ = bridge.respond(&hello_request("000000000101"));
        let response = bridge.respond(&list_request("000000000102", generation));
        failure(&response, "protocolViolation", None);
        assert_eq!(response.generation, Some(generation), "{body}");
        bridge.close();
    }
}

fn end_and_forget_review_body() -> Value {
    let id = uuid("00000000a001").to_text();
    json!({"endAndForgetReview": {"_0": {"route": {
        "recordID": {"rawValue": id},
        "current": {
            "host": {"hostID": id, "generation": fixture_generation().to_text()},
            "terminalID": {"rawValue": id}
        },
        "revision": 1
    }}}})
}

#[test]
fn valid_unrelated_review_is_ignored() {
    let generation = fixture_generation();
    let mut review = end_and_forget_review_body();
    review["endAndForgetReview"]["_0"]["private"] = json!("do not forward");
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![
            FakeReply::new(generation, review.clone()).with_id(uuid("000000000999")),
            FakeReply::new(generation, normal_hello_body()),
        ]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    let mut expected = fixture_body("ssh/response-hello.json");
    expected["hello"]["hostID"] = normal_hello_body()["hello"]["_0"]["hostID"].clone();
    assert_eq!(response_body(&response), expected);
    bridge.close();
}

#[test]
fn malformed_known_replies_close_the_channel_before_correlation() {
    let mut wrong_nested_type = end_and_forget_review_body();
    wrong_nested_type["endAndForgetReview"]["_0"]["route"]["current"]["terminalID"] = json!(42);
    let mut bad_hello = normal_hello_body();
    bad_hello["hello"]["_0"]["endAndForgetRevision"] = json!("wrong type");
    let mut bad_sessions = fixture_body("host/response-sessions.json");
    bad_sessions["sessions"]["_0"][0]["metadata"]["read"] = json!(false);
    for body in [
        json!({"endAndForgetReview": {"_0": {"session": "synthetic"}}}),
        wrong_nested_type,
        json!({"session": {"_0": {}}}),
        json!({"attachment": {"_0": "not-a-uuid", "_1": true}}),
        json!({"update": {"_0": {"title": {}}}}),
        json!({"worktree": {"_0": {}}}),
        json!({"worktrees": {"_0": [{}]}}),
        json!({"repositorySnapshot": {"_0": {}}}),
        json!({"repositoryDiff": {"_0": {}}}),
        json!({"repositoryFailure": {"_0": {"gitFailed": {}}}}),
        json!({"conversation": {"_0": {"bottom": {"sequence": 1, "_1": {}}}}}),
        json!({"conversationToolDetail": {"_0": {}}}),
        json!({"conversationFiles": {"_0": [false]}}),
        json!({"recreateContext": {"_0": {}}}),
        json!({"sourceEndReceipt": {"_0": {}}}),
        json!({"upgradeStatus": {"_0": {}}}),
        json!({"retirementReceipt": {"_0": {}}}),
        json!({"maintenanceEffectStatus": {"_0": {}}}),
        json!({"failure": {"_0": {"launchFailed": {"_0": true}}}}),
        json!({"failure": {"_0": {"endAndForget": {"_0": "not-an-issue"}}}}),
        bad_hello,
        bad_sessions,
    ] {
        let generation = fixture_generation();
        let reply_body = body.clone();
        let fake = FakeHost::start(Box::new(move |request, _| {
            match request.operation.as_str() {
                "hello" => vec![FakeReply::new(generation, normal_hello_body())],
                "list" => vec![
                    FakeReply::new(generation, reply_body.clone()).with_id(uuid("000000000999")),
                    FakeReply::new(generation, json!({"sessions": {"_0": [], "_1": false}})),
                ],
                other => panic!("unexpected {other}"),
            }
        }));
        let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
        let _ = bridge.respond(&hello_request("000000000101"));
        let response = bridge.respond(&list_request("000000000102", generation));
        assert_eq!(
            failure_code(&response_body(&response)),
            Some("hostUnavailable"),
            "{body}"
        );
        let cached = bridge.respond(&hello_request("000000000103"));
        failure(&cached, "hostUnavailable", None);
        bridge.close();
    }
}

#[test]
fn malformed_failure_payloads_are_host_unavailable() {
    for body in [
        json!({"failure": {}}),
        json!({"failure": {"_0": "not-an-error"}}),
        json!({"failure": {"_0": {}}}),
        json!({"failure": {"_0": {"notRunning": {}}, "extra": {}}}),
    ] {
        let generation = fixture_generation();
        let hello_body = normal_hello_body();
        let reply_body = body.clone();
        let fake = FakeHost::start(Box::new(move |request, _| {
            match request.operation.as_str() {
                "hello" => vec![FakeReply::new(generation, hello_body.clone())],
                "list" => vec![FakeReply::new(generation, reply_body.clone())],
                other => panic!("unexpected {other}"),
            }
        }));
        let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
        let _ = bridge.respond(&hello_request("000000000101"));
        let response = bridge.respond(&list_request("000000000102", generation));
        failure(&response, "hostUnavailable", None);
        bridge.close();
    }
}

#[test]
fn hello_ignores_unrelated_end_and_forget_revision() {
    let generation = fixture_generation();
    let mut hello_body = normal_hello_body();
    let host_id = hello_body["hello"]["_0"]["hostID"].clone();
    hello_body["hello"]["_0"]["endAndForgetRevision"] = json!(1);
    let fake = FakeHost::start(Box::new(move |_, _| {
        vec![FakeReply::new(generation, hello_body.clone())]
    }));
    let mut bridge = Bridge::for_test(fake.paths.clone(), Duration::from_secs(2), fixed_now);
    let response = bridge.respond(&hello_request("000000000101"));
    let mut expected = fixture_body("ssh/response-hello.json");
    expected["hello"]["hostID"] = host_id;
    assert_eq!(response_body(&response), expected);
    assert_eq!(response.generation, Some(generation));
    bridge.close();
}
