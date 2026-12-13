"""`program`: a cargo binary of a member as a program another rule can run.

buildrules' `cargo_package` gives a member's binaries as `:bin`, whose default outputs are the executables, each named as its cargo
target, with no `RunInfo`; buildrules' `proto_descriptors` takes its `dump` as a program (`RunInfo`) whose one default output is the
executable, and so do the `run` of a `doc_examples` (crates/hostkeeper-doc-examples/BUCK) and a tool of a `docs_site`
(crates/hostkeeper-hk/BUCK). `program` is one of those executables, unchanged: its one default output, and `RunInfo` that runs it with no
argument of its own. `exe` names the executable when `:bin` has more than one (hostkeeper-proto's `dump_descriptors` and
`dump_operator_api`); left out, `:bin` must have exactly one.
"""

def _program_impl(ctx):
    where = ctx.label.raw_target()
    outputs = ctx.attrs.bin[DefaultInfo].default_outputs
    if ctx.attrs.exe != None:
        outputs = [o for o in outputs if o.basename == ctx.attrs.exe]
        if len(outputs) != 1:
            fail("{}: {} has {} default outputs named {}; a program is one executable".format(where, ctx.attrs.bin.label.raw_target(), len(outputs), ctx.attrs.exe))
    elif len(outputs) != 1:
        fail("{}: {} has {} default outputs; a program is one executable (name it with exe)".format(where, ctx.attrs.bin.label.raw_target(), len(outputs)))
    return [DefaultInfo(default_output = outputs[0]), RunInfo(args = cmd_args(outputs[0]))]

program = rule(
    impl = _program_impl,
    doc = "One default output of `bin`, a package's binaries, as a program (`RunInfo`): the one named `exe`, or the only one.",
    attrs = {
        # The binaries of a cargo package (`:bin`).
        "bin": attrs.dep(),
        # The cargo target name of the executable, when `bin` has more than one.
        "exe": attrs.option(attrs.string(), default = None),
    },
)
