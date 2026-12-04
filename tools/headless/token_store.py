#!/usr/bin/env python3
"""Accountless prepaid token ledger (Token Store) for H2T M5.3 room gateway.

Design guarantees:
- Hash-only persistence: only SHA-256(token) is stored in SQLite; plaintext
  tokens (``h2t_tk_<entropy>``) are returned once on issue/reissue and never
  written to the database or audit log.
- Single-token mutual exclusion: one token can bind at most one active room
  (``active_room_id``) at any instant; repeated wake requests reuse the active
  room for reconnect instead of spawning a second instance.
- Prepaid minute billing with hard stop-loss: exact runtime minute deduction,
  configurable low-balance alert threshold (default <= 5.0 min), and forced
  ``quota_exhausted`` state at 0.0 min to trigger graceful save + sleep.
- Host token vs teammate join code isolation: short-lived random ``join_code``
  records resolve only room connection metadata and never expose host tokens.
- External order reissue: ``reissue_by_order(order_id)`` revokes the old token
  hash and seamlessly transfers remaining minutes and room binding to a new
  token.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import secrets
import sqlite3
import sys
import threading
import time
from typing import Any, Callable

TOKEN_PREFIX = "h2t_tk_"
JOIN_CODE_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
DEFAULT_LOW_BALANCE_MINUTES = 5.0
DEFAULT_JOIN_CODE_TTL_SECONDS = 3600.0


class TokenStoreError(Exception):
    """Base error for token ledger operations."""


class InvalidTokenError(TokenStoreError):
    """Raised when a token does not exist or has been revoked."""


class TokenRevokedError(InvalidTokenError):
    """Raised specifically when a revoked token is presented."""


class QuotaExhaustedError(TokenStoreError):
    """Raised when a token has zero remaining balance."""


class OrderNotFoundError(TokenStoreError):
    """Raised when an external order_id has no active/reissuable token."""


class OrderConflictError(TokenStoreError):
    """Raised when issuing a duplicate active token for the same order_id."""


@dataclass(frozen=True)
class TokenRecord:
    """Public non-secret view of a token row (never contains plaintext)."""

    token_id: str
    order_id: str | None
    balance_minutes: float
    total_granted_minutes: float
    total_consumed_minutes: float
    low_balance_threshold_minutes: float
    status: str
    default_room_id: str
    active_room_id: str | None
    lease_owner: str | None
    lease_acquired_at: float | None
    last_billed_at: float | None
    low_balance_notified: bool
    created_at: float
    updated_at: float
    revoked_at: float | None
    replaced_by_token_id: str | None

    @property
    def low_balance_warning(self) -> bool:
        return (
            self.status == "active"
            and 0.0 < self.balance_minutes <= self.low_balance_threshold_minutes
        )

    def to_public_dict(self) -> dict[str, Any]:
        return {
            "tokenId": self.token_id,
            "orderId": self.order_id,
            "balanceMinutes": round(self.balance_minutes, 4),
            "totalGrantedMinutes": round(self.total_granted_minutes, 4),
            "totalConsumedMinutes": round(self.total_consumed_minutes, 4),
            "lowBalanceThresholdMinutes": self.low_balance_threshold_minutes,
            "lowBalanceWarning": self.low_balance_warning,
            "status": self.status,
            "defaultRoomId": self.default_room_id,
            "activeRoomId": self.active_room_id,
            "createdAt": self.created_at,
            "updatedAt": self.updated_at,
            "revokedAt": self.revoked_at,
        }


@dataclass(frozen=True)
class IssuedToken:
    """Returned once upon minting or reissuing a token."""

    token: str
    record: TokenRecord

    def to_dict(self) -> dict[str, Any]:
        return {
            "token": self.token,
            **self.record.to_public_dict(),
        }


@dataclass(frozen=True)
class LeaseResult:
    """Result of acquiring or reusing a single-token room lease."""

    token_id: str
    room_id: str
    reused: bool
    balance_minutes: float
    low_balance_warning: bool
    status: str


@dataclass(frozen=True)
class DeductionResult:
    """Result of deducting runtime minutes from a token."""

    token_id: str
    room_id: str | None
    deducted_minutes: float
    balance_minutes: float
    status: str
    low_balance_alert_triggered: bool
    low_balance_warning: bool
    quota_exhausted: bool


@dataclass(frozen=True)
class JoinCodeRecord:
    """Public teammate join lookup payload (strictly isolated from host token)."""

    code: str
    room_id: str
    endpoint: str
    steam_lobby_id: str | None
    region: str | None
    created_at: float
    expires_at: float | None

    def to_public_dict(self) -> dict[str, Any]:
        return {
            "joinCode": self.code,
            "roomId": self.room_id,
            "endpoint": self.endpoint,
            "steamLobbyId": self.steam_lobby_id,
            "region": self.region,
            "createdAt": self.created_at,
            "expiresAt": self.expires_at,
        }


def hash_token(plaintext: str) -> str:
    """Return the lowercase hex SHA-256 digest of a plaintext token."""
    if not isinstance(plaintext, str) or not plaintext:
        raise ValueError("token must be a non-empty string")
    return hashlib.sha256(plaintext.encode("utf-8")).hexdigest()


def generate_plaintext_token() -> str:
    """Generate a high-entropy accountless token formatted as ``h2t_tk_<rand>``."""
    return f"{TOKEN_PREFIX}{secrets.token_urlsafe(24)}"


def generate_join_code(length: int = 8) -> str:
    """Generate a short human-typeable random join code without ambiguous chars."""
    if length < 4:
        raise ValueError("join code length must be >= 4")
    return "".join(secrets.choice(JOIN_CODE_ALPHABET) for _ in range(length))


def normalize_join_code(code: str) -> str:
    return "".join(ch for ch in code.strip().upper() if ch.isalnum())


class TokenStore:
    """Thread-safe SQLite-backed prepaid token & join-code ledger."""

    SCHEMA_SQL = """
    CREATE TABLE IF NOT EXISTS tokens (
        token_id TEXT PRIMARY KEY,
        token_hash TEXT UNIQUE NOT NULL,
        order_id TEXT,
        balance_minutes REAL NOT NULL,
        total_granted_minutes REAL NOT NULL,
        total_consumed_minutes REAL NOT NULL DEFAULT 0.0,
        low_balance_threshold_minutes REAL NOT NULL DEFAULT 5.0,
        status TEXT NOT NULL,
        default_room_id TEXT NOT NULL,
        active_room_id TEXT,
        lease_owner TEXT,
        lease_acquired_at REAL,
        last_billed_at REAL,
        low_balance_notified INTEGER NOT NULL DEFAULT 0,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        revoked_at REAL,
        replaced_by_token_id TEXT,
        metadata_json TEXT NOT NULL DEFAULT '{}'
    );

    CREATE INDEX IF NOT EXISTS idx_tokens_order_id ON tokens(order_id);
    CREATE INDEX IF NOT EXISTS idx_tokens_active_room_id ON tokens(active_room_id);

    CREATE TABLE IF NOT EXISTS join_codes (
        code TEXT PRIMARY KEY,
        room_id TEXT NOT NULL,
        token_id TEXT,
        endpoint TEXT NOT NULL,
        steam_lobby_id TEXT,
        region TEXT,
        created_at REAL NOT NULL,
        expires_at REAL,
        revoked INTEGER NOT NULL DEFAULT 0
    );

    CREATE INDEX IF NOT EXISTS idx_join_codes_room_id ON join_codes(room_id);

    CREATE TABLE IF NOT EXISTS ledger_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ts REAL NOT NULL,
        token_id TEXT NOT NULL,
        room_id TEXT,
        event_type TEXT NOT NULL,
        delta_minutes REAL NOT NULL DEFAULT 0.0,
        balance_after REAL NOT NULL,
        detail_json TEXT NOT NULL DEFAULT '{}'
    );

    CREATE INDEX IF NOT EXISTS idx_ledger_events_token_id ON ledger_events(token_id);
    CREATE INDEX IF NOT EXISTS idx_ledger_events_room_id ON ledger_events(room_id);
    """

    def __init__(
        self,
        db_path: str | Path,
        *,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.db_path = Path(db_path)
        self._clock = clock or time.time
        self._lock = threading.RLock()
        if str(self.db_path) != ":memory:":
            self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._conn = sqlite3.connect(
            str(self.db_path),
            check_same_thread=False,
            isolation_level=None,
        )
        self._conn.row_factory = sqlite3.Row
        self._init_db()

    def _init_db(self) -> None:
        with self._lock:
            self._conn.execute("PRAGMA foreign_keys = ON;")
            self._conn.execute("PRAGMA busy_timeout = 5000;")
            if str(self.db_path) != ":memory:":
                self._conn.execute("PRAGMA journal_mode = WAL;")
            self._conn.executescript(self.SCHEMA_SQL)

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def _now(self) -> float:
        return float(self._clock())

    def _begin_immediate(self) -> None:
        self._conn.execute("BEGIN IMMEDIATE;")

    def _row_to_record(self, row: sqlite3.Row) -> TokenRecord:
        return TokenRecord(
            token_id=row["token_id"],
            order_id=row["order_id"],
            balance_minutes=float(row["balance_minutes"]),
            total_granted_minutes=float(row["total_granted_minutes"]),
            total_consumed_minutes=float(row["total_consumed_minutes"]),
            low_balance_threshold_minutes=float(row["low_balance_threshold_minutes"]),
            status=row["status"],
            default_room_id=row["default_room_id"],
            active_room_id=row["active_room_id"],
            lease_owner=row["lease_owner"],
            lease_acquired_at=(
                float(row["lease_acquired_at"])
                if row["lease_acquired_at"] is not None
                else None
            ),
            last_billed_at=(
                float(row["last_billed_at"])
                if row["last_billed_at"] is not None
                else None
            ),
            low_balance_notified=bool(row["low_balance_notified"]),
            created_at=float(row["created_at"]),
            updated_at=float(row["updated_at"]),
            revoked_at=(
                float(row["revoked_at"]) if row["revoked_at"] is not None else None
            ),
            replaced_by_token_id=row["replaced_by_token_id"],
        )

    def _record_event(
        self,
        *,
        ts: float,
        token_id: str,
        room_id: str | None,
        event_type: str,
        delta_minutes: float,
        balance_after: float,
        detail: dict[str, Any] | None = None,
    ) -> None:
        self._conn.execute(
            """
            INSERT INTO ledger_events
                (ts, token_id, room_id, event_type, delta_minutes, balance_after, detail_json)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (
                ts,
                token_id,
                room_id,
                event_type,
                round(float(delta_minutes), 6),
                round(float(balance_after), 6),
                json.dumps(detail or {}, ensure_ascii=False, sort_keys=True),
            ),
        )

    def issue_token(
        self,
        minutes: float,
        *,
        order_id: str | None = None,
        low_balance_threshold_minutes: float = DEFAULT_LOW_BALANCE_MINUTES,
        default_room_id: str | None = None,
        metadata: dict[str, Any] | None = None,
    ) -> IssuedToken:
        """Mint a new prepaid token, persisting only its SHA-256 hash."""
        if minutes <= 0:
            raise ValueError("minutes must be > 0")
        if low_balance_threshold_minutes < 0:
            raise ValueError("low_balance_threshold_minutes must be >= 0")

        plaintext = generate_plaintext_token()
        digest = hash_token(plaintext)
        token_id = f"tk_{secrets.token_hex(8)}"
        room_id = default_room_id or f"rm_{secrets.token_hex(6)}"
        now = self._now()

        with self._lock:
            self._begin_immediate()
            try:
                if order_id is not None:
                    existing = self._conn.execute(
                        """
                        SELECT token_id FROM tokens
                        WHERE order_id = ? AND status != 'revoked'
                        LIMIT 1
                        """,
                        (order_id,),
                    ).fetchone()
                    if existing is not None:
                        raise OrderConflictError(
                            f"active token already exists for order_id={order_id!r}"
                        )

                low_notified = 1 if minutes <= low_balance_threshold_minutes else 0
                self._conn.execute(
                    """
                    INSERT INTO tokens (
                        token_id, token_hash, order_id,
                        balance_minutes, total_granted_minutes, total_consumed_minutes,
                        low_balance_threshold_minutes, status, default_room_id,
                        active_room_id, lease_owner, lease_acquired_at, last_billed_at,
                        low_balance_notified, created_at, updated_at, metadata_json
                    ) VALUES (?, ?, ?, ?, ?, 0.0, ?, 'active', ?, NULL, NULL, NULL, NULL, ?, ?, ?, ?)
                    """,
                    (
                        token_id,
                        digest,
                        order_id,
                        float(minutes),
                        float(minutes),
                        float(low_balance_threshold_minutes),
                        room_id,
                        low_notified,
                        now,
                        now,
                        json.dumps(metadata or {}, ensure_ascii=False, sort_keys=True),
                    ),
                )
                self._record_event(
                    ts=now,
                    token_id=token_id,
                    room_id=None,
                    event_type="issue",
                    delta_minutes=float(minutes),
                    balance_after=float(minutes),
                    detail={"orderId": order_id, "defaultRoomId": room_id},
                )
                row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
                ).fetchone()
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise

        return IssuedToken(token=plaintext, record=self._row_to_record(row))

    def verify_token(self, plaintext: str) -> TokenRecord | None:
        """Look up a token by SHA-256 hash; returns None if not found."""
        if not isinstance(plaintext, str) or not plaintext:
            return None
        digest = hash_token(plaintext)
        with self._lock:
            row = self._conn.execute(
                "SELECT * FROM tokens WHERE token_hash = ?", (digest,)
            ).fetchone()
        return self._row_to_record(row) if row is not None else None

    def get_token_by_id(self, token_id: str) -> TokenRecord | None:
        with self._lock:
            row = self._conn.execute(
                "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
            ).fetchone()
        return self._row_to_record(row) if row is not None else None

    def resolve_current_token_id(self, token_id: str) -> str:
        """Follow ``replaced_by_token_id`` links if a token was reissued while active."""
        current = token_id
        seen: set[str] = set()
        with self._lock:
            while current not in seen:
                seen.add(current)
                row = self._conn.execute(
                    "SELECT replaced_by_token_id FROM tokens WHERE token_id = ?",
                    (current,),
                ).fetchone()
                if row is None or not row["replaced_by_token_id"]:
                    break
                current = str(row["replaced_by_token_id"])
        return current

    def get_token_by_order(self, order_id: str) -> TokenRecord | None:
        with self._lock:
            row = self._conn.execute(
                """
                SELECT * FROM tokens
                WHERE order_id = ? AND status != 'revoked'
                ORDER BY created_at DESC
                LIMIT 1
                """,
                (order_id,),
            ).fetchone()
        return self._row_to_record(row) if row is not None else None

    def topup_token(
        self,
        token_id: str,
        minutes: float,
        *,
        note: str | None = None,
    ) -> TokenRecord:
        """Add prepaid minutes to a non-revoked token (reactivating quota_exhausted)."""
        if minutes <= 0:
            raise ValueError("minutes must be > 0")
        now = self._now()
        with self._lock:
            self._begin_immediate()
            try:
                row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
                ).fetchone()
                if row is None:
                    raise InvalidTokenError(f"unknown token_id={token_id!r}")
                if row["status"] == "revoked":
                    raise TokenRevokedError("cannot top up a revoked token")

                new_balance = float(row["balance_minutes"]) + float(minutes)
                new_granted = float(row["total_granted_minutes"]) + float(minutes)
                threshold = float(row["low_balance_threshold_minutes"])
                low_notified = 0 if new_balance > threshold else int(row["low_balance_notified"])

                self._conn.execute(
                    """
                    UPDATE tokens
                    SET balance_minutes = ?,
                        total_granted_minutes = ?,
                        status = 'active',
                        low_balance_notified = ?,
                        updated_at = ?
                    WHERE token_id = ?
                    """,
                    (new_balance, new_granted, low_notified, now, token_id),
                )
                self._record_event(
                    ts=now,
                    token_id=token_id,
                    room_id=row["active_room_id"],
                    event_type="topup",
                    delta_minutes=float(minutes),
                    balance_after=new_balance,
                    detail={"note": note} if note else {},
                )
                updated = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
                ).fetchone()
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise
        return self._row_to_record(updated)

    def acquire_room_lease(
        self,
        plaintext: str,
        requested_room_id: str | None = None,
        *,
        lease_owner: str | None = None,
        now: float | None = None,
    ) -> LeaseResult:
        """Atomically acquire or reuse the single active room lease for a token.

        If the token already holds an ``active_room_id``, returns that existing
        room with ``reused=True`` so callers reconnect rather than spawning a
        second concurrent authority process.
        """
        if not isinstance(plaintext, str) or not plaintext:
            raise InvalidTokenError("missing token")
        digest = hash_token(plaintext)
        ts = self._now() if now is None else float(now)

        with self._lock:
            self._begin_immediate()
            try:
                row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_hash = ?", (digest,)
                ).fetchone()
                if row is None:
                    raise InvalidTokenError("invalid token")
                if row["status"] == "revoked":
                    raise TokenRevokedError("token has been revoked")

                balance = float(row["balance_minutes"])
                if row["status"] == "quota_exhausted" or balance <= 0.0:
                    raise QuotaExhaustedError("token balance exhausted")

                token_id = row["token_id"]
                threshold = float(row["low_balance_threshold_minutes"])
                existing_room = row["active_room_id"]
                if existing_room:
                    self._record_event(
                        ts=ts,
                        token_id=token_id,
                        room_id=existing_room,
                        event_type="lease_reuse",
                        delta_minutes=0.0,
                        balance_after=balance,
                        detail={
                            "requestedRoomId": requested_room_id,
                            "leaseOwner": lease_owner,
                        },
                    )
                    self._conn.execute("COMMIT;")
                    return LeaseResult(
                        token_id=token_id,
                        room_id=existing_room,
                        reused=True,
                        balance_minutes=balance,
                        low_balance_warning=(0.0 < balance <= threshold),
                        status=row["status"],
                    )

                room_id = requested_room_id or row["default_room_id"]
                self._conn.execute(
                    """
                    UPDATE tokens
                    SET active_room_id = ?,
                        default_room_id = ?,
                        lease_owner = ?,
                        lease_acquired_at = ?,
                        last_billed_at = ?,
                        updated_at = ?
                    WHERE token_id = ?
                    """,
                    (room_id, room_id, lease_owner, ts, ts, ts, token_id),
                )
                self._record_event(
                    ts=ts,
                    token_id=token_id,
                    room_id=room_id,
                    event_type="lease_acquire",
                    delta_minutes=0.0,
                    balance_after=balance,
                    detail={"leaseOwner": lease_owner},
                )
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise

        return LeaseResult(
            token_id=token_id,
            room_id=room_id,
            reused=False,
            balance_minutes=balance,
            low_balance_warning=(0.0 < balance <= threshold),
            status="active",
        )

    def _deduct_locked(
        self,
        row: sqlite3.Row,
        elapsed_minutes: float,
        *,
        ts: float,
        room_id: str | None,
        reason: str,
        update_last_billed: bool,
    ) -> DeductionResult:
        token_id = row["token_id"]
        current_balance = float(row["balance_minutes"])
        threshold = float(row["low_balance_threshold_minutes"])
        already_notified = bool(row["low_balance_notified"])

        deduct = max(0.0, float(elapsed_minutes))
        actual_deduct = min(current_balance, deduct)
        new_balance = max(0.0, round(current_balance - actual_deduct, 6))
        new_consumed = round(float(row["total_consumed_minutes"]) + actual_deduct, 6)

        quota_exhausted = new_balance <= 0.0
        new_status = row["status"]
        if new_status != "revoked":
            new_status = "quota_exhausted" if quota_exhausted else "active"

        low_warning = (not quota_exhausted) and (new_balance <= threshold)
        low_alert_triggered = low_warning and (not already_notified)
        new_notified = 1 if (already_notified or low_alert_triggered) else 0

        if update_last_billed:
            self._conn.execute(
                """
                UPDATE tokens
                SET balance_minutes = ?,
                    total_consumed_minutes = ?,
                    status = ?,
                    low_balance_notified = ?,
                    last_billed_at = ?,
                    updated_at = ?
                WHERE token_id = ?
                """,
                (
                    new_balance,
                    new_consumed,
                    new_status,
                    new_notified,
                    ts,
                    ts,
                    token_id,
                ),
            )
        else:
            self._conn.execute(
                """
                UPDATE tokens
                SET balance_minutes = ?,
                    total_consumed_minutes = ?,
                    status = ?,
                    low_balance_notified = ?,
                    updated_at = ?
                WHERE token_id = ?
                """,
                (new_balance, new_consumed, new_status, new_notified, ts, token_id),
            )

        if actual_deduct > 0.0:
            self._record_event(
                ts=ts,
                token_id=token_id,
                room_id=room_id,
                event_type="deduct",
                delta_minutes=-actual_deduct,
                balance_after=new_balance,
                detail={"reason": reason},
            )
        if low_alert_triggered:
            self._record_event(
                ts=ts,
                token_id=token_id,
                room_id=room_id,
                event_type="low_balance_alert",
                delta_minutes=0.0,
                balance_after=new_balance,
                detail={"thresholdMinutes": threshold, "reason": reason},
            )
        if quota_exhausted and row["status"] != "quota_exhausted":
            self._record_event(
                ts=ts,
                token_id=token_id,
                room_id=room_id,
                event_type="quota_exhausted",
                delta_minutes=0.0,
                balance_after=0.0,
                detail={"reason": reason},
            )

        return DeductionResult(
            token_id=token_id,
            room_id=room_id,
            deducted_minutes=actual_deduct,
            balance_minutes=new_balance,
            status=new_status,
            low_balance_alert_triggered=low_alert_triggered,
            low_balance_warning=low_warning,
            quota_exhausted=quota_exhausted,
        )

    def deduct_minutes(
        self,
        token_id: str,
        elapsed_minutes: float,
        *,
        room_id: str | None = None,
        reason: str = "runtime",
        now: float | None = None,
    ) -> DeductionResult:
        """Directly deduct ``elapsed_minutes`` from ``token_id`` with hard stop-loss."""
        if elapsed_minutes < 0:
            raise ValueError("elapsed_minutes must be >= 0")
        ts = self._now() if now is None else float(now)
        with self._lock:
            self._begin_immediate()
            try:
                row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
                ).fetchone()
                if row is None:
                    raise InvalidTokenError(f"unknown token_id={token_id!r}")
                result = self._deduct_locked(
                    row,
                    elapsed_minutes,
                    ts=ts,
                    room_id=room_id or row["active_room_id"],
                    reason=reason,
                    update_last_billed=False,
                )
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise
        return result

    def settle_active_lease(
        self,
        token_id: str,
        *,
        now: float | None = None,
        reason: str = "tick",
    ) -> DeductionResult:
        """Settle elapsed runtime minutes since ``last_billed_at`` for an active lease."""
        ts = self._now() if now is None else float(now)
        with self._lock:
            self._begin_immediate()
            try:
                row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
                ).fetchone()
                if row is None:
                    raise InvalidTokenError(f"unknown token_id={token_id!r}")
                last_billed = row["last_billed_at"]
                elapsed_minutes = (
                    max(0.0, (ts - float(last_billed)) / 60.0)
                    if last_billed is not None
                    else 0.0
                )
                result = self._deduct_locked(
                    row,
                    elapsed_minutes,
                    ts=ts,
                    room_id=row["active_room_id"],
                    reason=reason,
                    update_last_billed=True,
                )
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise
        return result

    def release_room_lease(
        self,
        token_id: str,
        room_id: str | None = None,
        *,
        settle: bool = True,
        now: float | None = None,
        reason: str = "sleep",
    ) -> DeductionResult | None:
        """Settle final runtime minutes, release ``active_room_id``, and revoke room join codes."""
        ts = self._now() if now is None else float(now)
        with self._lock:
            self._begin_immediate()
            try:
                row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (token_id,)
                ).fetchone()
                if row is None:
                    self._conn.execute("COMMIT;")
                    return None

                active_room = row["active_room_id"]
                effective_room = room_id or active_room
                deduction: DeductionResult | None = None
                balance_after = float(row["balance_minutes"])

                if settle and row["last_billed_at"] is not None:
                    elapsed_minutes = max(
                        0.0, (ts - float(row["last_billed_at"])) / 60.0
                    )
                    deduction = self._deduct_locked(
                        row,
                        elapsed_minutes,
                        ts=ts,
                        room_id=effective_room,
                        reason=reason,
                        update_last_billed=True,
                    )
                    balance_after = deduction.balance_minutes

                if active_room is not None and (
                    room_id is None or active_room == room_id
                ):
                    self._conn.execute(
                        """
                        UPDATE tokens
                        SET active_room_id = NULL,
                            lease_owner = NULL,
                            lease_acquired_at = NULL,
                            last_billed_at = NULL,
                            updated_at = ?
                        WHERE token_id = ?
                        """,
                        (ts, token_id),
                    )
                    self._record_event(
                        ts=ts,
                        token_id=token_id,
                        room_id=active_room,
                        event_type="lease_release",
                        delta_minutes=0.0,
                        balance_after=balance_after,
                        detail={"reason": reason},
                    )

                if effective_room:
                    self._conn.execute(
                        "UPDATE join_codes SET revoked = 1 WHERE room_id = ? AND revoked = 0",
                        (effective_room,),
                    )

                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise
        return deduction

    def reissue_by_order(
        self,
        order_id: str,
        *,
        now: float | None = None,
    ) -> IssuedToken:
        """Revoke the existing token for ``order_id`` and transfer remaining minutes to a fresh token."""
        if not order_id:
            raise ValueError("order_id must be non-empty")
        ts = self._now() if now is None else float(now)
        plaintext = generate_plaintext_token()
        new_hash = hash_token(plaintext)
        new_token_id = f"tk_{secrets.token_hex(8)}"

        with self._lock:
            self._begin_immediate()
            try:
                old = self._conn.execute(
                    """
                    SELECT * FROM tokens
                    WHERE order_id = ? AND status != 'revoked'
                    ORDER BY created_at DESC
                    LIMIT 1
                    """,
                    (order_id,),
                ).fetchone()
                if old is None:
                    raise OrderNotFoundError(
                        f"no active token found for order_id={order_id!r}"
                    )

                old_token_id = old["token_id"]
                remaining = float(old["balance_minutes"])
                new_status = "quota_exhausted" if remaining <= 0.0 else "active"

                self._conn.execute(
                    """
                    UPDATE tokens
                    SET status = 'revoked',
                        active_room_id = NULL,
                        lease_owner = NULL,
                        lease_acquired_at = NULL,
                        last_billed_at = NULL,
                        revoked_at = ?,
                        replaced_by_token_id = ?,
                        updated_at = ?
                    WHERE token_id = ?
                    """,
                    (ts, new_token_id, ts, old_token_id),
                )
                self._record_event(
                    ts=ts,
                    token_id=old_token_id,
                    room_id=old["active_room_id"],
                    event_type="reissue_revoke",
                    delta_minutes=-remaining,
                    balance_after=0.0,
                    detail={"orderId": order_id, "replacedBy": new_token_id},
                )

                self._conn.execute(
                    """
                    INSERT INTO tokens (
                        token_id, token_hash, order_id,
                        balance_minutes, total_granted_minutes, total_consumed_minutes,
                        low_balance_threshold_minutes, status, default_room_id,
                        active_room_id, lease_owner, lease_acquired_at, last_billed_at,
                        low_balance_notified, created_at, updated_at, metadata_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        new_token_id,
                        new_hash,
                        order_id,
                        remaining,
                        float(old["total_granted_minutes"]),
                        float(old["total_consumed_minutes"]),
                        float(old["low_balance_threshold_minutes"]),
                        new_status,
                        old["default_room_id"],
                        old["active_room_id"],
                        old["lease_owner"],
                        old["lease_acquired_at"],
                        old["last_billed_at"],
                        int(old["low_balance_notified"]),
                        ts,
                        ts,
                        old["metadata_json"],
                    ),
                )
                if old["active_room_id"]:
                    self._conn.execute(
                        "UPDATE join_codes SET token_id = ? WHERE token_id = ? AND revoked = 0",
                        (new_token_id, old_token_id),
                    )
                self._record_event(
                    ts=ts,
                    token_id=new_token_id,
                    room_id=old["active_room_id"],
                    event_type="reissue_mint",
                    delta_minutes=remaining,
                    balance_after=remaining,
                    detail={"orderId": order_id, "replaces": old_token_id},
                )
                new_row = self._conn.execute(
                    "SELECT * FROM tokens WHERE token_id = ?", (new_token_id,)
                ).fetchone()
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise

        return IssuedToken(token=plaintext, record=self._row_to_record(new_row))

    def create_join_code(
        self,
        room_id: str,
        endpoint: str,
        *,
        token_id: str | None = None,
        steam_lobby_id: str | None = None,
        region: str | None = None,
        ttl_seconds: float | None = DEFAULT_JOIN_CODE_TTL_SECONDS,
        now: float | None = None,
    ) -> JoinCodeRecord:
        """Issue a short-lived teammate join code isolated from any host token."""
        ts = self._now() if now is None else float(now)
        expires_at = (ts + float(ttl_seconds)) if ttl_seconds is not None else None

        with self._lock:
            self._begin_immediate()
            try:
                # Revoke older active codes for this room so one canonical code is live.
                self._conn.execute(
                    "UPDATE join_codes SET revoked = 1 WHERE room_id = ? AND revoked = 0",
                    (room_id,),
                )
                code = ""
                for _ in range(16):
                    candidate = generate_join_code(8)
                    exists = self._conn.execute(
                        "SELECT 1 FROM join_codes WHERE code = ?", (candidate,)
                    ).fetchone()
                    if exists is None:
                        code = candidate
                        break
                if not code:
                    raise TokenStoreError("failed to allocate unique join code")

                self._conn.execute(
                    """
                    INSERT INTO join_codes
                        (code, room_id, token_id, endpoint, steam_lobby_id, region, created_at, expires_at, revoked)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0)
                    """,
                    (
                        code,
                        room_id,
                        token_id,
                        endpoint,
                        steam_lobby_id,
                        region,
                        ts,
                        expires_at,
                    ),
                )
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise

        return JoinCodeRecord(
            code=code,
            room_id=room_id,
            endpoint=endpoint,
            steam_lobby_id=steam_lobby_id,
            region=region,
            created_at=ts,
            expires_at=expires_at,
        )

    def resolve_join_code(
        self,
        code: str,
        *,
        now: float | None = None,
    ) -> JoinCodeRecord | None:
        """Resolve an active non-expired teammate join code to endpoint metadata."""
        norm = normalize_join_code(code)
        if not norm:
            return None
        ts = self._now() if now is None else float(now)
        with self._lock:
            row = self._conn.execute(
                "SELECT * FROM join_codes WHERE code = ? AND revoked = 0",
                (norm,),
            ).fetchone()
        if row is None:
            return None
        expires_at = float(row["expires_at"]) if row["expires_at"] is not None else None
        if expires_at is not None and ts >= expires_at:
            return None
        return JoinCodeRecord(
            code=row["code"],
            room_id=row["room_id"],
            endpoint=row["endpoint"],
            steam_lobby_id=row["steam_lobby_id"],
            region=row["region"],
            created_at=float(row["created_at"]),
            expires_at=expires_at,
        )

    def revoke_join_codes_for_room(self, room_id: str) -> int:
        with self._lock:
            self._begin_immediate()
            try:
                cur = self._conn.execute(
                    "UPDATE join_codes SET revoked = 1 WHERE room_id = ? AND revoked = 0",
                    (room_id,),
                )
                count = cur.rowcount
                self._conn.execute("COMMIT;")
            except Exception:
                self._conn.execute("ROLLBACK;")
                raise
        return count

    def get_audit_events(
        self,
        *,
        token_id: str | None = None,
        room_id: str | None = None,
        limit: int = 100,
    ) -> list[dict[str, Any]]:
        clauses: list[str] = []
        params: list[Any] = []
        if token_id is not None:
            clauses.append("token_id = ?")
            params.append(token_id)
        if room_id is not None:
            clauses.append("room_id = ?")
            params.append(room_id)
        where = f"WHERE {' AND '.join(clauses)}" if clauses else ""
        params.append(max(1, int(limit)))
        with self._lock:
            rows = self._conn.execute(
                f"""
                SELECT id, ts, token_id, room_id, event_type, delta_minutes, balance_after, detail_json
                FROM ledger_events
                {where}
                ORDER BY id ASC
                LIMIT ?
                """,
                params,
            ).fetchall()
        out: list[dict[str, Any]] = []
        for r in rows:
            out.append(
                {
                    "id": int(r["id"]),
                    "ts": float(r["ts"]),
                    "tokenId": r["token_id"],
                    "roomId": r["room_id"],
                    "eventType": r["event_type"],
                    "deltaMinutes": float(r["delta_minutes"]),
                    "balanceAfter": float(r["balance_after"]),
                    "detail": json.loads(r["detail_json"]),
                }
            )
        return out


def _build_cli() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="H2T M5.3 accountless prepaid token ledger CLI"
    )
    parser.add_argument(
        "--db",
        required=True,
        help="Path to SQLite ledger file (e.g. data/tokens.sqlite3)",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_issue = sub.add_parser("issue", help="Mint a new prepaid token")
    p_issue.add_argument("--minutes", type=float, required=True)
    p_issue.add_argument("--order-id", default=None)
    p_issue.add_argument(
        "--low-balance-threshold",
        type=float,
        default=DEFAULT_LOW_BALANCE_MINUTES,
    )

    p_reissue = sub.add_parser(
        "reissue", help="Revoke old token and mint replacement by order_id"
    )
    p_reissue.add_argument("--order-id", required=True)

    p_inspect = sub.add_parser("inspect", help="Inspect token status by token or order")
    g = p_inspect.add_mutually_exclusive_group(required=True)
    g.add_argument("--token", default=None)
    g.add_argument("--order-id", default=None)

    p_audit = sub.add_parser("audit", help="Dump recent ledger audit events")
    p_audit.add_argument("--token-id", default=None)
    p_audit.add_argument("--room-id", default=None)
    p_audit.add_argument("--limit", type=int, default=50)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_cli().parse_args(argv)
    store = TokenStore(args.db)
    try:
        if args.command == "issue":
            issued = store.issue_token(
                args.minutes,
                order_id=args.order_id,
                low_balance_threshold_minutes=args.low_balance_threshold,
            )
            print(json.dumps(issued.to_dict(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "reissue":
            reissued = store.reissue_by_order(args.order_id)
            print(json.dumps(reissued.to_dict(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "inspect":
            rec = (
                store.verify_token(args.token)
                if args.token is not None
                else store.get_token_by_order(args.order_id)
            )
            if rec is None:
                print(json.dumps({"ok": False, "error": "not_found"}))
                return 1
            print(json.dumps({"ok": True, "token": rec.to_public_dict()}, ensure_ascii=False, indent=2))
            return 0
        if args.command == "audit":
            events = store.get_audit_events(
                token_id=args.token_id,
                room_id=args.room_id,
                limit=args.limit,
            )
            print(json.dumps({"ok": True, "events": events}, ensure_ascii=False, indent=2))
            return 0
    finally:
        store.close()
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
