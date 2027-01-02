# =============================================================================
# ssh_book_any.mojo -- the book the coordinator holds: the database's or, in a test, memory.
# =============================================================================
#
# The Rust coordinator holds `Arc<dyn Book>`. Here the state the coordinator holds is a concrete closed set (the design page's decision on
# seams: a port is a trait, state held in the coordinator is a struct), so that the tunnels take no type parameter for the book:
# `AnyBook` is one of the two books and forwards each call to it.
# =============================================================================

from hostkeeper_coordinator_ssh.ssh_book import Book, BookError, Closing, HostKeys, OpenRefused, Opened, Opening, PinRefused, Polled
from hostkeeper_coordinator_ssh.ssh_book_memory import MemoryBook
from hostkeeper_coordinator_ssh.ssh_book_pg import PgBook


struct AnyBook(Book, Copyable, Movable):
    """The memory book or the Postgres book; exactly one is set."""

    var memory: Optional[MemoryBook]
    var postgres: Optional[PgBook]

    def __init__(out self, var memory: MemoryBook):
        self.memory = Optional[MemoryBook](memory^)
        self.postgres = Optional[PgBook]()

    def __init__(out self, var postgres: PgBook):
        self.memory = Optional[MemoryBook]()
        self.postgres = Optional[PgBook](postgres^)

    def heard(self, host_id: String, address: String, reported: List[String]) raises BookError:
        if self.postgres:
            self.postgres.value().heard(host_id, address, reported)
            return
        self.memory.value().heard(host_id, address, reported)

    def host_keys(self, host_id: String) raises BookError -> HostKeys:
        if self.postgres:
            return self.postgres.value().host_keys(host_id)
        return self.memory.value().host_keys(host_id)

    def pin(self, by: String, host_id: String, fingerprints: List[String]) raises PinRefused:
        if self.postgres:
            self.postgres.value().pin(by, host_id, fingerprints)
            return
        self.memory.value().pin(by, host_id, fingerprints)

    def open(self, opening: Opening) raises OpenRefused -> Opened:
        if self.postgres:
            return self.postgres.value().open(opening)
        return self.memory.value().open(opening)

    def close(self, closing: Closing) raises BookError:
        if self.postgres:
            self.postgres.value().close(closing)
            return
        self.memory.value().close(closing)

    def poll(self, instance: String, ids: List[UInt64], stale_secs: UInt64) raises BookError -> Polled:
        if self.postgres:
            return self.postgres.value().poll(instance, ids, stale_secs)
        return self.memory.value().poll(instance, ids, stale_secs)
