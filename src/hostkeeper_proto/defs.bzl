"""`hostkeeper_proto_library`: the Mojo of hostkeeper's `.proto` files, committed, through komira's Mojo proto toolchain.

The `.proto` files stay where the Rust crate hostkeeper-proto compiles them (`crates/hostkeeper-proto/proto`,
exported whole as `//crates/hostkeeper-proto:proto`), so one copy is the schema of both languages. komira's
`mojo_proto_library` takes `.proto` files of its own package only and passes the plugin no option but the wire, the
protocol and the package prefix; this macro runs the same generation (`generate_proto_dir`, the toolchain's plugin
and `proto_gen`) over that directory, with `messages_only=true` and the `module_names` it is given, and builds the
library the same way a committed `mojo_proto_library` is built (tools/build/gen/defs.bzl in komira):

    <name>_gen      the plugin's output for the current `.proto` files
    <name>_fresh    compares `generated/<name>/` with it byte by byte, naming the regenerate command
    <name>          a `mojo_library` over `generated/<name>/`, whose first gate is `<name>_fresh`

`messages_only`: the messages and enums, without the service clients and servers the plugin would write for each
`service`, so the package stays pure (no clock, no socket); the services are written over komira's gRPC runtime
where they are ported.

`module_names`: the generated package is flat, one module per `.proto` named for its basename, so two files of one
basename (`hostkeeper/agent/v1/maintenance.proto` and `hostkeeper/operator/v1/maintenance.proto`) each need a
module name of their own: `{<import path>: <module>}`.
"""

load("@komira//tools/build/gen:defs.bzl", "committed_sources", "declare_fresh", "declare_uncommitted", "generated_state")
load("@komira//tools/build/mojo:defs.bzl", "mojo_library")
load("@komira//tools/build/mojo:proto.bzl", "MojoProtoToolchainInfo", "check_proto_import_name", "generate_proto_dir", "proto_stem")

def _gen_impl(ctx):
    check_proto_import_name(ctx, ctx.attrs.import_name)
    ptc = ctx.attrs.proto_toolchain[MojoProtoToolchainInfo]
    for path in ctx.attrs.module_names:
        if path not in ctx.attrs.generate:
            fail("{}: `module_names` names `{}`, which is not a file of `generate`".format(ctx.label, path))
    names = []
    for path in ctx.attrs.generate:
        name = ctx.attrs.module_names.get(path, proto_stem(ctx, path)) + ".mojo"
        if name in names:
            fail("{}: two .proto files generate `{}`; the generated package is flat: name one in `module_names`".format(ctx.label, name))
        names.append(name)
    opts = [
        "default_wire=proto",
        "default_protocol=grpc",
        "package_prefix=" + ctx.attrs.import_name,
        "messages_only=true",
    ]
    if ctx.attrs.module_names:
        opts.append("module_names=" + "+".join([
            path + ":" + module
            for path, module in sorted(ctx.attrs.module_names.items())
        ]))
    tree = ctx.attrs.proto[DefaultInfo].default_outputs[0]
    gen_dir = generate_proto_dir(ctx, ptc.plugin, "mojo", ",".join(opts), [tree], ctx.attrs.generate, names, ctx.attrs.import_name)
    return [DefaultInfo(default_output = gen_dir)]

_hostkeeper_proto_gen = rule(
    impl = _gen_impl,
    attrs = {
        # The import paths, under `proto`, of the files whose Mojo is generated.
        "generate": attrs.list(attrs.string()),
        "import_name": attrs.string(),
        # The module each named file of `generate` is written as, in place of its basename.
        "module_names": attrs.dict(attrs.string(), attrs.string(), default = {}),
        # The directory of the `.proto` files, the root of their import paths.
        "proto": attrs.dep(),
        "proto_toolchain": attrs.toolchain_dep(default = "toolchains//:mojo_proto", providers = [MojoProtoToolchainInfo]),
    },
)

def hostkeeper_proto_library(name, proto, generate, deps, test_srcs, module_names = {}, visibility = None, **kwargs):
    """`<name>_gen`, `<name>_fresh` and the library `<name>` over `generated/<name>/` (the module docs).

    `kwargs` go to the `mojo_library` (`conda`, `readme`, `test_data`).
    """
    gen = name + "_gen"
    vis = {"visibility": visibility} if visibility != None else {}
    _hostkeeper_proto_gen(name = gen, proto = proto, generate = generate, module_names = module_names, import_name = name, **vis)
    state = generated_state(name)
    declare_fresh(name, ":" + gen, state, visibility)
    committed = committed_sources(state)
    if not committed:
        declare_uncommitted(name, ":" + gen, state, visibility)
        return
    mojo_library(
        name = name,
        srcs = committed,
        deps = deps,
        fresh_gate = ":" + name + "_fresh",
        test_srcs = test_srcs,
        **(vis | kwargs)
    )
