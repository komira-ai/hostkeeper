//! The descriptor dump, `dump_descriptors --out FILE` (`src/dump.rs`): what it writes, run as
//! buildrules' `proto_descriptors` rule runs it (an empty environment, an empty directory, a
//! relative path), and the shape of `hostkeeper.operator.v1` in the set it writes.
//!
//! The counts and names below are written by hand. A service, method, message or field added to
//! `hostkeeper.operator.v1` without the change here turns `counts_of_operator_v1` red.

use std::collections::BTreeSet;
use std::ffi::OsString;
use std::path::Path;
use std::process::{Command, Output, Stdio};

use prost::Message as _;
use prost_reflect::{DescriptorPool, Kind, Value};
use prost_types::FileDescriptorSet;

use hostkeeper_proto::FILE_DESCRIPTOR_SET;
use hostkeeper_proto::dump::{DumpError, run};
use hostkeeper_testkit::Scratch;

/// The package the counts are of.
const OPERATOR: &str = "hostkeeper.operator.v1";

/// Every service of `hostkeeper.operator.v1`, sorted.
const SERVICES: &[&str] = &[
    "Alerts",
    "ApiTokens",
    "Audit",
    "Console",
    "Enrollment",
    "Hardware",
    "HostGroups",
    "Hosts",
    "Layout",
    "Maintenance",
    "Mdm",
    "Releases",
    "Repositories",
    "Rollouts",
    "Services",
    "Ssh",
    "Users",
    "Xcode",
];

/// Every method of `hostkeeper.operator.v1` as `Service.Method`, sorted.
const METHODS: &[&str] = &[
    "Alerts.Acknowledge",
    "Alerts.List",
    "Alerts.Rebaseline",
    "ApiTokens.Create",
    "ApiTokens.List",
    "ApiTokens.Revoke",
    "Audit.List",
    "Console.Close",
    "Console.List",
    "Console.Open",
    "Console.Power",
    "Console.Probe",
    "Console.SetBootDevice",
    "Enrollment.AddRecord",
    "Enrollment.Approve",
    "Enrollment.List",
    "Enrollment.ListRecords",
    "Enrollment.OpenRecord",
    "Enrollment.Reject",
    "Enrollment.RemoveRecord",
    "Enrollment.UpdateRecord",
    "Hardware.Log",
    "HostGroups.Get",
    "HostGroups.List",
    "HostGroups.Move",
    "HostGroups.Put",
    "HostGroups.Remove",
    "Hosts.Abort",
    "Hosts.ClearRecord",
    "Hosts.Exclude",
    "Hosts.Get",
    "Hosts.Include",
    "Hosts.List",
    "Hosts.Retire",
    "Hosts.Retry",
    "Hosts.SetLabels",
    "Layout.AddRow",
    "Layout.Get",
    "Layout.Place",
    "Layout.PutDevice",
    "Layout.PutName",
    "Layout.PutRack",
    "Layout.PutSled",
    "Layout.RemoveDevice",
    "Layout.RemoveRack",
    "Layout.RemoveRow",
    "Layout.RemoveSled",
    "Layout.Unplace",
    "Maintenance.Cancel",
    "Maintenance.Get",
    "Maintenance.List",
    "Maintenance.PutBack",
    "Maintenance.RetryHost",
    "Maintenance.Schedule",
    "Mdm.ConfirmEnrollment",
    "Mdm.CreatePushRequest",
    "Mdm.GetAbmPublicKey",
    "Mdm.ListDevices",
    "Mdm.ListEnrollmentRequests",
    "Mdm.ListSecrets",
    "Mdm.ListSettings",
    "Mdm.PutAbmToken",
    "Mdm.PutName",
    "Mdm.PutPushCertificate",
    "Mdm.PutPushReply",
    "Mdm.PutSecret",
    "Mdm.PutSetting",
    "Mdm.Status",
    "Mdm.Verify",
    "Releases.ClearHalt",
    "Releases.Converge",
    "Releases.Force",
    "Releases.GetRelease",
    "Releases.Halt",
    "Releases.MarkBad",
    "Releases.SetDesired",
    "Releases.Status",
    "Releases.UnmarkBad",
    "Releases.WaitConverged",
    "Repositories.Add",
    "Repositories.Discover",
    "Repositories.Get",
    "Repositories.List",
    "Repositories.Put",
    "Repositories.Remove",
    "Rollouts.Advance",
    "Rollouts.Pause",
    "Rollouts.Resume",
    "Services.Assign",
    "Services.Hold",
    "Services.List",
    "Services.ListTrustedPublishers",
    "Services.Put",
    "Services.PutTrustedPublisher",
    "Services.Remove",
    "Services.RemoveTrustedPublisher",
    "Services.SetMinVersion",
    "Services.SetRepository",
    "Services.Unassign",
    "Services.Unhold",
    "Ssh.HostKeys",
    "Ssh.PinHostKeys",
    "Ssh.Revoke",
    "Ssh.SignUserCert",
    "Ssh.Tunnel",
    "Users.Create",
    "Users.Delete",
    "Users.Disable",
    "Users.Enable",
    "Users.List",
    "Users.ResetPassword",
    "Xcode.List",
    "Xcode.Remove",
];

