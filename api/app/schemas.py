import re
from datetime import time, datetime, timezone
from typing import Optional

from pydantic import BaseModel, field_validator, Field, field_serializer


def _ensure_utc(dt: Optional[datetime]) -> Optional[datetime]:
    """Convert naive datetimes (from legacy rows) to UTC-aware."""
    if dt is None:
        return None
    if dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt


# --- Auth ---
class UserCreate(BaseModel):
    email: str
    password: str = Field(min_length=6)
    name: str = Field(min_length=1)

    @field_validator("email")
    @classmethod
    def validate_email(cls, v: str) -> str:
        if not re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", v):
            raise ValueError("Invalid email format")
        return v.lower().strip()


class UserLogin(BaseModel):
    email: str
    password: str


class Token(BaseModel):
    access_token: str
    token_type: str = "bearer"


class UserOut(BaseModel):
    id: str
    email: str
    name: str


# --- Device ---
class DeviceCreate(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    child_name: str = Field(min_length=1, max_length=100)
    child_id: Optional[str] = None            # attach to an existing child; a new one is created if omitted
    platform: str = Field(default="macos", pattern="^(macos|android|ios)$")


class DeviceUpdate(BaseModel):
    name: Optional[str] = Field(None, min_length=1, max_length=100)
    child_name: Optional[str] = Field(None, min_length=1, max_length=100)
    child_id: Optional[str] = None
    daily_cap_minutes: Optional[int] = Field(default=None, ge=0, le=1440)
    deep_lock_enabled: Optional[bool] = None


class DeviceOut(BaseModel):
    id: str
    name: str
    child_name: str
    api_token: str
    shared_secret: Optional[str] = None
    agent_version: Optional[str] = None
    last_seen: Optional[datetime] = None
    created_at: datetime
    bonus_until: Optional[datetime] = None
    child_id: Optional[str] = None
    platform: str = "macos"
    daily_cap_minutes: Optional[int] = None
    deep_lock_enabled: bool = True

    @field_serializer("last_seen", "created_at", "bonus_until")
    def _serialize_dt(self, dt: Optional[datetime]) -> Optional[str]:
        dt = _ensure_utc(dt)
        return dt.isoformat() if dt else None


class DeviceListOut(BaseModel):
    id: str
    name: str
    child_name: str
    agent_version: Optional[str] = None
    last_seen: Optional[datetime] = None
    child_id: Optional[str] = None
    platform: str = "macos"
    daily_cap_minutes: Optional[int] = None

    @field_serializer("last_seen")
    def _serialize_last_seen(self, dt: Optional[datetime]) -> Optional[str]:
        dt = _ensure_utc(dt)
        return dt.isoformat() if dt else None


# --- Policy ---
TIME_PATTERN = re.compile(r"^([01]\d|2[0-3]):([0-5]\d)$")


def validate_time_str(v: str | None) -> str | None:
    if v is None:
        return None
    if not TIME_PATTERN.match(v):
        raise ValueError(f"Invalid time format '{v}', expected HH:MM (00:00-23:59)")
    return v


class PolicyUpdate(BaseModel):
    downtime_enabled: Optional[bool] = None
    downtime_start: Optional[str] = None
    downtime_end: Optional[str] = None
    downtime_weekday_start: Optional[str] = None
    downtime_weekday_end: Optional[str] = None
    downtime_weekend_start: Optional[str] = None
    downtime_weekend_end: Optional[str] = None
    screen_time_enabled: Optional[bool] = None
    screen_time_limit_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_weekend_limit_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_mon_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_tue_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_wed_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_thu_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_fri_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_sat_minutes: Optional[int] = Field(None, ge=1, le=1440)
    screen_time_sun_minutes: Optional[int] = Field(None, ge=1, le=1440)

    @field_validator(
        "downtime_start", "downtime_end",
        "downtime_weekday_start", "downtime_weekday_end",
        "downtime_weekend_start", "downtime_weekend_end",
    )
    @classmethod
    def check_time_format(cls, v):
        return validate_time_str(v)


class PolicyOut(BaseModel):
    downtime_enabled: bool
    downtime_start: str
    downtime_end: str
    downtime_weekday_start: Optional[str] = None
    downtime_weekday_end: Optional[str] = None
    downtime_weekend_start: Optional[str] = None
    downtime_weekend_end: Optional[str] = None
    screen_time_enabled: bool
    screen_time_limit_minutes: int
    screen_time_weekend_limit_minutes: Optional[int] = None
    screen_time_mon_minutes: Optional[int] = None
    screen_time_tue_minutes: Optional[int] = None
    screen_time_wed_minutes: Optional[int] = None
    screen_time_thu_minutes: Optional[int] = None
    screen_time_fri_minutes: Optional[int] = None
    screen_time_sat_minutes: Optional[int] = None
    screen_time_sun_minutes: Optional[int] = None


# --- Usage ---
DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")


DIAG_MAX_CHARS = 8000


class UsageReport(BaseModel):
    """Sent by the macOS agent to report usage."""
    date: str
    total_minutes: float = Field(ge=0.0)
    # Phones only: what the agent saw since its last report (usage events, armings), kept
    # in the usage journal to trace a disputed count.
    # Truncated, never rejected: a diag problem must not fail the usage report.
    diag: Optional[str] = None

    @field_validator("diag")
    @classmethod
    def truncate_diag(cls, v: Optional[str]) -> Optional[str]:
        return v[-DIAG_MAX_CHARS:] if v else v

    @field_validator("date")
    @classmethod
    def validate_date(cls, v: str) -> str:
        if not DATE_PATTERN.match(v):
            raise ValueError("Invalid date format, expected YYYY-MM-DD")
        return v


class UsageOut(BaseModel):
    date: str
    total_minutes: float


# --- Agent config (what the agent polls) ---
class AgentConfig(BaseModel):
    """Full config the agent needs to enforce rules."""
    downtime_enabled: bool
    downtime_start: str
    downtime_end: str
    screen_time_enabled: bool
    screen_time_limit_minutes: int
    used_minutes_today: float
    device_used_minutes: float = 0.0       # this device's own total for the day
    device_cap_minutes: Optional[int] = None  # per-device ceiling; null = no ceiling
    activities: list["ActivityOut"] = Field(default_factory=list)
    bonus_until: Optional[datetime] = None  # parent-granted temporary unlock window
    deep_lock_enabled: bool = True  # macOS: freeze apps + kiosk + key guard while locked

    @field_serializer("bonus_until")
    def _serialize_bonus_until(self, v: Optional[datetime]) -> Optional[str]:
        v = _ensure_utc(v)
        return v.isoformat() if v else None


class GrantBonusRequest(BaseModel):
    minutes: int = Field(ge=1, le=120)


class GrantBonusResponse(BaseModel):
    bonus_until: datetime

    @field_serializer("bonus_until")
    def _serialize(self, v: datetime) -> str:
        return _ensure_utc(v).isoformat()


class ActivityCreate(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    day_of_week: int = Field(ge=0, le=6)
    start_time: str
    end_time: str
    buffer_before_minutes: int = Field(5, ge=0, le=60)
    buffer_after_minutes: int = Field(5, ge=0, le=60)
    enabled: bool = True
    # None = every device of the child; otherwise only these (at least one).
    device_ids: Optional[list[str]] = Field(None, min_length=1, max_length=50)

    @field_validator("start_time", "end_time")
    @classmethod
    def check_time(cls, v):
        if not TIME_PATTERN.match(v):
            raise ValueError(f"Invalid time format '{v}', expected HH:MM")
        return v


class ActivityUpdate(BaseModel):
    name: Optional[str] = Field(None, min_length=1, max_length=100)
    day_of_week: Optional[int] = Field(None, ge=0, le=6)
    start_time: Optional[str] = None
    end_time: Optional[str] = None
    buffer_before_minutes: Optional[int] = Field(None, ge=0, le=60)
    buffer_after_minutes: Optional[int] = Field(None, ge=0, le=60)
    enabled: Optional[bool] = None
    # Unlike the fields above, an explicit null is meaningful: back to "every device".
    # Leaving the key out keeps the current choice (see `model_fields_set`).
    device_ids: Optional[list[str]] = Field(None, min_length=1, max_length=50)

    @field_validator("start_time", "end_time")
    @classmethod
    def check_time(cls, v):
        return validate_time_str(v)


class ActivityOut(BaseModel):
    id: str
    name: str
    day_of_week: int
    start_time: str
    end_time: str
    buffer_before_minutes: int
    buffer_after_minutes: int
    enabled: bool
    device_ids: Optional[list[str]] = None  # None = every device of the child


class TOTPVerifyRequest(BaseModel):
    code: str = Field(min_length=6, max_length=6)


class TOTPVerifyResponse(BaseModel):
    valid: bool
    granted_minutes: int = 0


# --- Children ---
class ChildCreate(BaseModel):
    name: str = Field(min_length=1, max_length=100)


class ChildUpdate(BaseModel):
    name: Optional[str] = Field(default=None, min_length=1, max_length=100)


class ChildOut(BaseModel):
    id: str
    name: str
    bonus_until: Optional[datetime] = None
    created_at: Optional[datetime] = None
    device_ids: list[str] = Field(default_factory=list)

    @field_serializer("bonus_until", "created_at")
    def _serialize_dt(self, v: Optional[datetime]) -> Optional[str]:
        v = _ensure_utc(v)
        return v.isoformat() if v else None


# Resolve forward reference
AgentConfig.model_rebuild()
