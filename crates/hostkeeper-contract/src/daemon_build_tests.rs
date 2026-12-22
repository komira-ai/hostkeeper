use std::net::{IpAddr, Ipv4Addr};

use super::{HostLine, LineError, Lookup, NO_SUCH_NAME, Said, TRY_AGAIN, asked_line, parse_asked};

const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);

/// Proves: each lookup is written as one line and read back as itself, and the two that fail
/// carry the standard library's words for `EAI_NONAME` and `EAI_AGAIN`.
///
/// Catches: a lookup the suite writes that the test build reads as another, so a scenario of a
/// lost name runs with the name still answering.
#[test]
fn each_lookup_is_one_line_read_back_as_itself() {
    for lookup in [
        Lookup::Answer(LOOPBACK),
        Lookup::NoSuchName,
        Lookup::TryAgain,
        Lookup::Hang,
    ] {
        assert_eq!(Lookup::parse(&format!("{lookup}\n")), Ok(lookup));
    }
    assert_eq!(Lookup::Answer(LOOPBACK).to_string(), "answer 127.0.0.1");
    assert_eq!(Lookup::NoSuchName.failure(), Some(NO_SUCH_NAME));
    assert_eq!(Lookup::TryAgain.failure(), Some(TRY_AGAIN));
    assert_eq!(Lookup::Hang.failure(), None);
    assert_eq!(Lookup::Answer(LOOPBACK).failure(), None);
}

/// Proves: a lookup line that is none of the four, or an answer that is no address, is refused
/// with the line.
///
/// Catches: an unknown line read as an answer.
#[test]
fn a_lookup_line_that_is_none_of_the_four_is_refused() {
    for line in ["", "answer", "answer nowhere", "hangs", "fail now"] {
        assert_eq!(
            Lookup::parse(line),
            Err(LineError {
                what: "lookup",
                line: line.to_owned(),
            })
        );
    }
    assert_eq!(
        Lookup::parse("answer nowhere")
            .expect_err("refused")
            .to_string(),
        "not a lookup line: \"answer nowhere\""
    );
}

/// Proves: the asked file's line is the name and the port, read back as both, and a line
/// without a port is refused.
///
/// Catches: a lookup of another name or port counted as the coordinator's.
#[test]
fn an_asked_line_is_the_name_and_the_port() {
    assert_eq!(
        asked_line("coordinator.test", 8443),
        "coordinator.test 8443"
    );
    assert_eq!(
        parse_asked("coordinator.test 8443"),
        Ok(("coordinator.test".to_owned(), 8443))
    );
    for line in ["coordinator.test", "coordinator.test port"] {
        assert_eq!(
            parse_asked(line),
            Err(LineError {
                what: "asked",
                line: line.to_owned(),
            })
        );
    }
}

/// Proves: each host line is read back as itself, and a line of another shape is refused.
///
/// Catches: a unit the suite stops that the test build keeps running.
#[test]
fn each_host_line_is_read_back_as_itself() {
    for line in [
        HostLine::Serves {
            service: "svc".to_owned(),
            version: "1.0.0".to_owned(),
            unit: "svc.service".to_owned(),
        },
        HostLine::Stops {
            unit: "svc.service".to_owned(),
        },
    ] {
        assert_eq!(HostLine::parse(&line.to_string()), Ok(line));
    }
    for line in ["serves svc 1.0.0", "stops", "starts svc.service"] {
        assert_eq!(
            HostLine::parse(line),
            Err(LineError {
                what: "host",
                line: line.to_owned(),
            })
        );
    }
}

/// Proves: what the test build says is read back as itself, a log line keeping its spaces, and
/// any other line is refused.
///
/// Catches: a beat that was not sent read as sent, or a log line cut at its first space.
#[test]
fn each_said_line_is_read_back_as_itself() {
    for said in [
        Said::Log("the coordinator answers at 127.0.0.1:1".to_owned()),
        Said::Sent,
        Said::NotSent("transport error: other".to_owned()),
    ] {
        assert_eq!(Said::parse(&said.to_string()), Ok(said));
    }
    for line in ["", "sent now", "said hello"] {
        assert_eq!(
            Said::parse(line),
            Err(LineError {
                what: "said",
                line: line.to_owned(),
            })
        );
    }
}
