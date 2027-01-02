# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("@buildrules//rules/blackbox:defs.bzl", "vm_booking_configured")
load("@buildrules//rules/docs:defs.bzl", "doc_examples", "docs_site")
load("//:buildrules.bzl", "cargo_workspace")
load("//:cargo_tests.bzl", "cargo_tests")
load("//crates/hostkeeper-proto:program.bzl", "program")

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
    "docs/docs.toml",
    "docs/examples",
    "docs/gateway.md",
    "docs/macos.md",
    "docs/operations/console.md",
    "docs/operations/network-install.md",
    "docs/operator-cli.md",
    "docs/reference",
    "docs/report/results/README.md",
    "packaging/container/Dockerfile",
    "packaging/container/mojo/Dockerfile",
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
# link to, are each read by the parser of the program that takes it (`:config_examples`), and the `hk` examples the skill links are run
# (`:skill_examples`). The reference: `:docs_api` writes the pages of the operator API, hostkeeper.operator.v1, from its descriptor set
# (docs.toml's `[api] protos`, which the manifest check reads from hostkeeper-proto's proto/), every element with its comment or named by
# docs/api-undocumented.txt, a list written by hand that may only shrink, each method page naming its command (`hk <service> <method>`);
# `:docs_cli` writes the command reference of `hk` from its help; render puts them under /reference/api/ and /reference/cli/. The skill,
# docs/skill.md (docs.toml's `[skill]`), is assembled by `:docs_skill` with that command reference and served under /skills/.
# `:reference_pages` holds the API pages to the protos and to a page written by hand. Every action runs on the farm's linux x86_64 workers.
#
# docs.toml's `[api.mcp]` makes `:docs_mcp`, the site's MCP server (docs/mcp.md): `docs-mcp`, a copy of buildrules' protomcp, and
# `docs-mcp.catalog.json` beside it, the tools `protodoc catalog` makes from the same descriptor set of `[api] protos` (`descriptors`, the
# operator API's; the protos themselves, `protos`, are read by `:docs_manifest`). `:hk_mcp` is that program with its catalog beside it, the
# tool `hk-mcp` of docs/mcp.md's blocks; `:mcp_examples` runs the end-to-end test of it, a build action `:docs` waits for.
docs_site(
    name = "docs",
    manifest = "docs/docs.toml",
    tools = {
        "hk": "//crates/hostkeeper-hk:hk",
        "hk-mcp": ":hk_mcp",
        "hk-mcp.catalog.json": ":hk_mcp_catalog",
    },
    interpreters = {"sh": "buildrules//rules/pins:busybox"},
    pages = [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "MIGRATION.md",
        "README.md",
        "SECURITY.md",
    ] + glob(["docs/**/*.md"]),
    examples = [
        ":config_examples",
        ":mcp_examples",
        ":reference_pages",
        ":skill_examples",
    ],
    example_roots = ["docs/examples"],
    protos = ["//crates/hostkeeper-proto:proto"],
    descriptors = "//crates/hostkeeper-proto:operator_api",
    allow_undocumented = "docs/api-undocumented.txt",
    api_cli_style = "hk",
    cli = "hk",
    skill = True,
    visibility = ["PUBLIC"],
)

# The MCP server `:docs_mcp` makes as a program: `docs-mcp`, with `docs-mcp.catalog.json` beside it in every action that runs it
# (protomcp started with no --catalog reads `<its own path>.catalog.json`).
program(
    name = "hk_mcp",
    bin = ":docs_mcp",
    exe = "docs-mcp",
)

# The catalog of `:docs_mcp` as a target of its own: the tool `hk-mcp.catalog.json` of docs/mcp.md's blocks, which the block names
# with `--catalog`, and the `--catalog` of `:mcp_examples`. Each action that reads the catalog has it as a declared input by its own
# path, not a file found beside the server's path (which, on the farm, the actions that ran the server did not have: FileNotFound).
program(
    name = "hk_mcp_catalog",
    bin = ":docs_mcp",
    exe = "docs-mcp.catalog.json",
)

