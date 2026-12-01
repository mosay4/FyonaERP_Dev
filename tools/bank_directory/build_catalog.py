#!/usr/bin/env python3
"""Builds assets/banks/bank_directory.json from seeds.py + Wikidata.

For every seed it searches Wikidata (English and Arabic), reads the
candidates' country (P17), kind (P31), official website (P856) and logo
(P154), and accepts a candidate only when the name matches well AND the
country agrees (or the seed is global). Anything uncertain keeps the seed's
names (for matching) without a Wikidata id, website or logo: no logo is
better than a wrong one.

Run: python3 tools/bank_directory/build_catalog.py  (needs internet)
"""
from __future__ import annotations

import json
import re
import sys
import time
import unicodedata
import urllib.parse
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from seeds import DOMAINS, HINTS, SEEDS  # noqa: E402

API = "https://www.wikidata.org/w/api.php"
UA = "FYONA-bank-directory-builder/1.0 (catalog build)"

COUNTRY_QID = {
    "YE": "Q805", "SA": "Q851", "AE": "Q878", "KW": "Q817", "QA": "Q846", "BH": "Q398",
    "OM": "Q842", "EG": "Q79", "JO": "Q810", "IQ": "Q796", "LB": "Q822", "SY": "Q858",
    "PS": "Q219060", "MA": "Q1028", "DZ": "Q262", "TN": "Q948", "LY": "Q1016", "SD": "Q1049",
    "TR": "Q43", "US": "Q30", "GB": "Q145", "DE": "Q183", "FR": "Q142", "CH": "Q39",
    "NL": "Q55", "ES": "Q29", "IT": "Q38", "CN": "Q148", "JP": "Q17", "IN": "Q668",
    "PK": "Q843", "MY": "Q833", "CA": "Q16", "AU": "Q408",
}
# Kinds that are clearly NOT an institution (a person, a place, a film...).
NOT_INSTITUTION = {"Q5", "Q515", "Q1549591", "Q11424", "Q482994", "Q7187", "Q4167410", "Q13406463",
                   "Q571", "Q7725634", "Q134556", "Q1093829", "Q486972"}


def get(params: dict) -> dict:
    url = API + "?" + urllib.parse.urlencode({**params, "format": "json"})
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    for attempt in range(6):
        time.sleep(1.2)   # polite pacing: Wikidata throttles bursts (429)
        try:
            with urllib.request.urlopen(req, timeout=12) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            wait = int(e.headers.get("Retry-After") or 0) if e.code == 429 else 0
            time.sleep(max(wait, 5 * (attempt + 1)))
        except Exception:
            time.sleep(3 * (attempt + 1))
    print(f"  (gave up: {params.get('search') or params.get('ids')})", flush=True)
    return {}


_AR_DIAC = re.compile(r"[ً-ْـ]")


def norm(s: str) -> str:
    s = unicodedata.normalize("NFKC", s or "").lower()
    s = _AR_DIAC.sub("", s)
    s = s.translate(str.maketrans("أإآٱىةؤئ", "اااايهوي"))
    s = re.sub(r"[^\w\s]", " ", s)
    return " ".join(s.split())


STOP = {"bank", "the", "of", "and", "for", "al", "el", "بنك", "مصرف", "البنك", "المصرف", "و",
        "للتمويل", "الاصغر", "الإسلامي", "الاسلامي", "islamic", "limited", "ltd", "plc", "group",
        "company", "co", "sa", "ag", "inc", "شركة"}


def tokens(s: str) -> set[str]:
    out = set()
    for t in norm(s).split():
        if t.startswith("ال") and len(t) > 4:
            t = t[2:]
        if t not in STOP and len(t) > 1:
            out.add(t)
    return out


def sim(a: str, b: str) -> float:
    ta, tb = tokens(a), tokens(b)
    if not ta or not tb:
        return 1.0 if norm(a) == norm(b) and norm(a) else 0.0
    return len(ta & tb) / len(ta | tb)


def claims_ids(entity: dict, prop: str) -> list[str]:
    out = []
    for c in entity.get("claims", {}).get(prop, []):
        v = c.get("mainsnak", {}).get("datavalue", {}).get("value")
        if isinstance(v, dict) and "id" in v:
            out.append(v["id"])
        elif isinstance(v, str):
            out.append(v)
    return out


