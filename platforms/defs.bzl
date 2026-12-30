"""The execution platforms of this repository: buildrules' and, on a farm with Macs, komira's macOS loopback twin.

`.buckconfig` names one target as `execution_platforms`; `exec_union` returns, in order, the execution platforms of the
targets it is given, so buildrules' platforms (linux x86_64, and the farm's Macs when `[buildrules_re]
macos_aarch64_properties` is set) come first and komira's `darwin-arm64-loopback` last, as komira registers it.
"""

load("@komira//tools/build/platforms:defs.bzl", "darwin_loopback_properties")

def _exec_union_impl(ctx):
    platforms = []
    for dep in ctx.attrs.deps:
        platforms.extend(dep[ExecutionPlatformRegistrationInfo].platforms)
    return [DefaultInfo(), ExecutionPlatformRegistrationInfo(platforms = platforms)]

exec_union = rule(
    impl = _exec_union_impl,
    attrs = {
        "deps": attrs.list(attrs.dep(providers = [ExecutionPlatformRegistrationInfo])),
    },
)

def _pairs(section, key):
    """The key=value pairs of `[section] key` of the root cell as a dict; empty when unset."""
    props = {}
    for pair in read_root_config(section, key, "").split(","):
        pair = pair.strip()
        if not pair:
            continue
        if "=" not in pair:
            fail("`[{}] {}`: expected key=value, got `{}`".format(section, key, pair))
        k, v = pair.split("=", 1)
        props[k.strip()] = v.strip()
    return props

def mac_loopback_properties():
    """The worker properties of a macOS job that binds Unix sockets, or None.

    A komira library with `access = ["loopback"]` (komira's tools/build/mojo/access.bzl) builds its macOS actions only on
    komira's execution platform `darwin-arm64-loopback`: the farm's Macs (`[buildrules_re] macos_aarch64_properties`)
    with the pairs of `[komira_re] darwin_arm64_loopback_properties` added. None when either is unset or the mode is local,
    so no such platform is registered and such a library names the key it lacks when it is analysed for macOS.
    """
    if read_root_config("buildrules_re", "mode", "remote").strip() != "remote":
        return None
    props, refusal = darwin_loopback_properties(
        _pairs("buildrules_re", "macos_aarch64_properties"),
        _pairs("komira_re", "darwin_arm64_loopback_properties"),
    )
    if refusal:
        fail("platforms/BUCK: " + refusal)
    return props
