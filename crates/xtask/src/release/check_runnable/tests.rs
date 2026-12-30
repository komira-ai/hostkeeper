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

/// What `--display --verbose=2` prints of a file signed ad hoc with the hardened runtime.
const ADHOC_DISPLAY: &str = "\
Identifier=hello
Format=Mach-O thin (arm64)
CodeDirectory v=20400 size=800 flags=0x10002(adhoc,runtime) hashes=20+2 location=embedded
Signature=adhoc
TeamIdentifier=not set
";

/// What it prints of a dylib signed by the release.
const RELEASE_DYLIB: &str = "\
Identifier=libMSupportGlobals
Format=Mach-O thin (arm64)
CodeDirectory v=20500 size=1234 flags=0x10000(runtime) hashes=30+2 location=embedded
Signature size=9012
Authority=Developer ID Application: Komira AI, Inc. (U7RTX4XD3X)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
Timestamp=Nov 21, 2026 at 10:00:00
TeamIdentifier=U7RTX4XD3X
";

/// A `codesign` whose answers are scripted by file name, recording `<verb> <path>` calls. A file
/// with no scripted answer is signed as `signature` says: ad hoc with the runtime, or by the
/// release (the program's identifier read from its name).
struct Codesign {
    signature: Signature,
    sign: HashMap<String, Result<Codesigned, PortError>>,
    verify: HashMap<String, Result<Codesigned, PortError>>,
    display: HashMap<String, String>,
    calls: RefCell<Vec<String>>,
}

