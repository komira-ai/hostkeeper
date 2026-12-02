//! The settings the packages install so that hostkeeper's maintenance is the one updater of a
//! Linux host's packages and the one restarter of what an update touches: apt's, which stops
//! `apt-daily-upgrade.service` from running unattended-upgrade, and needrestart's, which stops the
//! hook needrestart runs after every apt run from restarting services
//! (packaging/linux/README.md, "OS updates").

use crate::{APT_SETTING, NEEDRESTART_SETTING, altered, read, refuses};

/// The directory apt reads its configuration's parts from; apt reads no other.
const APT_CONF_D: &str = "/etc/apt/apt.conf.d";

/// The key that decides whether apt.systemd.daily runs unattended-upgrade, and the value that
/// stops it.
const UNATTENDED: (&str, &str) = ("APT::Periodic::Unattended-Upgrade", "0");

/// The parts of apt's configuration that Debian's and Ubuntu's packages install to set the
/// periodic upgrades up (update-notifier's `10periodic`, unattended-upgrades' `20auto-upgrades`
/// and `50unattended-upgrades`). apt reads the parts in the order of their names and a later
/// value replaces an earlier one, so the packages' file sorts after each.
const DISTRIBUTION_PARTS: [&str; 3] = ["10periodic", "20auto-upgrades", "50unattended-upgrades"];

/// The directory needrestart reads its configuration's parts from (the end of its
/// `needrestart.conf`); it reads no other.
const NEEDRESTART_CONF_D: &str = "/etc/needrestart/conf.d";

/// needrestart's restart mode that lists the services running a replaced library and restarts
/// none of them.
const RESTART_LIST: (&str, &str) = ("restart", "l");

/// `path` split into its directory and its file name.
fn split(path: &str) -> (&str, &str) {
    path.rsplit_once('/').unwrap_or(("", path))
}

/// Whether apt reads a part of its configuration named `name`: apt.conf(5) takes a name of
/// letters, digits, `-`, `_` and `.` only, with no extension or the extension `conf`, and ignores
/// any other file of the directory.
fn apt_reads(name: &str) -> bool {
    let allowed = name
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'));
    let extension_ok = match name.rsplit_once('.') {
        None => true,
        Some((_, extension)) => extension == "conf",
    };
    !name.is_empty() && allowed && extension_ok
}

/// The settings of a part of apt's configuration, `Key "value";` one to a line, by key. A blank
/// line or a `//` comment says nothing; any other line (a scope, a list, a `#` directive) is
/// refused, so that the check never reads a value apt reads otherwise.
fn apt_settings(text: &str) -> Result<Vec<(String, String)>, String> {
    let mut out = Vec::new();
    for (index, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with("//") {
            continue;
        }
        let setting = line
            .strip_suffix("\";")
            .and_then(|rest| rest.split_once(" \""))
            .filter(|(key, value)| {
                !key.is_empty()
                    && key
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, ':' | '-' | '_'))
                    && !value.contains('"')
            });
        match setting {
            Some((key, value)) => out.push((key.to_owned(), value.to_owned())),
            None => {
                return Err(format!(
                    "line {} is not a setting this check reads: {line:?}",
                    index + 1
                ));
            }
        }
    }
    Ok(out)
}

/// The part of apt's configuration the packages install at `installed`, with the text `text`:
/// in [`APT_CONF_D`], named so that apt reads it and after every part of
/// [`DISTRIBUTION_PARTS`], and setting [`UNATTENDED`] and nothing else, the refresh of the
/// package lists among what it leaves alone.
pub fn check_apt_setting(installed: &str, text: &str) -> Result<(), String> {
    let (dir, name) = split(installed);
    if dir != APT_CONF_D {
        return Err(format!("apt reads no part of its configuration in {dir}"));
    }
    if !apt_reads(name) {
        return Err(format!(
            "apt ignores a part of its configuration named {name}"
        ));
    }
    if let Some(part) = DISTRIBUTION_PARTS.iter().find(|part| name <= **part) {
        return Err(format!(
            "{name} does not sort after {part}, whose value would replace this one"
        ));
    }
    let settings = apt_settings(text)?;
    if let Some((key, _)) = settings.iter().find(|(key, _)| key != UNATTENDED.0) {
        return Err(format!("the file sets {key}, which is not its key"));
    }
    let (key, wanted) = UNATTENDED;
    match settings.as_slice() {
        [] => Err(format!("the file does not set {key}")),
        [(_, value)] if value == wanted => Ok(()),
        [(_, value)] => Err(format!("{key} is {value:?}, not {wanted:?}")),
        _ => Err(format!("the file sets {key} more than once")),
    }
}

