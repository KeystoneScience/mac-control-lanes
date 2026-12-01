import struct
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))

import chrome_leveldb


def _encode_varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def _snappy_compress_simple(data):
    """Minimal valid Snappy encoder supporting literals and a 1-byte/2-byte copy for test fixtures."""
    out = bytearray(_encode_varint(len(data)))
    # Emit as literal chunks of <= 60 bytes so we exercise literal decoding,
    # or if data has a repeated 8-byte suffix, emit a copy-1 tag.
    pos = 0
    n = len(data)
    while pos < n:
        # Look for a simple backreference of length >= 4 within 2047 bytes
        found = False
        if pos >= 4:
            window_start = max(0, pos - 2047)
            chunk = data[pos : pos + 11]
            if len(chunk) >= 4:
                idx = data.find(chunk[:4], window_start, pos)
                if idx != -1:
                    match_len = 4
                    while (
                        match_len < 11
                        and pos + match_len < n
                        and data[idx + match_len] == data[pos + match_len]
                    ):
                        match_len += 1
                    offset = pos - idx
                    tag = 1 | ((match_len - 4) << 2) | ((offset >> 8) << 5)
                    out.append(tag)
                    out.append(offset & 0xFF)
                    pos += match_len
                    found = True
        if not found:
            lit_len = min(60, n - pos)
            out.append((lit_len - 1) << 2)
            out.extend(data[pos : pos + lit_len])
            pos += lit_len
    return bytes(out)


def _make_log_record(seq, ops):
    """Build a LevelDB WAL FULL record containing a WriteBatch."""
    batch = bytearray(struct.pack("<QI", seq, len(ops)))
    for op_type, key, val in ops:
        batch.append(op_type)
        batch.extend(_encode_varint(len(key)))
        batch.extend(key)
        if op_type == 1:
            batch.extend(_encode_varint(len(val)))
            batch.extend(val)
    header = struct.pack("<IHB", 0, len(batch), 1)  # crc=0, len, FULL=1
    return header + bytes(batch)


def _make_ldb_block(entries):
    """Build an uncompressed LevelDB SSTable block from sorted (key, val) pairs."""
    buf = bytearray()
    prev = b""
    for key, val in entries:
        shared = 0
        while shared < len(prev) and shared < len(key) and prev[shared] == key[shared]:
            shared += 1
        non_shared = len(key) - shared
        buf.extend(_encode_varint(shared))
        buf.extend(_encode_varint(non_shared))
        buf.extend(_encode_varint(len(val)))
        buf.extend(key[shared:])
        buf.extend(val)
        prev = key
    # 1 restart point at offset 0
    buf.extend(struct.pack("<II", 0, 1))
    return bytes(buf)


def _make_ldb_file(entries, compress=True):
    """Build a minimal valid LevelDB .ldb SSTable file."""
    data_block = _make_ldb_block(entries)
    if compress:
        data_payload = _snappy_compress_simple(data_block)
        comp_type = 1
    else:
        data_payload = data_block
        comp_type = 0
    out = bytearray()
    data_offset = 0
    data_size = len(data_payload)
    out.extend(data_payload)
    out.append(comp_type)
    out.extend(b"\x00\x00\x00\x00")  # crc

    # Index block pointing to the single data block
    handle = _encode_varint(data_offset) + _encode_varint(data_size)
    last_key = entries[-1][0] if entries else b""
    index_block = _make_ldb_block([(last_key, handle)])
    index_offset = len(out)
    index_size = len(index_block)
    out.extend(index_block)
    out.append(0)  # uncompressed
    out.extend(b"\x00\x00\x00\x00")

    # Footer (48 bytes): metaindex_handle (0, 0), index_handle, padding, magic
    footer = bytearray()
    footer.extend(_encode_varint(0) + _encode_varint(0))
    footer.extend(_encode_varint(index_offset) + _encode_varint(index_size))
    footer.extend(b"\x00" * (40 - len(footer)))
    footer.extend(chrome_leveldb.LDB_MAGIC)
    out.extend(footer)
    return bytes(out)


class ChromeLevelDBTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.profile_dir = Path(self.tmp.name) / "Profile 1"
        self.ldb_dir = self.profile_dir / "Local Storage" / "leveldb"
        self.ldb_dir.mkdir(parents=True)
        self.key = chrome_leveldb.extension_storage_key()

    def test_snappy_decompress_literals_and_copies(self):
        sample = b"hello world! " * 10 + b"PlaywrightToken1234567890"
        compressed = _snappy_compress_simple(sample)
        self.assertEqual(chrome_leveldb.snappy_decompress(compressed), sample)

    def test_log_fixture_latin1_and_utf16le_and_latest_seq(self):
        old_tok = "a" * 43
        new_tok = "B" * 20 + "c" * 10 + "9" * 10 + "_-Z"
        self.assertEqual(len(new_tok), 43)

        rec1 = _make_log_record(10, [(1, self.key, b"\x01" + old_tok.encode("latin-1"))])
        rec2 = _make_log_record(25, [(1, self.key, b"\x00" + new_tok.encode("utf-16-le"))])
        (self.ldb_dir / "000003.log").write_bytes(rec1 + rec2)

        got = chrome_leveldb.read_extension_auth_token(self.profile_dir)
        self.assertEqual(got, new_tok)

    def test_snappy_ldb_fixture_and_log_override(self):
        ldb_tok = "L" * 43
        log_tok = "W" * 43

        internal_key = self.key + struct.pack("<Q", (50 << 8) | 1)
        ldb_bytes = _make_ldb_file([(internal_key, b"\x01" + ldb_tok.encode("latin-1"))], compress=True)
        (self.ldb_dir / "000005.ldb").write_bytes(ldb_bytes)

        # Without a newer .log entry, reads from snappy-compressed .ldb
        self.assertEqual(chrome_leveldb.read_extension_auth_token(self.profile_dir), ldb_tok)

        # With a newer .log entry (seq 60 > 50), .log wins
        rec = _make_log_record(60, [(1, self.key, b"\x01" + log_tok.encode("latin-1"))])
        (self.ldb_dir / "000006.log").write_bytes(rec)
        self.assertEqual(chrome_leveldb.read_extension_auth_token(self.profile_dir), log_tok)

        # A newer Delete (seq 70) returns None
        del_rec = _make_log_record(70, [(0, self.key, b"")])
        (self.ldb_dir / "000007.log").write_bytes(del_rec)
        self.assertIsNone(chrome_leveldb.read_extension_auth_token(self.profile_dir))

    def test_decode_localstorage_value_encodings(self):
        tok = "X" * 43
        self.assertEqual(chrome_leveldb.decode_localstorage_value(b"\x01" + tok.encode("latin-1")), tok)
        self.assertEqual(chrome_leveldb.decode_localstorage_value(b"\x00" + tok.encode("utf-16-le")), tok)
        self.assertIsNone(chrome_leveldb.decode_localstorage_value(b""))


if __name__ == "__main__":
    unittest.main()
