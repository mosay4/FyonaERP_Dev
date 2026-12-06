"""FYONA Bank Logo Engine — the server side.

The server keeps only PUBLIC data: the directory of financial institutions
and the official logos it verified. It never stores what a user typed.

Where a logo may come from (all published by the institution itself, or
curated for it):
  1. the institution's own App Store app — accepted only when the publisher
     IS the institution (or one of its known official publishers) and the
     app name names it;
  2. its official website — accepted only when the page title names the
     institution (parked / for-sale / unrelated pages are refused);
  3. the logo recorded for it on Wikidata (rendered by Wikimedia Commons).
Any doubt → no logo: the app keeps its default icon. A wrong logo is worse
than none (owner, 01-12).

Every logo is normalised once (trimmed, squared, 192 px PNG) and cached:
the next device gets it from the cache without any outside request.
"""

from __future__ import annotations

import asyncio
import hashlib
import io
import ipaddress
import json
import re
import socket
import time
import unicodedata
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Optional
from urllib.parse import quote, urljoin, urlparse

from sqlalchemy import (JSON, BigInteger, Column, LargeBinary, MetaData, String,
                        Table, select)
from sqlalchemy.ext.asyncio import AsyncConnection

metadata = MetaData()

logo_cache = Table(
    "bank_logo_cache", metadata,
    Column("institution_id", String(80), primary_key=True),
    Column("status", String(8), nullable=False),          # ok | none
    Column("sha", String(64)),
    Column("png", LargeBinary),
    Column("source", String(16)),                          # appstore | website | wikidata
    Column("source_url", String(500)),
    Column("checked_us", BigInteger, nullable=False),
)

directory_extra = Table(
    "bank_directory_extra", metadata,
    Column("id", String(80), primary_key=True),
    Column("data", JSON, nullable=False),
    Column("created_us", BigInteger, nullable=False),
)

UA = "Mozilla/5.0 (compatible; FYONA-BankLogo/1.0)"
LOGO_PX = 192
RETRY_NONE_S = 7 * 86400
REFRESH_OK_S = 120 * 86400
# App icons change with the seasons (national days): refreshed sooner.
REFRESH_APP_S = 30 * 86400
MAX_BYTES = 2 * 1024 * 1024

_installed = False
_locks: dict[str, asyncio.Lock] = {}


async def install(conn: AsyncConnection) -> None:
    global _installed
    if not _installed:
        await conn.run_sync(metadata.create_all)
        _installed = True


# ───────────────────────── directory + matching ─────────────────────────

_DIR_PATH = Path(__file__).resolve().parents[2] / "data" / "bank_directory.json"
_directory: Optional[dict[str, dict]] = None


def directory() -> dict[str, dict]:
    global _directory
    if _directory is None:
        data = json.loads(_DIR_PATH.read_text(encoding="utf-8"))
        _directory = {e["id"]: e for e in data["institutions"]}
    return _directory


_AR_DIAC = re.compile(r"[ً-ْـٰ]")
_AR_MAP = str.maketrans("أإآٱىةؤئ٠١٢٣٤٥٦٧٨٩", "اااايهوي0123456789")
STOP = {"bank", "the", "of", "and", "for", "al", "el", "بنك", "مصرف", "و", "شركة", "شركه",
        "limited", "ltd", "plc", "group", "company", "co", "inc", "ysc", "saog", "psc", "pjsc",
        "corporation", "corp", "sa", "ag", "llc", "للتمويل", "الاصغر", "اصغر", "تمويل",
        "microfinance", "islamic", "الاسلامي", "اسلامي", "international", "الدولي", "دولي",
        "محفظه", "wallet", "app", "mobile", "موبايل", "online", "digital", "e"}


def norm(s: str) -> str:
    s = unicodedata.normalize("NFKC", s or "").lower()
    s = _AR_DIAC.sub("", s).translate(_AR_MAP)
    s = re.sub(r"[^\w\s]|_", " ", s)
    return " ".join(s.split())


