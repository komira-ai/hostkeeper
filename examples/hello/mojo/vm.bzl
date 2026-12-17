"""`pack_deb`: a `.deb` of files and directories of the build, packed by `cargo xtask pack-deb` (crates/xtask/src/pack_deb.rs) in one action with
no shell; the package of the VM test of the Mojo hello (`:hello_vm`) is one.
"""

def _pack_deb_impl(ctx):
    out = ctx.actions.declare_output(ctx.attrs.package + ".deb")
    args = [
        ctx.attrs.xtask[RunInfo],
        "pack-deb",
        "--out",
        out.as_output(),
        "--package",
        ctx.attrs.package,
        "--version",
        ctx.attrs.version,
        "--arch",
        "amd64",
    ]
    for dest, src in sorted(ctx.attrs.files.items()):
        args += ["--file", cmd_args(dest, "=", src, delimiter = "")]
    for dest, tree in sorted(ctx.attrs.trees.items()):
        args += ["--tree", cmd_args(dest, "=", tree[DefaultInfo].default_outputs[0], delimiter = "")]
    ctx.actions.run(cmd_args(args), category = "pack_deb")
    return [DefaultInfo(default_output = out)]

pack_deb = rule(
    impl = _pack_deb_impl,
    doc = "A `.deb` for amd64 of `files` (path in the package to a file) and `trees` (path to a target whose output is a directory, packed file by file).",
    attrs = {
        # Absolute paths of the package to the file put there.
        "files": attrs.dict(attrs.string(), attrs.source(), default = {}),
        # The package's name and version, in its control file.
        "package": attrs.string(),
        # Absolute paths of the package to a target whose one output is a directory, whose files go below the path.
        "trees": attrs.dict(attrs.string(), attrs.dep(), default = {}),
        "version": attrs.string(),
        # The xtask program, which writes the package.
        "xtask": attrs.exec_dep(providers = [RunInfo]),
    },
)