/// The methods that stream, either way: `Ssh.Tunnel` streams both ways.
const STREAMS: &[&str] = &["Ssh.Tunnel"];

/// The `.proto` files of the package.
const FILES: usize = 18;

/// The messages the package declares, nested ones included; the entries protoc makes for a
/// `map<..>` field are not counted.
const MESSAGES: usize = 303;

/// The fields of those messages, the members of a `oneof` included; a `map<..>` field is one.
const FIELDS: usize = 1044;

/// The decoded set.
fn pool(bytes: &[u8]) -> DescriptorPool {
    DescriptorPool::decode(bytes).expect("the set decodes")
}

/// `<Service>.<Method>` of a method.
fn method_name(m: &prost_reflect::MethodDescriptor) -> String {
    format!("{}.{}", m.parent_service().name(), m.name())
}

/// A new, empty directory of this test's own under the target's scratch directory, removed
/// when it is dropped (a failed assertion too).
fn scratch(name: &str) -> Scratch {
    Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name).expect("a scratch directory")
}

/// The dump run as the rule runs it: no variable, in `dir`, stdin closed. The one exception is
/// `LLVM_PROFILE_FILE`, which `cargo llvm-cov` sets for a run under coverage: the binary is then
/// built with coverage counters, whose runtime (not the dump) reads it to know where the profile
/// goes; without it the runtime writes `default_*.profraw` into `dir`. Anywhere else it is not
/// set, and the environment is empty.
fn dump_in(dir: &Path, args: &[&str]) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_dump_descriptors"));
    command
        .args(args)
        .env_clear()
        .current_dir(dir)
        .stdin(Stdio::null());
    #[expect(
        clippy::disallowed_methods,
        reason = "the coverage tool's own variable, passed on to the instrumented binary; no setting"
    )]
    let profile = std::env::var_os("LLVM_PROFILE_FILE");
    command.envs(profile.map(|p| ("LLVM_PROFILE_FILE", p)));
    command.output().expect("run dump_descriptors")
}

