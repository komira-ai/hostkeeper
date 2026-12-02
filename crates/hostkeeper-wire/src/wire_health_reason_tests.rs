//! The reason a service's health is what it is (`health_reason` of a service entry), read as a
//! lenient optional fact: a bad value is `None` and costs nothing.

use serde_json::{Value, json};

use crate::wire::{ServiceBeat, read_heartbeat};

fn beat_with(service: Value) -> Vec<u8> {
    let wire = json!({"platform": "linux-x86_64", "version": "1.0", "health": "healthy",
        "services": [service]});
    serde_json::to_vec(&wire).expect("json")
}

fn web(health_reason: Option<Value>) -> Value {
    let mut one = json!({"name": "web", "version": "1.0", "health": "unhealthy"});
    if let Some(value) = health_reason {
        one["health_reason"] = value;
    }
    one
}

fn read_service(health_reason: Option<Value>) -> ServiceBeat {
    let read = read_heartbeat(&beat_with(web(health_reason)), None).expect("read");
    assert_eq!(read.services_dropped, None);
    assert_eq!(read.extras_dropped, None);
    read.beat
        .services
        .expect("the services")
        .into_iter()
        .next()
        .expect("one service")
}

/// Proves: a service entry's `health_reason` is read as given and written back as it was read.
#[test]
fn a_services_health_reason_is_read_and_carried() {
    let one = read_service(Some(json!("status_non_2xx")));
    assert_eq!(one.health_reason.as_deref(), Some("status_non_2xx"));
    let written = serde_json::to_value(&one).expect("json");
    assert_eq!(written["health_reason"], json!("status_non_2xx"));
    let back: ServiceBeat = serde_json::from_value(written).expect("back");
    assert_eq!(back, one);
}

/// Proves: an entry with no reason, a null one or one that is no text reads as none, and the beat
/// is still read whole: nothing is dropped.
#[test]
fn a_missing_or_bad_health_reason_reads_as_none_and_costs_nothing() {
    for case in [None, Some(Value::Null), Some(json!(7)), Some(json!(["a"]))] {
        let one = read_service(case.clone());
        assert_eq!(one.health_reason, None, "{case:?}");
    }
}

/// Proves: an entry with no reason is written without the key, byte for byte.
#[test]
fn no_health_reason_writes_no_key() {
    let one = read_service(None);
    assert_eq!(
        serde_json::to_string(&one).expect("json"),
        r#"{"name":"web","version":"1.0","health":"unhealthy","last_update":null,"updating":null}"#
    );
}
