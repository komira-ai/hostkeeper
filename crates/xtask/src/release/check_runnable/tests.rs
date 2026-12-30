//! The runnable-directory check: a directory signed as the release (or the macOS test job) signs
//! it passes, each way it differs is refused with its own line, and the tools run as the check
//! needs, in that order.

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use super::*;
use crate::release::fakes::{FakeExec, scratch};
use crate::release::mac_programs::MAC_PROGRAMS;
use crate::release::ports::{Codesigned, PortError, Said};
use crate::release::tests::verb;
use crate::testdir::TestDir;

/// The first bytes of a 64-bit little-endian Mach-O file.
const MACHO: [u8; 8] = [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01];

/// A runnable directory of `program` with the libraries `libs`, every file a Mach-O one.
fn runnable(name: &str, program: &str, libs: &[&str]) -> TestDir {
    let dir = scratch(name);
    std::fs::create_dir(dir.join("lib")).expect("lib/");
    for lib in libs {
        std::fs::write(dir.join("lib").join(lib), MACHO).expect("a dylib");
    }
    std::fs::write(dir.join(program), MACHO).expect("the program");
    dir
}

const LIBS: [&str; 3] = [
    "libAsyncRTRuntimeGlobals.dylib",
    "libKGENCompilerRTShared.dylib",
    "libMSupportGlobals.dylib",
];

fn ok(text: &str) -> Result<Codesigned, PortError> {
    Ok(Codesigned {
        success: true,
        text: text.to_owned(),
    })
}

fn failing(text: &str) -> Result<Codesigned, PortError> {
    Ok(Codesigned {
        success: false,
        text: text.to_owned(),
    })
}

/// A `codesign` whose answers are scripted by file name, recording `<verb> <path>` calls. A file
/// with no scripted answer is signed and verified.
struct Codesign {
    sign: HashMap<String, Result<Codesigned, PortError>>,
    verify: HashMap<String, Result<Codesigned, PortError>>,
    calls: RefCell<Vec<String>>,
}

impl Codesign {
    fn new() -> Codesign {
        Codesign {
            sign: HashMap::new(),
            verify: HashMap::new(),
            calls: RefCell::new(Vec::new()),
        }
    }

    fn record(&self, verb: &str, file: &Path) -> String {
        self.calls
            .borrow_mut()
            .push(format!("{verb} {}", file.display()));
        file.file_name()
            .and_then(|n| n.to_str())
            .expect("a file name")
            .to_owned()
    }
}

impl CodeSign for Codesign {
    fn verify(&self, binary: &Path) -> Result<Codesigned, PortError> {
        let name = self.record("verify", binary);
        self.verify
            .get(&name)
            .cloned()
            .unwrap_or_else(|| ok("valid on disk\n"))
    }

    fn display(&self, binary: &Path) -> Result<Codesigned, PortError> {
        self.record("display", binary);
        panic!("check-runnable reads no signature display");
    }

    fn requirements(&self, binary: &Path) -> Result<Codesigned, PortError> {
        self.record("requirements", binary);
        panic!("check-runnable reads no requirements");
    }

    fn sign_adhoc(&self, file: &Path) -> Result<Codesigned, PortError> {
        let name = self.record("sign", file);
        self.sign
            .get(&name)
            .cloned()
            .unwrap_or_else(|| ok("replacing existing signature\n"))
    }
}

/// A program that `--version` runs: what it said (or could not be started for).
struct Program {
    said: Result<Said, PortError>,
    calls: RefCell<Vec<String>>,
}

impl Program {
    fn printing(stdout: &str) -> Program {
        Program::ending(true, stdout, "")
    }

    fn ending(success: bool, stdout: &str, stderr: &str) -> Program {
        Program {
            said: Ok(Said {
                success,
                stdout: stdout.to_owned(),
                stderr: stderr.to_owned(),
            }),
            calls: RefCell::new(Vec::new()),
        }
    }
}

impl RunVersion for Program {
    fn version_of(&self, binary: &Path) -> Result<Said, PortError> {
        self.calls
            .borrow_mut()
            .push(format!("version_of {}", binary.display()));
        self.said.clone()
    }

