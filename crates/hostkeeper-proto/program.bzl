"""`program`: a cargo binary of a member, or another target's executable, as a program another rule can run.

buildrules' `cargo_package` gives a member's binaries as `:bin`, whose default outputs are the executables, with no `RunInfo`;
buildrules' `proto_descriptors` takes its `dump` as a program (`RunInfo`) whose one default output is the executable, and so do the
`run` of a `doc_examples` (crates/hostkeeper-doc-examples/BUCK) and a tool of a `docs_site` (crates/hostkeeper-hk/BUCK). `program` is that executable, unchanged: its one default output, and
`RunInfo` that runs it with no argument of its own.

With `exe`, `bin` may have more default outputs than one: the program is the one named `exe`, and the others stay beside it as hidden
inputs of every action that runs it. hostkeeper-proto's `dump_descriptors` and `dump_operator_api` are two executables of one `:bin`, each named by `exe`.
That is how the docs site's MCP server is a program (the root BUCK, `:hk_mcp`): `:docs_mcp` makes
the executable and the catalog it reads from beside itself, and an action that runs the executable must have the catalog there too. The
package of the VM test of hello (examples/hello/mojo/BUCK) takes `hostkeeper`, `xtask` and the test's driver from packages of several
binaries so.
"""

def _program_impl(ctx):
    where = ctx.label.raw_target()
    outputs = ctx.attrs.bin[DefaultInfo].default_outputs
    if ctx.attrs.exe == None:
        if len(outputs) != 1:
            fail("{}: {} has {} default outputs; a program is one executable".format(where, ctx.attrs.bin.label.raw_target(), len(outputs)))
        return [DefaultInfo(default_output = outputs[0]), RunInfo(args = cmd_args(outputs[0]))]
    chosen = [o for o in outputs if o.basename == ctx.attrs.exe]
    if len(chosen) != 1:
        fail("{}: {} has no one default output named {} (its default outputs: {})".format(
            where,
            ctx.attrs.bin.label.raw_target(),
            ctx.attrs.exe,
            ", ".join(sorted([o.basename for o in outputs])),
        ))
    beside = [o for o in outputs if o.basename != ctx.attrs.exe]
    return [DefaultInfo(default_output = chosen[0], other_outputs = beside), RunInfo(args = cmd_args(chosen[0], hidden = beside))]

program = rule(
    impl = _program_impl,
    doc = "The executable of `bin` as a program (`RunInfo`): its one default output, or the one named `exe` with the others beside it.",
    attrs = {
        # The binaries of a cargo package (`:bin`), or any target whose default outputs hold the executable.
        "bin": attrs.dep(),
        # The file name of the executable among the default outputs of `bin`; none: `bin` has exactly one.
        "exe": attrs.option(attrs.string(), default = None),
    },
)
