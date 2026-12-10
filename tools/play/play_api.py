#!/usr/bin/env python3
"""FYONA ↔ Google Play Developer API (androidpublisher v3).

One small tool, no Google SDK: a service-account JWT is exchanged for a
one-hour access token; every change goes through an *edit* that is only
published by an explicit `--commit`.

Credentials (never printed, never written to the repository):
  * env PLAY_SERVICE_ACCOUNT_JSON  — the key's JSON text (GitHub secret), or
  * env PLAY_SERVICE_ACCOUNT_FILE  — a path, default
    ~/.config/fyona-erp/google-play/service-account.json (must be chmod 600).

Commands
  check [--aab F]             read everything + dry-run writes in a throwaway
                              edit (validated, then deleted — nothing published)
  status                      tracks and their releases
  next-version-code [--min N] highest version code on Play (any track) + 1
  publish --aab F --track T   upload the bundle, set the release, optional
          [--notes-dir D]     store listing/images/video from --metadata, then
          [--metadata D]      validate; only `--commit` sends it to Google
          [--commit]          (changes go to review automatically)
  releases                    review state of every release (in review,
                              approved, published, not approved)
  watch [--telegram]          report each state change once (timer)
  telegram < text             send a Telegram text report
  listing --metadata D        listing/images/video only (validate; --commit)
          [--commit]

Metadata folder layout (every file optional):
  <D>/<lang>/title.txt  short_description.txt  full_description.txt  video.txt
  <D>/<lang>/images/icon.png  featureGraphic.png  promoGraphic.png  tvBanner.png
  <D>/<lang>/images/phoneScreenshots/*.png  sevenInchScreenshots/  tenInchScreenshots/
Release notes: <notes-dir>/<lang>.txt  (e.g. ar.txt, en-US.txt; max 500 chars)
"""

from __future__ import annotations

import argparse
import base64
import json
import mimetypes
import os
import stat
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

PACKAGE = "com.fyona.erp.fyona_flutter"
API = "https://androidpublisher.googleapis.com/androidpublisher/v3/applications"
UPLOAD = "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications"
SCOPE = "https://www.googleapis.com/auth/androidpublisher"
DEFAULT_KEY = Path.home() / ".config/fyona-erp/google-play/service-account.json"
IMAGE_TYPES = ("icon", "featureGraphic", "promoGraphic", "tvBanner",
               "phoneScreenshots", "sevenInchScreenshots", "tenInchScreenshots",
               "tvScreenshots", "wearScreenshots")


class PlayError(RuntimeError):
    pass


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _credentials() -> dict:
    text = os.environ.get("PLAY_SERVICE_ACCOUNT_JSON")
    if not text:
        path = Path(os.environ.get("PLAY_SERVICE_ACCOUNT_FILE", DEFAULT_KEY))
        if path.stat().st_mode & (stat.S_IRWXG | stat.S_IRWXO):
            raise PlayError(f"{path} must be private (chmod 600)")
        text = path.read_text(encoding="utf-8")
    info = json.loads(text)
    if info.get("type") != "service_account":
        raise PlayError("not a service-account key")
    return info


