//! `hk --help` and `hk <service> --help` against the descriptor set the command table is
//! generated from: every service of an operator package, and every unary method of it, is
//! listed, and nothing else is but the methods written by hand.

use std::collections::BTreeMap;

use hostkeeper_proto::ctl::Command;
use prost_reflect::DescriptorPool;

use crate::rig::{FIXTURE_SET, Opts, Rig, args, fixture};

/// The methods written by hand, which no descriptor has, by the command word of their service.
/// Listed here by hand, so that a new one is a change of this test.
const HAND: &[(&str, &[&str])] = &[("releases", &["wait"]), ("xcode", &["add", "verify"])];

/// A service or method name as a command word, read here apart from the generator's: a dash
/// before each capital but the first, all in lower case (`SetDesired` is `set-desired`).
fn kebab(name: &str) -> String {
    let mut out = String::new();
    for (i, c) in name.chars().enumerate() {
        if i > 0 && c.is_ascii_uppercase() {
            out.push('-');
        }
        out.push(c.to_ascii_lowercase());
    }
    out
}

/// The commands the descriptors in `pool` give: each service of a package whose first part is
/// `hostkeeper` and whose second is neither `agent` (the host API) nor `local` (the admin
/// socket), read part by part as the generator reads it, with its unary methods and its
/// hand-written ones, sorted.
fn described(pool: &DescriptorPool) -> BTreeMap<String, Vec<String>> {
    let mut tree = BTreeMap::new();
    for service in pool.services() {
        let package = service.package_name();
        let mut parts = package.split('.');
        if parts.next() != Some("hostkeeper")
            || parts
                .next()
                .is_none_or(|second| ["agent", "local"].contains(&second))
        {
            continue;
        }
        let word = kebab(service.name());
        let mut methods: Vec<String> = service
            .methods()
            .filter(|m| !m.is_client_streaming() && !m.is_server_streaming())
            .map(|m| kebab(m.name()))
            .collect();
        for (of, hand) in HAND {
            if *of == word {
                methods.extend(hand.iter().map(|m| (*m).to_owned()));
            }
        }
        methods.sort();
        tree.insert(word, methods);
    }
    tree
}

/// The names of the block of `help` under the line `heading`: its lines indented by two spaces,
/// up to the first empty line, a name's doc (indented further) left out.
fn block(help: &str, heading: &str) -> Vec<String> {
    help.lines()
        .skip_while(|l| *l != heading)
        .skip(1)
        .take_while(|l| !l.is_empty())
        .filter(|l| l.starts_with("  ") && !l.starts_with("   "))
        .map(|l| l.trim().to_owned())
        .collect()
}

/// The commands `hk` lists when it runs with `table`: the services of `hk --help`, each with the
/// methods its own `--help` lists, sorted.
fn listed(rig: &Rig, table: &[Command]) -> BTreeMap<String, Vec<String>> {
    let help = |words: &[&str]| {
        let opts = Opts {
            table,
            ..Opts::real()
        };
        let ran = rig.run(opts, &args(words));
        assert_eq!((ran.code, ran.stderr.as_str()), (0, ""), "{words:?}");
        ran.stdout
    };
    let mut tree = BTreeMap::new();
    for service in block(&help(&["--help"]), "Services:") {
        let mut methods = block(&help(&[service.as_str(), "--help"]), "Methods:");
        methods.sort();
        tree.insert(service, methods);
    }
    tree
}

/// Each way `listed` differs from `described`, named.
fn gaps(
    described: &BTreeMap<String, Vec<String>>,
    listed: &BTreeMap<String, Vec<String>>,
) -> Vec<String> {
    let mut out = Vec::new();
    for (service, methods) in described {
        let Some(have) = listed.get(service) else {
            out.push(format!(
                "{service}: in the descriptor set, not in `hk --help`"
            ));
            continue;
        };
        for method in methods.iter().filter(|m| !have.contains(m)) {
            out.push(format!(
                "hk {service} {method}: in the descriptor set, not in `hk {service} --help`"
            ));
        }
        for method in have.iter().filter(|m| !methods.contains(m)) {
            out.push(format!(
                "hk {service} {method}: in `hk {service} --help`, not in the descriptor set"
            ));
        }
    }
    for service in listed.keys().filter(|s| !described.contains_key(*s)) {
        out.push(format!(
            "{service}: in `hk --help`, not in the descriptor set"
        ));
    }
    out
}

