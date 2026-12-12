# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("//:buildrules.bzl", "cargo_workspace")

cargo_workspace(path = ".")

# The files of the repository outside the crates that a crate's code or tests read: an `include_str!`
# or `#[path]` at compile time, or a file a test opens. A Buck2 action sees only its declared inputs,
# so each member that reads one names it in `extra_srcs` (its BUCK file). Each is exported by
# reference: the file stays at its path in the repository, so the relative path the code uses
# (`../../packaging/linux/...`) resolves in the action as in a checkout.
_READ_BY_CRATES = [
    ".github/workflows/release.yml",
    "MIGRATION.md",
    "README.md",
    "docs/conformance.md",
    "docs/deploy/coordinator",
    "docs/deploy/verify-a-release.md",
    "docs/design/models/coordinator-multi-instance.md",
    "docs/gateway.md",
    "docs/macos.md",
    "docs/operations/console.md",
    "docs/operations/network-install.md",
    "docs/operator-cli.md",
    "docs/report/results/README.md",
    "packaging/container/Dockerfile",
    "packaging/coordinator/serve.toml.template",
    "packaging/linux",
    "packaging/macos-bootstrap",
    "packaging/netboot/pins.toml",
    "packaging/pxe/deb/pxe.service",
    "ui",
]

[
    export_file(
        name = path,
        src = path,
        mode = "reference",
        visibility = ["PUBLIC"],
    )
    for path in _READ_BY_CRATES
]

# The black-box suites a release waits for (blackbox.yml builds this on the farm after every push
# to main; `release plan` releases no commit without a successful run of it). Building it runs, as
# build actions, every test target of `hostkeeper-contract`: the coordinator's wire
# (tests/coordinator_wire) and the daemon's heartbeat (tests/daemon_heartbeat), each the real
# component through its external interface beside stand-ins for the others.
#
# Not here yet, each waiting on a runner capability that does not exist: the daemon's
# service-manager contract (crates/hostkeeper-privileged/BUCK says what its four cases wait on: a
# Linux VM job), and any Mac leg (a farm Mac action has no loopback network and is not root, and
# launchd's system domain needs root). Each joins this target once it can run on the farm.
alias(
    name = "blackbox",
    actual = "//crates/hostkeeper-contract:test",
    visibility = ["PUBLIC"],
)

# The Mojo packages of src/ (docs/design/mojo-hostkeeper.md, section 2.3), which the farm lane builds beside
# `:ci` (.github/workflows/farm.yml). Building a package runs its tests and its README's examples first,
# and the package exists only when they all pass. One line per package, sorted.
filegroup(
    name = "mojo",
    srcs = [
        "//src/hostkeeper_proto:hostkeeper_proto",
        "//src/hostkeeper_wire:hostkeeper_wire",
    ],
)
