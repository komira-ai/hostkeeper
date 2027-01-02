# =============================================================================
# ssh_testing.mojo -- what the tests of this package share: keys made by `ssh-keygen`, random sources, a certificate read field by
# field, a host store of a test, and files in a scratch directory.
# =============================================================================
#
# The keys `ED25519_KEY`, `ECDSA_KEY` and `RSA_KEY` are public keys `ssh-keygen` made for the Rust tests of crates/hostkeeper-
# coordinator/src/ssh_cert_tests.rs, with the fingerprints `ssh-keygen -l` printed for them. The random sources are the Rust tests'
# `counting(start)` (bytes that count up from `start`), `nothing` (no bytes) and `draws(n)` (n draws of 9, then none).
# =============================================================================

from encoding import base64_decode, base64_encode
from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat
from libc.fd_write_all import write_all_fd
from runtime_paths import test_tmpdir

from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_enrollment.random import RandomSource

from hostkeeper_coordinator_ssh.ssh_cert import Reader

comptime ED25519_KEY: StaticString = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINSW0c5QIg73t2MjzpzH78ySOEX8uwvfmJPtDPnxtDK9 fx"
comptime ED25519_PRINT: StaticString = "SHA256:wWOa+A9yA/9AqP2DOM1BhmqWuCcmVoGXJQBSRvYZro4"
comptime ECDSA_KEY: StaticString = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBL5xFNrCOU3xadLpn+rcsiSFdIwLq9gwD6Xcnbh00YJ8JKEqKjmhzlyOjsgzpQKGWTD3JkAclFZp+wkZG0N9KWk= fx"
comptime ECDSA_PRINT: StaticString = "SHA256:LeHLf0qk1jbaVdPf+THHQp8D44fOeY4lBWqZUHwZfEk"
comptime RSA_KEY: StaticString = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDJBg/+6a3MKXIqkFg8+iDopR+njDseGQprWcLX/P/+Y27vEY0q4h6soR3KK9DCbHHMVI26gmwh63l4zNbieRfcgFZBQc2bmx0I1+arTkITpKPfa/SKybRKZ7SA8//0P9WRi6bEFwLyZnrJH1YLrjNBnlNA66XoFBKxftOjw19UajW+xL7nnalytZLKDK4R1LLN/bdlxSl8KYYYaQY0OftOl58epLi2znXcbV5KnBVEfS7ywonjRUAjpoUrKIn0e6uuoiA214FUZcBLRmztIxX3XkIqSpvjQqMKd0R/+t+yhAmuBPVfCGFjzH3uVS1QKHIajhxwjhJ/0Brsr6P0fDORsE4T918Jx7k2kTJJDFsIVKKKNG+ARMlem0Nj05tH1dp5I07dZv6JlaWQ23ilebof5XOhhf7dXq7sEV39KV1KwsySHXxVs9tpsJPMleW/+ChhScjXKjo+WHks9ajHKzH+ZC1Iwd1aOUTq6zqR6yNrxguRgtpV6cd2aiV5oTx0CVU= fx"
comptime RSA_PRINT: StaticString = "SHA256:J+dp+kSHxW/1GgHoO7l6tRMx2HNlAFjKcJ6rnJT8AtE"
comptime ECDSA_384_KEY: StaticString = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBEr9yeKODi3cdIuwp2Cr2ygnlsdrOrAgmjjMHBo2TBAMvWB+twazzA+ch/47rzA9bTbz551s1axfHPWgsSFCWU2Dx3Bkr8WE5ikMtj6A/BBdta7A1khRSnP/vHC9DpqmVg== fx"
"""A key of a curve the CA does not sign."""
comptime RSA_2048_KEY: StaticString = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7DjHBm6kXQ92C5LtDk0w2ic/A08HWb1Se81u5x4NLhzVb/nFEMEKqu4Q1E/bGxgvvWmlhcmJRvXHM1ujgEesCegMvjPRbA4Y1BQWWbpRsIU9LIPxojqqVK7P3qRhgPX2/IZIKnWF9yNE/3NQ3JjzJKLj6/My26CxZDTS0dPLTJBURv7RZoXRA+ic6BJ7HDJTdUUFEN14u7UeoIbG2LXO6ba9RPiObaA7T4JysQS2gUu0HAzULZjh6YbfswWcROeohnkg8FtzWAd0SWs6q7XkCnpUHeR4Ytcj33G5opfGj7rcjnN4JiAGKgfHugvFepo3iNDCs30BJgI0iI59wSj/x fx"
"""An RSA key of 2048 bits."""


