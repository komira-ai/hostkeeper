"""`hostkeeper_wire`: what the update agent and the update coordinator say to each other, in Mojo
(docs/design/mojo-hostkeeper.md, section 2.3).

The port of the Rust crate `hostkeeper-wire`, written step by step in the order of that page's section 6.2.
Pure: it reads no clock and opens no socket.

Modules:
  - names.mojo : `RoleName` (a role read from and written to JSON with komira's
                 `json`) and `RoleNameError`; `HostId`, a DNS label, and
                 `HostIdError`, the first rule a host id breaks; `Platform`,
                 from a node's report or its name. The port of
                 `hostkeeper_wire::names`.

The public API takes and returns owned values only (`String`, `List`, `Optional`, `JsonValue`, the structs); no
pointers.
"""

from .names import (
    ROLE_MAX_LEN,
    HostId,
    HostIdError,
    Platform,
    RoleName,
    RoleNameError,
)
