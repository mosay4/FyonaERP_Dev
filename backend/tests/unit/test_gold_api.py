"""FYONA /gold router: authenticated forwarding to the local gold service
(fake service via httpx.MockTransport), caching, rate limit, 503 when the
service is down (never a fake price), advice body forwarded, not cached."""
import json
from uuid import uuid4

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from app.api import deps
from app.api.v1 import gold


class FakeService:
    def __init__(self):
        self.calls = []
        self.down = False
        self.status = 200

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.calls.append((request.method, request.url.path, dict(request.url.params),
                           request.content.decode() or None))
        if self.down:
            raise httpx.ConnectError("refused", request=request)
        if self.status != 200:
            return httpx.Response(self.status, json={"ok": False, "error": {"code": "NO_PRICE", "message": "x"}})
        p = request.url.path
        if p == "/v1/price":
            cur = request.url.params.get("currency", "USD")
            if cur == "XYZ":
                return httpx.Response(400, json={"ok": False, "error": {"code": "UNKNOWN_CURRENCY",
                                                                       "message": "unknown currency XYZ"}})
            return httpx.Response(200, json={"ok": True, "data": {"currency": cur, "spot_usd_oz": 4000.0,
                                                                  "status": "live"}})
        if p == "/v1/advice":
            body = json.loads(request.content)
            return httpx.Response(200, json={"ok": True, "data": {"action": "no_recommendation",
                                                                  "question": body["question"]}})
        return httpx.Response(200, json={"ok": True, "data": {"path": p}})


@pytest.fixture
def client():
    fake = FakeService()
    gold.set_transport(httpx.MockTransport(fake))
    app = FastAPI()
    app.include_router(gold.router, prefix="/api/v1")
    user = uuid4()
    app.dependency_overrides[deps.get_current_user_uuid] = lambda: user
    yield TestClient(app), fake, app
    gold.set_transport(None)


def test_requires_authentication():
    gold.set_transport(httpx.MockTransport(FakeService()))
    app = FastAPI()
    app.include_router(gold.router, prefix="/api/v1")
    from app.core.database import get_db
    app.dependency_overrides[get_db] = lambda: None
    r = TestClient(app).get("/api/v1/gold/price")
    assert r.status_code in (401, 403)
    gold.set_transport(None)


def test_price_forwarded_and_cached(client):
    c, fake, _ = client
    r = c.get("/api/v1/gold/price?currency=sar")
    assert r.status_code == 200
    body = r.json()
    assert body["success"] is True and body["data"]["currency"] == "SAR"
    assert fake.calls[-1][:3] == ("GET", "/v1/price", {"currency": "SAR"})
    c.get("/api/v1/gold/price?currency=SAR")
    assert len(fake.calls) == 1  # served from the short cache
    c.get("/api/v1/gold/price?currency=EGP")
    assert len(fake.calls) == 2


def test_other_endpoints_forward(client):
    c, fake, _ = client
    for path, svc in (("history?range=1y&currency=SAR", "/v1/history"), ("analysis", "/v1/analysis"),
                      ("making-charge?country=SA&karat=21K&grams=10&type=jewelry&currency=SAR",
                       "/v1/making-charge"),
                      ("events?since=100", "/v1/events"), ("currencies", "/v1/currencies"),
                      ("health", "/v1/health")):
        r = c.get(f"/api/v1/gold/{path}")
        assert r.status_code == 200 and r.json()["data"]["path"] == svc


def test_service_down_is_503_never_a_price(client):
    c, fake, _ = client
    fake.down = True
    r = c.get("/api/v1/gold/price?currency=USD")
    assert r.status_code == 503
    assert r.json()["detail"]["code"] == "GOLD_SERVICE_UNAVAILABLE"
    assert "spot_usd_oz" not in r.text
    fake.down = False
    fake.status = 500
    r = c.get("/api/v1/gold/analysis")
    assert r.status_code == 503 and r.json()["detail"]["code"] == "GOLD_SERVICE_UNAVAILABLE"
    fake.status = 503
    r = c.get("/api/v1/gold/health")
    assert r.status_code == 503 and r.json()["detail"]["code"] == "NO_PRICE"


def test_service_errors_keep_their_code(client):
    c, _, _ = client
    r = c.get("/api/v1/gold/price?currency=XYZ")
    assert r.status_code == 400 and r.json()["detail"]["code"] == "UNKNOWN_CURRENCY"
    r = c.get("/api/v1/gold/price?currency=SA1R")
    assert r.status_code == 400


def test_advice_forwarded_not_cached(client):
    c, fake, _ = client
    body = {"question": "sell", "position": {"currency": "SAR",
                                             "holdings": [{"karat": "21K", "grams": 3, "avg_cost": 380}]}}
    for _ in range(2):
        r = c.post("/api/v1/gold/advice", json=body)
        assert r.status_code == 200 and r.json()["data"]["question"] == "sell"
    posts = [x for x in fake.calls if x[0] == "POST"]
    assert len(posts) == 2 and json.loads(posts[0][3]) == body
    assert not any("advice" in k for k in gold._cache)


def test_rate_limit_per_user(client, monkeypatch):
    c, _, _ = client
    monkeypatch.setattr(gold.settings, "GOLD_RATE_LIMIT_PER_MIN", 5)
    codes = [c.get("/api/v1/gold/price").status_code for _ in range(7)]
    assert codes[:5] == [200] * 5 and codes[5] == 429
    r = c.get("/api/v1/gold/price")
    assert r.json()["detail"]["code"] == "GOLD_RATE_LIMITED" and r.json()["detail"]["retry_after"] >= 1


def test_gold_parked_by_default():
    """Owner 06-12: Gold Wallet is parked — no routes, no Sara tools."""
    from app.core.config import settings
    from app.domain.services import sara_agent_service as smod
    assert settings.GOLD_FEATURE_ENABLED is False
    names = {t["function"]["name"] for t in smod.APP_TOOLS}
    assert not names & smod._GOLD_TOOL_NAMES