struct TestRandom(Copyable, Movable, RandomSource):
    """A random source of a test: bytes that count up (`counting`), no bytes (`never`), or `n` draws of 9 and then none (`draws`)."""

    var _mode: Int
    var _next: UInt8
    var _left: Int

    def __init__(out self, mode: Int, next: UInt8, left: Int):
        self._mode = mode
        self._next = next
        self._left = left

    @staticmethod
    def counting(start: UInt8) -> TestRandom:
        """Bytes that count up from `start`, across draws, so a test's keys and nonces are the same every run."""
        return TestRandom(0, start, 0)

    @staticmethod
    def never() -> TestRandom:
        """A source that gives nothing."""
        return TestRandom(1, 0, 0)

    @staticmethod
    def draws(n: Int) -> TestRandom:
        """A source that serves `n` draws (every byte 9) and then gives nothing."""
        return TestRandom(2, 0, n)

    @staticmethod
    def constant(byte: UInt8) -> TestRandom:
        """Every byte `byte`: the key of the Rust config tests, `fill(seed)`."""
        return TestRandom(3, byte, 0)

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        if self._mode == 3:
            for i in range(len(dst)):
                dst[i] = self._next
            return True
        if self._mode == 1:
            return False
        if self._mode == 2:
            if self._left <= 0:
                return False
            self._left -= 1
            for i in range(len(dst)):
                dst[i] = 9
            return True
        for i in range(len(dst)):
            dst[i] = self._next
            self._next += 1
        return True


def bytes_from(start: Int, count: Int) -> List[UInt8]:
    """`count` bytes that count up from `start`."""
    var out = List[UInt8]()
    for i in range(count):
        out.append(UInt8((start + i) & 0xFF))
    return out^


def blob_of(line: String) raises -> List[UInt8]:
    """The blob of the public key line `line`."""
    var fields = line.split()
    return base64_decode(String(fields[1]))


def line_of(kind: String, blob: List[UInt8]) -> String:
    """The public key line of type `kind` and `blob`, with no comment."""
    return kind + " " + base64_encode(Span(blob))


def text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


struct Extension(Copyable, Movable):
    var name: String
    var data: List[UInt8]

    def __init__(out self, var name: String, var data: List[UInt8]):
        self.name = name^
        self.data = data^


struct Cert(Movable):
    """What a test reads out of a certificate line: every field, as PROTOCOL.certkeys orders them."""

    var kind: String
    var nonce: List[UInt8]
    var key: List[List[UInt8]]
    var serial: UInt64
    var cert_type: UInt32
    var key_id: String
    var principals: List[String]
    var valid_after: UInt64
    var valid_before: UInt64
    var critical: List[UInt8]
    var extensions: List[Extension]
    var reserved: List[UInt8]
    var ca: List[UInt8]
    var raw_signature: List[UInt8]
    """The 64 bytes of the Ed25519 signature the certificate ends with."""
    var signed: List[UInt8]
    """Every byte of the certificate before its signature."""
    var well_formed: Bool
    """Whether every field was there, the signature was `ssh-ed25519` and 64 bytes, and nothing followed it."""

    def __init__(out self):
        self.kind = String()
        self.nonce = List[UInt8]()
        self.key = List[List[UInt8]]()
        self.serial = 0
        self.cert_type = 0
        self.key_id = String()
        self.principals = List[String]()
        self.valid_after = 0
        self.valid_before = 0
        self.critical = List[UInt8]()
        self.extensions = List[Extension]()
        self.reserved = List[UInt8]()
        self.ca = List[UInt8]()
        self.raw_signature = List[UInt8]()
        self.signed = List[UInt8]()
        self.well_formed = False


