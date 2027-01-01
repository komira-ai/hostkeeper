# hostkeeper_coordinator_console

The coordinator's console in Mojo (step H13 of [the design page](../../docs/design/mojo-hostkeeper.md)): the port of the module
`console` of the coordinator crate.

The dial of a Mac's Screen Sharing connects to an IPv4 or an IPv6 address, or to a name (its IPv4 answer). It is bounded by its
connect timeout on the caller's lane (the lanes are step H14's): the connect is polled until it is made, refused or the timeout passes.
The resolution of a name is the system's and has no bound of its own, where the Rust's timeout covers both.
