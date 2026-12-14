# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("@buildrules//rules/docs:defs.bzl", "doc_examples", "docs_site")
load("//:buildrules.bzl", "cargo_workspace")
load("//:cargo_tests.bzl", "cargo_tests")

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
    "docs/examples",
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

# The documentation site (buildrules' rules/docs/README.md, "docs_site"): README.md, the Markdown files beside it and every page under
# docs/, the pages docs/docs.toml lists or excludes, and the checks of each. docs/ has no BUCK file of its own, so README.md and the pages
# under docs/ are files of this package, the package of the call; docs/tests is a package of its own and none of its pages is given. `:docs`
# is the site, written into buck-out only once every check passed (farm.yml builds it, with check-dist on it and its publish bundle, which
# no build runs). The tool `hk` is the operator's command line of this commit, on the PATH of every block; README.md runs `hk --help`.
# Blocks of sh run under the pinned busybox. The example files under docs/examples/ (docs.toml's `[examples] roots`), which the pages
# link to, are each read by the parser of the program that takes it (`:config_examples`). Every action runs on the farm's linux x86_64
# workers.
docs_site(
    name = "docs",
    manifest = "docs/docs.toml",
    tools = {"hk": "//crates/hostkeeper-hk:hk"},
    interpreters = {"sh": "buildrules//rules/pins:busybox"},
    pages = [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "MIGRATION.md",
        "README.md",
        "SECURITY.md",
    ] + glob(["docs/**/*.md"]),
    examples = [":config_examples"],
    example_roots = ["docs/examples"],
    visibility = ["PUBLIC"],
)

# The example files of the documentation, each read by the reader of the program that takes it: the daemon config by the daemon's, the
# operator keys and host prerequisites files by the coordinator's (crates/hostkeeper-doc-examples, which says which reads which).
doc_examples(
    name = "config_examples",
    srcs = [
        "docs/examples/host-prerequisites.toml",
        "docs/examples/hostkeeper.toml",
        "docs/examples/operator-keys.toml",
    ],
    run = "//crates/hostkeeper-doc-examples:checker",
    args = [
        "docs/examples/host-prerequisites.toml",
        "docs/examples/hostkeeper.toml",
        "docs/examples/operator-keys.toml",
    ],
)

# The black-box suites a release waits for (blackbox.yml tests this on the farm after every push to main, `buck2 test //:blackbox`;
# `release plan` releases no commit without a successful run of it): every test of `hostkeeper-contract`, the coordinator's wire
# (tests/coordinator_wire) and the daemon's heartbeat (tests/daemon_heartbeat), each the real component through its external interface
# beside stand-ins for the others; and the Mojo hello installed, updated and rolled back by the real daemon in a VM of the farm
# (examples/hello/mojo/BUCK, `hello_vm`). The VM test books its VM by `[buildrules_re] vm_properties`; while that is unset it is
# incompatible, and so is this suite, which then fails by name instead of passing without it.
# `:blackbox_contract`, after it, is the contract suites alone, without the VM test: what blackbox.yml tests in farm-down mode (the
# repository variable RELEASE_FARM_DOWN), on a GitHub-hosted runner with local execution, where no VM can be booked; the run's summary
# says the VM test did not run.
#
# Not here yet, each waiting on a runner capability that does not exist: the daemon's service-manager contract
# (crates/hostkeeper-privileged/BUCK says what its four cases wait on), and any Mac leg (a farm Mac action has no loopback network and
# is not root, and launchd's system domain needs root). Each joins this target once it can run on the farm.
test_suite(
    name = "blackbox",
    tests = cargo_tests("hostkeeper-contract") + [
        "//examples/hello/mojo:hello_vm",
    ],
    visibility = ["PUBLIC"],
)

test_suite(
    name = "blackbox_contract",
    tests = cargo_tests("hostkeeper-contract"),
    visibility = ["PUBLIC"],
)

# The Mojo packages of src/ and the Mojo hello of examples/hello/mojo with its program
# (docs/design/mojo-hostkeeper.md, section 2.3), which the farm lane builds beside
# `:ci` (.github/workflows/farm.yml). Building a package runs its tests and its README's examples first,
# and the package exists only when they all pass. One line per package, sorted.
filegroup(
    name = "mojo",
    srcs = [
        "//examples/hello/mojo:hello",
        "//examples/hello/mojo:hello_lib",
        "//src/hostkeeper_wire:hostkeeper_wire",
    ],
)