/// The names in `dir`, sorted.
fn listing(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .expect("read the directory")
        .map(|e| {
            e.expect("an entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    names
}

/// One run of the dump in a new empty directory, as the rule runs it: the bytes it wrote.
fn dump_once(name: &str) -> Vec<u8> {
    let held = scratch(name);
    let dir = held.path();
    let out = dump_in(dir, &["--out", "descriptors.binpb"]);
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&out.stdout), "");
    assert_eq!(String::from_utf8_lossy(&out.stderr), "");
    // It writes the one file and nothing beside it.
    assert_eq!(listing(dir), ["descriptors.binpb"]);
    std::fs::read(dir.join("descriptors.binpb")).expect("read what the dump wrote")
}

/// `run` over string arguments.
fn run_with(args: &[&str]) -> Result<(), DumpError> {
    run(args.iter().map(OsString::from))
}

/// Catches: a service or method added to or removed from `hostkeeper.operator.v1` without this
/// list, a method that starts or stops streaming, and a message or field added or removed
/// without the counts.
#[test]
fn counts_of_operator_v1() {
    let pool = pool(FILE_DESCRIPTOR_SET);

    let services: Vec<String> = pool
        .services()
        .filter(|s| s.package_name() == OPERATOR)
        .map(|s| s.name().to_owned())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    assert_eq!(services, SERVICES);

    let methods: Vec<_> = pool
        .services()
        .filter(|s| s.package_name() == OPERATOR)
        .flat_map(|s| s.methods().collect::<Vec<_>>())
        .collect();
    let mut names: Vec<String> = methods.iter().map(method_name).collect();
    names.sort();
    assert_eq!(names, METHODS);

    let mut streams: Vec<String> = methods
        .iter()
        .filter(|m| m.is_client_streaming() || m.is_server_streaming())
        .map(method_name)
        .collect();
    streams.sort();
    assert_eq!(streams, STREAMS);
    let tunnel = pool
        .get_service_by_name("hostkeeper.operator.v1.Ssh")
        .and_then(|s| s.methods().find(|m| m.name() == "Tunnel"))
        .expect("Ssh.Tunnel");
    assert!(tunnel.is_client_streaming() && tunnel.is_server_streaming());

    let files = pool
        .files()
        .filter(|f| f.package_name() == OPERATOR)
        .count();
    assert_eq!(files, FILES);

    let messages: Vec<_> = pool
        .all_messages()
        .filter(|m| m.package_name() == OPERATOR && !m.is_map_entry())
        .collect();
    assert_eq!(messages.len(), MESSAGES);
    let fields: usize = messages.iter().map(|m| m.fields().count()).sum();
    assert_eq!(fields, FIELDS);
}

/// Catches: a dump whose bytes depend on the run (a time, a path, a variable, an order), or
/// that differ from the set the crate's code is built with (decoded and encoded again, or
/// compiled a second time); and a dump that leaves anything beside its file.
#[test]
fn dump_is_byte_stable_two_runs() {
    let first = dump_once("stable-first");
    let second = dump_once("stable-second");
    assert!(
        first == second,
        "two runs of the dump wrote different bytes"
    );
    assert!(
        first == FILE_DESCRIPTOR_SET,
        "the dump wrote other bytes than FILE_DESCRIPTOR_SET"
    );
}

/// Catches: a set that loses `(hostkeeper.secret)`, its declaration or its use, on the way to
/// the file (a set decoded into prost-types' messages and encoded again drops every extension).
#[test]
fn dump_keeps_secret_option() {
    let pool = pool(&dump_once("secret"));
    let secret = pool
        .get_extension_by_name("hostkeeper.secret")
        .expect("(hostkeeper.secret) is declared in the dump");
    assert_eq!(secret.number(), 50000);
    assert_eq!(
        secret.containing_message().full_name(),
        "google.protobuf.FieldOptions"
    );
    assert!(matches!(secret.kind(), Kind::Bool));

    let request = pool
        .get_message_by_name("hostkeeper.agent.v1.EnrollRequest")
        .expect("EnrollRequest");
    let marked = |field: &str| {
        let f = request.get_field_by_name(field).expect("the field");
        f.options().get_extension(&secret).as_ref() == &Value::Bool(true)
    };
    assert!(marked("mac_nonce"), "mac_nonce lost (hostkeeper.secret)");
    // A field that carries no option reads as not marked: the check above is not always true.
    assert!(!marked("csr_der"));
}

/// Catches: a set without the files its files import (the well-known types, both options.proto, the
/// agent's protos the operator's import), or without the comments the reference is written from.
#[test]
fn dump_keeps_imports_and_comments() {
    let bytes = dump_once("imports");
    let set = FileDescriptorSet::decode(&bytes[..]).expect("the set decodes");
    let names: BTreeSet<&str> = set.file.iter().map(|f| f.name()).collect();
    for file in &set.file {
        for import in &file.dependency {
            assert!(
                names.contains(import.as_str()),
                "{} imports {import}, which the set lacks",
                file.name()
            );
        }
    }

    // What `hostkeeper.operator.v1` imports, directly or not.
    let pool = pool(&bytes);
    let mut closure = BTreeSet::new();
    let mut todo: Vec<_> = pool
        .files()
        .filter(|f| f.package_name() == OPERATOR)
        .collect();
    while let Some(file) = todo.pop() {
        if closure.insert(file.name().to_owned()) {
            todo.extend(file.dependencies());
        }
    }
    for import in [
        "buildrules/mcp/options.proto",
        "google/protobuf/descriptor.proto",
        "hostkeeper/options.proto",
        "hostkeeper/agent/v1/agent.proto",
        "hostkeeper/release/v1/release.proto",
    ] {
        assert!(
            closure.contains(import),
            "operator.v1 does not reach {import}"
        );
    }

    // Source info: every service of the package keeps its comment (path 6, i: the service).
    for file in set.file.iter().filter(|f| f.package() == OPERATOR) {
        let info = file.source_code_info.as_ref().expect("source info");
        for (i, service) in file.service.iter().enumerate() {
            let path = [6, i32::try_from(i).expect("an index")];
            let comment = info
                .location
                .iter()
                .find(|l| l.path == path)
                .and_then(|l| l.leading_comments.as_deref())
                .unwrap_or_default();
            assert!(
                !comment.trim().is_empty(),
                "{} lost its comment",
                service.name()
            );
        }
    }
}

/// Catches: a dump that guesses at a command line other than `--out FILE` (writing somewhere
/// the rule does not look, or to an empty path) instead of refusing it.
#[test]
fn dump_refuses_a_command_line_that_is_not_out_file() {
    let refused_lines: [&[&str]; 7] = [
        &[],
        &["--out"],
        &["--out", ""],
        &["--out", "a", "b"],
        &["--output", "descriptors.binpb"],
        &["-o", "descriptors.binpb"],
        &["descriptors.binpb", "--out"],
    ];
    for args in refused_lines {
        let refused = run_with(args);
        assert!(
            matches!(refused, Err(DumpError::Usage)),
            "{args:?}: {refused:?}"
        );
        assert_eq!(
            refused.map_err(|e| e.to_string()),
            Err("usage: dump_descriptors --out FILE".to_owned())
        );
    }

    let held = scratch("usage");
    let dir = held.path();
    let out = dump_in(dir, &["--output", "descriptors.binpb"]);
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "");
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "dump_descriptors: usage: dump_descriptors --out FILE\n"
    );
    assert_eq!(listing(dir), Vec::<String>::new());
}

