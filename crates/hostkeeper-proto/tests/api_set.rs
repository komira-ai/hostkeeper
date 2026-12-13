//! The operator API's descriptor set (`src/api_set.rs`) and its dump, `dump_operator_api --out
//! FILE` (`src/dump.rs`): which files and services it keeps from the real set, that what it keeps
//! is the bytes it was given, and each way a set it cannot read is refused.
//!
//! The malformed sets are written by hand, byte by byte, each with the one defect its test names.

use std::collections::BTreeSet;
use std::ffi::OsString;
use std::path::Path;
use std::process::{Command, Output, Stdio};

use prost::Message as _;
use prost_reflect::{DescriptorPool, Value};
use prost_types::source_code_info::Location;
use prost_types::{FileDescriptorProto, FileDescriptorSet, ServiceDescriptorProto, SourceCodeInfo};

use hostkeeper_proto::FILE_DESCRIPTOR_SET;
use hostkeeper_proto::api_set::{ApiSetError, OPERATOR_PACKAGE, operator_api};
use hostkeeper_proto::dump::{DumpError, run_operator_api};
use hostkeeper_testkit::Scratch;

/// The files the operator API's set holds, sorted: the files of `hostkeeper.operator.v1` and every
/// file they import, written by hand from the protos' imports. `hostkeeper/local/v1/admin.proto`,
/// which no operator file imports, is not one.
const KEPT: &[&str] = &[
    "buildrules/mcp/options.proto",
    "google/protobuf/descriptor.proto",
    "hostkeeper/agent/v1/agent.proto",
    "hostkeeper/agent/v1/host_health.proto",
    "hostkeeper/agent/v1/maintenance.proto",
    "hostkeeper/operator/v1/accounts.proto",
    "hostkeeper/operator/v1/alert_notes.proto",
    "hostkeeper/operator/v1/console.proto",
    "hostkeeper/operator/v1/enrollment.proto",
    "hostkeeper/operator/v1/entry.proto",
    "hostkeeper/operator/v1/hardware.proto",
    "hostkeeper/operator/v1/hostgroups.proto",
    "hostkeeper/operator/v1/hosts_orders.proto",
    "hostkeeper/operator/v1/layout.proto",
    "hostkeeper/operator/v1/maintenance.proto",
    "hostkeeper/operator/v1/mdm.proto",
    "hostkeeper/operator/v1/operator.proto",
    "hostkeeper/operator/v1/repositories.proto",
    "hostkeeper/operator/v1/rollouts.proto",
    "hostkeeper/operator/v1/services_repository.proto",
    "hostkeeper/operator/v1/ssh.proto",
    "hostkeeper/operator/v1/waits.proto",
    "hostkeeper/operator/v1/xcode.proto",
    "hostkeeper/options.proto",
    "hostkeeper/release/v1/release.proto",
];

/// The varint at the start of `bytes`, and how many bytes it took.
fn varint(bytes: &[u8]) -> (u64, usize) {
    let mut buf = bytes;
    let value = prost::encoding::decode_varint(&mut buf).expect("a varint");
    (value, bytes.len() - buf.len())
}

/// The bytes of each file of the encoded set `set`, in order: the value of each field 1.
fn file_bytes(set: &[u8]) -> Vec<&[u8]> {
    let mut out = Vec::new();
    let mut at = 0;
    while at < set.len() {
        let (key, n) = varint(&set[at..]);
        assert_eq!(key, (1 << 3) | 2, "a set holds only its files");
        let (length, m) = varint(&set[at + n..]);
        let start = at + n + m;
        let end = start + usize::try_from(length).expect("a length");
        out.push(&set[start..end]);
        at = end;
    }
    out
}

/// The decoded set.
fn decoded(set: &[u8]) -> FileDescriptorSet {
    FileDescriptorSet::decode(set).expect("the set decodes")
}

/// The file `name` of `set`.
fn file_of<'a>(set: &'a FileDescriptorSet, name: &str) -> &'a FileDescriptorProto {
    set.file
        .iter()
        .find(|f| f.name() == name)
        .unwrap_or_else(|| panic!("{name} is in the set"))
}

