"""`hostkeeper_wire`: what the update agent and the update coordinator say to each other, in Mojo
(docs/design/mojo-hostkeeper.md, section 2.3).

The port of the Rust crate `hostkeeper-wire`, written step by step in the order of that page's section 6.2.
Pure: it reads no clock and opens no socket.
"""
