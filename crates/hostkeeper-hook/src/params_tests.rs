//! `updater.after_force`: its name, how it reads, and what is refused.

use super::*;

/// Catches the key renamed, read as set when it is absent or `false`, or a value that is not a
/// boolean read as one: the key is `updater.after_force`; `true` reads `true`; `false` and no key
/// read `false`; text, a number or a float is refused with its message, word for word; and the
/// manifest's own `[params]` may not set it.
#[test]
fn after_force_reads_a_boolean_and_refuses_anything_else() {
    assert_eq!(AFTER_FORCE_KEY, "updater.after_force");
    let read = |text: &str| Params::parse(text).map(|params| params.after_force());
    assert!(read("\"updater.after_force\" = true\n").expect("parses"));
    assert!(!read("\"updater.after_force\" = false\n").expect("parses"));
    assert!(!read("").expect("parses"));
    assert!(!read("after_force = true\n").expect("parses"));

    for bad in [
        "\"updater.after_force\" = \"true\"\n",
        "\"updater.after_force\" = 1\n",
        "\"updater.after_force\" = 1.0\n",
    ] {
        let err = read(bad).expect_err("refused");
        assert!(matches!(err, ParamsError::BadAfterForce), "{bad}: {err:?}");
        assert_eq!(err.to_string(), "updater.after_force must be a boolean");
    }

    assert!(matches!(
        Params::parse_declared("\"updater.after_force\" = true\n"),
        Err(ParamsError::ReservedKey(key)) if key == AFTER_FORCE_KEY
    ));
}

/// Catches the key written as anything the hook's reader refuses: the updater's table with the
/// key set writes `"updater.after_force" = true` and reads back as set.
#[test]
fn after_force_round_trips_through_the_file() {
    let mut params = Params::default();
    params.insert(AFTER_FORCE_KEY, Scalar::Bool(true));
    let text = params.to_toml();
    assert_eq!(text, "\"updater.after_force\" = true\n");
    assert!(Params::parse(&text).expect("parses").after_force());
}