/// The paths of the source locations of `file` that are not under its services.
fn other_locations(file: &FileDescriptorProto) -> Vec<Vec<i32>> {
    file.source_code_info
        .as_ref()
        .expect("source info")
        .location
        .iter()
        .map(|l| l.path.clone())
        .filter(|p| p.first() != Some(&6))
        .collect()
}

/// A set of `files`, encoded.
fn set_of(files: Vec<FileDescriptorProto>) -> Vec<u8> {
    FileDescriptorSet { file: files }.encode_to_vec()
}

/// A file named `name` of `package` that imports `dependency`, with one service `service`.
fn file(name: &str, package: &str, dependency: &[&str], service: &str) -> FileDescriptorProto {
    FileDescriptorProto {
        name: Some(name.to_owned()),
        package: Some(package.to_owned()),
        dependency: dependency.iter().map(|d| (*d).to_owned()).collect(),
        service: vec![ServiceDescriptorProto {
            name: Some(service.to_owned()),
            ..ServiceDescriptorProto::default()
        }],
        ..FileDescriptorProto::default()
    }
}

/// `bytes` as one file field of a set: key 1, length-delimited.
fn as_file(bytes: &[u8]) -> Vec<u8> {
    // A length under 128 is a varint of one byte.
    assert!(bytes.len() < 128, "a short file");
    let mut out = vec![0x0a, u8::try_from(bytes.len()).expect("a short file")];
    out.extend_from_slice(bytes);
    out
}

/// Catches: a set that keeps a service of another package (the host API's `Coordinator`, the
/// frozen `Admin`), a file no operator file imports, or a file an operator file needs left out;
/// and files put in another order.
#[test]
fn operator_api_keeps_the_operator_files_and_their_imports() {
    let set = decoded(&operator_api(FILE_DESCRIPTOR_SET).expect("the set is made"));
    let names: Vec<&str> = set.file.iter().map(FileDescriptorProto::name).collect();
    let sorted: BTreeSet<&str> = names.iter().copied().collect();
    assert_eq!(sorted, KEPT.iter().copied().collect::<BTreeSet<_>>());
    assert_eq!(names.len(), KEPT.len(), "no file twice");
    // In the order of the whole set.
    let whole = decoded(FILE_DESCRIPTOR_SET);
    let in_order: Vec<&str> = whole
        .file
        .iter()
        .map(FileDescriptorProto::name)
        .filter(|n| KEPT.contains(n))
        .collect();
    assert_eq!(names, in_order);
    let services: BTreeSet<String> = set
        .file
        .iter()
        .flat_map(|f| {
            f.service
                .iter()
                .map(move |s| format!("{}.{}", f.package(), s.name()))
        })
        .collect();
    let operator: BTreeSet<String> = decoded(FILE_DESCRIPTOR_SET)
        .file
        .iter()
        .filter(|f| f.package() == OPERATOR_PACKAGE)
        .flat_map(|f| {
            f.service
                .iter()
                .map(move |s| format!("{}.{}", f.package(), s.name()))
        })
        .collect();
    assert_eq!(services, operator);
    assert!(!services.is_empty());
}

/// Catches: an operator file decoded and encoded again on the way, which could drop a field the
/// decoder does not know; and a file that is not an operator file whose other fields change.
#[test]
fn operator_files_are_the_bytes_of_the_whole_set() {
    let whole = decoded(FILE_DESCRIPTOR_SET);
    let made = operator_api(FILE_DESCRIPTOR_SET).expect("the set is made");
    let whole_bytes = file_bytes(FILE_DESCRIPTOR_SET);
    let made_files = decoded(&made).file;
    for (bytes, file) in file_bytes(&made).into_iter().zip(&made_files) {
        let at = whole
            .file
            .iter()
            .position(|f| f.name() == file.name())
            .expect("a file of the whole set");
        if file.package() == OPERATOR_PACKAGE {
            assert_eq!(
                bytes,
                whole_bytes[at],
                "{} is the bytes it was",
                file.name()
            );
        } else {
            let mut expected = whole.file[at].clone();
            expected.service.clear();
            if let Some(info) = expected.source_code_info.as_mut() {
                info.location.retain(|l| l.path.first() != Some(&6));
            }
            assert_eq!(
                file,
                &expected,
                "{} is as it was, but its services",
                file.name()
            );
        }
    }
}

