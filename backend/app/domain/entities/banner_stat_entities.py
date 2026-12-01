"""Daily banner counters (aggregates only — no user identifiers)."""
import uuid

from sqlalchemy import BigInteger, Column, Date, Integer, String, UniqueConstraint
from sqlalchemy.dialects.postgresql import UUID

from app.core.database import Base


class BannerDailyStat(Base):
    __tablename__ = "banner_daily_stats"
    __table_args__ = (
        UniqueConstraint("banner_id", "day", "section", "platform",
                         name="uq_banner_daily_stats_key"),
    )

    id = Column(UUID(as_uuid=True), primary_key=True, default=uuid.uuid4)
    banner_id = Column(String(64), nullable=False, index=True)
    day = Column(Date, nullable=False, index=True)
    section = Column(String(16), nullable=False, default="personal")
    platform = Column(String(16), nullable=False, default="other")
    views = Column(Integer, nullable=False, default=0)
    clicks = Column(Integer, nullable=False, default=0)
    watch_seconds = Column(BigInteger, nullable=False, default=0)
