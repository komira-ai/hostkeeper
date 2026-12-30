//! The verbs and the flag of the update before the hand-over are gone from the `hostkeeper`
//! command line (docs/design/two-programs.md, section 4, stage 3): `hostkeeper daemon` is the
//! verb that runs the daemon, and what the units, the pkg and the releases before it used to call
//! is a usage error. So is `daemon --maintenance-macos-major`, the switch no launchd job passed:
//! a Mac reports the newest major upgrade of macOS it is offered, and its group's `macos_major`
//! alone decides whether it is due (docs/design/maintenance-updates.md, section 3).

use clap::Parser;
use clap::error::ErrorKind;
use hostkeeper_daemon::cli::Cli;

/// The command lines the removed verbs were called with: the plumbing verbs of the fallback and
/// the seed, the Mac config, the hook of hostkeeper's own package and the step words a launcher
/// ran it with, and the check of a repositories directory.
const REMOVED: [&[&str]; 11] = [
    &["self-update-protocol"],
    &["self-update-fallback", "--dir", "/x"],
    &["self-update-seed", "--state-dir", "/x", "--binary", "/y"],
    &["mac-config"],
    &["update-hook", "prepare"],
    &["prepare"],
    &["cutover"],
    &["verify", "extra"],
    &["rollback"],
    &["cleanup"],
    &["check-repositories", "--dir", "/x"],
];

/// Proves: each removed verb, with the arguments it was called with, is clap's unknown
/// subcommand, exit status 2, naming the verb, before anything runs.
///
/// Catches: a removed verb left in the command line, or its arguments taken by another verb.
#[test]
fn a_removed_verb_is_a_usage_error() {
    for words in REMOVED {
        let line: Vec<&str> = ["hostkeeper"]
            .into_iter()
            .chain(words.iter().copied())
            .collect();
        let refused = Cli::try_parse_from(&line).expect_err("the verb is gone");
        assert_eq!(refused.kind(), ErrorKind::InvalidSubcommand, "{line:?}");
        assert_eq!(refused.exit_code(), 2, "{line:?}");
        let text = refused.to_string();
        assert!(
            text.starts_with(&format!("error: unrecognized subcommand '{}'\n", words[0])),
            "{line:?}: {text}"
        );
    }
}

/// Proves: `daemon --admin-socket <path>`, the flag of the units before stage 2, is clap's unknown
/// argument, exit status 2, naming the flag; with the rest of such a unit's flags too.
///
/// Catches: the flag accepted and ignored again.
#[test]
fn the_admin_socket_flag_is_a_usage_error() {
    for line in [
        &["hostkeeper", "daemon", "--admin-socket", "/x"][..],
        &[
            "hostkeeper",
            "daemon",
            "--config",
            "/etc/hostkeeper/hostkeeper.toml",
            "--admin-socket=/run/hostkeeper/admin.sock",
            "--notify-systemd",
        ],
    ] {
        let refused = Cli::try_parse_from(line).expect_err("the flag is gone");
        assert_eq!(refused.kind(), ErrorKind::UnknownArgument, "{line:?}");
        assert_eq!(refused.exit_code(), 2, "{line:?}");
        let text = refused.to_string();
        assert!(
            text.starts_with("error: unexpected argument '--admin-socket"),
            "{line:?}: {text}"
        );
    }
}

/// Proves: `daemon --maintenance-macos-major`, alone, with a value, or beside the flags the
/// daemon still takes, is clap's unknown argument, exit status 2, naming the flag, so a launchd
/// job that still passed it would not start the daemon.
///
/// Catches: the switch accepted and ignored, or kept as a second say beside the group's
/// `macos_major` over a major upgrade.
#[test]
fn the_macos_major_flag_is_a_usage_error() {
    for line in [
        &["hostkeeper", "daemon", "--maintenance-macos-major"][..],
        &["hostkeeper", "daemon", "--maintenance-macos-major=true"],
        &[
            "hostkeeper",
            "daemon",
            "--maintenance-linux-scope",
            "all",
            "--maintenance-macos-major",
        ],
    ] {
        let refused = Cli::try_parse_from(line).expect_err("the flag is gone");
        assert_eq!(refused.kind(), ErrorKind::UnknownArgument, "{line:?}");
        assert_eq!(refused.exit_code(), 2, "{line:?}");
        let text = refused.to_string();
        assert!(
            text.starts_with("error: unexpected argument '--maintenance-macos-major"),
            "{line:?}: {text}"
        );
    }
}

