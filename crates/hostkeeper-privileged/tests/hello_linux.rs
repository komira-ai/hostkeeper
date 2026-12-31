#![cfg(feature = "privileged")]
//! hello's Linux package installed, updated and rolled back end to end, as root, under the real
//! systemd of the host, with the Rust build of hello: the program under test of the role `hello`
//! (`shared/programs.rs`, by default the test build `hello-e2e`). The rig, the scenarios and what
//! each proves are `tests/linux_hello/`, which `tests/hello_vm.rs` runs with the Mojo build too.
//!
//! The tests of this file run one at a time (`--test-threads=1` in privileged.yml).

mod e2e;
mod linux_hello;

use linux_hello::Hello;

/// Proves and catches: [`linux_hello::installs_and_slot_a_serves_the_installed_version`].
#[test]
fn hello_installs_and_slot_a_serves_the_installed_version() {
    linux_hello::installs_and_slot_a_serves_the_installed_version(&Hello::under_test(), "hlin");
}

/// Proves and catches: [`linux_hello::updates_to_the_second_version_on_the_other_slot`].
#[test]
fn hello_updates_to_the_second_version_on_the_other_slot() {
    linux_hello::updates_to_the_second_version_on_the_other_slot(&Hello::under_test(), "hlup");
}

/// Proves and catches: [`linux_hello::update_to_the_failing_build_is_rolled_back`].
#[test]
fn hello_update_to_the_failing_build_is_rolled_back() {
    linux_hello::update_to_the_failing_build_is_rolled_back(&Hello::under_test(), "hlrb");
}
