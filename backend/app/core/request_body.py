"""Reading a JSON body inside guards and hand-written handlers.

Red team 06-12: a body that is not JSON, or JSON that is not an object (a
list, a number), made several guards answer 500. Here it is a clean 422.
"""
from fastapi import HTTPException, Request


async def json_object(request: Request, *, required: bool = True) -> dict:
    try:
        body = await request.json()
    except ValueError:
        body = None
    if isinstance(body, dict):
        return body
    if not required:
        return {}
    raise HTTPException(status_code=422, detail="بيانات الطلب غير صالحة")


def object_items(body: dict, key: str = "items") -> list[dict]:
    """A list of objects from the body; anything else is refused (422)."""
    value = body.get(key) or []
    if not isinstance(value, list) or not all(isinstance(v, dict) for v in value):
        raise HTTPException(status_code=422, detail="بيانات الطلب غير صالحة")
    return value
