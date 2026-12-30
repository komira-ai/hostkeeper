# =============================================================================
# testing_iso.mojo -- ISO 9660 images with Rock Ridge names, made in memory. The port of
# crates/hostkeeper-pxe/src/testing/iso.rs: the volume descriptors at sector 16, the directories, then the files, each
# directory's records packed so none crosses a sector. A record's ISO 9660 name is a short counter (the reader never reads
# it); its Rock Ridge name is in `NM` entries. `Image` holds the knobs the reader's tests turn.
#
# Deviations from the Rust: a `BTreeMap` is a list kept in byte order of its keys (`_Dir`, `_Blocks`); a Rust `expect` of a
# value that does not fit is a raised `Error`.
# =============================================================================

from hostkeeper_pxe._text import split

comptime SECTOR: Int = 2048
comptime PVD: Int = 16 * SECTOR
"""The offset of the primary volume descriptor of an image `Image.build(...)` made without a boot record."""


def both32(value: UInt32) -> List[UInt8]:
    """A both-endian 32-bit field: little-endian, then big-endian."""
    var out = List[UInt8]()
    for i in range(4):
        out.append(UInt8((value >> UInt32(8 * i)) & 0xFF))
    for i in range(4):
        out.append(UInt8((value >> UInt32(8 * (3 - i))) & 0xFF))
    return out^


def _to_u32(value: Int) raises -> UInt32:
    if value < 0 or value > 0xFFFFFFFF:
        raise Error("a value that does not fit the image")
    return UInt32(value)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def record(
    block: UInt32, bytes: UInt32, flags: UInt8, iso_name: List[UInt8], system_use: List[UInt8]
) raises -> List[UInt8]:
    """A directory record."""
    var pad = 1 if len(iso_name) % 2 == 0 else 0
    var length = 33 + len(iso_name) + pad + len(system_use)
    if length > 255:
        raise Error("a record under 256 bytes")
    if len(iso_name) > 255:
        raise Error("a short name")
    var out = List[UInt8]()
    out.append(UInt8(length))
    out.append(0)
    out.extend(both32(block))
    out.extend(both32(bytes))
    for _ in range(7):
        out.append(0)
    out.append(flags)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(UInt8(len(iso_name)))
    out.extend(Span(iso_name))
    for _ in range(pad):
        out.append(0)
    out.extend(Span(system_use))
    return out^


def entry(signature: String, data: List[UInt8]) raises -> List[UInt8]:
    """A system use entry."""
    if 4 + len(data) > 255:
        raise Error("a short entry")
    var out = _bytes(signature)
    out.append(UInt8(4 + len(data)))
    out.append(1)
    out.extend(Span(data))
    return out^


def _name_entry(flags: UInt8, part: List[UInt8]) raises -> List[UInt8]:
    var data = List[UInt8]()
    data.append(flags)
    data.extend(Span(part))
    return entry("NM", data)


def name_entries(name: String, split_name: Bool) raises -> List[UInt8]:
    """The `NM` entries of `name`: one, or, split, two halves, the first with the CONTINUE flag."""
    var bytes = _bytes(name)
    if not split_name:
        return _name_entry(0, bytes)
    var half = len(bytes) // 2
    var first = List[UInt8]()
    var rest = List[UInt8]()
    for i in range(len(bytes)):
        if i < half:
            first.append(bytes[i])
        else:
            rest.append(bytes[i])
    var out = _name_entry(1, first)
    out.extend(_name_entry(0, rest))
    return out^


def continuation(block: UInt32, offset: UInt32, length: UInt32) raises -> List[UInt8]:
    """A `CE` entry pointing at `length` bytes at `offset` of `block`."""
    var data = List[UInt8]()
    data.extend(both32(block))
    data.extend(both32(offset))
    data.extend(both32(length))
    return entry("CE", data)


def layout(records: List[List[UInt8]]) -> List[UInt8]:
    """The sectors a directory of these records takes, records never crossing a sector."""
    var out = List[UInt8]()
    for record in records:
        var used = len(out) % SECTOR
        if used + len(record) > SECTOR:
            for _ in range(SECTOR - used):
                out.append(0)
        out.extend(Span(record))
    var sectors = (len(out) + SECTOR - 1) // SECTOR
    if sectors < 1:
        sectors = 1
    for _ in range(sectors * SECTOR - len(out)):
        out.append(0)
    return out^