/// Proves: `hostkeeper --help` lists `daemon` and none of the removed verbs, and `daemon --help`
/// lists none of the removed flags.
///
/// Catches: a removed verb or flag still offered in the help.
#[test]
fn the_help_lists_only_the_daemon() {
    let help = Cli::try_parse_from(["hostkeeper", "--help"]).expect_err("help is not a command");
    assert_eq!(help.kind(), ErrorKind::DisplayHelp);
    let text = help.to_string();
    assert!(text.contains("\n  daemon "), "{text}");
    for words in REMOVED {
        assert!(!text.contains(&format!("\n  {} ", words[0])), "{text}");
    }
    let daemon = Cli::try_parse_from(["hostkeeper", "daemon", "--help"]).expect_err("help");
    assert!(!daemon.to_string().contains("admin-socket"), "{daemon}");
    assert!(!daemon.to_string().contains("macos-major"), "{daemon}");
}

/// The help texts both builds of the daemon print, each held to its golden file
/// `tests/fixtures/shared/cli/help_<name>.txt`, which the Mojo daemon's test
/// `test_cli_help_text_goldens.mojo` reads too: the file's name and the words that print it.
const HELP_GOLDENS: &[(&str, &[&str])] = &[
    ("top_long", &["--help"]),
    ("top_short", &["-h"]),
    ("daemon_long", &["daemon", "--help"]),
    ("daemon_short", &["daemon", "-h"]),
    ("maintenance_hook_long", &["maintenance-hook", "--help"]),
    ("maintenance_hook_short", &["maintenance-hook", "-h"]),
    ("activate_long", &["activate", "--help"]),
    ("activate_short", &["activate", "-h"]),
    ("pin_long", &["pin", "--help"]),
    ("pin_short", &["pin", "-h"]),
    ("unpin_long", &["unpin", "--help"]),
    ("unpin_short", &["unpin", "-h"]),
    ("renew_long", &["renew", "--help"]),
    ("renew_short", &["renew", "-h"]),
];

/// Proves: each help `hostkeeper` prints, `--help` and `-h` of the program and of each command,
/// is byte for byte its golden file under `tests/fixtures/shared/cli`, the files the Mojo
/// daemon's help texts are held to as well. Writes nothing: on a difference the text clap
/// rendered is printed between two marker lines, to be copied into the golden by hand.
///
/// Catches: a help text of either build that drifts from the other's, or a golden that no
/// longer shows what the program prints.
#[test]
fn each_help_text_equals_its_shared_golden() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/shared/cli");
    let mut differ = Vec::new();
    for (name, words) in HELP_GOLDENS {
        let line: Vec<&str> = std::iter::once("hostkeeper")
            .chain(words.iter().copied())
            .collect();
        let help = Cli::try_parse_from(&line).expect_err("help is not a command");
        assert_eq!(help.kind(), ErrorKind::DisplayHelp, "{line:?}");
        let text = help.render().to_string();
        let golden =
            std::fs::read_to_string(dir.join(format!("help_{name}.txt"))).unwrap_or_default();
        if text != golden {
            eprintln!("----- help_{name}.txt begin -----\n{text}----- help_{name}.txt end -----");
            differ.push(name);
        }
    }
    assert!(
        differ.is_empty(),
        "the help texts differ from their goldens: {differ:?}"
    );
}
