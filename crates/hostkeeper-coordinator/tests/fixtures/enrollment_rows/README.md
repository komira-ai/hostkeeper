# Enrollment rows written by the Rust coordinator

One host, enrolled by the Rust coordinator, as the rows it leaves in the enrollment tables. The Rust test
`src/store/postgres/tests/enrollment_golden.rs` holds `rows.sql` to what the coordinator writes and renews the host
from it; the Mojo package `src/hostkeeper_coordinator_enrollment` reads the same files in its test
`tests/test_rust_enrolled_host.mojo`: the host renews against the Mojo coordinator, and the Mojo coordinator's own
enrollment of the same host writes the same rows.

| file | what |
|---|---|
| `host.key` | the host's key, a P-256 key, PKCS#8 DER. Made once with openssl. |
| `host-csr.der` | a certificate request of that key for `CN=host:pending`, ECDSA with SHA-256, DER. Made once with openssl. |
| `rows.sql` | what the Rust test's sequence leaves in `enrollment_requests`, `enrollment_issued`, `enrollment_hosts`, `enrollment_host_running`, `enrollment_deny`, `enrollment_serial` and `mac_nonces`, one statement for each row. Printed by the Rust test `the_enrollment_rows_are_what_the_rust_coordinator_writes` when it differs from this file or the file is missing; the file is that output. |

The sequence runs on a fresh migrated database at the fixed time 1800000000, with the CA of
`crates/hostkeeper-enrollment/tests/fixtures/ca`: `Enroll` (machine `machine-1`, image `hostkeeper-image-1`), `Approve` as
host `web-1` (role `web`, service `api`, approver `alice`, reason `new rack`), then a `Poll` signed with `host.key`, which
issues the certificate.

The certificate in `rows.sql` (the last column of its `enrollment_issued` row) is random: an ECDSA signature differs from one
signing to the next. Both languages compare the rows with that one value masked; a test of each checks the certificate itself
(it verifies under the CA, certifies `host.key`, names `web-1`).
