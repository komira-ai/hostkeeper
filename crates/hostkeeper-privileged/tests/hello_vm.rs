//! hello's Linux package installed, updated and rolled back end to end by the real hostkeeper
//! daemon, with the Mojo build of hello (`examples/hello/mojo`, its test build `hello_e2e`), as
//! root in a VM of the build farm whose PID 1 is systemd: the three scenarios of
//! `tests/linux_hello/`, the same checks with the same failure messages as `tests/hello_linux.rs`
//! makes of the Rust build.
//!
//! Where it runs: `//examples/hello/mojo:hello_vm`, a `blackbox_test` that books the VM, puts the
//! package `hello_vm_payload` over its root and runs `hostkeeper-hello-vm-driver /`, which runs
//! these tests from this binary with `--ignored`. The package holds, in [`DIR`], this binary, the
//! driver, the shipped `hostkeeper` program, the Mojo `hello_e2e` and its `lib/` (below `hello/`),
//! and `programs.toml`, which names the daemon and hello for `shared/programs.rs` (no path a
//! build baked into this binary is in the guest). A run anywhere else has none of it: there the
//! tests are ignored, with the reason, and `cargo test` lists them as such.

mod e2e;
mod linux_hello;

use std::path::Path;

use linux_hello::Hello;

/// Where the VM's package puts this binary and what it runs.
const DIR: &str = "/usr/lib/hostkeeper-vm";

/// The Mojo build of hello in the VM's package: the program under test of the role `hello`
/// (`programs.toml` of [`DIR`] names `hello/hello_e2e`) with its `lib/` beside it.
fn mojo_hello() -> Hello {
    let hello = Hello::under_test();
    let lib = hello
        .program
        .parent()
        .map(|dir| dir.join("lib"))
        .unwrap_or_else(|| panic!("{} has no directory", hello.program.display()));
    assert!(
        hello.program.starts_with(Path::new(DIR)),
        "the program under test hello is {}, not the Mojo build of the VM's package in {DIR}",
        hello.program.display()
    );
    Hello {
        program: hello.program,
        lib: Some(lib),
    }
}

/// Proves and catches: [`linux_hello::installs_and_slot_a_serves_the_installed_version`], for the
/// Mojo build.
#[test]
#[ignore = "runs as root in the VM of //examples/hello/mojo:hello_vm, whose driver passes --ignored"]
fn mojo_hello_installs_and_slot_a_serves_the_installed_version() {
    linux_hello::installs_and_slot_a_serves_the_installed_version(&mojo_hello(), "mvin");
}

/// Proves and catches: [`linux_hello::updates_to_the_second_version_on_the_other_slot`], for the
/// Mojo build.
#[test]
#[ignore = "runs as root in the VM of //examples/hello/mojo:hello_vm, whose driver passes --ignored"]
fn mojo_hello_updates_to_the_second_version_on_the_other_slot() {
    linux_hello::updates_to_the_second_version_on_the_other_slot(&mojo_hello(), "mvup");
}

/// Proves and catches: [`linux_hello::update_to_the_failing_build_is_rolled_back`], for the Mojo
/// build.
#[test]
#[ignore = "runs as root in the VM of //examples/hello/mojo:hello_vm, whose driver passes --ignored"]
fn mojo_hello_update_to_the_failing_build_is_rolled_back() {
    linux_hello::update_to_the_failing_build_is_rolled_back(&mojo_hello(), "mvrb");
}
