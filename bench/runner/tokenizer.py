import hashlib
import json
from functools import lru_cache


TOKENIZER_VERSION = "0.12.0"
ENCODINGS = ("o200k_base", "cl100k_base")


def canonical_json(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False, sort_keys=True, allow_nan=False)


@lru_cache(maxsize=len(ENCODINGS))
def encoder(name):
    try:
        import tiktoken
    except ImportError as exc:
        raise RuntimeError("Install the pinned tokenizer with python3 -m pip install -r bench/runner/requirements.txt") from exc
    if tiktoken.__version__ != TOKENIZER_VERSION:
        raise RuntimeError(f"Expected tiktoken {TOKENIZER_VERSION}, found {tiktoken.__version__}")
    return tiktoken.get_encoding(name)


def measure(text):
    raw = text.encode("utf-8")
    return {"utf8_bytes": len(raw), **{name: len(encoder(name).encode_ordinary(text)) for name in ENCODINGS}}


def fingerprint(text):
    return {**measure(text), "sha256": hashlib.sha256(text.encode("utf-8")).hexdigest()}


def within_token_cap(measurement, maximum):
    return measurement["o200k_base"] <= maximum


def self_test():
    golden = canonical_json({"z": "你好 🌍", "a": [1, True]})
    if golden != '{"a":[1,true],"z":"你好 🌍"}' or measure(golden) != {
        "utf8_bytes": 32, "o200k_base": 12, "cl100k_base": 14,
    }:
        raise RuntimeError("Canonical JSON or tokenizer golden changed")
    exact = measure("Hello, world!")
    regression = measure("Hello, world! again")
    if exact != {"utf8_bytes": 13, "o200k_base": 4, "cl100k_base": 4} or regression != {
        "utf8_bytes": 19, "o200k_base": 5, "cl100k_base": 5,
    } or not within_token_cap(exact, 4) or within_token_cap(regression, 4):
        raise RuntimeError("Tokenizer +1 regression self-test failed")


if __name__ == "__main__":
    self_test()
    print("Exact tokenizer self-test passed.")