/// The settings of a part of needrestart's configuration (Perl), `$nrconf{key} = 'value';` one to
/// a line, by key. A blank line or a `#` comment says nothing; any other line is refused, so that
/// the check never reads a value Perl reads otherwise.
fn needrestart_settings(text: &str) -> Result<Vec<(String, String)>, String> {
    let mut out = Vec::new();
    for (index, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let setting = line
            .strip_prefix("$nrconf{")
            .and_then(|rest| rest.strip_suffix("';"))
            .and_then(|rest| rest.split_once("} = '"))
            .filter(|(key, value)| {
                !key.is_empty()
                    && key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                    && !value.contains('\'')
            });
        match setting {
            Some((key, value)) => out.push((key.to_owned(), value.to_owned())),
            None => {
                return Err(format!(
                    "line {} is not a setting this check reads: {line:?}",
                    index + 1
                ));
            }
        }
    }
    Ok(out)
}

/// The part of needrestart's configuration the packages install at `installed`, with the text
/// `text`: a `.conf` file of [`NEEDRESTART_CONF_D`] that sets [`RESTART_LIST`] and nothing else.
pub fn check_needrestart_setting(installed: &str, text: &str) -> Result<(), String> {
    let (dir, name) = split(installed);
    if dir != NEEDRESTART_CONF_D {
        return Err(format!(
            "needrestart reads no part of its configuration in {dir}"
        ));
    }
    if name.strip_suffix(".conf").is_none_or(str::is_empty) {
        return Err(format!(
            "needrestart reads only the *.conf files of {NEEDRESTART_CONF_D}, not {name}"
        ));
    }
    let settings = needrestart_settings(text)?;
    if let Some((key, _)) = settings.iter().find(|(key, _)| key != RESTART_LIST.0) {
        return Err(format!(
            "the file sets $nrconf{{{key}}}, which is not its key"
        ));
    }
    let (key, wanted) = RESTART_LIST;
    match settings.as_slice() {
        [] => Err(format!("the file does not set $nrconf{{{key}}}")),
        [(_, value)] if value == wanted => Ok(()),
        [(_, value)] => Err(format!("$nrconf{{{key}}} is '{value}', not '{wanted}'")),
        _ => Err(format!("the file sets $nrconf{{{key}}} more than once")),
    }
}

const UNATTENDED_LINE: &str = "APT::Periodic::Unattended-Upgrade \"0\";\n";

/// Catches a host whose daily apt timer still installs updates on its own, outside
/// hostkeeper's maintenance: the setting missing, set to anything but "0", set twice, or written
/// in a form this check does not read; a file that also turns off the refresh of the package
/// lists or every periodic job; and a file that apt never reads or whose value a distribution's
/// part replaces: outside `/etc/apt/apt.conf.d`, with a name apt ignores, or sorting before (or
/// equal to) `10periodic`, `20auto-upgrades` or `50unattended-upgrades`.
#[test]
fn apt_setting_stops_unattended_upgrades_and_keeps_the_list_refresh() {
    let (source, installed) = APT_SETTING;
    let text = read(source);
    let check = |t: &str| check_apt_setting(installed, t);
    assert_eq!(check(&text), Ok(()));
    let cases = [
        (
            altered(&text, UNATTENDED_LINE, ""),
            "does not set APT::Periodic::Unattended-Upgrade",
        ),
        (
            altered(
                &text,
                UNATTENDED_LINE,
                "APT::Periodic::Unattended-Upgrade \"1\";\n",
            ),
            "APT::Periodic::Unattended-Upgrade is \"1\", not \"0\"",
        ),
        (
            altered(&text, UNATTENDED_LINE, &UNATTENDED_LINE.repeat(2)),
            "sets APT::Periodic::Unattended-Upgrade more than once",
        ),
        (
            altered(
                &text,
                UNATTENDED_LINE,
                &format!("{UNATTENDED_LINE}APT::Periodic::Update-Package-Lists \"0\";\n"),
            ),
            "sets APT::Periodic::Update-Package-Lists, which is not its key",
        ),
        (
            altered(
                &text,
                UNATTENDED_LINE,
                &format!("{UNATTENDED_LINE}APT::Periodic::Enable \"0\";\n"),
            ),
            "sets APT::Periodic::Enable, which is not its key",
        ),
        (
            altered(
                &text,
                UNATTENDED_LINE,
                "APT::Periodic { Unattended-Upgrade \"0\"; };\n",
            ),
            "is not a setting this check reads",
        ),
        (
            altered(
                &text,
                UNATTENDED_LINE,
                &format!("#include /etc/apt/other.conf\n{UNATTENDED_LINE}"),
            ),
            "is not a setting this check reads",
        ),
    ];
    refuses(check, &cases);
    let names = [
        (
            "/usr/lib/apt/apt.conf.d/99hostkeeper-maintenance",
            "apt reads no part of its configuration in /usr/lib/apt/apt.conf.d",
        ),
        (
            "/etc/apt/apt.conf.d/99hostkeeper-maintenance.disabled",
            "apt ignores a part of its configuration named 99hostkeeper-maintenance.disabled",
        ),
        (
            "/etc/apt/apt.conf.d/99hostkeeper maintenance",
            "apt ignores a part of its configuration named 99hostkeeper maintenance",
        ),
        (
            "/etc/apt/apt.conf.d/15hostkeeper-maintenance",
            "15hostkeeper-maintenance does not sort after 20auto-upgrades",
        ),
        (
            "/etc/apt/apt.conf.d/20auto-upgrades",
            "20auto-upgrades does not sort after 20auto-upgrades",
        ),
        (
            "/etc/apt/apt.conf.d/50hostkeeper-maintenance",
            "50hostkeeper-maintenance does not sort after 50unattended-upgrades",
        ),
        (
            "/etc/apt/apt.conf.d/",
            "apt ignores a part of its configuration named ",
        ),
    ];
    for (path, words) in names {
        let refused = check_apt_setting(path, &text).expect_err(path);
        assert!(refused.contains(words), "{refused:?} lacks {words:?}");
    }
    // The extension `conf`, and a name just after the last distribution part, are read.
    for path in [
        "/etc/apt/apt.conf.d/99hostkeeper-maintenance.conf",
        "/etc/apt/apt.conf.d/50unattended-upgrades0",
    ] {
        assert_eq!(check_apt_setting(path, &text), Ok(()), "{path}");
    }
}

