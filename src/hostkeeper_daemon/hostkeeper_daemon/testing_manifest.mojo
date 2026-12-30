# =============================================================================
# testing_manifest.mojo -- the manifest text the daemon's test doubles carry.
# =============================================================================
#
# The port of `manifest` of crates/hostkeeper-daemon/src/testing.rs (lines 556-577) and `manifest_with` of
# crates/hostkeeper-daemon/tests/support/mod.rs (lines 650-654): a manifest for a service at a version that every load rule
# accepts, its hook `bin/hook`, built for the platform the tests run on (`Platform.current()`); and the same with lines added to
# its `[hook]` table. `testing_versions.entry_of` turns the text into an entry.
#
# Deviations from the Rust:
#   * `manifest` is `manifest_text` (the name `manifest` is the function of `target_manifest`).
#   * `manifest_with` takes the lines as a list and writes each on a line of its own, where the Rust takes one string that may
#     hold newlines: a list of one line gives the Rust text for that line; an empty list gives the Rust text for an empty string.
# =============================================================================

from hostkeeper_config import Platform


def manifest_text(service: String, version: String) -> String:
    """A manifest for `service` at `version` that every load rule accepts, its hook `bin/hook`, built for the platform these
    tests run on (the daemon's own, `Platform.current()`)."""
    return (
        'schema = 1\nname = "'
        + service
        + '"\nversion = "'
        + version
        + '"\nplatform = "'
        + Platform.current().as_str()
        + '"\nmin_hostkeeper = "0.1.0"\n\n[hook]\ncommand = ["bin/hook", "update-hook"]\nverify_deadline_secs = 1600\n\n'
        + "[hook.timeout_secs]\nprepare = 600\ncutover = 300\nverify = 1000\nrollback = 600\ncleanup = 1300\n"
    )


def manifest_with(service: String, version: String, hook_lines: List[String]) -> String:
    """`manifest_text` of `service` at `version` with these lines added to its `[hook]` table, each on a line of its own."""
    var added = String()
    for i in range(len(hook_lines)):
        if i > 0:
            added += "\n"
        added += hook_lines[i]
    return manifest_text(service, version).replace("[hook]\n", "[hook]\n" + added + "\n")