def _put(mut image: List[UInt8], at: Int, bytes: List[UInt8]):
    """Writes `bytes` at `at` of `image`."""
    for i in range(len(bytes)):
        image[at + i] = bytes[i]


struct _Dir(Copyable, Movable):
    """A directory by its path, and its children by name, each with whether it is a directory."""

    var path: String
    var names: List[String]
    var is_dir: List[Bool]

    def __init__(out self, path: String):
        self.path = path.copy()
        self.names = List[String]()
        self.is_dir = List[Bool]()

    def put(mut self, name: String, is_dir: Bool):
        for i in range(len(self.names)):
            if self.names[i] == name:
                self.is_dir[i] = is_dir
                return
        var place = len(self.names)
        for i in range(len(self.names)):
            if name < self.names[i]:
                place = i
                break
        self.names.insert(place, name.copy())
        self.is_dir.insert(place, is_dir)


struct _Blocks(Copyable, Movable):
    """A block and a size by path."""

    var paths: List[String]
    var blocks: List[UInt32]
    var sizes: List[UInt32]

    def __init__(out self):
        self.paths = List[String]()
        self.blocks = List[UInt32]()
        self.sizes = List[UInt32]()

    def put(mut self, path: String, block: UInt32, size: UInt32):
        self.paths.append(path.copy())
        self.blocks.append(block)
        self.sizes.append(size)

    def block_of(self, path: String) -> UInt32:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.blocks[i]
        return 0

    def size_of(self, path: String) -> UInt32:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.sizes[i]
        return 0