def _u64(mut read: Reader) -> UInt64:
    var high = UInt64(read.u32().or_else(0))
    return (high << 32) | UInt64(read.u32().or_else(0))


def read_cert(line: String, key_fields: Int) raises -> Cert:
    """The fields of the certificate `line`, of a key that has `key_fields` fields of its own."""
    var fields = line.split(" ")
    var bytes = base64_decode(String(fields[1]))
    var read = Reader(bytes.copy())
    var out = Cert()
    out.kind = text_of(read.string().or_else(List[UInt8]()))
    out.nonce = read.string().or_else(List[UInt8]())
    for _ in range(key_fields):
        out.key.append(read.string().or_else(List[UInt8]()))
    out.serial = _u64(read)
    out.cert_type = read.u32().or_else(0)
    out.key_id = text_of(read.string().or_else(List[UInt8]()))
    var packed = Reader(read.string().or_else(List[UInt8]()))
    while not packed.done():
        out.principals.append(text_of(packed.string().or_else(List[UInt8]())))
    out.valid_after = _u64(read)
    out.valid_before = _u64(read)
    out.critical = read.string().or_else(List[UInt8]())
    var exts = Reader(read.string().or_else(List[UInt8]()))
    while not exts.done():
        var name = text_of(exts.string().or_else(List[UInt8]()))
        out.extensions.append(Extension(name^, exts.string().or_else(List[UInt8]())))
    out.reserved = read.string().or_else(List[UInt8]())
    out.ca = read.string().or_else(List[UInt8]())
    var before = len(bytes) - read.remaining()
    var signature = read.string()
    var ended = read.done()
    for i in range(before):
        out.signed.append(bytes[i])
    if signature:
        var inner = Reader(signature.take())
        var kind = inner.string().or_else(List[UInt8]())
        out.raw_signature = inner.string().or_else(List[UInt8]())
        out.well_formed = ended and text_of(kind) == "ssh-ed25519" and len(out.raw_signature) == 64 and inner.done()
    return out^


struct FakeHosts(EnrolledHosts, Copyable, Movable):
    """The enrollment store of a test: the hosts it holds, and whether reading fails."""

    var hosts: List[EnrolledHost]
    var fail: Bool

    def __init__(out self):
        self.hosts = List[EnrolledHost]()
        self.fail = False

    def has_enrollment(self) -> Bool:
        return True

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        if self.fail:
            raise EnrolledError(String("the store is down"))
        return self.hosts.copy()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        if self.fail:
            raise EnrolledError(String("the store is down"))
        for i in range(len(self.hosts)):
            if self.hosts[i].node_id == node_id:
                return Optional[EnrolledHost](self.hosts[i].copy())
        return Optional[EnrolledHost]()

    def held(self, node_id: String) raises EnrolledError -> Int:
        return 0

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        raise EnrolledError(String("not in this fake"), True)

    def forget_updating(mut self, node_id: String, service: String):
        pass

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        return False

    def retire(mut self, node_id: String):
        pass

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        pass


def scratch(name: String) raises -> String:
    """A directory `name` below the test's temporary directory (made if it is not there): `name` is the test's own."""
    var dir = test_tmpdir() + "/ssh_" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir^


def write_bytes(path: String, bytes: List[UInt8], mode: Int) raises:
    """Writes `bytes` to `path`, a file made new or emptied, of permission bits `mode` (less the umask)."""
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, mode)
    _ = write_all_fd(fd.raw(), Span(bytes), "write " + path)
    _ = fd^


def write_file(path: String, text: String, mode: Int) raises:
    """Writes `text` to `path`, a file made new or emptied, of permission bits `mode` (less the umask)."""
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, mode)
    var bytes = List[UInt8](text.as_bytes())
    _ = write_all_fd(fd.raw(), Span(bytes), "write " + path)
    _ = fd^
