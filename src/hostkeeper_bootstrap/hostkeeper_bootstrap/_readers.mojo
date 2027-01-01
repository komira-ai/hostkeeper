# =============================================================================
# _readers.mojo -- reads of a parsed TOML value and of a property list that answer nothing, never an error, for a value of another kind.
# =============================================================================
#
# komira's `toml` and `plist` accessors raise when a value is of another kind than the one asked for. The settings check the kind they
# need and read what they found, so each read here is one accessor and an answer of nothing when it did not hold. No module of the package
# catches an error of komira's anywhere else.
# =============================================================================

from plist import PlistValue
from toml import TomlValue


def member(table: TomlValue, key: String) -> Optional[TomlValue]:
    """The value of `key` in `table`; nothing when `table` is no table or has no such key."""
    try:
        return Optional[TomlValue](table.get(key).copy())
    except:
        return Optional[TomlValue]()


def element(array: TomlValue, index: Int) -> Optional[TomlValue]:
    """Element `index` of `array`; nothing when `array` is no array or is shorter."""
    try:
        return Optional[TomlValue](array.at(index).copy())
    except:
        return Optional[TomlValue]()


def key_list(table: TomlValue) -> List[String]:
    """The keys of `table`; none when it is no table."""
    try:
        return table.keys()
    except:
        return List[String]()


def text_of(value: TomlValue) -> Optional[String]:
    """The text of a string; nothing for another kind."""
    try:
        return Optional[String](value.as_string())
    except:
        return Optional[String]()


def int_of(value: TomlValue) -> Optional[Int64]:
    """The value of an integer; nothing for another kind."""
    try:
        return Optional[Int64](value.as_int())
    except:
        return Optional[Int64]()


def bool_of(value: TomlValue) -> Optional[Bool]:
    """The value of a boolean; nothing for another kind."""
    try:
        return Optional[Bool](value.as_bool())
    except:
        return Optional[Bool]()


def plist_keys(value: PlistValue) -> List[String]:
    """The keys of a dictionary; none for another kind."""
    try:
        return value.keys()
    except:
        return List[String]()


def plist_child(value: PlistValue, key: String) -> Optional[PlistValue]:
    """The value of `key` in a dictionary; nothing for another kind or a key it lacks."""
    try:
        return Optional[PlistValue](value.get(key).copy())
    except:
        return Optional[PlistValue]()


def plist_item(value: PlistValue, index: Int) -> Optional[PlistValue]:
    """Item `index` of an array; nothing for another kind or an index past its end."""
    try:
        return Optional[PlistValue](value.at(index).copy())
    except:
        return Optional[PlistValue]()


def plist_text(value: PlistValue) -> Optional[String]:
    """The text of a string; nothing for another kind."""
    try:
        return Optional[String](value.as_string())
    except:
        return Optional[String]()


def plist_flag(value: PlistValue) -> Optional[Bool]:
    """The value of a boolean; nothing for another kind."""
    try:
        return Optional[Bool](value.as_bool())
    except:
        return Optional[Bool]()


def plist_int(value: PlistValue) -> Optional[Int64]:
    """The value of an integer that fits 64 bits signed; nothing for another kind or a larger one."""
    try:
        return Optional[Int64](value.as_signed())
    except:
        return Optional[Int64]()