impl Codesign {
    fn new(signature: Signature) -> Codesign {
        Codesign {
            signature,
            sign: HashMap::new(),
            verify: HashMap::new(),
            display: HashMap::new(),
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
        let name = self.record("display", binary);
        if let Some(text) = self.display.get(&name) {
            return ok(text);
        }
        match (self.signature, MacProgram::named(&name)) {
            (Signature::Adhoc, _) => ok(ADHOC_DISPLAY),
            (Signature::DeveloperId, None) => ok(RELEASE_DYLIB),
            (Signature::DeveloperId, Some(p)) => ok(&RELEASE_DYLIB.replace(
                "Identifier=libMSupportGlobals",
                &format!("Identifier={}", p.identifier),
            )),
        }
    }

    fn requirements(&self, binary: &Path) -> Result<Codesigned, PortError> {
        let name = self.record("requirements", binary);
        let program = MacProgram::named(&name).expect("a program");
        ok(&format!("designated => {}\n", program.requirement()))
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
fn an_adhoc_run_signs_every_library_in_name_order_then_the_program_and_reads_them_back() {
    // Proves: the libraries are signed (sorted by name) before the program, since the program's
    // signature seals nothing of them but a Mac signs inside out, then each file is verified and
    // displayed in that order, and the program is run last, with its sealed `--version`.
    // Catches: a program signed before its libraries, an unordered listing, a check that reads
    // nothing back.
    let dir = runnable("runnable-adhoc", "hello", &LIBS);
    let tools = Codesign::new(Signature::Adhoc);
    let run = Program::printing("hello 0.1.2+0123456789ab\n");
    let out = check(&tools, &run, &dir, "hello", Signature::Adhoc).expect("a runnable directory");
    let file = |rest: &str| path(&dir, rest);
    let files = [
        file("lib/libAsyncRTRuntimeGlobals.dylib"),
        file("lib/libKGENCompilerRTShared.dylib"),
        file("lib/libMSupportGlobals.dylib"),
        file("hello"),
    ];
    let mut want: Vec<String> = files.iter().map(|f| format!("sign {f}")).collect();
    for f in &files {
        want.push(format!("verify {f}"));
        want.push(format!("display {f}"));
    }
    assert_eq!(*tools.calls.borrow(), want);
    assert_eq!(*run.calls.borrow(), [format!("sealed {}", file("hello"))]);
    assert_eq!(
        out,
        [
            format!("{}: signed ad hoc, with the hardened runtime", files[0]),
            format!("{}: signed ad hoc, with the hardened runtime", files[1]),
            format!("{}: signed ad hoc, with the hardened runtime", files[2]),
            format!(
                "{}: signed ad hoc, with the hardened runtime, and runs: hello 0.1.2+0123456789ab",
                files[3]
            ),
        ]
    );
}

#[test]
fn a_developer_id_run_signs_nothing_and_holds_the_program_to_the_release_signature() {
    // Proves: with the release's signature the verb only reads: nothing is signed, each
    // library is read for the runtime and the team, and the program through check-code-signature
    // (its requirements are read too).
    // Catches: a developer-id check that re-signs the files it is checking, or reads the program
    // as it reads a library.
    for program in MAC_PROGRAMS {
        let dir = runnable("runnable-dev-id", program.name, &LIBS[..1]);
        let tools = Codesign::new(Signature::DeveloperId);
        let run = Program::printing(&format!("{} 0.1.2\n", program.name));
        let out = check(&tools, &run, &dir, program.name, Signature::DeveloperId)
            .unwrap_or_else(|e| panic!("{}: {e}", program.name));
        let lib = path(&dir, "lib/libAsyncRTRuntimeGlobals.dylib");
        let exe = path(&dir, program.name);
        assert_eq!(
            *tools.calls.borrow(),
            [
                format!("verify {lib}"),
                format!("display {lib}"),
                format!("verify {exe}"),
                format!("display {exe}"),
                format!("requirements {exe}"),
            ]
        );
        assert_eq!(
            out,
            [
                format!("{lib}: signed by the release, with the hardened runtime"),
                format!(
                    "{exe}: signed by the release, with the hardened runtime, and runs: {} 0.1.2",
                    program.name
                ),
            ]
        );
    }
}

#[test]
fn a_library_signed_by_another_team_is_refused_and_the_program_is_not_run() {
    // Proves: a dylib of another team (which the hardened runtime's library validation would
    // refuse to load) is named by its path and team, beside the programs' own problems, and the
    // program is not started.
    // Catches: a check that reads only the program's signature.
    let dir = runnable("runnable-other-team", "hello", &LIBS);
    let mut tools = Codesign::new(Signature::DeveloperId);
    tools.display.insert(
        "libKGENCompilerRTShared.dylib".to_owned(),
        RELEASE_DYLIB.replace("U7RTX4XD3X", "ABCDE12345"),
    );
    let run = Program::printing("hello\n");
    let lines = refused(check(&tools, &run, &dir, "hello", Signature::DeveloperId));
    assert_eq!(
        lines,
        [format!(
            "{}: the team is [\"ABCDE12345\"], not \"U7RTX4XD3X\"",
            path(&dir, "lib/libKGENCompilerRTShared.dylib")
        )]
    );
    assert!(run.calls.borrow().is_empty());
}

#[test]
fn an_adhoc_library_beside_a_developer_id_run_is_refused_as_adhoc_and_teamless() {
    // Proves: a library the signing run missed (still ad hoc) is refused by both its signature
    // kind and its missing team.
    // Catches: an ad hoc dylib accepted because it carries the runtime flag.
    let dir = runnable("runnable-adhoc-lib", "hk", &LIBS[..1]);
    let mut tools = Codesign::new(Signature::DeveloperId);
    tools
        .display
        .insert(LIBS[0].to_owned(), ADHOC_DISPLAY.to_owned());
    let lines = refused(check(
        &tools,
        &Program::printing("hk\n"),
        &dir,
        "hk",
        Signature::DeveloperId,
    ));
    let lib = path(&dir, "lib/libAsyncRTRuntimeGlobals.dylib");
    assert_eq!(
        lines,
        [
            format!("{lib}: the signature is ad hoc, not a Developer ID signature"),
            format!("{lib}: the team is [\"not set\"], not \"U7RTX4XD3X\""),
        ]
    );
}

#[test]
fn a_file_without_the_runtime_flag_is_refused_by_its_path() {
    // Proves: a library or the program whose CodeDirectory flags lack `runtime` is named, in an
    // ad hoc run (what `codesign --options runtime` should have set).
    // Catches: a sign step that drops --options runtime going unseen.
    let dir = runnable("runnable-no-runtime", "hello", &LIBS[..2]);
    let mut tools = Codesign::new(Signature::Adhoc);
    let plain = ADHOC_DISPLAY.replace("(adhoc,runtime)", "(adhoc)");
    tools.display.insert(LIBS[1].to_owned(), plain.clone());
    tools.display.insert("hello".to_owned(), plain);
    let lines = refused(check(
        &tools,
        &Program::printing("hello\n"),
        &dir,
        "hello",
        Signature::Adhoc,
    ));
    let why = "the hardened runtime is not on (no runtime flag in the CodeDirectory flags)";
    assert_eq!(
        lines,
        [
            format!("{}: {why}", path(&dir, "lib/libKGENCompilerRTShared.dylib")),
            format!("{}: {why}", path(&dir, "hello")),
        ]
    );
}

#[test]
fn a_file_that_fails_the_strict_verification_or_lacks_the_runtime_is_refused_with_codesigns_words()
{
    // Proves: codesign's own text of a failed --verify or --display is in the refusal.
    // Catches: a refusal that hides what codesign said.
    let dir = runnable("runnable-verify", "hello", &LIBS[..2]);
    let mut tools = Codesign::new(Signature::Adhoc);
    tools.verify.insert(
        LIBS[0].to_owned(),
        failing("a.dylib: invalid signature (code or signature have been modified)\n"),
    );
    tools.display.insert(LIBS[1].to_owned(), String::new());
    let lines = refused(check(
        &tools,
        &Program::printing("hello\n"),
        &dir,
        "hello",
        Signature::Adhoc,
    ));
    assert_eq!(
        lines,
        [
            format!(
                "{}: codesign --verify fails: a.dylib: invalid signature (code or signature have been modified)",
                path(&dir, "lib/libAsyncRTRuntimeGlobals.dylib")
            ),
            format!(
                "{}: the hardened runtime is not on (no runtime flag in the CodeDirectory flags)",
                path(&dir, "lib/libKGENCompilerRTShared.dylib")
            ),
        ]
    );
}

#[test]
fn a_display_that_fails_is_refused_with_codesigns_words() {
    // Proves: a failed `codesign --display` is named with its text.
    // Catches: a failed display read as an empty signature.
    struct NoDisplay(Codesign);
    impl CodeSign for NoDisplay {
        fn verify(&self, binary: &Path) -> Result<Codesigned, PortError> {
            self.0.verify(binary)
        }
        fn display(&self, _binary: &Path) -> Result<Codesigned, PortError> {
            failing("code object is not signed at all\n")
        }
        fn requirements(&self, binary: &Path) -> Result<Codesigned, PortError> {
            self.0.requirements(binary)
        }
        fn sign_adhoc(&self, file: &Path) -> Result<Codesigned, PortError> {
            self.0.sign_adhoc(file)
        }
    }
    let dir = runnable("runnable-display", "hello", &LIBS[..1]);
    let lines = refused(check(
        &NoDisplay(Codesign::new(Signature::Adhoc)),
        &Program::printing("hello\n"),
        &dir,
        "hello",
        Signature::Adhoc,
    ));
    let why = "codesign --display fails: code object is not signed at all";
    assert_eq!(
        lines,
        [
            format!(
                "{}: {why}",
                path(&dir, "lib/libAsyncRTRuntimeGlobals.dylib")
            ),
            format!("{}: {why}", path(&dir, "hello")),
        ]
    );
}

#[test]
fn a_program_not_signed_as_the_release_signs_it_is_refused_by_check_code_signature() {
    // Proves: in a developer-id run the program's problems are those of check-code-signature (an
    // ad hoc program is named as ad hoc), listed after the libraries'.
    // Catches: a developer-id run that accepts a program the release's own check refuses.
    let dir = runnable("runnable-prog", "hello", &LIBS[..1]);
    let mut tools = Codesign::new(Signature::DeveloperId);
    tools
        .display
        .insert("hello".to_owned(), ADHOC_DISPLAY.to_owned());
    let lines = refused(check(
        &tools,
        &Program::printing("hello\n"),
        &dir,
        "hello",
        Signature::DeveloperId,
    ));
    let exe = path(&dir, "hello");
    assert_eq!(
        lines[0],
        format!("{exe}: the signature is ad hoc, not a Developer ID signature")
    );
    assert_eq!(lines.len(), 5, "{lines:?}");
    assert!(lines.iter().all(|l| l.starts_with(&format!("{exe}: "))));
}

#[test]
fn a_program_that_exits_non_zero_is_refused_with_its_exact_stderr() {
    // Proves: a program the loader refuses to start (a dyld library-validation refusal, here)
    // is reported with its own stderr, trimmed of the trailing line break only.
    // Catches: a refusal that says only "failed", hiding the loader's reason.
    let dir = runnable("runnable-dyld", "hello", &LIBS);
    let dyld = "dyld[4242]: Library not loaded: @rpath/libMSupportGlobals.dylib\n  Referenced from: <ABC> /x/hello\n  Reason: tried: '/x/lib/libMSupportGlobals.dylib' (code signature in <DEF> '/x/lib/libMSupportGlobals.dylib' not valid for use in process: mapping process and mapped file (non-platform) have different Team IDs)\n";
    let run = Program::ending(false, "", dyld);
    let text = failed(check(
        &Codesign::new(Signature::Adhoc),
        &run,
        &dir,
        "hello",
        Signature::Adhoc,
    ));
    assert_eq!(
        text,
        format!(
            "{} --version fails: {}",
            path(&dir, "hello"),
            dyld.trim_end()
        )
    );
}

#[test]
fn a_version_that_does_not_name_the_program_is_refused_with_what_it_printed() {
    // Proves: a program that exits 0 but prints another program's name (or nothing) is refused.
    // Catches: a program that starts and exits 0 for any reason passing as itself.
    let dir = runnable("runnable-name", "hostkeeper-bootstrap", &LIBS[..1]);
    let text = failed(check(
        &Codesign::new(Signature::Adhoc),
        &Program::printing("hk 0.1.2\n"),
        &dir,
        "hostkeeper-bootstrap",
        Signature::Adhoc,
    ));
    assert_eq!(
        text,
        format!(
            "{} --version printed \"hk 0.1.2\\n\", which does not name \"hostkeeper-bootstrap\"",
            path(&dir, "hostkeeper-bootstrap")
        )
    );
}

#[test]
fn a_refusal_of_codesign_to_sign_stops_the_run_with_its_text() {
    // Proves: when `codesign --sign` fails on a library, its text is the error and nothing after
    // it is signed or run.
    // Catches: a signing failure ignored, leaving the checks to say something less exact.
    let dir = runnable("runnable-sign-fails", "hello", &LIBS);
    let mut tools = Codesign::new(Signature::Adhoc);
    tools.sign.insert(
        LIBS[1].to_owned(),
        failing("libKGENCompilerRTShared.dylib: the codesign_allocate helper tool cannot be found or used\n"),
    );
    let run = Program::printing("hello\n");
    let text = failed(check(&tools, &run, &dir, "hello", Signature::Adhoc));
    assert_eq!(
        text,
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
    let mut tools = Codesign::new(Signature::Adhoc);
    tools.sign.insert(
        LIBS[0].to_owned(),
        Err(PortError::new("codesign --force", "no such file")),
    );
    assert_eq!(
        check(
            &tools,
            &Program::printing("hello\n"),
            &dir,
            "hello",
            Signature::Adhoc
        ),
        Err(Error::Port(PortError::new(
            "codesign --force",
            "no such file"
        )))
    );
    let mut tools = Codesign::new(Signature::Adhoc);
    tools.verify.insert(
        LIBS[0].to_owned(),
        Err(PortError::new("codesign --verify", "gone")),
    );
    assert_eq!(
        check(
            &tools,
            &Program::printing("hello\n"),
            &dir,
            "hello",
            Signature::Adhoc
        ),
        Err(Error::Port(PortError::new("codesign --verify", "gone")))
    );
    let unstartable = Program {
        said: Err(PortError::new("hello --version", "not startable")),
        calls: RefCell::new(Vec::new()),
    };
    assert_eq!(
        check(
            &Codesign::new(Signature::Adhoc),
            &unstartable,
            &dir,
            "hello",
            Signature::Adhoc
        ),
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
    let tools = Codesign::new(Signature::Adhoc);
    let run = Program::printing("hello\n");

    let none = scratch("runnable-no-lib");
    std::fs::write(none.join("hello"), MACHO).expect("program");
    let lines = refused(check(&tools, &run, &none, "hello", Signature::Adhoc));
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
        refused(check(&tools, &run, &empty, "hello", Signature::Adhoc)),
        [format!("{}: holds no file", path(&empty, "lib"))]
    );

    let mixed = runnable("runnable-mixed", "hello", &LIBS[..1]);
    std::fs::write(mixed.join("lib/notes.txt"), "text\n").expect("a text file");
    std::fs::write(mixed.join("lib/short"), [0xcf, 0xfa]).expect("a short file");
    std::fs::create_dir(mixed.join("lib/sub")).expect("a subdirectory");
    std::fs::write(mixed.join("hello"), "#!/bin/sh\n").expect("a script");
    assert_eq!(
        refused(check(&tools, &run, &mixed, "hello", Signature::Adhoc)),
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
        refused(check(&tools, &run, &missing, "hello", Signature::Adhoc)),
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
    let tools = Codesign::new(Signature::Adhoc);
    let run = Program::printing("");
    assert_eq!(
        failed(check(
            &tools,
            &run,
            Path::new("/nonexistent/dir"),
            "launchd_device",
            Signature::Adhoc
        )),
        "--program \"launchd_device\" is not a program of the release's table"
    );
    assert!(tools.calls.borrow().is_empty() && run.calls.borrow().is_empty());
}

#[test]
fn the_verb_parses_its_flags_and_a_signature_outside_the_two_is_refused() {
    // Proves: `check-runnable <dir> --program <name> --signature adhoc|developer-id` is the
    // argv, and any other signature is a usage error.
    // Catches: a flag renamed or a third signature accepted.
    for (word, want) in [
        ("adhoc", Signature::Adhoc),
        ("developer-id", Signature::DeveloperId),
    ] {
        match verb(&[
            "check-runnable",
            "out/hello",
            "--program",
            "hello",
            "--signature",
            word,
        ]) {
            crate::release::Verb::CheckRunnable {
                dir,
                program,
                signature,
            } => {
                assert_eq!(
                    (dir, program.as_str(), signature),
                    (PathBuf::from("out/hello"), "hello", want)
                );
            }
            _ => panic!("another verb"),
        }
    }
    for argv in [
        &[
            "check-runnable",
            "d",
            "--program",
            "hello",
            "--signature",
            "none",
        ][..],
        &["check-runnable", "d", "--program", "hello"][..],
        &[
            "check-runnable",
            "--program",
            "hello",
            "--signature",
            "adhoc",
        ][..],
    ] {
        assert!(crate::release::tests::parse(argv).is_err(), "{argv:?}");
    }
}

#[test]
fn the_codesign_adapter_signs_ad_hoc_with_the_runtime_in_place() {
    // Proves: the adapter's argv is `codesign --force --sign - --options runtime <file>` and its
    // answer is stdout then stderr; a codesign that cannot start is a port error with the argv.
    // Catches: --options runtime dropped from the signing (the program then fails the runtime
    // check), or --force dropped (a linker-signed file kept its signature).
    use crate::release::code_signature::CodesignCli;
    let line = [
        "codesign",
        "--force",
        "--sign",
        "-",
        "--options",
        "runtime",
        "/x/lib/a.dylib",
    ];
    let cli = CodesignCli::new(FakeExec::default().on(&line, true, "out", "a.dylib: replacing\n"));
    assert_eq!(
        cli.sign_adhoc(Path::new("/x/lib/a.dylib")),
        ok("out\na.dylib: replacing\n")
    );
    let absent = CodesignCli::new(FakeExec::default());
    assert_eq!(
        absent.sign_adhoc(Path::new("/x/lib/a.dylib")),
        Err(PortError::new(
            "codesign --force --sign - --options runtime /x/lib/a.dylib",
            "not scripted: codesign --force --sign - --options runtime /x/lib/a.dylib"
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