struct Image(Copyable, Movable):
    """What goes into an image."""

    var paths: List[String]
    """Each file by its path (parts separated by `/`); the directories on the way are made."""
    var contents: List[List[UInt8]]
    """The bytes of each file of `paths`."""
    var no_rock_ridge: Bool
    """Leave out the root's `SP` entry: an image with no Rock Ridge names."""
    var split_names: Bool
    """Write each name as two `NM` entries, the first with the CONTINUE flag."""
    var continued_names: Bool
    """Put each file's `NM` entries in a continuation area (a `CE` entry), with a `PX` entry before and an `ST` entry after the
    `CE`."""
    var multi_extent: List[String]
    """The paths of the files recorded with the multi-extent flag."""
    var boot_record_first: Bool
    """Write a boot record descriptor (type 0) before the primary one."""

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[List[UInt8]]()
        self.no_rock_ridge = False
        self.split_names = False
        self.continued_names = False
        self.multi_extent = List[String]()
        self.boot_record_first = False

    def add(mut self, path: String, var bytes: List[UInt8]):
        """Adds the file `path` with `bytes`."""
        self.paths.append(path.copy())
        self.contents.append(bytes^)

    def _tree(self) -> List[_Dir]:
        """The directories by path, the root's `""` first, each with its children."""
        var tree = List[_Dir]()
        for path in self.paths:
            var parts = split(path, ord("/"))
            for at in range(len(parts)):
                var dir = String()
                for k in range(at):
                    if k > 0:
                        dir += "/"
                    dir += parts[k]
                var found = -1
                for i in range(len(tree)):
                    if tree[i].path == dir:
                        found = i
                if found < 0:
                    var place = len(tree)
                    for i in range(len(tree)):
                        if dir < tree[i].path:
                            place = i
                            break
                    tree.insert(place, _Dir(dir))
                    found = place
                tree[found].put(parts[at], at + 1 < len(parts))
        return tree^

    def _records(
        self,
        dir: _Dir,
        dirs: _Blocks,
        files: _Blocks,
        continuation_block: UInt32,
        mut offset: UInt32,
    ) raises -> List[List[UInt8]]:
        """The records of the directory `dir`: `.`, `..`, then each child."""
        var block = dirs.block_of(dir.path)
        var bytes = dirs.size_of(dir.path)
        var sp = List[UInt8]()
        if dir.path.byte_length() == 0 and not self.no_rock_ridge:
            var data = List[UInt8]()
            data.append(0xBE)
            data.append(0xEF)
            data.append(0)
            sp = entry("SP", data)
        var records = List[List[UInt8]]()
        var zero = List[UInt8]()
        zero.append(0)
        var one = List[UInt8]()
        one.append(1)
        records.append(record(block, bytes, 2, zero, sp))
        records.append(record(block, bytes, 2, one, List[UInt8]()))
        for index in range(len(dir.names)):
            var name = dir.names[index]
            var full = name.copy()
            if dir.path.byte_length() > 0:
                full = dir.path + "/" + name
            var child_block: UInt32
            var child_bytes: UInt32
            var flags: UInt8
            if dir.is_dir[index]:
                child_block = dirs.block_of(full)
                child_bytes = dirs.size_of(full)
                flags = 2
            else:
                child_block = files.block_of(full)
                child_bytes = files.size_of(full)
                flags = 0
            for m in self.multi_extent:
                if m == full:
                    flags |= 0x80
            var names = name_entries(name, self.split_names)
            var system_use = List[UInt8]()
            if self.continued_names:
                system_use = entry("PX", List[UInt8](length=32, fill=UInt8(0)))
                system_use.extend(continuation(continuation_block, offset, _to_u32(len(names))))
                system_use.extend(entry("ST", List[UInt8]()))
                offset += _to_u32(len(names))
            else:
                system_use = names^
            records.append(record(child_block, child_bytes, flags, _bytes("N" + String(index)), system_use))
        return records^

    def build(self) raises -> List[UInt8]:
        """The bytes of the image."""
        var dirs = self._tree()
        # Two passes: the first sizes every directory (sizes depend on names only), the second writes the records with the
        # sectors the first pass gave.
        var first_dir = 16 + 1 + (1 if self.boot_record_first else 0) + 1
        var placed = _Blocks()
        var next = first_dir
        for dir in dirs:
            var scratch_offset = UInt32(0)
            var records = self._records(dir, _Blocks(), _Blocks(), 0, scratch_offset)
            var bytes = len(layout(records))
            placed.put(dir.path, _to_u32(next), _to_u32(bytes))
            next += bytes // SECTOR
        var continuation_block = next
        next += 1
        var file_blocks = _Blocks()
        for i in range(len(self.paths)):
            file_blocks.put(self.paths[i], _to_u32(next), _to_u32(len(self.contents[i])))
            var sectors = (len(self.contents[i]) + SECTOR - 1) // SECTOR
            next += sectors if sectors > 1 else 1
        var image = List[UInt8](length=next * SECTOR, fill=UInt8(0))
        var descriptor_at = 16
        if self.boot_record_first:
            image[16 * SECTOR] = 0
            _put(image, 16 * SECTOR + 1, _bytes("CD001"))
            descriptor_at = 17
        var pvd = descriptor_at * SECTOR
        image[pvd] = 1
        _put(image, pvd + 1, _bytes("CD001"))
        image[pvd + 6] = 1
        _put(image, pvd + 80, both32(_to_u32(next)))
        image[pvd + 128] = 0
        image[pvd + 129] = 8
        image[pvd + 130] = 8
        image[pvd + 131] = 0
        var zero = List[UInt8]()
        zero.append(0)
        var root_record = record(placed.block_of(""), placed.size_of(""), 2, zero, List[UInt8]())
        _put(image, pvd + 156, root_record)
        var terminator = (descriptor_at + 1) * SECTOR
        image[terminator] = 255
        _put(image, terminator + 1, _bytes("CD001"))
        var continued = List[List[UInt8]]()
        var offset = UInt32(0)
        for dir in dirs:
            var records = self._records(dir, placed, file_blocks, _to_u32(continuation_block), offset)
            var laid = layout(records)
            _put(image, Int(placed.block_of(dir.path)) * SECTOR, laid)
            if self.continued_names:
                for name in dir.names:
                    continued.append(name_entries(name, self.split_names))
        if Int(offset) > SECTOR:
            raise Error("the continuation area is one sector")
        if self.continued_names:
            var at_offset = 0
            for names in continued:
                _put(image, continuation_block * SECTOR + at_offset, names)
                at_offset += len(names)
        for i in range(len(self.paths)):
            _put(image, Int(file_blocks.block_of(self.paths[i])) * SECTOR, self.contents[i])
        return image^
