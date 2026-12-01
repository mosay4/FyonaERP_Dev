"""FYONA Bank Logo Engine (owner, 01-12): the right logo, or none.

Matching runs on the real directory; the outside world (App Store, official
websites, Wikimedia) is a mock — nothing leaves the process.
"""

from __future__ import annotations

import io
import json

import httpx
import pytest
import pytest_asyncio
from PIL import Image
from sqlalchemy.ext.asyncio import create_async_engine

from app.domain.services import bank_logo_engine as eng

_REAL_PUBLIC = eng._public_host


def _png(w=256, h=256, flat=False, alpha=False) -> bytes:
    im = Image.new("RGBA" if alpha else "RGB", (w, h), (0, 0, 0, 0) if alpha else (255, 255, 255))
    if not flat:
        for x in range(w // 4, 3 * w // 4):
            for y in range(h // 3, 2 * h // 3):
                im.putpixel((x, y), (150, 20, 40, 255) if alpha else (150, 20, 40))
    b = io.BytesIO()
    im.save(b, "PNG")
    return b.getvalue()


# ── matching ──

@pytest.mark.parametrize("typed,expected", [
    ("الكريمي", "ye-al-kuraimi-islamic-microfinance-bank"),
    ("بنك الكريمى", "ye-al-kuraimi-islamic-microfinance-bank"),        # ى for ي
    ("Kuraimi", "ye-al-kuraimi-islamic-microfinance-bank"),
    ("مصرف الراجحي", "sa-al-rajhi-bank"),
    ("الراجحى", "sa-al-rajhi-bank"),
    ("Al Rajhi Bnak", "sa-al-rajhi-bank"),                            # typo
    ("Alrajhi", "sa-al-rajhi-bank"),
    ("بنك التضامن", "ye-tadhamon-bank"),
    ("YKB", "ye-yemen-kuwait-bank"),                                   # abbreviation
    ("بنك اليمن و الكويت", "ye-yemen-kuwait-bank"),
    ("جوالي", "ye-jawali"),
    ("فلوسك", "ye-floosak"),
    ("Western Unoin", "global-western-union"),                          # typo
    ("ويسترن يونيون", "global-western-union"),
    ("PayPal", "global-paypal"),
    ("بنك الكويت الوطني", "kw-national-bank-of-kuwait"),
    ("الإنماء", "sa-alinma-bank"),
])
def test_match_finds_the_institution(typed, expected):
    m = eng.match(typed, None)
    assert m.entry is not None, (typed, m.candidates[:3])
    assert m.entry["id"] == expected


@pytest.mark.parametrize("typed", [
    "بنك",                 # just «bank»
    "البنك الأهلي",        # Saudi? Egyptian? Yemeni? — ambiguous across countries
    "حسابي الخاص",         # not an institution
    "الوطني",              # NBK / National Bank of Oman / ...
    "xyz",
])
def test_doubt_gives_no_institution(typed):
    assert eng.match(typed, None).entry is None


def test_country_breaks_a_tie_between_namesakes():
    # «البنك الأهلي» in Yemen is the National Bank of Yemen…
    m = eng.match("البنك الأهلي اليمني", "YE")
    assert m.entry and m.entry["id"] == "ye-national-bank-of-yemen"
    # …and the Egyptian one stays Egyptian.
    m = eng.match("البنك الأهلي المصري", "YE")
    assert m.entry and m.entry["id"] == "eg-national-bank-of-egypt"


def test_wallets_are_not_their_operators():
    # Mahfathati is Tadhamon's wallet, not the bank itself.
    m = eng.match("Mahfathati", "YE")
    assert m.entry and m.entry["id"] == "ye-mahfathati"


@pytest.mark.parametrize("typed", ["كاش", "Cash", "محفظتي", "الصندوق", "خزينة", "حسابي", "بنك"])
def test_own_money_places_never_get_a_logo(typed):
    # The personal cash account is «كاش»: never the Yemeni «Cash» wallet.
    assert eng.match(typed, "YE").entry is None


# ── image normalisation ──

def test_normalise_square_icon_and_wide_logo():
    out = Image.open(io.BytesIO(eng.normalise(_png())))
    assert out.size == (eng.LOGO_PX, eng.LOGO_PX)
    wide = Image.open(io.BytesIO(eng.normalise(_png(600, 200, alpha=True))))
    assert wide.size == (eng.LOGO_PX, eng.LOGO_PX)
    assert wide.getpixel((2, 2))[3] == 0           # padded, transparent corners


def test_normalise_refuses_tiny_flat_or_broken():
    assert eng.normalise(_png(32, 32)) is None
    assert eng.normalise(_png(flat=True)) is None
    assert eng.normalise(b"<html>not an image</html>") is None


# ── sources against a mocked internet ──

KURAIMI = "ye-al-kuraimi-islamic-microfinance-bank"


def _client(routes: dict) -> httpx.AsyncClient:
    def handler(req: httpx.Request) -> httpx.Response:
        url = str(req.url)
        for prefix, resp in routes.items():
            if url.startswith(prefix):
                return resp() if callable(resp) else resp
        return httpx.Response(404)
    return httpx.AsyncClient(transport=httpx.MockTransport(handler))


def _apps(*items):
    return httpx.Response(200, json={"results": [
        {"trackName": t, "sellerName": s, "artistName": s,
         "artworkUrl512": f"https://is1.example.test/{i}/512x512bb.png"}
        for i, (t, s) in enumerate(items)]})


@pytest.fixture(autouse=True)
def _public(monkeypatch):
    monkeypatch.setattr(eng, "_public_host", lambda host: True)


@pytest_asyncio.fixture
async def conn(tmp_path):
    e = create_async_engine(f"sqlite+aiosqlite:///{tmp_path}/logos.db")
    eng._installed = False
    async with e.begin() as c:
        yield c
    await e.dispose()


async def test_appstore_icon_of_the_institution_itself(conn):
    client = _client({
        "https://itunes.apple.com/search": _apps(
            ("Kuraimi Jawal", "ALKURAIMI ISLAMIC MICROFINANCE BANK"),
            ("Jaib - Digital Wallet", "AHD FOR FINANCIAL SERVICES")),
        "https://is1.example.test/0/": httpx.Response(200, content=_png()),
    })
    got = await eng.logo(conn, KURAIMI, client=client)
    assert got and got["source"] == "appstore"
    # Cached: the next call never goes outside.
    dead = _client({})
    again = await eng.logo(conn, KURAIMI, client=dead)
    assert again and again["sha"] == got["sha"]


async def test_an_app_by_someone_else_is_refused(conn):
    client = _client({
        "https://itunes.apple.com/search": _apps(("Kuraimi Rates", "Some Developer")),
        "https://is1.example.test/": httpx.Response(200, content=_png()),
        "https://kuraimibank.com/": httpx.Response(200, text="<title>Bank</title>"),
    })
    assert await eng.logo(conn, KURAIMI, client=client) is None


async def test_official_website_only_when_its_title_names_the_institution(conn):
    page = ('<html><head><title>الرئيسية | بنك الكريمي للتمويل الأصغر الإسلامي</title>'
            '<link rel="apple-touch-icon" href="/icon-180.png"></head></html>')
    client = _client({
        "https://itunes.apple.com/search": _apps(),
        "https://kuraimibank.com/icon-180.png": httpx.Response(200, content=_png()),
        "https://kuraimibank.com/": httpx.Response(200, text=page),
    })
    got = await eng.logo(conn, KURAIMI, client=client)
    assert got and got["source"] == "website"


async def test_a_parked_or_foreign_page_is_refused(conn):
    parked = '<title>kuraimibank.com — domain for sale</title><link rel="icon" href="/i.png">'
    client = _client({
        "https://itunes.apple.com/search": _apps(),
        "https://kuraimibank.com/i.png": httpx.Response(200, content=_png()),
        "https://kuraimibank.com/": httpx.Response(200, text=parked),
    })
    assert await eng.logo(conn, KURAIMI, client=client) is None
    eng._installed = False


async def test_a_redirect_to_another_site_is_refused(conn):
    client = _client({
        "https://itunes.apple.com/search": _apps(),
        "https://kuraimibank.com/": httpx.Response(302, headers={"location": "https://evil.example/"}),
        "https://evil.example/": httpx.Response(
            200, text='<title>بنك الكريمي</title><link rel="icon" href="/i.png">'),
        "https://evil.example/i.png": httpx.Response(200, content=_png()),
    })
    assert await eng.logo(conn, KURAIMI, client=client) is None


def test_loopback_is_not_public():
    assert _REAL_PUBLIC("127.0.0.1") is False and _REAL_PUBLIC("localhost") is False


async def test_private_addresses_are_never_fetched(monkeypatch):
    calls = []

    def handler(req):
        calls.append(str(req.url))
        return httpx.Response(200)

    monkeypatch.setattr(eng, "_public_host", lambda host: host != "10.0.0.5")
    client = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    assert await eng._get(client, "https://10.0.0.5/x") is None
    assert await eng._get(client, "http://example.test/x") is None   # https only
    assert calls == []


async def test_discovery_adds_a_verified_institution_for_everyone(conn):
    client = _client({
        "https://itunes.apple.com/search": httpx.Response(200, json={"results": [
            {"trackName": "Bank Nizwa", "sellerName": "Bank Nizwa SAOG",
             "artistName": "Bank Nizwa SAOG", "primaryGenreName": "Finance",
             "artworkUrl512": "https://is1.example.test/0/512x512bb.png"}]}),
    })
    entry = await eng.discover_institution(conn, "Bank Nizwa", "OM", client=client)
    assert entry and entry["id"].startswith("x-")
    assert await eng.institution(conn, entry["id"]) is not None
    # The typed text itself is never stored.
    assert entry["aliases"] == []


async def test_discovery_refuses_a_loose_match(conn):
    client = _client({
        "https://itunes.apple.com/search": httpx.Response(200, json={"results": [
            {"trackName": "Nizwa Travel", "sellerName": "Travel Co",
             "primaryGenreName": "Travel", "artworkUrl512": "https://x.test/a.png"}]}),
    })
    assert await eng.discover_institution(conn, "Bank Nizwa", "OM", client=client) is None
    assert await eng.discover_institution(conn, "بنك مجهول", "OM", client=client) is None


def test_backend_and_app_ship_the_same_directory():
    from pathlib import Path
    root = Path(__file__).resolve().parents[3]
    a = json.loads((root / "assets/banks/bank_directory.json").read_text(encoding="utf-8"))
    b = json.loads((root / "backend/app/data/bank_directory.json").read_text(encoding="utf-8"))
    assert a == b