/// Catches: the method option `(buildrules.mcp.access)` lost on the way, which the reference's
/// header line reads (`access: read-only` of `Releases/Converge`).
#[test]
fn operator_api_keeps_the_access_option() {
    let made = operator_api(FILE_DESCRIPTOR_SET).expect("the set is made");
    let pool = DescriptorPool::decode(&made[..]).expect("the set decodes");
    let access = pool
        .get_extension_by_name("buildrules.mcp.access")
        .expect("the option is declared");
    let converge = pool
        .get_service_by_name("hostkeeper.operator.v1.Releases")
        .expect("Releases")
        .methods()
        .find(|m| m.name() == "Converge")
        .expect("Converge");
    let value = converge.options().get_extension(&access).into_owned();
    assert_eq!(value, Value::EnumNumber(1));
}

/// Catches: the comments of a file whose services are taken out dropped with them, or the
/// comments of its services kept, which name what the set no longer holds.
#[test]
fn a_file_without_its_services_keeps_its_other_comments() {
    let whole = decoded(FILE_DESCRIPTOR_SET);
    let made = decoded(&operator_api(FILE_DESCRIPTOR_SET).expect("the set is made"));
    let agent = "hostkeeper/agent/v1/agent.proto";
    let before = file_of(&whole, agent);
    let after = file_of(&made, agent);
    assert!(
        !before.service.is_empty(),
        "agent.proto declares Coordinator"
    );
    assert!(after.service.is_empty());
    let after_paths: Vec<Vec<i32>> = after
        .source_code_info
        .as_ref()
        .expect("source info")
        .location
        .iter()
        .map(|l| l.path.clone())
        .collect();
    assert_eq!(after_paths, other_locations(before));
    assert!(!after_paths.is_empty());
}

/// Catches: a set built from files whose imports are missing, which `protodoc` could not
/// resolve, written instead of refused.
#[test]
fn an_import_the_set_does_not_hold_is_refused() {
    let set = set_of(vec![file(
        "o.proto",
        OPERATOR_PACKAGE,
        &["gone.proto"],
        "S",
    )]);
    assert_eq!(
        operator_api(&set),
        Err(ApiSetError::MissingDependency {
            file: "o.proto".to_owned(),
            dependency: "gone.proto".to_owned(),
        })
    );
    assert_eq!(
        operator_api(&set).map_err(|e| e.to_string()),
        Err("o.proto imports gone.proto, which the set does not hold".to_owned())
    );
}

/// Catches: an empty set written for a set with no operator file.
#[test]
fn a_set_with_no_operator_file_is_refused() {
    let set = set_of(vec![file("a.proto", "other.v1", &[], "S")]);
    assert_eq!(operator_api(&set), Err(ApiSetError::NoOperatorFile));
    assert_eq!(operator_api(&[]), Err(ApiSetError::NoOperatorFile));
    assert_eq!(
        ApiSetError::NoOperatorFile.to_string(),
        "the set holds no file of the package hostkeeper.operator.v1"
    );
}

/// Catches: a file imported twice (by two files, and again by itself through a third) written
/// twice, a file no operator file reaches kept, and the order of the set changed.
#[test]
fn a_file_imported_twice_is_kept_once_in_its_place() {
    let set = set_of(vec![
        file("base.proto", "base.v1", &[], "Base"),
        file("lone.proto", "lone.v1", &[], "Lone"),
        file("mid.proto", "mid.v1", &["base.proto"], "Mid"),
        file(
            "o.proto",
            OPERATOR_PACKAGE,
            &["mid.proto", "base.proto"],
            "Op",
        ),
    ]);
    let made = decoded(&operator_api(&set).expect("the set is made"));
    let names: Vec<&str> = made.file.iter().map(FileDescriptorProto::name).collect();
    assert_eq!(names, ["base.proto", "mid.proto", "o.proto"]);
    let services: Vec<usize> = made.file.iter().map(|f| f.service.len()).collect();
    assert_eq!(services, [0, 0, 1]);
}

