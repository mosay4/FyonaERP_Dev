"""Security round 06-12: the Google tokeninfo fallback of /auth/firebase must
not accept a Google ID token that was issued to another app."""
from types import SimpleNamespace

from app.core import firebase
from app.core.config import settings


def _fake(monkeypatch, claims):
    monkeypatch.setattr(firebase.httpx, "get", lambda *a, **k: SimpleNamespace(
        status_code=200, json=lambda: claims, text=""))


def _claims(**over):
    base = {"aud": settings.GOOGLE_WEB_CLIENT_ID, "iss": "https://accounts.google.com",
            "email": "Someone@Example.test", "email_verified": "true", "sub": "123"}
    return {**base, **over}


def test_tokens_of_fyona_clients_are_accepted(monkeypatch):
    for aud in (settings.GOOGLE_WEB_CLIENT_ID, settings.GOOGLE_IOS_CLIENT_ID):
        _fake(monkeypatch, _claims(aud=aud))
        got = firebase._verify_via_google_tokeninfo("t")
        assert got and got["email"] == "someone@example.test"


def test_foreign_unverified_or_forged_issuer_tokens_are_refused(monkeypatch):
    for bad in (_claims(aud="999-other-app.apps.googleusercontent.com"),
                _claims(aud=""), _claims(iss="https://evil.example"),
                _claims(email_verified="false")):
        _fake(monkeypatch, bad)
        assert firebase._verify_via_google_tokeninfo("t") is None
