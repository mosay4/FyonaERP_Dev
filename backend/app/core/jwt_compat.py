"""JWT for FYONA, on PyJWT (security round 06-12).

python-jose had known vulnerabilities with no fixed release (it also pulled
in ecdsa and an old pyasn1), so the server moved to PyJWT, which it already
used for Apple purchases. Tokens are plain HS256 JWS either way: tokens
issued before the switch keep working.

The surface mirrors what the code used from jose (`jwt.encode/decode`,
`get_unverified_claims/header`, `JWTError`, `ExpiredSignatureError`), so
every call site keeps its exact behaviour. Algorithms are always pinned by
the caller; `none` is never accepted for verification.
"""
from __future__ import annotations

from typing import Any, Iterable, Optional

import jwt as _pyjwt

JWTError = _pyjwt.PyJWTError
ExpiredSignatureError = _pyjwt.ExpiredSignatureError


class _Jwt:
    @staticmethod
    def encode(claims: dict, key: Any, algorithm: str = "HS256",
               headers: Optional[dict] = None) -> str:
        return _pyjwt.encode(dict(claims), key, algorithm=algorithm, headers=headers)

    @staticmethod
    def decode(token: Any, key: Any, algorithms: Optional[Iterable[str]] = None,
               options: Optional[dict] = None, audience: Any = None,
               issuer: Any = None, subject: Optional[str] = None) -> dict:
        algs = [a for a in (algorithms or []) if str(a).lower() != "none"]
        if not algs:
            raise _pyjwt.InvalidAlgorithmError("an algorithm must be pinned")
        if isinstance(token, bytes):
            token = token.decode("ascii", "replace")
        if not isinstance(token, str):
            raise _pyjwt.DecodeError("token must be a string")
        opts = {"verify_sub": False, "verify_jti": False, **(options or {})}
        claims = _pyjwt.decode(token, key, algorithms=algs, options=opts,
                               audience=audience, issuer=issuer)
        if subject is not None and claims.get("sub") != subject:
            raise _pyjwt.InvalidTokenError("invalid subject")
        return claims

    @staticmethod
    def get_unverified_claims(token: str) -> dict:
        return _pyjwt.decode(token, options={"verify_signature": False})

    @staticmethod
    def get_unverified_header(token: str) -> dict:
        return _pyjwt.get_unverified_header(token)


jwt = _Jwt()

__all__ = ["jwt", "JWTError", "ExpiredSignatureError"]
