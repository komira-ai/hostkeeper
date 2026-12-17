"""The parts of the service-manager contract's VM tests (BUCK): the driver of one case, and a guest package written again with gzip.

`contract_driver(name, bin, case_name)`: the contract (`tests/bin/service_manager_contract/`) as the driver of one case's `blackbox_test`. buildrules'
black-box runner runs a driver with one argument, the root the packages were put onto (`/` in a VM), so the case is in the name the program is
started by: the driver is a directory that holds the contract under the name `hostkeeper-service-manager-contract-<case>`, which the program reads
its case from, and beside it the two programs it runs, `hostkeeper-selfupdate-daemon` and `hostkeeper-slot-service`, which it finds beside its own
executable. The three are default outputs of `bin` (this package's `:bin`). The driver runs the contract in that directory, with the directory as a
hidden input, so the three reach the guest together as inputs of the test's command.

`deb_gzip(name, deb)`: the Debian package `deb` with its zstd members written again as gzip, by `cargo xtask deb-gzip` (crates/xtask/src/deb_gzip.rs),
for the runner, which refuses a zstd data member; Ubuntu builds its packages with zstd.
"""

# The contract's executable among the default outputs of `bin`, and the two programs it runs, which must be beside it.
_CONTRACT = "hostkeeper-service-manager-contract"
_BESIDE = ["hostkeeper-selfupdate-daemon", "hostkeeper-slot-service"]

def _driver_impl(ctx):
    outputs = {o.basename: o for o in ctx.attrs.bin[DefaultInfo].default_outputs}
    missing = [name for name in [_CONTRACT] + _BESIDE if name not in outputs]
    if missing:
        fail("{}: {} has no default output named {} (its default outputs: {})".format(
            ctx.label.raw_target(),
            ctx.attrs.bin.label.raw_target(),
            ", ".join(missing),
            ", ".join(sorted(outputs.keys())),
        ))
    driver = "{}-{}".format(_CONTRACT, ctx.attrs.case_name)
    files = {driver: outputs[_CONTRACT]}
    for name in _BESIDE:
        files[name] = outputs[name]
    directory = ctx.actions.copied_dir("driver", files)
    return [
        DefaultInfo(default_output = directory),
        RunInfo(args = cmd_args(directory.project(driver), hidden = [directory])),
    ]

contract_driver = rule(
    impl = _driver_impl,
    doc = "The contract as the driver of the case `case_name`: `hostkeeper-service-manager-contract-<case>` in a directory with the two programs it runs.",
    attrs = {
        # This package's binaries (`:bin`): the contract and the two programs among its default outputs.
        "bin": attrs.dep(),
        # The case, as the contract's `--case` names it.
        "case_name": attrs.string(),
    },
)

def _deb_gzip_impl(ctx):
    out = ctx.actions.declare_output("package.deb")
    ctx.actions.run(
        cmd_args(ctx.attrs._xtask[RunInfo], "deb-gzip", "--deb", ctx.attrs.deb, "--out", out.as_output()),
        category = "deb_gzip",
    )
    return [DefaultInfo(default_output = out)]

deb_gzip = rule(
    impl = _deb_gzip_impl,
    doc = "The Debian package `deb` with its zstd members as gzip (`cargo xtask deb-gzip`), a package buildrules' black-box runner unpacks.",
    attrs = {
        # The package: a pinned download of it.
        "deb": attrs.source(),
        "_xtask": attrs.exec_dep(default = "//crates/hostkeeper-privileged:xtask", providers = [RunInfo]),
    },
)
