"""Update management (round 2): optional / forced, staged rollout, halting a
bad version, «what's new» once per version, Windows package integrity."""

import hashlib

import pytest

from app.api.v1.app_updates import bucket, decide
from tests.unit.auth2_support import DeviceKey, env, register  # noqa: F401
from tests.unit.test_admin_center import _as_admin


def rel(id, build, **kw):
    return {"id": id, "platform": kw.pop("platform", "android"), "version": f"1.4.{build}", "build": build,
            "kind": kw.pop("kind", "optional"), "status": kw.pop("status", "active"), "rollout": kw.pop("rollout", 100),
            "notes_ar": kw.pop("notes_ar", ["تحسين"]), "notes_en": ["Better"], **kw}


def test_rules():
    rows = [rel("a", 100, notes_ar=["أ"]), rel("b", 101, kind="forced"), rel("c", 102)]
    d = decide(rows, "android", 100, "x")
    assert d["update"]["build"] == 102 and d["update"]["kind"] == "forced"  # a skipped forced stays forced
    assert d["whats_new"]["notes_ar"] == ["أ"]
    assert decide(rows, "android", 102, "x")["update"] is None
    assert decide(rows, "ios", 1, "x")["update"] is None  # other platform
    # halted: never offered; an install ON a halted build must move.
    rows = [rel("a", 100, status="halted"), rel("b", 101)]
    assert decide(rows, "android", 99, "x")["update"]["build"] == 101
    assert decide(rows, "android", 100, "x")["update"]["kind"] == "forced"
    assert decide([rel("h", 103, status="halted")], "android", 100, "x")["update"] is None


def test_staged_rollout_is_stable_and_proportional():
    ids = [f"install-{i}" for i in range(2000)]
    inside = [i for i in ids if decide([rel("r", 200, rollout=25)], "android", 1, i)["update"]]
    assert 400 < len(inside) < 600
    # growing the stage keeps everyone already in
    wider = {i for i in ids if decide([rel("r", 200, rollout=60)], "android", 1, i)["update"]}
    assert set(inside) <= wider
    assert decide([rel("r", 200, rollout=0)], "android", 1, "x")["update"] is None
    assert bucket("x", "r") == bucket("x", "r")


def test_windows_needs_a_package():
    r = rel("w", 300, platform="windows")
    assert decide([r], "windows", 1, "x")["update"] is None
    r["package"] = {"file": "f.exe", "sha256": "ab" * 32, "size": 10}
    u = decide([r], "windows", 1, "x")["update"]
    assert u["download_path"] == "/app/update/package/w" and u["sha256"] == "ab" * 32


@pytest.mark.asyncio
async def test_admin_flow_and_package(env, monkeypatch, tmp_path):
    import app.api.v1.app_updates as m
    monkeypatch.setattr(m, "UPLOAD_ROOT", str(tmp_path))
    await register(env, DeviceKey())
    h = await _as_admin(env, monkeypatch)
    c = env.client
    r = await c.post("/admin/app-releases", headers=h, json={
        "platform": "windows", "version": "1.4.134", "build": 6200, "kind": "optional",
        "notes_ar": "- سرعة أعلى\n- إصلاحات", "rollout": 100})
    assert r.status_code == 200, r.text
    rid = r.json()["data"]["release"]["id"]
    assert r.json()["data"]["release"]["notes_ar"] == ["سرعة أعلى", "إصلاحات"]
    assert (await c.post("/admin/app-releases", headers=h, json={"platform": "windows", "version": "1.4.134", "build": 6200})).status_code == 409
    assert (await c.get("/app/update", params={"platform": "windows", "build": 6193})).json()["data"]["update"] is None
    blob = b"MZ" + b"\0" * 1000
    r = await c.post(f"/admin/app-releases/{rid}/package", headers=h, files={"package": ("setup.exe", blob, "application/octet-stream")})
    assert r.status_code == 200, r.text
    u = (await c.get("/app/update", params={"platform": "windows", "build": 6193, "install_id": "i"})).json()["data"]["update"]
    assert u["sha256"] == hashlib.sha256(blob).hexdigest() and u["size"] == len(blob)
    got = await c.get(u["download_path"])
    assert got.status_code == 200 and got.content == blob
    # halt: no longer offered nor downloadable
    assert (await c.put(f"/admin/app-releases/{rid}", headers=h, json={"status": "halted"})).status_code == 200
    assert (await c.get("/app/update", params={"platform": "windows", "build": 6193})).json()["data"]["update"] is None
    assert (await c.get(u["download_path"])).status_code == 404
    assert (await c.get("/app/update", params={"platform": "symbian", "build": 1})).status_code == 400
    assert (await c.delete(f"/admin/app-releases/{rid}", headers=h)).status_code == 200
    # iOS needs its App Store link (owner 05-12: a release with none showed
    # nothing on iPhones), on create and on edit.
    ios = {"platform": "ios", "version": "1.4.138", "build": 6400, "kind": "forced", "rollout": 100}
    assert (await c.post("/admin/app-releases", headers=h, json=ios)).status_code == 400
    r = await c.post("/admin/app-releases", headers=h, json={
        **ios, "store_url": "https://apps.apple.com/app/id6839845206"})
    assert r.status_code == 200, r.text
    iid = r.json()["data"]["release"]["id"]
    assert (await c.put(f"/admin/app-releases/{iid}", headers=h, json={"store_url": ""})).status_code == 400
