//! The Markdown reference of `hk`, written from a command table. It is never checked in: the test
//! of tests/docs.rs writes it to `cli.md` in the target directory's `tmp`. The hand-written page
//! of `hk` is `docs/operator-cli.md`, whose tables `doc_tests` holds to the code.

use std::fmt::Write as _;

use hostkeeper_proto::ctl::{Command, Input};

use crate::help::RULES;
use crate::table::{
    DEFAULT_TIMEOUT_SECS, EXIT_CODES, GLOBALS, MEANINGS, field_flags, is_served, shape,
};
use crate::{PROGRAM, hand};

/// A text as one cell of a Markdown table: one line, `|` escaped.
fn cell(text: &str) -> String {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .replace('|', "\\|")
}

/// The hand-written methods of `service` ([`hand`]), after its generated ones: each with its doc
/// and its own flags, and no gateway path, since none is called.
fn hand_methods(out: &mut String, service: &str) {
    for method in hand::of(service) {
        let _ = write!(
            out,
            "\n#### `{PROGRAM} {} {}`\n\n{}\n",
            method.service, method.method, method.doc
        );
        if !method.flags.is_empty() {
            out.push_str("\n| flag | value | meaning |\n|---|---|---|\n");
        }
        for flag in method.flags {
            let _ = writeln!(
                out,
                "| `{}` | {} | {} |",
                flag.name,
                cell(flag.value),
                cell(flag.help)
            );
        }
    }
}

/// The Markdown reference of `hk` for `commands`: the rules, the global flags, the exit codes and
/// every command [`is_served`] keeps, with its flags, and after the methods of a service its
/// hand-written ones.
pub fn markdown(commands: &[Command]) -> String {
    let mut out = String::from(
        "# hk\n\n\
         <!-- Generated from the protos by `hostkeeper_hk::markdown`; never checked in. -->\n\n\
         `hk` is the operator's command line of hostkeeper's coordinator: one program, generated \
         from the protobuf services of `hostkeeper-proto`, that calls one method of the \
         coordinator's JSON gateway (`docs/gateway.md`) per command, and has the SSH \
         tunnel built in. It is released as `hk-<version>-<platform>.tar.gz`, attested like every \
         other asset (`docs/deploy/verify-a-release.md`); `hk --version` \
         prints `hk <version>+<first 12 hex digits of the commit>`. The archive holds the one \
         file `hk`, and the program says `hk:` before its diagnostics whatever file name it is \
         run as. Every command, flag and help text below is \
         generated from the descriptors; the host API (`hostkeeper.agent.v<n>`), whose caller is \
         the daemon, is not here.\n\n## Rules\n\n",
    );
    out.push_str(RULES);
    out.push_str(
        "\n\n## Global flags\n\n| flag | value | default | meaning |\n|---|---|---|---|\n",
    );
    for g in &GLOBALS {
        let default = if g.flag == "timeout-secs" {
            DEFAULT_TIMEOUT_SECS.to_string()
        } else {
            String::new()
        };
        let _ = writeln!(
            out,
            "| `--{}` | {} | {default} | {} |",
            g.flag,
            cell(g.value),
            cell(g.help)
        );
    }
    out.push_str("\n## Exit codes\n\n| code | meaning | gateway codes |\n|---|---|---|\n");
    for (code, meaning) in MEANINGS {
        let names: Vec<&str> = EXIT_CODES
            .iter()
            .filter(|(name, exit)| *exit == code && *name != "OK")
            .map(|(name, _)| *name)
            .collect();
        let _ = writeln!(out, "| {code} | {} | {} |", cell(meaning), names.join(", "));
    }
    out.push_str("\n## Commands\n");
    let mut service = "";
    for command in commands.iter().filter(|c| is_served(c)) {
        if command.service_command != service {
            hand_methods(&mut out, service);
            service = command.service_command;
            let _ = write!(
                out,
                "\n### `{service}`\n\nThe service `{}` of the package `{}`. {}\n",
                command.service,
                command.package,
                cell(command.service_doc)
            );
        }
        let _ = write!(
            out,
            "\n#### `{PROGRAM} {} {}`\n\n`{}`\n\n{}\n",
            command.service_command, command.method_command, command.path, command.doc
        );
        let flags: Vec<String> = command
            .fields
            .iter()
            .flat_map(field_flags)
            .map(|(flag, help)| {
                let (name, value) = flag.split_once(' ').unwrap_or((flag.as_str(), ""));
                format!("| `{name}` | {} | {} |", cell(value), cell(&help))
            })
            .collect();
        if !flags.is_empty() {
            out.push_str("\n| flag | value | meaning |\n|---|---|---|\n");
            out.push_str(&flags.join("\n"));
            out.push('\n');
        }
        let file_only: Vec<String> = command
            .fields
            .iter()
            .filter(|f| f.input == Input::RequestFile)
            .map(|f| format!("`{}` ({})", f.name, shape(f)))
            .collect();
        if !file_only.is_empty() {
            let _ = writeln!(out, "\nThrough `--request` only: {}.", file_only.join(", "));
        }
    }
    hand_methods(&mut out, service);
    // No line ends in a space, which an editor would strip.
    out.lines().map(|l| format!("{}\n", l.trim_end())).collect()
}

#[cfg(test)]
#[path = "doc_tests.rs"]
mod tests;