const RESTART_LINE: &str = "$nrconf{restart} = 'l';\n";

/// Catches a host where a library update of any apt run (an unattended one, an operator's, or a
/// service install of hostkeeper's) restarts a service that still runs the old library:
/// needrestart's restart mode missing (Ubuntu's apt hook then restarts automatically), set to
/// restart automatically (`a`) or to ask (`i`), set twice, or written in a form this check does
/// not read; a file that sets another key of needrestart; and a file needrestart never reads:
/// outside `/etc/needrestart/conf.d`, or not named `*.conf`.
#[test]
fn needrestart_setting_lists_services_and_restarts_none() {
    let (source, installed) = NEEDRESTART_SETTING;
    let text = read(source);
    let check = |t: &str| check_needrestart_setting(installed, t);
    assert_eq!(check(&text), Ok(()));
    let cases = [
        (
            altered(&text, RESTART_LINE, ""),
            "does not set $nrconf{restart}",
        ),
        (
            altered(&text, RESTART_LINE, "$nrconf{restart} = 'a';\n"),
            "$nrconf{restart} is 'a', not 'l'",
        ),
        (
            altered(&text, RESTART_LINE, "$nrconf{restart} = 'i';\n"),
            "$nrconf{restart} is 'i', not 'l'",
        ),
        (
            altered(&text, RESTART_LINE, &RESTART_LINE.repeat(2)),
            "sets $nrconf{restart} more than once",
        ),
        (
            altered(
                &text,
                RESTART_LINE,
                &format!("{RESTART_LINE}$nrconf{{ui}} = 'NeedRestart::UI::stdio';\n"),
            ),
            "sets $nrconf{ui}, which is not its key",
        ),
        (
            altered(&text, RESTART_LINE, "$nrconf{restart} = \"l\";\n"),
            "is not a setting this check reads",
        ),
        (
            altered(
                &text,
                RESTART_LINE,
                "$nrconf{override_rc}{qr(^js-agent)} = 0;\n",
            ),
            "is not a setting this check reads",
        ),
    ];
    refuses(check, &cases);
    let names = [
        (
            "/etc/needrestart/hostkeeper-maintenance.conf",
            "needrestart reads no part of its configuration in /etc/needrestart",
        ),
        (
            "/etc/needrestart/conf.d/hostkeeper-maintenance",
            "needrestart reads only the *.conf files of /etc/needrestart/conf.d, not hostkeeper-maintenance",
        ),
        (
            "/etc/needrestart/conf.d/.conf",
            "needrestart reads only the *.conf files of /etc/needrestart/conf.d, not .conf",
        ),
    ];
    for (path, words) in names {
        let refused = check_needrestart_setting(path, &text).expect_err(path);
        assert!(refused.contains(words), "{refused:?} lacks {words:?}");
    }
}