def _lev(a: str, b: str) -> int:
    """Edit distance where swapping two neighbours is ONE edit («Bnak»)."""
    if a == b:
        return 0
    d = [[0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i in range(len(a) + 1):
        d[i][0] = i
    for j in range(len(b) + 1):
        d[0][j] = j
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            cost = a[i - 1] != b[j - 1]
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
            if i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]:
                d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
    return d[-1][-1]


# Latin only: in Arabic one letter changes the word («مصري» ≠ «مصرف»).
_LONG_STOP = [w for w in STOP if len(w) >= 4 and w.isascii()]


def _is_stop(t: str) -> bool:
    """A stop word, also mistyped («bnak», «bnk» stays a word)."""
    if t in STOP:
        return True
    return len(t) >= 4 and t.isascii() and any(abs(len(t) - len(w)) <= 1 and _lev(t, w) <= 1 for w in _LONG_STOP)


def tokens(s: str) -> list[str]:
    out = []
    for t in norm(s).split():
        if t.startswith("ال") and len(t) > 4:
            t = t[2:]
        elif t.startswith("al") and len(t) > 5 and t not in ("alinma",):
            t = t[2:]
        if len(t) > 1 and not _is_stop(t):
            out.append(t)
    return out


def tok_sim(a: str, b: str) -> float:
    """1 for the same word; 0.95 for one typo (5+ letters); 0.85 for two
    typos in a long word (8+); else 0."""
    if a == b:
        return 1.0
    if min(len(a), len(b)) < 5:
        return 0.0
    d = _lev(a, b)
    if d == 1:
        return 0.95
    if d == 2 and min(len(a), len(b)) >= 8:
        return 0.85
    return 0.0


def name_sim(a: str, b: str) -> float:
    """Soft Jaccard over meaningful tokens (typos tolerated per token)."""
    ta, tb = tokens(a), tokens(b)
    if not ta or not tb:
        return 1.0 if norm(a) and norm(a) == norm(b) else 0.0
    used: set[int] = set()
    total = 0.0
    for x in ta:
        best, bj = 0.0, -1
        for j, y in enumerate(tb):
            if j in used:
                continue
            s = tok_sim(x, y)
            if s > best:
                best, bj = s, j
        if bj >= 0 and best > 0:
            used.add(bj)
            total += best
    return total / (len(ta) + len(tb) - total)


def containment(name: str, text: str) -> float:
    """Share of the name's tokens found in a longer text (page / app title)."""
    tn, tt = tokens(name), tokens(text)
    if not tn or not tt:
        return 0.0
    hit = sum(1 for x in tn if any(tok_sim(x, y) >= 0.8 for y in tt))
    return hit / len(tn)


def names_of(e: dict) -> list[str]:
    return [e.get("en", ""), e.get("ar", ""), *e.get("aliases", [])]


def score(query: str, e: dict) -> float:
    q = norm(query)
    best = 0.0
    for n in names_of(e):
        if not n:
            continue
        if norm(n) == q:
            return 1.0
        if len(q) <= 5 and q.replace(" ", "") == norm(n).replace(" ", "") :
            best = max(best, 0.97)
        best = max(best, name_sim(query, n))
    return best


# Names people give their OWN money places: never an institution (the
# personal cash account is literally «كاش»; «محفظتي» is «my wallet»).
GENERIC = {norm(x) for x in (
    "كاش", "cash", "نقد", "نقدي", "نقدا", "نقدية", "الصندوق", "صندوق", "خزينة", "الخزينة",
    "خزنة", "محفظة", "المحفظة", "محفظتي", "حسابي", "wallet", "my wallet", "safe", "box",
    "بنك", "البنك", "مصرف", "bank", "حساب", "account", "جيبي", "فلوسي", "مدخرات", "savings",
    "petty cash", "عهدة", "العهدة", "توفير", "الادخار", "ادخار")}


def is_generic(query: str) -> bool:
    q = norm(query)
    return not q or q in GENERIC or not tokens(query)


@dataclass
class Match:
    entry: Optional[dict]
    confidence: float
    candidates: list[tuple[dict, float]]


def match(query: str, country: Optional[str], extras: list[dict] = ()) -> Match:
    if is_generic(query):
        return Match(None, 0.0, [])
    pool = list(directory().values()) + list(extras)
    scored = []
    for e in pool:
        s = score(query, e)
        if s < 0.45:
            continue
        if country and e.get("country") == country:
            s += 0.04
        elif country and e.get("country") not in ("*", country):
            s -= 0.04
        scored.append((e, round(min(s, 1.0), 3)))
    scored.sort(key=lambda x: -x[1])
    if not scored:
        return Match(None, 0.0, [])
    top, s1 = scored[0]
    s2 = scored[1][1] if len(scored) > 1 else 0.0
    # Doubt (weak, or two institutions too close) → no automatic pick.
    sure = s1 >= 0.86 and (s1 - s2) >= 0.08
    return Match(top if sure else None, s1, scored[:6])


# ───────────────────────── safe fetching ─────────────────────────

def _public_host(host: str) -> bool:
    try:
        infos = socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP)
    except OSError:
        return False
    for info in infos:
        ip = ipaddress.ip_address(info[4][0])
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved \
                or ip.is_multicast or ip.is_unspecified:
            return False
    return True


