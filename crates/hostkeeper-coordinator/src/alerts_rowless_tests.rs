//! The alerts of host health are not noted in the rows of `alerts`: the rows' key has no finding,
//! and a coordinator of the release before deletes the rows of the kinds it did not derive. They
//! take the book's memory path whatever the rows are; the rows' own tests are in the database's
//! tests.

use super::rows::{key, rowed_keys};
use super::{Alert, Book, Kind, Said, Subject};
use crate::store::postgres::alert_rows::Key;
use crate::testutil::Log;

/// The unix time of the coordinator's clock at 0.
const UNIX: u64 = 1_800_000_000;

/// An alert of `kind` about `host` and `finding`, with `message`.
fn alert(kind: Kind, host: &str, finding: &str, message: &str) -> Alert {
    Alert {
        subject: Subject {
            host: host.to_owned(),
            finding: finding.to_owned(),
            ..Subject::of(kind)
        },
        message: message.to_owned(),
        said: Said::default(),
    }
}

/// The hosts and findings of `alerts`, in their order, each with its first observed second.
fn firsts(observed: &[super::Observed]) -> Vec<(String, String, u64)> {
    observed
        .iter()
        .map(|one| {
            (
                one.alert.subject.host.clone(),
                one.alert.subject.finding.clone(),
                one.first_unix,
            )
        })
        .collect()
}

/// Proves: of a found set that mixes kinds the rows hold and kinds they do not, only the keys of
/// the first reach the rows, in the order the alerts are in; a set of host-health alerts alone
/// reaches them as no key at all.
///
/// Catches: a host-health alert noted in the rows, where its key (six texts with no finding)
/// would be shared by two findings of one kind and host, and would be deleted by a coordinator of
/// the release before.
#[test]
fn the_rows_are_given_the_keys_of_the_alerts_they_hold_alone() {
    let halt = alert(Kind::Halt, "", "", "halted");
    let silent = alert(Kind::SilentHost, "n1", "", "silent");
    let fault = alert(Kind::HardwareFault, "n1", "x/DIMM D1", "a DIMM");
    let other = alert(Kind::HardwareFault, "n1", "x/DIMM D2", "another DIMM");
    let full = alert(Kind::StorageFailing, "n1", "filesystem_full//", "full");
    let all = [
        halt.clone(),
        fault.clone(),
        silent.clone(),
        other,
        full.clone(),
    ];
    assert_eq!(rowed_keys(&all), [key(&halt), key(&silent)]);
    assert_eq!(rowed_keys(&[fault, full]), Vec::<Key>::new());
    assert_eq!(rowed_keys(&[]), Vec::<Key>::new());
}

/// Proves: a book with no rows answers a mix of alerts in the order it was given, a host-health
/// alert keeps the second it was first observed through later observations while one of the rows'
/// kinds sits beside it, each is logged once when it first appears (a second finding of one kind
/// and host is logged on its own), and a host-health alert that ends and comes back is first
/// observed anew.
///
/// Catches: a host-health alert logged at every observation (its memory not kept), a first second
/// that moves, an answer reordered by the split between the kinds the rows hold and those they do
/// not, and two findings of one kind and host taken for one alert.
#[test]
fn a_host_health_alert_keeps_its_first_second_beside_the_alerts_of_the_rows() {
    let book = Book::default();
    let log = Log::default();
    let _guard = log.install();
    let silent = alert(Kind::SilentHost, "n1", "", "n1 is silent");
    let fault = alert(Kind::HardwareFault, "n1", "x/DIMM D1", "n1: a DIMM");
    let other = alert(Kind::HardwareFault, "n1", "x/DIMM D2", "n1: another DIMM");
    let (first, second, third) = (UNIX, UNIX + 15, UNIX + 30);

    let one = book
        .observe_with(|| Ok::<_, ()>((vec![fault.clone(), silent.clone()], first)))
        .expect("observed");
    assert_eq!(
        firsts(&one),
        [
            ("n1".to_owned(), "x/DIMM D1".to_owned(), first),
            ("n1".to_owned(), String::new(), first)
        ]
    );
    let two = book
        .observe_with(|| Ok::<_, ()>((vec![other.clone(), fault.clone(), silent.clone()], second)))
        .expect("observed");
    assert_eq!(
        firsts(&two),
        [
            ("n1".to_owned(), "x/DIMM D2".to_owned(), second),
            ("n1".to_owned(), "x/DIMM D1".to_owned(), first),
            ("n1".to_owned(), String::new(), first)
        ]
    );
    assert_eq!(
        log.text().matches("n1: a DIMM").count(),
        1,
        "{}",
        log.text()
    );
    assert_eq!(
        log.text().matches("n1: another DIMM").count(),
        1,
        "{}",
        log.text()
    );
    assert_eq!(
        log.text().matches("n1 is silent").count(),
        1,
        "{}",
        log.text()
    );

    // The first finding ends, and comes back: logged again, first observed anew.
    book.observe_with(|| Ok::<_, ()>((vec![other.clone(), silent.clone()], third)))
        .expect("observed");
    let back = book
        .observe_with(|| Ok::<_, ()>((vec![other.clone(), fault.clone()], third + 15)))
        .expect("observed");
    assert_eq!(
        firsts(&back),
        [
            ("n1".to_owned(), "x/DIMM D2".to_owned(), second),
            ("n1".to_owned(), "x/DIMM D1".to_owned(), third + 15)
        ]
    );
    assert_eq!(
        log.text().matches("n1: a DIMM").count(),
        2,
        "{}",
        log.text()
    );
    assert_eq!(
        log.text().matches("n1: another DIMM").count(),
        1,
        "{}",
        log.text()
    );
}
