# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("@buildrules//rules/docs:defs.bzl", "doc_examples", "docs_site")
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
    examples = [
        ":config_examples",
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