/// Catches: a source location read only in its packed form, or a location with no path (the
/// whole file) or an empty one taken for a service's; each kept unless it is under field 6.
#[test]
fn source_locations_are_judged_by_the_first_element_of_their_path() {
    let mut base = file("base.proto", "base.v1", &[], "Base");
    base.source_code_info = Some(SourceCodeInfo {
        location: vec![
            Location {
                path: vec![6, 0],
                ..Location::default()
            },
            Location {
                path: vec![4, 0],
                ..Location::default()
            },
            Location::default(),
        ],
    });
    let mut base_bytes = base.encode_to_vec();
    // One more location of a service, its path unpacked (one varint field per element), and one
    // whose path is packed but empty: key 9 (source_code_info), then key 1 (location).
    for location in [vec![0x08, 0x06, 0x08, 0x00], vec![0x0a, 0x00]] {
        let mut info = vec![0x0a, u8::try_from(location.len()).expect("short")];
        info.extend_from_slice(&location);
        base_bytes.extend_from_slice(&[0x4a, u8::try_from(info.len()).expect("short")]);
        base_bytes.extend_from_slice(&info);
    }
    let operator = file("o.proto", OPERATOR_PACKAGE, &["base.proto"], "Op").encode_to_vec();
    let mut set = as_file(&base_bytes);
    set.extend_from_slice(&as_file(&operator));
    let made = decoded(&operator_api(&set).expect("the set is made"));
    let paths: Vec<Vec<i32>> = file_of(&made, "base.proto")
        .source_code_info
        .as_ref()
        .expect("source info")
        .location
        .iter()
        .map(|l| l.path.clone())
        .collect();
    assert_eq!(paths, [vec![4, 0], vec![], vec![]]);
}

/// Catches: a field of a fixed width (a `double` default, say, or an unknown field) misread,
/// which would shift every field after it.
#[test]
fn fixed_width_fields_are_copied_as_they_are() {
    let operator = file("o.proto", OPERATOR_PACKAGE, &["base.proto"], "Op").encode_to_vec();
    let mut base = file("base.proto", "base.v1", &[], "Base").encode_to_vec();
    // Field 100 as fixed64 and field 101 as fixed32: unknown fields of the file.
    base.extend_from_slice(&[0xa1, 0x06, 1, 2, 3, 4, 5, 6, 7, 8]);
    base.extend_from_slice(&[0xad, 0x06, 1, 2, 3, 4]);
    let mut set = as_file(&base);
    set.extend_from_slice(&as_file(&operator));
    let made = operator_api(&set).expect("the set is made");
    let kept = file_bytes(&made)[0];
    assert!(kept.ends_with(&[0xa1, 0x06, 1, 2, 3, 4, 5, 6, 7, 8, 0xad, 0x06, 1, 2, 3, 4]));
}

/// Catches: a field the reader does not know (one a newer protobuf may add) taken for a file of
/// the set or a location of a file's source info, or a source info's unknown field dropped.
#[test]
fn unknown_fields_of_the_set_and_of_source_info_are_passed_over_or_kept() {
    let operator = file("o.proto", OPERATOR_PACKAGE, &["base.proto"], "Op").encode_to_vec();
    let mut base = file("base.proto", "base.v1", &[], "Base").encode_to_vec();
    // Key 9 (source_code_info) holding field 2 as a varint (0x10, 7): no location.
    base.extend_from_slice(&[0x4a, 0x02, 0x10, 0x07]);
    // Field 2 of the set (0x10, 1), before and after the files: no file.
    let mut set = vec![0x10, 0x01];
    set.extend_from_slice(&as_file(&base));
    set.extend_from_slice(&as_file(&operator));
    set.extend_from_slice(&[0x10, 0x01]);
    let made = operator_api(&set).expect("the set is made");
    assert_eq!(file_bytes(&made).len(), 2);
    let kept = file_bytes(&made)[0];
    assert!(kept.ends_with(&[0x4a, 0x02, 0x10, 0x07]), "{kept:?}");
    assert_eq!(file_bytes(&made)[1], &operator[..]);
}

