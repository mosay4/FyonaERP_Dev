"""Apple In-App Purchase (StoreKit 2) records — new, additive tables.

One row per App Store transaction id (idempotency). The original transaction
id binds a subscription to exactly ONE FYONA account: a restore from another
account is refused, so one Apple purchase can never unlock two accounts.
"""
import uuid
from datetime import datetime, timezone

from sqlalchemy import Boolean, Column, DateTime, ForeignKey, Index, Integer, String
from sqlalchemy.dialects.postgresql import UUID as PG_UUID

from app.core.database import Base


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


class AppleIapTransaction(Base):
    __tablename__ = "apple_iap_transactions"
    __table_args__ = (
        Index("ix_apple_iap_original", "original_transaction_id"),
        Index("ix_apple_iap_org", "organization_id"),
    )

    id = Column(PG_UUID(as_uuid=True), primary_key=True, default=uuid.uuid4)
    transaction_id = Column(String(64), nullable=False, unique=True)
    original_transaction_id = Column(String(64), nullable=False)
    user_id = Column(PG_UUID(as_uuid=True), ForeignKey("users.id", ondelete="SET NULL"), nullable=True)
    organization_id = Column(PG_UUID(as_uuid=True), ForeignKey("organizations.id", ondelete="SET NULL"), nullable=True)
    product_id = Column(String(100), nullable=False)
    plan = Column(String(20), nullable=False)               # personal | business | premium
    environment = Column(String(20), nullable=False)        # Sandbox | Production | Xcode
    purchase_date = Column(DateTime(timezone=True))
    expires_date = Column(DateTime(timezone=True))
    price_milli = Column(Integer)                            # Apple price × 1000 (customer price)
    currency = Column(String(3))
    storefront = Column(String(3))
    status = Column(String(20), nullable=False, default="active")  # active | revoked | upgraded | conflict | expired
    auto_renew = Column(Boolean)
    invoice_number = Column(String(40))
    source = Column(String(20), default="app")               # app | restore | notification
    created_at = Column(DateTime(timezone=True), default=utcnow)
    updated_at = Column(DateTime(timezone=True), default=utcnow, onupdate=utcnow)


class AppleIapNotification(Base):
    """App Store Server Notifications V2: processed at most once per UUID."""
    __tablename__ = "apple_iap_notifications"

    notification_uuid = Column(String(64), primary_key=True)
    notification_type = Column(String(60), nullable=False)
    subtype = Column(String(60))
    environment = Column(String(20))
    status = Column(String(20), default="processed")
    processed_at = Column(DateTime(timezone=True), default=utcnow)