    fn version_sealed(&self, binary: &Path) -> Result<Said, PortError> {
        self.calls
            .borrow_mut()
            .push(format!("sealed {}", binary.display()));
        self.said.clone()
    }
}

fn refused(result: Result<Vec<String>, Error>) -> Vec<String> {
    match result {
        Err(Error::Refused(lines)) => lines,
        other => panic!("not refused: {other:?}"),
    }
}

fn failed(result: Result<Vec<String>, Error>) -> String {
    match result {
        Err(Error::Failed(text)) => text,
        other => panic!("not failed: {other:?}"),
    }
}

fn path(dir: &Path, rest: &str) -> String {
    dir.join(rest).display().to_string()
}

#[test]
fn every_file_is_signed_ad_hoc_in_name_order_then_verified_and_the_program_runs_last() {
    // Proves: the libraries (sorted by name) and then the program are signed, each is verified
    // in that order, and the program is run last, sealed (empty environment), with its output
    // reported.
    // Catches: a program signed before its libraries, an unordered listing, a check that reads
    // nothing back, a run before the files are verified.
    let dir = runnable("runnable-adhoc", "hello", &LIBS);
    let tools = Codesign::new();
    let run = Program::printing("hello 0.1.2+0123456789ab\n");
    let out = check(&tools, &run, &dir, "hello").expect("a runnable directory");
    let file = |rest: &str| path(&dir, rest);
    let files = [
        file("lib/libAsyncRTRuntimeGlobals.dylib"),
        file("lib/libKGENCompilerRTShared.dylib"),
        file("lib/libMSupportGlobals.dylib"),
        file("hello"),
    ];
    let mut want: Vec<String> = files.iter().map(|f| format!("sign {f}")).collect();
    want.extend(files.iter().map(|f| format!("verify {f}")));
    assert_eq!(*tools.calls.borrow(), want);
    assert_eq!(*run.calls.borrow(), [format!("sealed {}", file("hello"))]);
    assert_eq!(
        out,
        [
            format!("{}: signed ad hoc and verified", files[0]),
            format!("{}: signed ad hoc and verified", files[1]),
            format!("{}: signed ad hoc and verified", files[2]),
            format!(
                "{}: signed ad hoc and verified, and runs with an empty environment: hello 0.1.2+0123456789ab",
                files[3]
            ),
        ]
    );
}

#[test]
fn every_program_of_the_table_is_checked_by_its_own_name() {
    // Proves: each program of the release's table has its directory read as `<dir>/<name>`.
    // Catches: a program name hard-coded to one program.
    for program in MAC_PROGRAMS {
        let dir = runnable("runnable-table", program.name, &LIBS[..1]);
        let tools = Codesign::new();
        let run = Program::printing("x\n");
        check(&tools, &run, &dir, program.name).unwrap_or_else(|e| panic!("{}: {e}", program.name));
        assert_eq!(
            *run.calls.borrow(),
            [format!("sealed {}", path(&dir, program.name))]
        );
    }
}

#[test]
fn a_file_that_fails_the_strict_verification_is_refused_with_codesigns_words_and_nothing_runs() {
    // Proves: every file that fails `codesign --verify` is named by path with the tool's text,
    // all of them in one refusal, and the program is not run.
    // Catches: a verification failure ignored, or only the first reported.
    let dir = runnable("runnable-verify-fails", "hello", &LIBS);
    let mut tools = Codesign::new();
    tools
        .verify
        .insert(LIBS[0].to_owned(), failing("a.dylib: invalid Info.plist\n"));
    tools.verify.insert(
        "hello".to_owned(),
        failing("hello: a sealed resource is missing\n"),
    );
    let run = Program::printing("hello\n");
    assert_eq!(
        refused(check(&tools, &run, &dir, "hello")),
        [
            format!(
                "{}: codesign --verify fails: a.dylib: invalid Info.plist",
                path(&dir, "lib/libAsyncRTRuntimeGlobals.dylib")
            ),
            format!(
                "{}: codesign --verify fails: hello: a sealed resource is missing",
                path(&dir, "hello")
            ),
        ]
    );
    assert!(run.calls.borrow().is_empty());
}

