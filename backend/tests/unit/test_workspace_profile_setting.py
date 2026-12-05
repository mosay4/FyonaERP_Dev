"""FYONA Smart Workspace (owner, 01-12): the shared business setting only
takes known features and small values."""

import pytest
from fastapi import HTTPException

from app.api.v1.project_settings import SettingsPatch, _workspace


def test_a_valid_profile_is_kept_clean():
    out = _workspace({'features': ['sales', 'inventory', 'sales'], 'activity': 'restaurant',
                      'answers': {'stock': True}, 'at': 1700000000000})
    assert out == {'v': 1, 'features': ['inventory', 'sales'], 'activity': 'restaurant',
                   'answers': {'stock': True}, 'at': 1700000000000}
    # «everything» is features = None.
    assert _workspace({'features': None, 'at': 5})['features'] is None


@pytest.mark.parametrize('bad', [
    {'features': ['sales', 'delete_everything'], 'at': 1},
    {'features': 'sales', 'at': 1},
    {'features': [], 'activity': 'x' * 41, 'at': 1},
    {'features': [], 'answers': {'a': 'yes'}, 'at': 1},
    {'features': [], 'at': -1},
    {'features': []},
])
def test_anything_else_is_refused(bad):
    with pytest.raises(HTTPException):
        _workspace(bad)


def test_the_patch_accepts_the_new_key():
    p = SettingsPatch(workspace_profile={'features': ['sales'], 'at': 1})
    assert p.model_dump(exclude_none=True) == {'workspace_profile': {'features': ['sales'], 'at': 1}}


# ── Per branch (owner, 05-12 e) ─────────────────────────────────────────────
import json
import uuid
from types import SimpleNamespace

import app.main  # noqa: F401  (every mapper, as in the running API)
from app.api.v1 import project_settings as ps

ORG = str(uuid.uuid4())
B1, B2 = str(uuid.uuid4()), str(uuid.uuid4())


class _Db:
    def __init__(self):
        self.row = None

    async def get(self, _model, _key):
        return self.row

    def add(self, row):
        self.row = row

    async def commit(self):
        pass


def _request(scope=None):
    return SimpleNamespace(headers={'X-Branch-Token': 'tok' if scope else None},
                           url=SimpleNamespace(path='/api/v1/business/project-settings'))


async def _save(db, monkeypatch, body, *, policy=None, scope=None):
    async def _policy(*_a):
        return policy
    monkeypatch.setattr(ps, 'member_policy', _policy)
    monkeypatch.setattr(ps, 'decode_scope_token', lambda t: scope if t else None)
    out = await ps.save_settings(SettingsPatch(**body), _request(scope), ORG, uuid.uuid4(), db)
    return json.loads(db.row.settings)


def _profile(feats, at):
    return {'features': feats, 'at': at}


async def test_each_branch_keeps_its_own_customization(monkeypatch):
    db = _Db()
    await _save(db, monkeypatch, {'branch_workspace_profile': {'branch_id': B1, 'profile': _profile(['sales'], 10)}})
    s = await _save(db, monkeypatch, {'branch_workspace_profile': {'branch_id': B2, 'profile': _profile(['debts'], 11)}})
    assert s['branches'][B1]['workspace_profile']['features'] == ['sales']
    assert s['branches'][B2]['workspace_profile']['features'] == ['debts']
    assert 'workspace_profile' not in s  # the company-wide value is untouched
    # An older change from another device never overwrites a newer one.
    s = await _save(db, monkeypatch, {'branch_workspace_profile': {'branch_id': B1, 'profile': _profile(['returns'], 5)}})
    assert s['branches'][B1]['workspace_profile']['features'] == ['sales']


async def test_invoice_design_per_branch_merges_templates(monkeypatch):
    db = _Db()
    await _save(db, monkeypatch, {'branch_invoice_design': {'branch_id': B1, 'design': {'paper': {'a': 1}}}})
    s = await _save(db, monkeypatch, {'branch_invoice_design': {'branch_id': B1, 'design': {'thermal': {'b': 2}}}})
    assert s['branches'][B1]['invoice_design'] == {'paper': {'a': 1}, 'thermal': {'b': 2}}
    assert B2 not in s['branches'] and 'invoice_design' not in s


async def test_all_branches_view_never_writes(monkeypatch):
    db = _Db()
    with pytest.raises(HTTPException) as e:
        await _save(db, monkeypatch, {'branch_workspace_profile': {'branch_id': B1, 'profile': _profile(['sales'], 1)}},
                    scope={'mode': 'all', 'branch_ids': [B1, B2]})
    assert e.value.status_code == 409


async def test_an_employee_customizes_only_their_branch(monkeypatch):
    full = {'*': True}
    monkeypatch.setattr(ps, 'full_access', lambda p: True)
    db = _Db()
    with pytest.raises(HTTPException) as e:
        await _save(db, monkeypatch, {'branch_workspace_profile': {'branch_id': B2, 'profile': _profile(['sales'], 1)}},
                    policy=full, scope={'mode': 'branch', 'branch': B1})
    assert e.value.status_code == 403
    s = await _save(db, monkeypatch, {'branch_workspace_profile': {'branch_id': B1, 'profile': _profile(['sales'], 1)}},
                    policy=full, scope={'mode': 'branch', 'branch': B1})
    assert s['branches'][B1]['workspace_profile']['features'] == ['sales']


async def test_bad_branch_id_is_refused(monkeypatch):
    with pytest.raises(HTTPException):
        await _save(_Db(), monkeypatch, {'branch_workspace_profile': {'branch_id': 'x; drop', 'profile': _profile([], 1)}})