# The end-to-end test of the MCP server (crates/hostkeeper-contract/tests/bin/mcp.rs): it starts the server the way the `.mcp.json`
# example names it (`hk-mcp serve --call hk`), with `hk-mcp` this server and `hk` the operator's command line of this commit, over a
# stand-in gateway of its own on loopback, and runs its cases and the protocol sessions; the instructions page is what the catalog
# must carry. A build action on the farm's linux x86_64 workers, which `:docs` waits for.
doc_examples(
    name = "mcp_examples",
    srcs = [
        "docs/examples/mcp.json",
        "docs/mcp-instructions.md",
    ],
    run = ":mcp_contract",
    args = [
        "check",
        "--mcp-json",
        "docs/examples/mcp.json",
        "--instructions",
        "docs/mcp-instructions.md",
        "--catalog",
        "$(location :hk_mcp_catalog)",
        "--program",
        "hk-mcp=$(exe :hk_mcp)",
        "--program",
        "hk=$(exe //crates/hostkeeper-hk:hk)",
    ],
)

# The program of that test, one of the binaries of crates/hostkeeper-contract.
program(
    name = "mcp_contract",
    bin = "//crates/hostkeeper-contract:bin",
    exe = "hostkeeper-contract-mcp",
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

# The `hk` examples the skill links (docs/skill.md), each one command: run in process against a fake gateway, the request `hk` sends
# held to the `.hk.expected` beside it, written by hand (crates/hostkeeper-doc-examples, its module hk_example).
doc_examples(
    name = "skill_examples",
    srcs = [
        "docs/examples/host-groups-move.hk",
        "docs/examples/host-groups-move.hk.expected",
        "docs/examples/releases-converge.hk",
        "docs/examples/releases-converge.hk.expected",
    ],
    run = "//crates/hostkeeper-doc-examples:checker",
    args = [
        "docs/examples/host-groups-move.hk",
        "docs/examples/releases-converge.hk",
    ],
)

# The pages of the operator API that `:docs_api` wrote, held to the protos and to a page written by hand (crates/hostkeeper-doc-examples,
# its module reference): every method of hostkeeper.operator.v1 has its page or a reason in docs.toml's `[api.excluded]`; no page is of
# another package's service; and the page of Releases/Converge is, byte for byte, docs/reference/releases_converge.md.golden, the page
# buildrules' protodoc holds itself to.
doc_examples(
    name = "reference_pages",
    srcs = [
        "docs/docs.toml",
        "docs/reference/releases_converge.md.golden",
    ],
    run = "//crates/hostkeeper-doc-examples:reference",
    args = [
        "--docs",
        "docs/docs.toml",
        "--api",
        "$(location :docs_api)",
        "--golden",
        "Releases/Converge.md=docs/reference/releases_converge.md.golden",
    ],
)

# The black-box suites a release waits for (blackbox.yml tests this on the farm after every push to main, `buck2 test //:blackbox`;
# `release plan` releases no commit without a successful run of it): every test of `hostkeeper-contract`, the coordinator's wire
# (tests/coordinator_wire) and the daemon's heartbeat (tests/daemon_heartbeat), each the real component through its external interface
# beside stand-ins for the others; and, where the farm books VMs, the VM tests, BLACKBOX_VM_TESTS: the Mojo hello installed, updated and
# rolled back by the real daemon in a VM of the farm (examples/hello/mojo/BUCK, `hello_vm`). A VM test books its VM by
# `[buildrules_re] vm_properties`, which blackbox.yml gives buck2 from the organisation's variable FARM_VM_PROPERTIES (`-c`; farm-connect
# has no input for a VM). While that is empty the VM test is incompatible, and buildrules' `vm_booking_configured()` is false, so the
# suite leaves it out and runs the contract suites alone rather than failing every push run: a release then waits for those alone.
# `:blackbox_contract`, after it, is the contract suites alone, without the VM tests: what blackbox.yml tests in farm-down mode (the
# repository variable RELEASE_FARM_DOWN), on a GitHub-hosted runner with local execution, where no VM can be booked; the run's summary
# says the VM test did not run.
#
# Not here yet: the daemon's service-manager contract, four `blackbox_test`s that each book a Linux VM
# (crates/hostkeeper-privileged/BUCK, `:service_manager_contract_<case>`), VM tests of the shape of `hello_vm` that would join
# BLACKBOX_VM_TESTS, left to a change of their own; and any Mac leg (a farm Mac action has no loopback network and is not root, and
# launchd's system domain needs root), which waits on a runner capability that does not exist.
BLACKBOX_VM_TESTS = [
    "//examples/hello/mojo:hello_vm",
]

test_suite(
    name = "blackbox",
    tests = cargo_tests("hostkeeper-contract") + (BLACKBOX_VM_TESTS if vm_booking_configured() else []),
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
        "//src/hostkeeper_bootstrap:hostkeeper-bootstrap",
        "//src/hostkeeper_bootstrap:hostkeeper_bootstrap",
        "//src/hostkeeper_config:hostkeeper_config",
        "//src/hostkeeper_console:hostkeeper_console",
        "//src/hostkeeper_coordinator:hostkeeper-coordinator",
        "//src/hostkeeper_coordinator:hostkeeper_coordinator",
        "//src/hostkeeper_coordinator_alerts:hostkeeper_coordinator_alerts",
        "//src/hostkeeper_coordinator_api:hostkeeper_coordinator_api",
        "//src/hostkeeper_coordinator_console:hostkeeper_coordinator_console",
        "//src/hostkeeper_coordinator_e2e:hostkeeper_coordinator_e2e",
        "//src/hostkeeper_coordinator_enrollment:hostkeeper_coordinator_enrollment",
        "//src/hostkeeper_coordinator_fleet:hostkeeper_coordinator_fleet",
        "//src/hostkeeper_coordinator_groups:hostkeeper_coordinator_groups",
        "//src/hostkeeper_coordinator_maintenance:hostkeeper_coordinator_maintenance",
        "//src/hostkeeper_coordinator_ssh:hostkeeper_coordinator_ssh",
        "//src/hostkeeper_coordinator_store:hostkeeper_coordinator_store",
        "//src/hostkeeper_coordinator_update:hostkeeper_coordinator_update",
        "//src/hostkeeper_coordinator_update:hostkeeper_coordinator_update_bin",
        "//src/hostkeeper_coordinator_xcode:hostkeeper_coordinator_xcode",
        "//src/hostkeeper_daemon:hostkeeper",
        "//src/hostkeeper_daemon:hostkeeper_daemon",
        "//src/hostkeeper_daemon_health:hostkeeper_daemon_health",
        "//src/hostkeeper_daemon_mac:hostkeeper_daemon_mac",
        "//src/hostkeeper_daemon_maintenance:hostkeeper_daemon_maintenance",
        "//src/hostkeeper_daemon_ssh:hostkeeper_daemon_ssh",
        "//src/hostkeeper_decide:hostkeeper_decide",
        "//src/hostkeeper_enroll:hostkeeper_enroll",
        "//src/hostkeeper_enrollment:hostkeeper_enrollment",
        "//src/hostkeeper_enrollment_store:hostkeeper_enrollment_store",
        "//src/hostkeeper_hk:hk",
        "//src/hostkeeper_hk:hostkeeper_hk",
        "//src/hostkeeper_hk_e2e:hostkeeper_hk_e2e",
        "//src/hostkeeper_install:hostkeeper_install",
        "//src/hostkeeper_launchd:hostkeeper_launchd",
        "//src/hostkeeper_launchd:launchd_device",
        "//src/hostkeeper_link:hostkeeper_link",
        "//src/hostkeeper_observe:hostkeeper_observe",
        "//src/hostkeeper_oidc:hostkeeper_oidc",
        "//src/hostkeeper_openrc:hostkeeper_openrc",
        "//src/hostkeeper_package:hostkeeper_package",
        "//src/hostkeeper_placed:hostkeeper_placed",
        "//src/hostkeeper_proto:hostkeeper_proto",
        "//src/hostkeeper_pxe:hostkeeper_pxe",
        "//src/hostkeeper_pxe:pxe",
        "//src/hostkeeper_pxe_packets:hostkeeper_pxe_packets",
        "//src/hostkeeper_pxe_seed:hostkeeper_pxe_seed",
        "//src/hostkeeper_release:hostkeeper_release",
        "//src/hostkeeper_steps:hostkeeper_steps",
        "//src/hostkeeper_testdb:hostkeeper_testdb",
        "//src/hostkeeper_testkit:hostkeeper_testkit",
        "//src/hostkeeper_wire:hostkeeper_wire",
    ],
)

# The Mojo programs a Mac runs, built for darwin-arm64 by mac-farm.yml's job `mojo` (`--target-platforms
# //platforms:darwin_arm64`): building each program builds its packages and runs their tests on a farm Mac first. The
# runnable directory of each (the program and `lib/` beside it) is its `[runnable]` subtarget, which that job builds
# next. One line per program, sorted.
filegroup(
    name = "mojo_macos",
    srcs = [
        "//examples/hello/mojo:hello",
        "//src/hostkeeper_bootstrap:hostkeeper-bootstrap",
        "//src/hostkeeper_daemon:hostkeeper",
        "//src/hostkeeper_hk:hk",
        "//src/hostkeeper_launchd:launchd_device",
    ],
)
