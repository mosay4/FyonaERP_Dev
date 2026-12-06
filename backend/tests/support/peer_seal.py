"""Reference implementation of the sealed debt copy (security round 06-12).

Same format as lib/core/security/peer_sealed_box.dart: a random AES-256-GCM
content key encrypts the copy (AAD binds link and operation); the key is
wrapped for each recipient device with X25519 (fresh ephemeral key) + HKDF-
SHA256 + AES-256-GCM. Used by the server tests and to produce the vector the
Dart test opens, so both sides provably speak the same format.
"""
from __future__ import annotations

import base64
import os

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

ALG = "X25519-HKDF-SHA256-A256GCM"
b64 = lambda b: base64.b64encode(b).decode()  # noqa: E731


def raw_public(private: X25519PrivateKey) -> bytes:
    return private.public_key().public_bytes(serialization.Encoding.Raw,
                                             serialization.PublicFormat.Raw)


def _kek(shared: bytes, epk: bytes, rpk: bytes, device: str, link: str, op: str) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=epk + rpk,
                info=f"fyona-peer-wrap-v1|{device}|{link}|{op}".encode()).derive(shared)


def seal(plain: bytes, recipients: dict[str, bytes], link: str, op: str) -> dict:
    cek, nonce = AESGCM.generate_key(256), os.urandom(12)
    body = AESGCM(cek).encrypt(nonce, plain, f"fyona-peer-v1|{link}|{op}".encode())
    keys = {}
    for device, rpk in recipients.items():
        eph = X25519PrivateKey.generate()
        epk = raw_public(eph)
        shared = eph.exchange(X25519PublicKey.from_public_bytes(rpk))
        wn = os.urandom(12)
        keys[device] = {"e": b64(epk), "n": b64(wn),
                        "w": b64(AESGCM(_kek(shared, epk, rpk, device, link, op)).encrypt(wn, cek, None))}
    return {"v": 1, "alg": ALG, "n": b64(nonce), "c": b64(body), "k": keys}


def open_sealed(env: dict, private: X25519PrivateKey, device: str, link: str, op: str) -> bytes:
    wrap = env["k"][device]
    epk = base64.b64decode(wrap["e"])
    shared = private.exchange(X25519PublicKey.from_public_bytes(epk))
    cek = AESGCM(_kek(shared, epk, raw_public(private), device, link, op)).decrypt(
        base64.b64decode(wrap["n"]), base64.b64decode(wrap["w"]), None)
    return AESGCM(cek).decrypt(base64.b64decode(env["n"]), base64.b64decode(env["c"]),
                               f"fyona-peer-v1|{link}|{op}".encode())