def domain_of(url: str) -> str | None:
    try:
        host = urllib.parse.urlparse(url).hostname or ""
    except Exception:
        return None
    host = host.lower()
    return host[4:] if host.startswith("www.") else host or None


def resolve(seed):
    country, kind, en, ar, aliases = seed
    names = [en, ar, *aliases]
    cands: dict[str, None] = {}
    for q, lang in ((en, "en"), (ar, "ar")):
        res = get({"action": "wbsearchentities", "search": q, "language": lang, "uselang": lang,
                   "limit": 7, "type": "item"})
        for hit in res.get("search", []):
            cands[hit["id"]] = None
    if not cands:
        return None
    ents = get({"action": "wbgetentities", "ids": "|".join(list(cands)[:14]),
                "props": "labels|aliases|claims", "languages": "en|ar"}).get("entities", {})
    best, best_score = None, 0.0
    for qid, e in ents.items():
        labels = [v["value"] for v in e.get("labels", {}).values()]
        labels += [a["value"] for lst in e.get("aliases", {}).values() for a in lst]
        if not labels:
            continue
        s = max(sim(n, l) for n in names for l in labels)
        p31 = set(claims_ids(e, "P31"))
        if p31 & NOT_INSTITUTION:
            continue
        p17 = set(claims_ids(e, "P17"))
        if country != "*":
            want = COUNTRY_QID.get(country)
            if p17 and want not in p17:
                continue
            if not p17:
                s -= 0.25  # unknown country: only a very strong name match passes
        if s > best_score:
            best, best_score = (qid, e), s
    if best is None or best_score < 0.6:
        return None
    qid, e = best
    sites = claims_ids(e, "P856")
    logos = claims_ids(e, "P154")
    al = {a["value"] for lst in e.get("aliases", {}).values() for a in lst}
    labels = {k: v["value"] for k, v in e.get("labels", {}).items()}
    return {"wd": qid, "score": round(best_score, 2), "domain": domain_of(sites[0]) if sites else None,
            "logo_file": logos[0] if logos else None, "wd_labels": labels, "wd_aliases": sorted(al)}


def slug(s: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode().lower())
    return s.strip("-")


def main():
    # --offline: the curated list only (Wikidata throttles anonymous
    # builders; logos are still verified at runtime from official sources).
    offline = "--offline" in sys.argv
    resolved = [None if offline else resolve(seed) for seed in SEEDS]
    out = []
    seen = set()
    for seed, r in zip(SEEDS, resolved):
        country, kind, en, ar, aliases = seed
        sid = f"{country.lower() if country != '*' else 'global'}-{slug(en)}"
        assert sid not in seen, sid
        seen.add(sid)
        entry = {"id": sid, "country": country, "type": kind, "en": en, "ar": ar,
                 "aliases": sorted(set(aliases))}
        if r:
            entry["wd"] = r["wd"]
            if r["domain"]:
                entry["domain"] = r["domain"]
            if r["logo_file"]:
                entry["logo"] = r["logo_file"]
            extra = [a for a in r["wd_aliases"] + list(r["wd_labels"].values())
                     if a not in (en, ar) and len(a) <= 60]
            entry["aliases"] = sorted(set(entry["aliases"]) | set(extra))
        hint = HINTS.get(en, {})
        doms = list(dict.fromkeys(([entry["domain"]] if "domain" in entry else []) + hint.get("domains", [])
                                  + ([DOMAINS[en]] if en in DOMAINS else [])))
        entry.pop("domain", None)
        if doms:
            entry["domains"] = doms
        if hint.get("publishers"):
            entry["publishers"] = hint["publishers"]
        print(f"{sid:55} {r['wd'] if r else '-':10} {(r or {}).get('score', '')!s:5} "
              f"{(r or {}).get('domain') or '':28} {'logo' if r and r['logo_file'] else ''}", flush=True)
        out.append(entry)
    root = Path(__file__).resolve().parents[2]
    data = {"version": 1, "built": time.strftime("%Y-%m-%d"), "institutions": out}
    for target in (root / "assets/banks/bank_directory.json",
                   root / "backend/app/data/bank_directory.json"):
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
