# The managed block of `authorized_keys`, held by both builds of the daemon

Each directory is one case of the managed block (`crates/hostkeeper-daemon/src/authorized_keys.rs`): `before` is a login
account's `authorized_keys` as the daemon finds it, `keys` is the set the coordinator sent (one key per line; an empty
file is the empty set) and `after` is the file the daemon makes of them. The Rust test
`the_shared_fixtures_are_what_this_writer_makes` (`tests/authorized_keys_shared.rs`) holds the Rust writer to every `after`,
and the Mojo package `src/hostkeeper_daemon_ssh` reads the same files in `tests/test_authorized_keys_shared.mojo`, so a
file one build wrote is one the other keeps line for line. A new case is a new directory here and a new name in both
tests' lists of cases; the Rust test `every_shared_case_is_checked` fails until the Rust list names it.

The lines outside the block are those an operator may add by hand and sshd accepts: a comment, a key with options, a key
whose comment is not UTF-8 (a Latin-1 byte), a line that ends in a carriage return, a line that only starts with the
begin marker's text, and (in `add_to_a_hand_file`) a last line with no newline. In `replace_the_block` the begin marker
ends in a carriage return, which the daemon reads as the marker.

- `add_to_a_hand_file`: a file with no block gets the block at its end, after a newline.
- `replace_the_block`: the block's keys are replaced; every line before and after it is kept in place.
- `remove_the_block`: the empty set takes the block's lines away and nothing else.
- `the_same_set`: the file holds the set already; `after` is `before`, and the daemon does not write it.

The keys are made up: the type `ssh-ed25519` and a blob of one repeated byte, as the tests' `key` helper lays it out.
They are no one's key.