#[test]
fn a_program_that_exits_non_zero_is_refused_with_its_exact_stderr() {
    // Proves: a program that fails `--version` (a dyld refusal, say) is refused with its stderr
    // exactly and its path.
    // Catches: a refusal that hides what the loader said.
    let dir = runnable("runnable-exit", "hello", &LIBS);
    let run = Program::ending(
        false,
        "",
        "dyld[1]: Library not loaded: @rpath/libKGENCompilerRTShared.dylib\n",
    );
    assert_eq!(
        failed(check(&Codesign::new(), &run, &dir, "hello")),
        format!(
            "{} --version fails: dyld[1]: Library not loaded: @rpath/libKGENCompilerRTShared.dylib",
            path(&dir, "hello")
        )
    );
}

#[test]
fn a_refusal_of_codesign_to_sign_stops_the_run_with_its_text() {
    // Proves: when `codesign --sign` fails on a library, its text is the error and nothing after
    // it is signed, verified or run.
    // Catches: a signing failure ignored, leaving the checks to say something less exact.
    let dir = runnable("runnable-sign-fails", "hello", &LIBS);
    let mut tools = Codesign::new();
    tools.sign.insert(
        LIBS[1].to_owned(),
        failing("libKGENCompilerRTShared.dylib: the codesign_allocate helper tool cannot be found or used\n"),
    );
    let run = Program::printing("hello\n");
    assert_eq!(
        failed(check(&tools, &run, &dir, "hello")),
        format!(
            "{}: codesign --sign - fails: libKGENCompilerRTShared.dylib: the codesign_allocate helper tool cannot be found or used",
            path(&dir, "lib/libKGENCompilerRTShared.dylib")
        )
    );
    assert_eq!(
        *tools.calls.borrow(),
        [
            format!("sign {}", path(&dir, "lib/libAsyncRTRuntimeGlobals.dylib")),
            format!("sign {}", path(&dir, "lib/libKGENCompilerRTShared.dylib")),
        ]
    );
    assert!(run.calls.borrow().is_empty());
}

#[test]
fn a_port_error_of_a_tool_or_of_the_program_is_passed_on() {
    // Proves: a tool that cannot start (codesign missing, the program not startable) is the
    // verb's error, not a refusal of the files.
    // Catches: a port error swallowed into a pass.
    let dir = runnable("runnable-port", "hello", &LIBS[..1]);
    let mut tools = Codesign::new();
    tools.sign.insert(
        LIBS[0].to_owned(),
        Err(PortError::new("codesign --force", "no such file")),
    );
    assert_eq!(
        check(&tools, &Program::printing("hello\n"), &dir, "hello"),
        Err(Error::Port(PortError::new(
            "codesign --force",
            "no such file"
        )))
    );
    let mut tools = Codesign::new();
    tools.verify.insert(
        LIBS[0].to_owned(),
        Err(PortError::new("codesign --verify", "gone")),
    );
    assert_eq!(
        check(&tools, &Program::printing("hello\n"), &dir, "hello"),
        Err(Error::Port(PortError::new("codesign --verify", "gone")))
    );
    let unstartable = Program {
        said: Err(PortError::new("hello --version", "not startable")),
        calls: RefCell::new(Vec::new()),
    };
    assert_eq!(
        check(&Codesign::new(), &unstartable, &dir, "hello"),
        Err(Error::Port(PortError::new(
            "hello --version",
            "not startable"
        )))
    );
}

