"""Pure-Python stdlib reader for Chrome extension localStorage in LevelDB.

Reads `.log` (WAL) and `.ldb` (SSTable, including Snappy-compressed blocks)
without taking Chrome's LOCK file, by copying files to a temporary directory.
"""
import re
import shutil
import struct
import tempfile
from pathlib import Path

EXT_ID = "mmlmfjhmonkocbjadbfplnigmagldckm"
LOG_BLOCK_SIZE = 32768
LOG_HEADER_SIZE = 7
LDB_MAGIC = b"\x57\xfb\x80\x8b\x24\x75\x47\xdb"
TOKEN_PREFIX = "PLAYWRIGHT_MCP_EXTENSION_TOKEN="
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")


def normalize_token(raw):
    """Validate and normalize a 43-character Playwright Extension pairing token."""
    if isinstance(raw, bytes):
        text = raw.decode("utf-8", errors="ignore")
    elif isinstance(raw, str):
        text = raw
    else:
        return None
    text = text.strip()
    if text.startswith(TOKEN_PREFIX):
        text = text[len(TOKEN_PREFIX) :].strip()
        if len(text) >= 2 and text[0] == text[-1] and text[0] in ("'", '"'):
            text = text[1:-1].strip()
    return text if TOKEN_RE.fullmatch(text) else None


def _read_varint(buf, pos):
    """Decode an unsigned LEB128 varint from buf[pos:]. Returns (value, new_pos)."""
    result = 0
    shift = 0
    end = len(buf)
    while pos < end:
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not (byte & 0x80):
            return result, pos
        shift += 7
        if shift > 63:
            raise ValueError("varint overflow")
    raise ValueError("truncated varint")


def snappy_decompress(data):
    """Decompress a Snappy-compressed byte string (pure Python, stdlib only)."""
    if not data:
        return b""
    uncompressed_len, pos = _read_varint(data, 0)
    out = bytearray()
    end = len(data)

    while pos < end:
        tag = data[pos]
        pos += 1
        tag_type = tag & 0x03

        if tag_type == 0:
            # Literal
            length_code = tag >> 2
            if length_code < 60:
                length = length_code + 1
            else:
                extra_bytes = length_code - 59
                if pos + extra_bytes > end:
                    raise ValueError("truncated snappy literal length")
                length = int.from_bytes(data[pos : pos + extra_bytes], "little") + 1
                pos += extra_bytes
            if pos + length > end:
                raise ValueError("truncated snappy literal")
            out.extend(data[pos : pos + length])
            pos += length
        else:
            if tag_type == 1:
                length = ((tag >> 2) & 0x07) + 4
                if pos >= end:
                    raise ValueError("truncated snappy copy1")
                offset = ((tag & 0xE0) << 3) | data[pos]
                pos += 1
            elif tag_type == 2:
                length = (tag >> 2) + 1
                if pos + 2 > end:
                    raise ValueError("truncated snappy copy2")
                offset = int.from_bytes(data[pos : pos + 2], "little")
                pos += 2
            else:  # tag_type == 3
                length = (tag >> 2) + 1
                if pos + 4 > end:
                    raise ValueError("truncated snappy copy4")
                offset = int.from_bytes(data[pos : pos + 4], "little")
                pos += 4

            if offset == 0 or offset > len(out):
                raise ValueError("invalid snappy copy offset")

            if offset >= length:
                start = len(out) - offset
                out.extend(out[start : start + length])
            else:
                # Overlapping copy (run-length style)
                start = len(out) - offset
                remaining = length
                while remaining > 0:
                    chunk = min(remaining, offset)
                    out.extend(out[start : start + chunk])
                    remaining -= chunk

    if len(out) != uncompressed_len:
        raise ValueError(f"snappy length mismatch: expected {uncompressed_len}, got {len(out)}")
    return bytes(out)


def _parse_write_batch(record, target_key):
    """Parse a LevelDB WriteBatch payload and return matching (seq, val_type, val) tuples."""
    matches = []
    if len(record) < 12:
        return matches
    seq, count = struct.unpack_from("<QI", record, 0)
    pos = 12
    end = len(record)
    for i in range(count):
        if pos >= end:
            break
        val_type = record[pos]
        pos += 1
        try:
            key_len, pos = _read_varint(record, pos)
            if pos + key_len > end:
                break
            key = record[pos : pos + key_len]
            pos += key_len
            if val_type == 1:  # Put
                val_len, pos = _read_varint(record, pos)
                if pos + val_len > end:
                    break
                val = record[pos : pos + val_len]
                pos += val_len
                if key == target_key:
                    matches.append((seq + i, 1, val))
            elif val_type == 0:  # Delete
                if key == target_key:
                    matches.append((seq + i, 0, b""))
            else:
                break
        except ValueError:
            break
    return matches


def parse_log_file(path, target_key):
    """Parse a LevelDB .log (WAL) file for entries matching target_key."""
    data = Path(path).read_bytes()
    matches = []
    pos = 0
    end = len(data)
    fragment = bytearray()
    in_fragment = False

    while pos < end:
        block_offset = pos % LOG_BLOCK_SIZE
        leftover = LOG_BLOCK_SIZE - block_offset
        if leftover < LOG_HEADER_SIZE:
            pos += leftover
            continue
        if pos + LOG_HEADER_SIZE > end:
            break

        _crc, length, rec_type = struct.unpack_from("<IHB", data, pos)
        pos += LOG_HEADER_SIZE

        if rec_type == 0 and length == 0:
            # Zero-padded remainder of block
            pos += LOG_BLOCK_SIZE - (pos % LOG_BLOCK_SIZE)
            continue

        if pos + length > end:
            break
        payload = data[pos : pos + length]
        pos += length

        if rec_type == 1:  # FULL
            fragment.clear()
            in_fragment = False
            matches.extend(_parse_write_batch(payload, target_key))
        elif rec_type == 2:  # FIRST
            fragment = bytearray(payload)
            in_fragment = True
        elif rec_type == 3:  # MIDDLE
            if in_fragment:
                fragment.extend(payload)
        elif rec_type == 4:  # LAST
            if in_fragment:
                fragment.extend(payload)
                matches.extend(_parse_write_batch(bytes(fragment), target_key))
                fragment.clear()
                in_fragment = False
        else:
            fragment.clear()
            in_fragment = False

    return matches