/// `table` with `extra` put after its last command of the same service word, or at its end.
fn with(table: &[Command], extra: Command) -> Vec<Command> {
    let mut out = table.to_vec();
    let at = out
        .iter()
        .rposition(|c| c.service_command == extra.service_command)
        .map_or(out.len(), |i| i + 1);
    out.insert(at, extra);
    out
}

/// Proves: the help of the real `hk` lists exactly the services and unary methods of the
/// operator packages of `hostkeeper-proto`'s descriptor set, with `releases wait`, `xcode add` and
/// `xcode verify` beside them, none of the host API or the admin socket, and not the streaming `Ssh.Tunnel`; the
/// fixture's `hk` lists its own protos' the same way. Catches a method of the descriptors that
/// `hk` does not list, a service it does not list, and a method or a service it lists that no
/// descriptor has, each by name, on fixture tables that lose or gain one.
#[test]
fn cli_help_still_lists_every_service_method() {
    let rig = Rig::new("help-tree");
    let real =
        DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("the descriptor set");
    let want = described(&real);
    assert_eq!(
        gaps(&want, &listed(&rig, hostkeeper_proto::ctl::COMMANDS)),
        Vec::<String>::new()
    );
    assert!(want["releases"].contains(&"set-desired".to_owned()));
    assert!(want["host-groups"].contains(&"put".to_owned()));
    assert!(!want["ssh"].contains(&"tunnel".to_owned()));
    assert_eq!(
        want["xcode"]
            .iter()
            .filter(|m| ["add", "verify"].contains(&m.as_str()))
            .count(),
        2
    );
    assert!(!want.contains_key("coordinator") && !want.contains_key("admin"));

    let pool = DescriptorPool::decode(FIXTURE_SET).expect("the fixture's descriptors");
    let fixture_want = described(&pool);
    assert_eq!(
        fixture_want.keys().collect::<Vec<_>>(),
        ["gadgets", "widgets"]
    );
    assert_eq!(
        gaps(&fixture_want, &listed(&rig, fixture::COMMANDS)),
        Vec::<String>::new()
    );

    let lost: Vec<Command> = fixture::COMMANDS
        .iter()
        .filter(|c| c.method_command != "brand-new-method")
        .copied()
        .collect();
    assert_eq!(
        gaps(&fixture_want, &listed(&rig, &lost)),
        ["hk widgets brand-new-method: in the descriptor set, not in `hk widgets --help`"]
    );

    let no_gadgets: Vec<Command> = fixture::COMMANDS
        .iter()
        .filter(|c| c.service_command != "gadgets")
        .copied()
        .collect();
    assert_eq!(
        gaps(&fixture_want, &listed(&rig, &no_gadgets)),
        ["gadgets: in the descriptor set, not in `hk --help`"]
    );

    let widget = *fixture::COMMANDS
        .iter()
        .find(|c| c.service_command == "widgets")
        .expect("a widgets method");
    let spare = with(
        fixture::COMMANDS,
        Command {
            method_command: "spare",
            ..widget
        },
    );
    assert_eq!(
        gaps(&fixture_want, &listed(&rig, &spare)),
        ["hk widgets spare: in `hk widgets --help`, not in the descriptor set"]
    );
    let sprockets = with(
        fixture::COMMANDS,
        Command {
            service_command: "sprockets",
            ..widget
        },
    );
    assert_eq!(
        gaps(&fixture_want, &listed(&rig, &sprockets)),
        ["sprockets: in `hk --help`, not in the descriptor set"]
    );
}