/// Catches: a set the reader cannot read written as if it could, each defect refused by its
/// own error with the offset and field it names.
#[test]
fn a_set_that_is_not_protobuf_is_refused() {
    let cases: Vec<(Vec<u8>, ApiSetError, &str)> = vec![
        (
            vec![0x0a, 0x80],
            ApiSetError::Varint { at: 1 },
            "a varint at byte 1 of a message is cut off or longer than ten bytes",
        ),
        (
            vec![0x0a, 0x05, 0x00],
            ApiSetError::Truncated { field: 1, at: 0 },
            "field 1 at byte 0 of a message runs past its end",
        ),
        (
            vec![0x09, 0x00],
            ApiSetError::Truncated { field: 1, at: 0 },
            "field 1 at byte 0 of a message runs past its end",
        ),
        (
            vec![0x0d, 0x00],
            ApiSetError::Truncated { field: 1, at: 0 },
            "field 1 at byte 0 of a message runs past its end",
        ),
        (
            vec![
                0x0a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01,
            ],
            ApiSetError::Truncated { field: 1, at: 0 },
            "field 1 at byte 0 of a message runs past its end",
        ),
        (
            vec![0x02, 0x00],
            ApiSetError::FieldNumber { at: 0 },
            "a field number of 0 or above 2^29 - 1 at byte 0 of a message",
        ),
        (
            vec![0x80, 0x80, 0x80, 0x80, 0x10],
            ApiSetError::FieldNumber { at: 0 },
            "a field number of 0 or above 2^29 - 1 at byte 0 of a message",
        ),
        (
            vec![0x0b],
            ApiSetError::WireType {
                field: 1,
                wire: 3,
                at: 0,
            },
            "field 1 at byte 0 of a message has wire type 3, which a descriptor never has",
        ),
        (
            vec![0x08, 0x80],
            ApiSetError::Varint { at: 1 },
            "a varint at byte 1 of a message is cut off or longer than ten bytes",
        ),
        (
            vec![0x08, 0x01],
            ApiSetError::NotLen { field: 1, at: 0 },
            "field 1 at byte 0 of a message is not length-delimited",
        ),
        (
            as_file(&[0x0a, 0x01, 0xff]),
            ApiSetError::NotUtf8,
            "a file's name, package or dependency is not UTF-8",
        ),
    ];
    for (set, error, text) in cases {
        assert_eq!(operator_api(&set).as_ref(), Err(&error), "{set:02x?}");
        assert_eq!(error.to_string(), text);
    }
}