#[test]
fn a_directory_without_lib_or_with_a_file_that_is_not_a_mach_o_is_refused_before_anything_runs() {
    // Proves: a missing or empty lib/, a library or program that is not a Mach-O file, and a
    // subdirectory in lib/ are each named by path, and no tool runs.
    // Catches: a directory of the wrong shape reaching codesign, or a script signed as a library.
    let tools = Codesign::new();
    let run = Program::printing("hello\n");

    let none = scratch("runnable-no-lib");
    std::fs::write(none.join("hello"), MACHO).expect("program");
    let lines = refused(check(&tools, &run, &none, "hello"));
    assert_eq!(lines.len(), 1, "{lines:?}");
    assert!(
        lines[0].starts_with(&format!(
            "{}: cannot be read as a directory: ",
            path(&none, "lib")
        )),
        "{lines:?}"
    );

    let empty = runnable("runnable-empty-lib", "hello", &[]);
    assert_eq!(
        refused(check(&tools, &run, &empty, "hello")),
        [format!("{}: holds no file", path(&empty, "lib"))]
    );

    let mixed = runnable("runnable-mixed", "hello", &LIBS[..1]);
    std::fs::write(mixed.join("lib/notes.txt"), "text\n").expect("a text file");
    std::fs::write(mixed.join("lib/short"), [0xcf, 0xfa]).expect("a short file");
    std::fs::create_dir(mixed.join("lib/sub")).expect("a subdirectory");
    std::fs::write(mixed.join("hello"), "#!/bin/sh\n").expect("a script");
    assert_eq!(
        refused(check(&tools, &run, &mixed, "hello")),
        [
            format!("{}: is not a Mach-O file", path(&mixed, "lib/notes.txt")),
            format!("{}: is not a Mach-O file", path(&mixed, "lib/short")),
            format!("{}: is not a Mach-O file", path(&mixed, "lib/sub")),
            format!("{}: is not a Mach-O file", path(&mixed, "hello")),
        ]
    );

    let missing = runnable("runnable-no-program", "hello", &LIBS[..1]);
    std::fs::remove_file(missing.join("hello")).expect("remove");
    assert_eq!(
        refused(check(&tools, &run, &missing, "hello")),
        [format!("{}: is not a Mach-O file", path(&missing, "hello"))]
    );
    assert!(tools.calls.borrow().is_empty());
    assert!(run.calls.borrow().is_empty());
}

#[test]
fn every_magic_number_of_a_mach_o_file_is_accepted() {
    // Proves: thin 32 and 64 bit files of either byte order, and universal files, are Mach-O.
    // Catches: a universal (fat) library refused.
    let dir = scratch("runnable-magics");
    for (i, magic) in [
        [0xfe, 0xed, 0xfa, 0xce],
        [0xfe, 0xed, 0xfa, 0xcf],
        [0xce, 0xfa, 0xed, 0xfe],
        [0xcf, 0xfa, 0xed, 0xfe],
        [0xca, 0xfe, 0xba, 0xbe],
        [0xca, 0xfe, 0xba, 0xbf],
    ]
    .iter()
    .enumerate()
    {
        let file = dir.join(format!("m{i}"));
        std::fs::write(&file, magic).expect("write");
        assert!(is_macho(&file), "{magic:x?}");
    }
    let other = dir.join("elf");
    std::fs::write(&other, [0x7f, b'E', b'L', b'F']).expect("write");
    assert!(!is_macho(&other));
}

#[test]
fn a_name_outside_the_table_is_refused_before_the_directory_is_read() {
    // Proves: an unknown --program is refused by name, with no tool run and no file read.
    // Catches: a directory of an unlisted program signed and run.
    let tools = Codesign::new();
    let run = Program::printing("");
    assert_eq!(
        failed(check(
            &tools,
            &run,
            Path::new("/nonexistent/dir"),
            "launchd_device"
        )),
        "--program \"launchd_device\" is not a program of the release's table"
    );
    assert!(tools.calls.borrow().is_empty() && run.calls.borrow().is_empty());
}

#[test]
fn the_verb_parses_its_flags_and_takes_no_signature_flag() {
    // Proves: `check-runnable <dir> --program <name>` is the whole argv; a missing directory or
    // program, and a `--signature` flag, are usage errors.
    // Catches: a mode flag (a developer-id or an ad hoc plus runtime path) creeping back in.
    match verb(&["check-runnable", "out/hello", "--program", "hello"]) {
        crate::release::Verb::CheckRunnable { dir, program } => {
            assert_eq!(
                (dir, program.as_str()),
                (PathBuf::from("out/hello"), "hello")
            );
        }
        _ => panic!("another verb"),
    }
    for argv in [
        &[
            "check-runnable",
            "d",
            "--program",
            "hello",
            "--signature",
            "adhoc",
        ][..],
        &["check-runnable", "d"][..],
        &["check-runnable", "--program", "hello"][..],
    ] {
        assert!(crate::release::tests::parse(argv).is_err(), "{argv:?}");
    }
}

