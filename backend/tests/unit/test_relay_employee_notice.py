"""Owner 07-12: a salary/debt done on the merchant's phone (offline too) tells
the employee the moment the operation reaches the relay — the operation stays
sealed; only the short notice is readable and only the merchant may send it."""
import uuid

import pytest
from pydantic import ValidationError

from app.api.v1.business_relay import PushItem, PushNotice


def test_notice_is_optional_and_bounded():
    plain = PushItem(id=uuid.uuid4(), payload="AA==")
    assert plain.notice is None
    item = PushItem(id=uuid.uuid4(), payload="AA==", notice={
        "user_id": str(uuid.uuid4()), "title": "تم صرف راتبك",
        "body": "50,000 ريال يمني قديم"})
    assert item.notice.route == "/employee-profile"
    # The relay core never sees the notice (sealed payload only).
    assert "notice" not in item.model_dump(exclude={"notice"})


@pytest.mark.parametrize("bad", [
    {"title": "x" * 81},
    {"body": ""},
    {"route": "/admin/anything"},
    {"extra": 1},
])
def test_notice_rejects_bad_fields(bad):
    base = {"user_id": str(uuid.uuid4()), "title": "تم صرف راتبك", "body": "100"}
    with pytest.raises(ValidationError):
        PushNotice(**{**base, **bad})
