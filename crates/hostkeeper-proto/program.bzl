"""`program`: a cargo binary of a member as a program another rule can run.

buildrules' `cargo_package` gives a member's binaries as `:bin`, whose default outputs are the executables, with no `RunInfo`;
buildrules' `proto_descriptors` takes its `dump` as a program (`RunInfo`) whose one default output is the executable, and so do the
`run` of a `doc_examples` (crates/hostkeeper-doc-examples/BUCK) and a tool of a `docs_site` (crates/hostkeeper-hk/BUCK). `program` is that executable, unchanged: its one default output, and
`RunInfo` that runs it with no argument of its own. A package of several binaries names the one it means by its file name (`binary`): the package of
the VM test of hello (examples/hello/mojo/BUCK) takes `hostkeeper`, `xtask` and the test's driver so.
"""

def _program_impl(ctx):
    outputs = ctx.attrs.bin[DefaultInfo].default_outputs
    if ctx.attrs.binary:
        named = [o for o in outputs if o.basename == ctx.attrs.binary]
        if len(named) != 1:
            fail("{}: {} has {} default outputs named {}, not one: {}".format(
                ctx.label.raw_target(),
                ctx.attrs.bin.label.raw_target(),
                len(named),
                ctx.attrs.binary,
                sorted([o.basename for o in outputs]),
            ))
        outputs = named
    if len(outputs) != 1:
        fail("{}: {} has {} default outputs; a program is one executable".format(ctx.label.raw_target(), ctx.attrs.bin.label.raw_target(), len(outputs)))
    return [DefaultInfo(default_output = outputs[0]), RunInfo(args = cmd_args(outputs[0]))]

program = rule(
    impl = _program_impl,
    doc = "The one default output of `bin`, a package's binaries (the one named `binary`, when given), as a program (`RunInfo`).",
    attrs = {
        # The binaries of a cargo package (`:bin`): exactly one, or exactly one named `binary`.
        "bin": attrs.dep(),
        # The file name of the one binary of `bin` meant; "" when `bin` has one.
        "binary": attrs.string(default = ""),
    },
)
