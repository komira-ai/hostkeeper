"""`hostkeeper_testkit`: the fixtures the tests of `hostkeeper_release` build releases and repositories from.

Test-only (named in `hostkeeper_release`'s `test_deps`, never built into a program). The port of the support modules
of `crates/hostkeeper-release/tests` (`manifest/support.rs`, `registry/support.rs`, `registry/real.rs`). It depends
on `hostkeeper_config`, `hostkeeper_proto` and komira's `crypto`, and never on `hostkeeper_release`: a fingerprint is
computed here from the packets' bytes, not by the code under test.

Modules:
  - release_manifests.mojo : valid manifests and entries for every installer, each passing every check.
  - release_registry.mojo  : hand-built OpenPGP packets, their fingerprints, the real keyring and valid repository
                             entries.
"""

from .release_manifests import (
    LINUX,
    attested_artifact,
    bare_manifest,
    bounds,
    container,
    container_manifest,
    digest,
    entry,
    hook,
    list_of,
    location,
    manifest,
    named,
    named_list,
    native_hook,
    pad_manifest_to,
    place,
    placed_manifest,
    platform_of,
    repository_entry,
    targets,
    text,
    unlisted,
    version,
    web,
)
from .release_registry import (
    REAL_PRIMARY,
    REAL_SUBKEY,
    key,
    new_packet,
    old,
    real_keyring,
    repository,
    subkey,
    unhex,
    upper,
    v4_body,
    v4_print,
    v6_body,
    v6_print,
    with_keys,
)