def access_token() -> tuple[str, str]:
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import padding

    info = _credentials()
    now = int(time.time())
    header = _b64(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
    claims = _b64(json.dumps({
        "iss": info["client_email"], "scope": SCOPE, "aud": info["token_uri"],
        "iat": now, "exp": now + 3600,
    }).encode())
    key = serialization.load_pem_private_key(info["private_key"].encode(), None)
    signature = key.sign(f"{header}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
    body = urllib.parse.urlencode({
        "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
        "assertion": f"{header}.{claims}.{_b64(signature)}",
    }).encode()
    with urllib.request.urlopen(urllib.request.Request(info["token_uri"], body), timeout=30) as r:
        return json.load(r)["access_token"], info["client_email"]


class Play:
    def __init__(self, package: str = PACKAGE):
        self.package = package
        self.token, self.account = access_token()

    def call(self, method: str, path: str, body=None, *, data: bytes | None = None,
             content_type: str | None = None, upload: bool = False, query: dict | None = None):
        base = UPLOAD if upload else API
        url = f"{base}/{self.package}{path}"
        if query:
            url += "?" + urllib.parse.urlencode(query)
        headers = {"Authorization": f"Bearer {self.token}"}
        if body is not None:
            data = json.dumps(body).encode()
            content_type = "application/json"
        if content_type:
            headers["Content-Type"] = content_type
        request = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=900 if upload else 60) as r:
                raw = r.read()
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", "replace")
            try:
                detail = json.loads(detail)["error"]["message"]
            except Exception:
                detail = detail[:500]
            raise PlayError(f"{method} {path or '/'} → HTTP {e.code}: {detail}") from None
        return json.loads(raw) if raw else {}

    # edits -----------------------------------------------------------------
    def open_edit(self) -> str:
        return self.call("POST", "/edits", {})["id"]

    def delete_edit(self, edit: str) -> None:
        try:
            self.call("DELETE", f"/edits/{edit}")
        except PlayError:
            pass  # an edit that expired or was committed is already gone

    def validate(self, edit: str) -> None:
        self.call("POST", f"/edits/{edit}:validate")

    def commit(self, edit: str, review: bool = True) -> dict:
        # changesNotSentForReview=false → Google sends the changes to review now;
        # true → saved in Play Console only (owner sends them later).
        return self.call("POST", f"/edits/{edit}:commit",
                         query={"changesNotSentForReview": "false" if review else "true"})

    def upload_bundle(self, edit: str, aab: Path) -> int:
        result = self.call("POST", f"/edits/{edit}/bundles", data=aab.read_bytes(),
                           content_type="application/octet-stream", upload=True,
                           query={"uploadType": "media"})
        return int(result["versionCode"])

    def version_codes(self, edit: str) -> list[int]:
        codes = set()
        for track in self.call("GET", f"/edits/{edit}/tracks").get("tracks", []):
            for release in track.get("releases", []):
                codes.update(int(c) for c in release.get("versionCodes", []))
        for bundle in self.call("GET", f"/edits/{edit}/bundles").get("bundles", []):
            codes.add(int(bundle["versionCode"]))
        return sorted(codes)

    # listings ----------------------------------------------------------------
    def apply_metadata(self, edit: str, root: Path, log) -> None:
        for lang_dir in sorted(p for p in root.iterdir() if p.is_dir()):
            lang = lang_dir.name
            fields = {}
            for name, key in (("title", "title"), ("short_description", "shortDescription"),
                              ("full_description", "fullDescription"), ("video", "video")):
                f = lang_dir / f"{name}.txt"
                if f.exists():
                    fields[key] = f.read_text(encoding="utf-8").strip()
            if fields:
                self.call("PATCH", f"/edits/{edit}/listings/{lang}", fields)
                log(f"listing {lang}: {', '.join(fields)}")
            images = lang_dir / "images"
            for image_type in IMAGE_TYPES:
                single = next((images / f"{image_type}{ext}" for ext in (".png", ".jpg", ".jpeg")
                               if (images / f"{image_type}{ext}").exists()), None)
                folder = images / image_type
                files = [single] if single else (sorted(p for p in folder.iterdir() if p.is_file())
                                                 if folder.is_dir() else [])
                if not files:
                    continue
                self.call("DELETE", f"/edits/{edit}/listings/{lang}/{image_type}")
                for f in files:
                    self.call("POST", f"/edits/{edit}/listings/{lang}/{image_type}",
                              data=f.read_bytes(), upload=True, query={"uploadType": "media"},
                              content_type=mimetypes.guess_type(f.name)[0] or "image/png")
                log(f"images {lang}/{image_type}: {len(files)}")


STATE_AR = {
    "RELEASE_LIFECYCLE_STATE_DRAFT": "مسودة",
    "RELEASE_LIFECYCLE_STATE_NOT_SENT_FOR_REVIEW": "لم تُرسل للمراجعة",
    "RELEASE_LIFECYCLE_STATE_IN_REVIEW": "قيد مراجعة Google",
    "RELEASE_LIFECYCLE_STATE_APPROVED_NOT_PUBLISHED": "تمت الموافقة — بانتظار النشر",
    "RELEASE_LIFECYCLE_STATE_NOT_APPROVED": "مرفوض من Google",
    "RELEASE_LIFECYCLE_STATE_PUBLISHED": "منشور",
}


def telegram(text: str) -> bool:
    """Send a text report: env TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID (GitHub
    secrets) or the private ~/.config/fyona-erp/telegram.json (dev server)."""
    token, chat = os.environ.get("TELEGRAM_BOT_TOKEN"), os.environ.get("TELEGRAM_CHAT_ID")
    if not (token and chat):
        cfg = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "fyona-erp/telegram.json"
        if not cfg.exists():
            print("telegram: no credentials", file=sys.stderr)
            return False
        data = json.loads(cfg.read_text(encoding="utf-8"))
        token, chat = data["bot_token"], str(data["chat_id"])
    body = urllib.parse.urlencode({"chat_id": chat, "text": text[:4000]}).encode()
    try:
        with urllib.request.urlopen(f"https://api.telegram.org/bot{token}/sendMessage", body, timeout=30) as r:
            return bool(json.load(r).get("ok"))
    except Exception as e:  # never print the URL (it holds the token)
        print(f"telegram: send failed ({type(e).__name__})", file=sys.stderr)
        return False


def _track_path(track: str) -> str:
    return "/tracks/" + urllib.parse.quote(track, safe="")


def releases(play: "Play", only: list[str] | None = None) -> list[dict]:
    # The release-state endpoint has a small quota: ask only for tracks that
    # hold a release (and only the ones asked for).
    edit = play.open_edit()
    try:
        names = [t["track"] for t in play.call("GET", f"/edits/{edit}/tracks").get("tracks", [])
                 if any(r.get("versionCodes") for r in t.get("releases", []))]
    finally:
        play.delete_edit(edit)
    if only:
        names = [n for n in names if n in only]
    out = []
    for name in names:
        for r in play.call("GET", f"{_track_path(name)}/releases").get("releases", []):
            out.append({"track": name, "name": r.get("releaseName", ""),
                        "codes": [a.get("versionCode") for a in r.get("activeArtifacts", [])],
                        "state": r.get("releaseLifecycleState", "")})
    return out


def _notes(notes_dir: Path | None) -> list[dict]:
    if not notes_dir:
        return []
    notes = []
    for f in sorted(notes_dir.glob("*.txt")):
        text = f.read_text(encoding="utf-8").strip()
        if len(text) > 500:
            raise PlayError(f"{f.name}: release notes over 500 characters")
        notes.append({"language": f.stem, "text": text})
    return notes


def cmd_check(play: Play, args) -> int:
    log = print
    log(f"account: {play.account}")
    log(f"package: {play.package}")
    edit = play.open_edit()
    log("edit opened (throwaway — will be deleted, never committed)")
    try:
        details = play.call("GET", f"/edits/{edit}/details")
        log(f"default language: {details.get('defaultLanguage')}")
        listings = play.call("GET", f"/edits/{edit}/listings").get("listings", [])
        for l in listings:
            log(f"listing {l['language']}: title «{l.get('title', '')}», video: {'yes' if l.get('video') else 'no'}")
        if listings:
            lang = details.get("defaultLanguage") or listings[0]["language"]
            for image_type in ("icon", "featureGraphic", "phoneScreenshots"):
                n = len(play.call("GET", f"/edits/{edit}/listings/{lang}/{image_type}").get("images", []))
                log(f"images {lang}/{image_type}: {n}")
        tracks = play.call("GET", f"/edits/{edit}/tracks").get("tracks", [])
        for t in tracks:
            for r in t.get("releases", []) or [{}]:
                log(f"track {t['track']}: {r.get('status', '-')} codes={r.get('versionCodes', [])} "
                    f"name={r.get('name', '')} fraction={r.get('userFraction', '')}")
        codes = play.version_codes(edit)
        log(f"highest version code on Play: {max(codes) if codes else 'none'}")
        # Write permission, dry run: put the same values back, then validate.
        play.call("PUT", f"/edits/{edit}/details",
                  {k: v for k, v in details.items() if k in ("defaultLanguage", "contactEmail",
                                                             "contactPhone", "contactWebsite")})
        log("write test: app details (same values) — accepted")
        if listings:
            l = listings[0]
            play.call("PUT", f"/edits/{edit}/listings/{l['language']}",
                      {k: l[k] for k in ("language", "title", "shortDescription",
                                         "fullDescription", "video") if k in l})
            log(f"write test: listing {l['language']} (same text) — accepted")
        prod = next((t for t in tracks if t["track"] == "production"), None)
        if prod:
            play.call("PUT", f"/edits/{edit}/tracks/production", prod)
            log("write test: production track (same release) — accepted")
        if args.aab:
            code = play.upload_bundle(edit, Path(args.aab))
            log(f"upload test: bundle accepted by Google (version code {code}, upload key OK)")
        play.validate(edit)
        log("validate: OK (the edit could be committed)")
    finally:
        play.delete_edit(edit)
        log("edit deleted — nothing was published")
    return 0


def cmd_status(play: Play, args) -> int:
    edit = play.open_edit()
    try:
        out = {"tracks": play.call("GET", f"/edits/{edit}/tracks").get("tracks", [])}
    finally:
        play.delete_edit(edit)
    print(json.dumps(out, ensure_ascii=False, indent=1))
    return 0


def cmd_releases(play: Play, args) -> int:
    for r in releases(play, args.tracks):
        print(f"{r['track']}: {r['name']} codes={r['codes']} → {r['state']}")
    return 0


def cmd_watch(play: Play, args) -> int:
    """Report every review/publish state change once (run by a timer)."""
    state_file = Path(args.state)
    old = json.loads(state_file.read_text()) if state_file.exists() else None
    try:
        now = {f"{r['track']}|{r['name']}": r for r in releases(play, args.tracks)}
    except PlayError as e:
        if "quota" in str(e).lower():
            print(f"quota reached, next run retries: {e}")
            return 0
        raise
    changes = []
    for key, r in now.items():
        before = (old or {}).get(key, {}).get("state")
        if old is not None and before != r["state"]:
            changes.append(r)
    for r in changes:
        msg = (f"Google Play — FYONA\nالمسار: {r['track']}\nالإصدار: {r['name']} (كود {', '.join(map(str, r['codes']))})\n"
               f"الحالة: {STATE_AR.get(r['state'], r['state'])}")
        if r["state"] == "RELEASE_LIFECYCLE_STATE_NOT_APPROVED":
            msg += "\nسبب الرفض يظهر في Play Console (Policy status) وفي بريد المطوّر — النشر متوقف."
        print(msg)
        if args.telegram:
            telegram(msg)
    state_file.parent.mkdir(parents=True, exist_ok=True)
    state_file.write_text(json.dumps(now, ensure_ascii=False))
    if old is None:
        print(f"baseline saved: {len(now)} releases")
    return 0


def cmd_next(play: Play, args) -> int:
    edit = play.open_edit()
    try:
        codes = play.version_codes(edit)
    finally:
        play.delete_edit(edit)
    print(max([args.min - 1, *codes]) + 1)
    return 0


def _finish(play: Play, edit: str, commit: bool, log, review: bool = True) -> None:
    if not review:
        # Save as a draft in Play Console, NOT sent for review (owner 10-12:
        # needed so Console shows the declarations a new bundle requires).
        try:
            play.commit(edit, review=False)
        except PlayError as e:
            # Apps without managed publishing refuse the flag; a release in
            # «draft» status is still never reviewed or rolled out.
            if "changesNotSentForReview must not be set" not in str(e):
                raise
            play.call("POST", f"/edits/{edit}:commit")
        log("SAVED in Play Console as a DRAFT release — not rolled out, not sent for review")
        return
    play.validate(edit)
    log("validate: OK")
    if commit:
        play.commit(edit)
        log("COMMITTED — sent to Google for review")
    else:
        play.delete_edit(edit)
        log("dry run: edit deleted, nothing published (add --commit to publish)")


def cmd_publish(play: Play, args) -> int:
    log = print
    aab = Path(args.aab)
    edit = play.open_edit()
    try:
        code = play.upload_bundle(edit, aab)
        log(f"bundle uploaded: version code {code}")
        release = {"versionCodes": [str(code)], "status": args.status}
        if args.name:
            release["name"] = args.name
        if args.status == "inProgress":
            release["userFraction"] = args.fraction
        notes = _notes(Path(args.notes_dir) if args.notes_dir else None)
        if notes:
            release["releaseNotes"] = notes
            log(f"release notes: {', '.join(n['language'] for n in notes)}")
        play.call("PUT", f"/edits/{edit}{_track_path(args.track)}",
                  {"track": args.track, "releases": [release]})
        log(f"track {args.track}: {args.status}")
        if args.metadata:
            play.apply_metadata(edit, Path(args.metadata), log)
        _finish(play, edit, args.commit or args.save_only, log, review=not args.save_only)
    except Exception:
        play.delete_edit(edit)
        raise
    return 0


def cmd_listing(play: Play, args) -> int:
    edit = play.open_edit()
    try:
        play.apply_metadata(edit, Path(args.metadata), print)
        _finish(play, edit, args.commit, print)
    except Exception:
        play.delete_edit(edit)
        raise
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--package", default=PACKAGE)
    sub = parser.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--aab", help="also upload this bundle into the throwaway edit (signing-key test)")
    sub.add_parser("status")
    n = sub.add_parser("next-version-code")
    n.add_argument("--min", type=int, default=1)
    p = sub.add_parser("publish")
    p.add_argument("--aab", required=True)
    p.add_argument("--track", default="production")
    p.add_argument("--status", default="completed", choices=["completed", "inProgress", "draft", "halted"])
    p.add_argument("--fraction", type=float, default=0.1)
    p.add_argument("--name")
    p.add_argument("--notes-dir")
    p.add_argument("--metadata")
    p.add_argument("--commit", action="store_true")
    p.add_argument("--save-only", action="store_true",
                   help="commit as saved changes WITHOUT sending for review (use with --status draft)")
    rl = sub.add_parser("releases")
    rl.add_argument("--tracks", nargs="*")
    w = sub.add_parser("watch")
    w.add_argument("--tracks", nargs="*", default=["production"])
    w.add_argument("--state", default=str(Path.home() / ".local/state/fyona-play/releases.json"))
    w.add_argument("--telegram", action="store_true")
    t = sub.add_parser("telegram", help="send stdin as a Telegram text message")
    l = sub.add_parser("listing")
    l.add_argument("--metadata", required=True)
    l.add_argument("--commit", action="store_true")
    args = parser.parse_args()
    if getattr(args, "save_only", False) and args.status != "draft":
        parser.error("--save-only needs --status draft")
    handlers = {"check": cmd_check, "status": cmd_status, "next-version-code": cmd_next,
                "publish": cmd_publish, "listing": cmd_listing,
                "releases": cmd_releases, "watch": cmd_watch}
    if args.cmd == "telegram":
        return 0 if telegram(sys.stdin.read()) else 1
    try:
        return handlers[args.cmd](Play(args.package), args)
    except PlayError as e:
        print(f"PLAY ERROR: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
