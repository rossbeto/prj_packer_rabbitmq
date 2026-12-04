import base64
import hashlib

import pytest
from hypothesis import given
from hypothesis import strategies as st
from rmqdefs.hashing import ALGORITHMS, SALT_BYTES, hash_password, verify_password

ALGS = sorted(ALGORITHMS)


def test_known_vector_recomputed_from_the_decoded_salt() -> None:
    salt = b"\x01\x02\x03\x04"
    h = hash_password("secret", salt=salt)
    raw = base64.b64decode(h)
    assert raw[:SALT_BYTES] == salt
    assert raw[SALT_BYTES:] == hashlib.sha256(salt + b"secret").digest()
    assert len(raw) == SALT_BYTES + 32


def test_sha512_layout() -> None:
    raw = base64.b64decode(hash_password("x", "rabbit_password_hashing_sha512"))
    assert len(raw) == SALT_BYTES + 64
    assert raw[SALT_BYTES:] == hashlib.sha512(raw[:SALT_BYTES] + b"x").digest()


def test_random_salt_differs() -> None:
    assert hash_password("same") != hash_password("same")


@pytest.mark.parametrize("bad", ["rabbit_password_hashing_md5", "sha256", ""])
def test_unsupported_algorithms(bad: str) -> None:
    with pytest.raises(ValueError, match="unsupported"):
        hash_password("x", bad)


def test_salt_length_is_enforced() -> None:
    with pytest.raises(ValueError, match="4 bytes"):
        hash_password("x", salt=b"123")


@pytest.mark.parametrize("junk", ["", "not base64!", base64.b64encode(b"abc").decode()])
def test_verify_rejects_malformed_hashes(junk: str) -> None:
    assert not verify_password("x", junk)


@given(password=st.text(min_size=1), alg=st.sampled_from(ALGS), salt=st.binary(min_size=4, max_size=4))
def test_roundtrip(password: str, alg: str, salt: bytes) -> None:
    h = hash_password(password, alg, salt)
    assert verify_password(password, h, alg)
    assert not verify_password(password + "x", h, alg)