def _read_ldb_block(data, offset, size):
    """Read and optionally Snappy-decompress a LevelDB SSTable block."""
    if offset + size + 5 > len(data):
        raise ValueError("block out of range")
    raw = data[offset : offset + size]
    compression = data[offset + size]
    if compression == 0:
        return raw
    if compression == 1:
        return snappy_decompress(raw)
    raise ValueError(f"unsupported compression type: {compression}")


def _iter_block_entries(block):
    """Iterate over (key, value) pairs in a LevelDB SSTable block."""
    if len(block) < 4:
        return
    (num_restarts,) = struct.unpack_from("<I", block, len(block) - 4)
    entries_end = len(block) - 4 - 4 * num_restarts
    if entries_end < 0:
        return
    pos = 0
    prev_key = b""
    while pos < entries_end:
        try:
            shared, pos = _read_varint(block, pos)
            non_shared, pos = _read_varint(block, pos)
            val_len, pos = _read_varint(block, pos)
        except ValueError:
            break
        if pos + non_shared + val_len > entries_end:
            break
        key = prev_key[:shared] + block[pos : pos + non_shared]
        pos += non_shared
        val = block[pos : pos + val_len]
        pos += val_len
        prev_key = key
        yield key, val


def parse_ldb_file(path, target_key):
    """Parse a LevelDB .ldb (SSTable) file for entries matching target_key."""
    data = Path(path).read_bytes()
    matches = []
    if len(data) < 48:
        return matches
    footer = data[-48:]
    if footer[-8:] != LDB_MAGIC:
        return matches

    try:
        # Footer: metaindex_handle (offset, size), index_handle (offset, size)
        _, pos = _read_varint(footer, 0)
        _, pos = _read_varint(footer, pos)
        index_offset, pos = _read_varint(footer, pos)
        index_size, _ = _read_varint(footer, pos)
        index_block = _read_ldb_block(data, index_offset, index_size)
    except ValueError:
        return matches

    for _index_key, handle_bytes in _iter_block_entries(index_block):
        try:
            blk_offset, hpos = _read_varint(handle_bytes, 0)
            blk_size, _ = _read_varint(handle_bytes, hpos)
            data_block = _read_ldb_block(data, blk_offset, blk_size)
        except ValueError:
            continue
        for internal_key, val in _iter_block_entries(data_block):
            if len(internal_key) < 8:
                continue
            user_key = internal_key[:-8]
            if user_key != target_key:
                continue
            (tag,) = struct.unpack_from("<Q", internal_key, len(internal_key) - 8)
            val_type = tag & 0xFF
            seq = tag >> 8
            matches.append((seq, val_type, val))

    return matches


def decode_localstorage_value(raw):
    """Decode a Chrome LevelDB localStorage value (handles 0x01 Latin-1 and 0x00 UTF-16LE)."""
    if not raw:
        return None
    prefix = raw[0]
    payload = raw[1:]
    if prefix == 0x01:
        return payload.decode("latin-1")
    if prefix == 0x00:
        return payload.decode("utf-16-le", errors="ignore")
    return raw.decode("utf-8", errors="ignore")


def extension_storage_key(ext_id=EXT_ID, key_name="auth-token"):
    """Build the Chrome localStorage LevelDB key for an extension."""
    return f"_chrome-extension://{ext_id}\x00\x01{key_name}".encode("ascii")


def read_extension_auth_token(profile_dir, ext_id=EXT_ID, key_name="auth-token"):
    """Read and validate the newest extension auth-token from a Chrome profile's LevelDB.

    Copies `.log` and `.ldb` files to a temporary directory so Chrome's LOCK is never touched.
    Returns the validated 43-character token string, or None if not found/deleted/invalid.
    """
    leveldb_dir = Path(profile_dir) / "Local Storage" / "leveldb"
    if not leveldb_dir.is_dir():
        return None

    target_key = extension_storage_key(ext_id=ext_id, key_name=key_name)
    entries = []

    with tempfile.TemporaryDirectory(prefix="mcl-ldb-") as tmp:
        tmp_dir = Path(tmp)
        for src in leveldb_dir.iterdir():
            if src.suffix not in (".log", ".ldb"):
                continue
            if not src.is_file():
                continue
            dst = tmp_dir / src.name
            try:
                shutil.copy2(src, dst)
            except OSError:
                continue

        for path in sorted(tmp_dir.iterdir()):
            try:
                if path.suffix == ".ldb":
                    entries.extend(parse_ldb_file(path, target_key))
                elif path.suffix == ".log":
                    entries.extend(parse_log_file(path, target_key))
            except OSError:
                continue

    if not entries:
        return None

    # Take the entry with the highest sequence number.
    best_seq, best_type, best_val = max(entries, key=lambda item: item[0])
    if best_type != 1:
        return None
    decoded = decode_localstorage_value(best_val)
    return normalize_token(decoded)
