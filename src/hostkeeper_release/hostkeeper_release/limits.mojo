# =============================================================================
# limits.mojo -- the limits of a release's targets and manifests.
# =============================================================================
#
# The port of the constants of crates/hostkeeper-release/src/lib.rs.
# =============================================================================

comptime MAX_ENTRIES: Int = 8
"""The most entries of one platform's list."""
comptime MAX_LOCATIONS: Int = 8
"""The most locations of an artifact, and of an attestation."""
comptime MAX_LOCATOR_BYTES_PER_ENTRY: Int = 2048
"""The most bytes of all the locators of one entry, the artifact's and the attestation's."""
comptime MAX_ENTRY_BYTES: Int = 24576
"""The most bytes of one entry, encoded."""
comptime MAX_ATTESTATION_BYTES: UInt64 = 1048576
"""The most bytes of an attestation bundle."""
comptime MAX_MANIFEST_BYTES: Int = 16384
"""The most bytes of one manifest, encoded."""
comptime MAX_RUN: Int = 64
"""The most `run` entries of a manifest."""
comptime MAX_PLACE: Int = 256
"""The most `place` entries of a manifest."""
comptime MAX_PARAMS: Int = 64
"""The most params of a manifest."""
comptime MAX_CONTAINERS: Int = 32
"""The most containers of a manifest."""
comptime MAX_INSTALLER_SECS: UInt64 = 3600
"""The longest an installer step may be bounded, in seconds."""
comptime MIN_HOST_PORT: UInt32 = 1024
"""The lowest host port a container may publish: no privileged port."""