#[test]
fn the_codesign_adapter_signs_ad_hoc_without_the_runtime_in_place() {
    // Proves: the adapter's argv is exactly `codesign --force --sign - <file>` (no `--options`)
    // and its answer is stdout then stderr; a codesign that cannot start is a port error with
    // the argv.
    // Catches: --options runtime added to the signing (the test would then prove Apple's rule,
    // not ours), or --force dropped (a linker-signed file kept its signature).
    use crate::release::code_signature::CodesignCli;
    let line = ["codesign", "--force", "--sign", "-", "/x/lib/a.dylib"];
    let cli = CodesignCli::new(FakeExec::default().on(&line, true, "out", "a.dylib: replacing\n"));
    assert_eq!(
        cli.sign_adhoc(Path::new("/x/lib/a.dylib")),
        ok("out\na.dylib: replacing\n")
    );
    let absent = CodesignCli::new(FakeExec::default());
    assert_eq!(
        absent.sign_adhoc(Path::new("/x/lib/a.dylib")),
        Err(PortError::new(
            "codesign --force --sign - /x/lib/a.dylib",
            "not scripted: codesign --force --sign - /x/lib/a.dylib"
        ))
    );
}

#[test]
fn the_version_adapter_runs_the_program_in_its_directory_with_an_empty_environment() {
    // Proves: `version_sealed` starts the absolute program with only `--version`, no
    // environment variable, in the program's own directory, and returns what it printed; a
    // program that cannot start is a port error naming it.
    // Catches: the environment of the CI runner (DYLD_* variables, PATH) reaching a program
    // whose loader refusal the check is meant to see.
    use crate::release::check_binary::VersionOf;
    use crate::release::ports::{Exec, ExecSealed, Ran, Sealed};
    /// A process runner that shares its script, so the test reads what the adapter asked for.
    #[derive(Clone)]
    struct Shared(Rc<FakeExec>);
    impl Exec for Shared {
        fn spawn(&self, program: &str, args: &[String]) -> std::io::Result<Ran> {
            self.0.spawn(program, args)
        }
    }
    impl ExecSealed for Shared {
        fn spawn_sealed(&self, run: &Sealed) -> std::io::Result<Ran> {
            self.0.spawn_sealed(run)
        }
    }
    let exec =
        Rc::new(FakeExec::default().on(&["/x/out/hello", "--version"], false, "o", "dyld: no\n"));
    let of = VersionOf::new(Shared(exec.clone()));
    assert_eq!(
        of.version_sealed(Path::new("/x/out/hello")),
        Ok(Said {
            success: false,
            stdout: "o".to_owned(),
            stderr: "dyld: no\n".to_owned()
        })
    );
    assert_eq!(
        *exec.sealed.borrow(),
        [Sealed {
            program: "/x/out/hello".into(),
            args: vec!["--version".to_owned()],
            env: Vec::new(),
            cwd: "/x/out".into(),
        }]
    );
    let absent = VersionOf::new(FakeExec::default());
    assert_eq!(
        absent.version_sealed(Path::new("/x/out/hello")),
        Err(PortError::new(
            "/x/out/hello --version (empty environment)",
            "not scripted: /x/out/hello --version"
        ))
    );
    // A relative path is made absolute against the current directory before it runs.
    assert!(of.version_sealed(Path::new("hello")).is_err());
    assert!(exec.sealed.borrow()[1].program.is_absolute());
    // A path with no directory (the root) cannot be run in its directory.
    assert_eq!(
        absent.version_sealed(Path::new("/")),
        Err(PortError::new(
            "/ --version (empty environment)",
            "the path has no directory"
        ))
    );
}