/// Catches: a write that fails and still exits 0, or fails without saying which file and why.
#[test]
fn dump_fails_when_the_file_cannot_be_written() {
    let held = scratch("unwritable");
    let dir = held.path();
    let missing = dir.join("missing").join("descriptors.binpb");
    let failed = run_with(&["--out", missing.to_str().expect("a UTF-8 path")]);
    assert!(
        matches!(&failed, Err(DumpError::Write { path, .. }) if path == &missing),
        "{failed:?}"
    );
    assert_eq!(
        failed.map_err(|e| e.to_string()),
        Err(format!(
            "cannot write {}: No such file or directory (os error 2)",
            missing.display()
        ))
    );

    let out = dump_in(dir, &["--out", "missing/descriptors.binpb"]);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "");
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "dump_descriptors: cannot write missing/descriptors.binpb: No such file or directory (os error 2)\n"
    );
    assert_eq!(listing(dir), Vec::<String>::new());
}

/// Catches: a run that writes the file and reports a failure, or writes another path than `--out`
/// names (an absolute one here, as a caller other than the rule passes it).
#[test]
fn run_writes_the_set_to_the_path_out_names() {
    let held = scratch("absolute");
    let dir = held.path();
    let file = dir.join("set.binpb");
    run_with(&["--out", file.to_str().expect("a UTF-8 path")]).expect("the dump writes");
    assert_eq!(listing(dir), ["set.binpb"]);
    assert!(std::fs::read(&file).expect("read it") == FILE_DESCRIPTOR_SET);
}