/// Catches: a broken file that is not an operator file (its source info, a location, a path)
/// copied as if it could be read, instead of refused.
#[test]
fn a_broken_file_outside_the_package_is_refused() {
    let operator = file("o.proto", OPERATOR_PACKAGE, &["base.proto"], "Op").encode_to_vec();
    let base = file("base.proto", "base.v1", &[], "Base").encode_to_vec();
    let broken = |tail: &[u8]| {
        let mut bytes = base.clone();
        bytes.extend_from_slice(tail);
        let mut set = as_file(&bytes);
        set.extend_from_slice(&as_file(&operator));
        set
    };
    let cases: Vec<(Vec<u8>, ApiSetError)> = vec![
        // source_code_info as a varint, at the end of the file.
        (
            broken(&[0x48, 0x01]),
            ApiSetError::NotLen {
                field: 9,
                at: base.len(),
            },
        ),
        // a location as a varint.
        (
            broken(&[0x4a, 0x02, 0x08, 0x01]),
            ApiSetError::NotLen { field: 1, at: 0 },
        ),
        // a location whose path is fixed32.
        (
            broken(&[0x4a, 0x07, 0x0a, 0x05, 0x0d, 1, 2, 3, 4]),
            ApiSetError::NotLen { field: 1, at: 0 },
        ),
        // a location with a field it cannot read.
        (
            broken(&[0x4a, 0x03, 0x0a, 0x01, 0x0b]),
            ApiSetError::WireType {
                field: 1,
                wire: 3,
                at: 0,
            },
        ),
    ];
    for (set, error) in cases {
        assert_eq!(operator_api(&set), Err(error), "{set:02x?}");
    }
    // A packed path whose one varint is cut off: a byte with its continuation bit set, then the
    // end.
    let cut = broken(&[0x4a, 0x05, 0x0a, 0x03, 0x0a, 0x01, 0x86]);
    assert_eq!(operator_api(&cut), Err(ApiSetError::Varint { at: 0 }));
}

/// A new, empty directory of this test's own, removed when it is dropped.
fn scratch(name: &str) -> Scratch {
    Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name).expect("a scratch directory")
}

/// `dump_operator_api` run as buildrules' `proto_descriptors` rule runs it: no variable (but the
/// coverage tool's, as `tests/descriptors.rs` says), in `dir`, stdin closed.
fn dump_in(dir: &Path, args: &[&str]) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_dump_operator_api"));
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
    command.output().expect("run dump_operator_api")
}

/// Catches: a dump whose bytes are not the operator API's set of the compiled-in set, or that
/// leaves anything beside its file, or says anything when it succeeds.
#[test]
fn dump_operator_api_writes_the_operator_api_set() {
    let held = scratch("operator-api-dump");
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
    let names: Vec<String> = std::fs::read_dir(dir)
        .expect("the directory")
        .map(|e| {
            e.expect("an entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    assert_eq!(names, ["descriptors.binpb"]);
    assert_eq!(
        std::fs::read(dir.join("descriptors.binpb")).expect("the file"),
        operator_api(FILE_DESCRIPTOR_SET).expect("the set is made")
    );
}

/// Catches: a dump that takes a command line other than `--out FILE`, or names the other
/// program in its usage.
#[test]
fn dump_operator_api_refuses_a_command_line_that_is_not_out_file() {
    let usage = Err("usage: dump_operator_api --out FILE".to_owned());
    for args in [
        &[][..],
        &["--out"],
        &["--out", ""],
        &["--output", "x"],
        &["--out", "x", "y"],
    ] {
        let result = run_operator_api(FILE_DESCRIPTOR_SET, args.iter().map(OsString::from));
        assert_eq!(result.map_err(|e| e.to_string()), usage, "{args:?}");
    }
    let held = scratch("operator-api-usage");
    let out = dump_in(held.path(), &["--output", "descriptors.binpb"]);
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "dump_operator_api: usage: dump_operator_api --out FILE\n"
    );
}

/// Catches: a file written when the set cannot be made, and a failed write reported as success.
#[test]
fn dump_operator_api_writes_nothing_when_it_fails() {
    let held = scratch("operator-api-fails");
    let path = held.path().join("descriptors.binpb");
    let args = || ["--out".into(), path.clone().into_os_string()];
    let result = run_operator_api(&[0x0b], args());
    assert!(
        matches!(result, Err(DumpError::ApiSet(ApiSetError::WireType { .. }))),
        "{result:?}"
    );
    assert_eq!(
        result.map_err(|e| e.to_string()),
        Err(
            "cannot make the operator API's set: field 1 at byte 0 of a message has wire type 3, \
             which a descriptor never has"
                .to_owned()
        )
    );
    assert!(!path.exists());

    let out = dump_in(held.path(), &["--out", "missing/descriptors.binpb"]);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "dump_operator_api: cannot write missing/descriptors.binpb: No such file or directory (os error 2)\n"
    );
}