async def _get(client, url: str, *, max_bytes: int = MAX_BYTES):
    """GET over https only, public hosts only, bounded size, ≤4 redirects."""
    for _ in range(5):
        p = urlparse(url)
        if p.scheme != "https" or not p.hostname:
            return None
        if not await asyncio.to_thread(_public_host, p.hostname):
            return None
        async with client.stream("GET", url, headers={"User-Agent": UA}) as r:
            if r.status_code in (301, 302, 303, 307, 308) and r.headers.get("location"):
                url = urljoin(url, r.headers["location"])
                continue
            if r.status_code != 200:
                return None
            body = b""
            async for chunk in r.aiter_bytes():
                body += chunk
                if len(body) > max_bytes:
                    return None
            return url, r.headers.get("content-type", ""), body
    return None


# ───────────────────────── image normalisation ─────────────────────────

def normalise(raw: bytes, *, min_px: int = 64) -> Optional[bytes]:
    """Trimmed, squared, 192 px PNG — or None when it is not a usable logo."""
    from PIL import Image, ImageStat

    try:
        im = Image.open(io.BytesIO(raw))
        if getattr(im, "n_frames", 1) > 1 and im.format == "ICO":
            sizes = sorted(im.info.get("sizes", []), key=lambda s: -s[0])
            if sizes:
                im.size = sizes[0]
        im.load()
    except Exception:
        return None
    im = im.convert("RGBA")
    if min(im.size) < min_px:
        return None
    alpha = im.getchannel("A")
    # One flat colour (an empty or broken icon) is not a logo; a one-colour
    # mark on transparency is (judged on white, before trimming).
    on_white = Image.new("RGB", im.size, (255, 255, 255))
    on_white.paste(im, mask=alpha)
    if max(ImageStat.Stat(on_white).stddev) < 6:
        return None
    bbox = alpha.getbbox() if alpha.getextrema()[0] < 250 else None
    if bbox:
        im = im.crop(bbox)
        alpha = im.getchannel("A")
    w, h = im.size
    opaque = alpha.getextrema()[0] >= 250
    square = abs(w - h) <= max(w, h) * 0.04
    canvas = Image.new("RGBA", (LOGO_PX, LOGO_PX), (0, 0, 0, 0))
    if opaque and square:
        canvas = im.resize((LOGO_PX, LOGO_PX), Image.LANCZOS)   # full-bleed app icon
    else:
        inner = LOGO_PX - 24
        k = min(inner / w, inner / h)
        fit = im.resize((max(1, round(w * k)), max(1, round(h * k))), Image.LANCZOS)
        canvas.paste(fit, ((LOGO_PX - fit.width) // 2, (LOGO_PX - fit.height) // 2), fit)
    out = io.BytesIO()
    canvas.save(out, "PNG", optimize=True)
    return out.getvalue()


# ───────────────────────── sources ─────────────────────────

VARIANT_WORDS = {
    "international", "intl", "int", "global", "uk", "hk", "usa", "us", "egypt", "uae", "ksa",
    "bahrain", "oman", "qatar", "kuwait", "jordan", "lebanon", "iraq", "india", "pakistan",
    "business", "corporate", "corp", "ecorp", "sme", "biz", "merchant", "merchants", "agent",
    "agents", "pos", "lite", "kids", "teen", "youth", "junior", "capital", "invest", "trade",
    "trading", "securities", "academy", "careers", "rewards", "token", "authenticator", "otp",
    "اعمال", "الاعمال", "شركات", "الشركات", "تجار", "وكيل", "وكلاء", "اكاديمي",
}

# Words an app name adds to the institution's name without meaning another
# product («NBK Mobile Banking» is NBK's main app).
APP_WORDS = {"banking", "bank", "app", "online", "mobile", "net", "plus", "go", "تطبيق", "الجوال"}

PARKED = ("for sale", "domain", "parked", "نطاق متاح", "coming soon", "under construction",
          "just a moment", "attention required", "access denied", "404", "not found")


# A store app is one candidate: {track, seller, icon, finance, domain, store}.
FINANCE_WORDS = {"bank", "banking", "finance", "financial", "microfinance", "exchange", "money",
                 "pay", "payment", "payments", "wallet", "cash", "remittance", "credit",
                 "بنك", "مصرف", "تمويل", "صرافه", "صرافة", "محفظه", "محفظة", "دفع", "حوالات"}


def _domain_of(url: str) -> Optional[str]:
    try:
        host = (urlparse(url).hostname or "").lower()
    except ValueError:
        return None
    host = host.removeprefix("www.")
    if not host or host.endswith(("apple.com", "google.com", "facebook.com", "instagram.com",
                                   "twitter.com", "x.com", "linkedin.com", "youtube.com")):
        return None
    return host


async def _appstore_candidates(client, term: str, stores: list[str]) -> list[dict]:
    out: list[dict] = []
    for store in dict.fromkeys(stores):
        got = await _get(client, f"https://itunes.apple.com/search?term={quote(term)}"
                                 f"&entity=software&limit=10&country={store}")
        if not got:
            continue
        try:
            results = json.loads(got[2]).get("results", [])
        except ValueError:
            continue
        for r in results:
            art = r.get("artworkUrl512") or r.get("artworkUrl100")
            if not art:
                continue
            out.append({
                "track": r.get("trackName", ""),
                "seller": r.get("sellerName", "") or r.get("artistName", ""),
                "artist": r.get("artistName", ""),
                "icon": re.sub(r"/\d+x\d+bb\.(png|jpg)$", "/256x256bb.png", art),
                "finance": r.get("primaryGenreName") in ("Finance", "Business"),
                "domain": _domain_of(r.get("sellerUrl") or ""),
                "store": "appstore",
            })
        if out:
            break
    return out


_LD_RE = re.compile(r'<script type="application/ld\+json"[^>]*>(.*?)</script>', re.S)


async def _play_candidates(client, term: str, country: Optional[str], *, limit: int = 4) -> list[dict]:
    """Google Play: the search page gives app ids; each app page carries
    structured data (name, publisher, category, icon)."""
    gl = country if country and country != "*" else "US"
    got = await _get(client, f"https://play.google.com/store/search?q={quote(term)}&c=apps"
                             f"&hl=en&gl={gl}", max_bytes=3_000_000)
    if not got:
        return []
    html = got[2].decode("utf-8", "ignore")
    ids = list(dict.fromkeys(re.findall(r"/store/apps/details\?id=([\w.]+)", html)))[:limit]
    out: list[dict] = []
    for app_id in ids:
        page = await _get(client, f"https://play.google.com/store/apps/details?id={app_id}&hl=en",
                          max_bytes=3_000_000)
        if not page:
            continue
        text = page[2].decode("utf-8", "ignore")
        for m in _LD_RE.finditer(text):
            try:
                j = json.loads(m.group(1))
            except ValueError:
                continue
            author = j.get("author") or {}
            icon = j.get("image") or ""
            if not icon.startswith("https://play-lh.googleusercontent.com/"):
                continue
            dev = re.search(r'href="(https?://[^"]+)"[^>]*>\s*(?:<[^>]+>\s*)*Website', text)
            out.append({
                "track": j.get("name", ""),
                "seller": author.get("name", "") if isinstance(author, dict) else "",
                "artist": "",
                "icon": icon.split("=")[0] + "=s256",
                "finance": (j.get("applicationCategory") or "").upper() in ("FINANCE", "BUSINESS"),
                "domain": _domain_of(dev.group(1)) if dev else None,
                "store": "play",
            })
            break
    return out


_HEAD_SPLIT = re.compile(r"\s*[-–—:|/(]\s*")


def title_is(name: str, track: str) -> bool:
    """The app's title (or one of its «-» / «:» parts) IS the name:
    «GCash», «Nubank: Conta…», «Shumul Bank-بنك الشمول»."""
    want = tokens(name)
    # Abbreviations repeat between countries (YKB = Yemen Kuwait Bank and
    # Yapı Kredi Bank): a short name never proves who the publisher is.
    if not want or len(_squash(name)) < 5:
        return False
    for seg in [track, *_HEAD_SPLIT.split(track)]:
        got = tokens(seg)
        if got and len(got) == len(want) and all(
                any(tok_sim(x, y) >= 0.95 for y in got) for x in want):
            return True
    return False


def _squash(s: str) -> str:
    return norm(s).replace(" ", "")


def publisher_like(name: str, seller: str) -> bool:
    """«ONECASHYE» is One Cash's publisher (names glued together)."""
    a, b = _squash(name), _squash(seller)
    return len(a) >= 5 and len(b) >= 5 and (a in b or b in a)


def _judge(e: dict, cands: list[dict]):
    """Best verified candidate: the publisher IS the institution (or one of
    its known official publishers) and the app names it. → (rank, cand, clean)."""
    names = [n for n in names_of(e) if n]
    publishers = names + list(e.get("publishers", []))
    own = {x for n in names for x in tokens(n)}
    best = None
    for c in cands:
        seller, artist, track = c["seller"], c["artist"], c["track"]
        pub = max(max(name_sim(seller, p), name_sim(artist, p) if artist else 0.0,
                      containment(p, seller), 0.8 if publisher_like(p, seller) else 0.0)
                  for p in publishers)
        t = max(max(containment(n, track), name_sim(n, track)) for n in names)
        # A finance app titled exactly with the institution's name, from a
        # publisher with another legal name (GCash ← Mynt, Nubank ← Nu).
        if pub < 0.6 and c["finance"] and any(title_is(n, track) for n in names):
            pub = 0.65
        if pub < 0.6 or t < 0.5:
            continue
        # The main app wins over regional / segment variants
        # («NBK International», «HSBC HK», «Alinma Business»).
        variant = sum(1 for w in norm(track).split() if w in VARIANT_WORDS)
        rank = pub + t - 0.01 * len(tokens(track)) - 0.3 * variant + (0.05 if c["finance"] else 0)
        clean = variant == 0 and all(
            any(tok_sim(x, y) >= 0.9 for y in own) or x in APP_WORDS for x in tokens(track))
        if best is None or rank > best[0]:
            best = (rank, c, clean)
    return best


async def _icon(client, cand: dict) -> Optional[bytes]:
    got = await _get(client, cand["icon"])
    return normalise(got[2], min_px=96) if got else None


async def from_stores(client, e: dict) -> Optional[tuple[bytes, str, bool, Optional[str]]]:
    """App Store, then Google Play: the institution's own app icon.
    → (png, url, clean, publisher's website domain)."""
    c = (e.get("country") or "").lower()
    stores = ([c] if c and c != "*" else []) + ["us"]
    country = (e.get("country") or "").upper()
    country = None if country in ("", "*") else country
    # English name, Arabic name, then a short abbreviation (YKB, BM).
    abbr = [a for a in e.get("aliases", []) if 2 <= len(a) <= 6 and a.replace(" ", "").isalnum()]
    terms = list(dict.fromkeys(t for t in [e.get("en"), e.get("ar"), *abbr[:1]] if t))
    best = None
    for term in terms:
        found = _judge(e, await _appstore_candidates(client, term, stores))
        if found is None or not found[2]:
            play = _judge(e, await _play_candidates(client, term, country))
            if play and (found is None or (play[2] and not found[2]) or play[0] > found[0]):
                found = play
        if found and (best is None or (found[2] and not best[2]) or found[0] > best[0]):
            best = found
        if best and best[2]:
            break
    if best is None:
        return None
    png = await _icon(client, best[1])
    return (png, best[1]["icon"], best[2], best[1]["domain"]) if png else None


async def from_favicon(client, domains: list[str]) -> Optional[tuple[bytes, str]]:
    """Google's icon service for an OFFICIAL domain (directory / the
    publisher's own website): reaches sites that refuse robots. 96 px+."""
    for domain in dict.fromkeys(d for d in domains if d):
        url = f"https://www.google.com/s2/favicons?domain={quote(domain)}&sz=256"
        got = await _get(client, url)
        png = normalise(got[2], min_px=96) if got else None
        if png:
            return png, url
    return None


_ICON_RE = re.compile(r"<link\b[^>]*>", re.I)


def _attr(tag: str, name: str) -> str:
    m = re.search(rf'{name}\s*=\s*["\']([^"\']*)["\']', tag, re.I)
    return m.group(1) if m else ""


async def from_website(client, e: dict) -> Optional[tuple[bytes, str]]:
    names = [n for n in names_of(e) if n]
    for domain in e.get("domains", []):
        got = await _get(client, f"https://{domain}/", max_bytes=1_500_000)
        if not got:
            continue
        final, _ctype, body = got
        host = (urlparse(final).hostname or "").lower()
        base = domain.lower().removeprefix("www.")
        if not (host == base or host.endswith("." + base)):
            continue   # sent elsewhere: not the official site
        html = body.decode("utf-8", "ignore")
        m = re.search(r"<title[^>]*>(.*?)</title>", html, re.S | re.I)
        title = m.group(1).strip() if m else ""
        site = re.search(r'property=["\']og:site_name["\'][^>]*content=["\']([^"\']+)', html, re.I)
        text = f"{title} {site.group(1) if site else ''}"
        low = text.lower()
        if any(p in low for p in PARKED):
            continue
        clean = re.sub(r"\b[\w-]+\.(com|net|org|ye|sa|ae|bank)\b", " ", text)
        if max(max(containment(n, clean), name_sim(n, clean)) for n in names) < 0.6:
            continue   # the page does not name the institution
        icons = []
        for tag in _ICON_RE.findall(html):
            rel = _attr(tag, "rel").lower()
            href = _attr(tag, "href")
            if not href or "icon" not in rel:
                continue
            size = 0
            sm = re.search(r"(\d+)x\d+", _attr(tag, "sizes"))
            if sm:
                size = int(sm.group(1))
            if "apple-touch-icon" in rel:
                size = max(size, 180)
            icons.append((size, urljoin(final, href)))
        icons.sort(key=lambda x: -x[0])
        icons.append((0, urljoin(final, "/apple-touch-icon.png")))
        for _size, url in icons[:5]:
            img = await _get(client, url)
            png = normalise(img[2], min_px=96) if img else None
            if png:
                return png, url
    return None


async def from_wikidata(client, e: dict) -> Optional[tuple[bytes, str]]:
    file = e.get("logo")
    if not file:
        return None
    url = f"https://commons.wikimedia.org/wiki/Special:FilePath/{quote(file)}?width=320"
    got = await _get(client, url)
    png = normalise(got[2]) if got else None
    return (png, url) if png else None


# ───────────────────────── cache ─────────────────────────

def _now_us() -> int:
    return int(time.time() * 1e6)


async def extras(conn: AsyncConnection) -> list[dict]:
    rows = (await conn.execute(select(directory_extra.c.data))).scalars().all()
    return [dict(r) for r in rows]


async def institution(conn: AsyncConnection, inst_id: str) -> Optional[dict]:
    e = directory().get(inst_id)
    if e:
        return e
    row = (await conn.execute(select(directory_extra.c.data).where(
        directory_extra.c.id == inst_id))).scalar_one_or_none()
    return dict(row) if row else None


async def logo(conn: AsyncConnection, inst_id: str, *, client=None) -> Optional[dict]:
    """{sha, png, source} for a verified logo, or None. One fetch per
    institution at a time; the result (also «none») is cached."""
    await install(conn)
    row = (await conn.execute(select(logo_cache).where(
        logo_cache.c.institution_id == inst_id))).mappings().one_or_none()
    now = _now_us()
    if row is not None:
        age = (now - row["checked_us"]) / 1e6
        fresh = REFRESH_APP_S if row["source"] == "appstore" else REFRESH_OK_S
        if row["status"] == "ok" and age < fresh:
            return {"sha": row["sha"], "png": row["png"], "source": row["source"]}
        if row["status"] == "none" and age < RETRY_NONE_S:
            return None
    e = await institution(conn, inst_id)
    if e is None:
        return None
    lock = _locks.setdefault(inst_id, asyncio.Lock())
    async with lock:
        found = await _discover(e, client)
        values: dict[str, Any] = {"checked_us": now}
        if found:
            png, source, url = found
            values.update(status="ok", png=png, sha=hashlib.sha256(png).hexdigest(),
                          source=source, source_url=url[:500])
        elif row is not None and row["status"] == "ok":
            # The source is unreachable today: keep serving the verified one.
            return {"sha": row["sha"], "png": row["png"], "source": row["source"]}
        else:
            values.update(status="none", png=None, sha=None, source=None, source_url=None)
        if row is None:
            await conn.execute(logo_cache.insert().values(institution_id=inst_id, **values))
        else:
            await conn.execute(logo_cache.update().where(
                logo_cache.c.institution_id == inst_id).values(**values))
        if values["status"] == "ok":
            return {"sha": values["sha"], "png": values["png"], "source": values["source"]}
        return None


async def _discover(e: dict, client=None):
    import httpx

    own = client is None
    client = client or httpx.AsyncClient(timeout=httpx.Timeout(8.0), follow_redirects=False)
    try:
        async def run(coro):
            try:
                return await coro
            except Exception:
                return None

        app = await run(from_stores(client, e))
        if app and app[2]:
            return app[0], "appstore", app[1]
        # The app is a variant («HSBC UK», «Kuraimi Jawal») or there is none:
        # the official website's own icon, then Google's icon of that site.
        site = await run(from_website(client, e))
        if site:
            return site[0], "website", site[1]
        domains = list(e.get("domains", [])) + ([app[3]] if app and app[3] else [])
        fav = await run(from_favicon(client, domains))
        if fav:
            return fav[0], "website", fav[1]
        if app:
            return app[0], "appstore", app[1]
        wiki = await run(from_wikidata(client, e))
        if wiki:
            return wiki[0], "wikidata", wiki[1]
        return None
    finally:
        if own:
            await client.aclose()


_ARABIC = re.compile(r"[\u0600-\u06FF]")


async def discover_institution(conn: AsyncConnection, query: str, country: Optional[str],
                               *, client=None) -> Optional[dict]:
    """A name the directory does not know (Arabic or English): look for the
    institution's own app on the App Store and Google Play, in the user's
    country store first. Accepted only for a finance app whose publisher
    carries the name, or whose app name IS the name and whose publisher is a
    financial institution. Verified → added to the directory for everyone
    (public names only: never the text the user typed); doubt → None."""
    import httpx

    q = " ".join(query.split())[:80]
    if is_generic(q):
        return None
    own = client is None
    client = client or httpx.AsyncClient(timeout=httpx.Timeout(8.0), follow_redirects=False)
    try:
        cc = (country or "").lower()
        stores = ([cc] if cc and cc != "*" else []) + (["sa", "ae", "eg"] if _ARABIC.search(q) else []) + ["us"]
        cands = await _appstore_candidates(client, q, stores)
        cands += await _play_candidates(client, q, (country or "").upper() or None, limit=5)
        best, best_score = None, 0.0
        for c in cands:
            if not c["finance"]:
                continue
            seller, track = c["seller"], c["track"]
            by_seller = max(name_sim(q, seller), containment(q, seller),
                            0.85 if publisher_like(q, seller) else 0.0)
            # The app's title IS the name (finance app): «GCash», «Nubank: …».
            score = by_seller if by_seller >= 0.75 else (0.9 if title_is(q, track) else 0)
            if containment(q, track) < 0.6 and by_seller < 0.9:
                score = 0
            if any(w in norm(track).split() for w in VARIANT_WORDS):
                score -= 0.2
            if score > best_score:
                best, best_score = c, score
        if best is None or best_score < 0.75:
            return None
        seller = best["seller"]
        inst_id = "x-" + hashlib.sha1(norm(seller).encode(), usedforsecurity=False).hexdigest()[:12]
        ar_track = best["track"] if _ARABIC.search(best["track"]) else ""
        entry = {"id": inst_id, "country": (country or "*"), "type": "bank",
                 "en": seller.title() if seller.isupper() else seller, "ar": ar_track,
                 "aliases": [a for a in [best["track"]] if a and a != ar_track],
                 "publishers": [seller], "discovered": True,
                 **({"domains": [best["domain"]]} if best.get("domain") else {})}
        await install(conn)
        exists = await institution(conn, inst_id)
        if exists is None:
            await conn.execute(directory_extra.insert().values(
                id=inst_id, data=entry, created_us=_now_us()))
        return exists or entry
    finally:
        if own:
            await client.aclose()
