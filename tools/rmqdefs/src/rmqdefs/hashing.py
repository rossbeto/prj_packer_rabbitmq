"""RabbitMQ's internal password hashing (rabbit_password_hashing_sha256 / _sha512).

The stored form is base64(salt + H(salt + utf8(password))) with a 4-byte random salt: the format
`rabbitmqctl export_definitions` writes and `import_definitions` reads. Cross-checked against a
real broker in L2 (`rabbitmqctl authenticate_user`, tests/container/in/30-first-boot.sh).
"""

import base64
import hashlib
import hmac
import secrets

SALT_BYTES = 4
ALGORITHMS = {
    "rabbit_password_hashing_sha256": "sha256",
    "rabbit_password_hashing_sha512": "sha512",
}
DEFAULT_ALGORITHM = "rabbit_password_hashing_sha256"


def _digest(algorithm: str, data: bytes) -> bytes:
    try:
        name = ALGORITHMS[algorithm]
    except KeyError:
        raise ValueError(f"unsupported hashing_algorithm {algorithm!r}") from None
    return hashlib.new(name, data).digest()


def hash_password(password: str, algorithm: str = DEFAULT_ALGORITHM, salt: bytes | None = None) -> str:
    """The password_hash value for `password`. `salt` is for tests only; production uses a random one."""
    if salt is None:
        salt = secrets.token_bytes(SALT_BYTES)
    if len(salt) != SALT_BYTES:
        raise ValueError(f"the salt must be {SALT_BYTES} bytes")
    return base64.b64encode(salt + _digest(algorithm, salt + password.encode("utf-8"))).decode("ascii")


def verify_password(password: str, password_hash: str, algorithm: str = DEFAULT_ALGORITHM) -> bool:
    """True if `password_hash` (as stored by RabbitMQ) is the hash of `password`."""
    try:
        raw = base64.b64decode(password_hash, validate=True)
    except ValueError:
        return False
    salt, stored = raw[:SALT_BYTES], raw[SALT_BYTES:]
    if len(salt) != SALT_BYTES:
        return False
    return hmac.compare_digest(stored, _digest(algorithm, salt + password.encode("utf-8")))
