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
