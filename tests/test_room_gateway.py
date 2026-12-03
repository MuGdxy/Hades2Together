#!/usr/bin/env python3
"""Offline unit & loopback HTTP integration tests for D112 / M5.3 gateway.

Covers:
1. Accountless prepaid TokenStore: hash-only SQLite persistence (verified by
   scanning raw DB bytes for plaintext), minute deduction, <= 5 min low-balance
   warning & audit event, 0 min hard stop-loss (`quota_exhausted`), single-token
   concurrent mutual exclusion, and `reissue_by_order(order_id)`.
2. Join-code isolation: `GET /api/join/<code>` exposes room endpoint / Steam
   Lobby ID / region while never leaking host token, hash, order ID, balance,
   or ops webPort.
3. RoomGateway wake-on-connect: isolated per-room `saved_games` + `h2t_save`
   directories, non-conflicting `playerPort`/`webPort`/`H2T_INSTANCE_ID`,
   `/api/status` HTTP readiness probe, and 10-way concurrent wake coalescing
   (10 parallel HTTP wakes spawn exactly 1 authority process).
4. Idle-sleep auto-save + archive (`h2tsave.cur` / `.prev` with SHA-256
   manifest) + resource/port/lease release + seamless second wake restoring the
   exact same room directory & saves.
5. Zero-balance forced save + sleep during runtime and HTTP 402 refusal on
   subsequent wake.
6. Self-hosted `--no-billing` mode, `max_active_rooms` capacity protection
   (HTTP 503), and slot recovery after sleep.
7. Safety guards (`Saved Games` refusal) and strict UTF-8 no-BOM check on all
   D112 Python and Markdown deliverables.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

from tools.headless.room_gateway import (
    AuthorityLaunchSpec,
    LaunchAuthorityBackend,
    MockProcessBackend,
    RoomGateway,
    assert_safe_data_root,
    create_gateway_http_server,
)
from tools.headless.token_store import (
    InvalidTokenError,
    OrderConflictError,
    OrderNotFoundError,
    QuotaExhaustedError,
    TokenRevokedError,
    TokenStore,
    hash_token,
)

REPO_ROOT = Path(__file__).resolve().parent.parent


class _FakeClock:
    def __init__(self, start: float = 1_700_000_000.0) -> None:
        self._lock = threading.Lock()
        self._now = float(start)

    def __call__(self) -> float:
        with self._lock:
            return self._now

    def advance(self, seconds: float) -> float:
        with self._lock:
            self._now += float(seconds)
            return self._now


def _http_json(
    base_url: str,
    method: str,
    path: str,
    body: dict | None = None,
    headers: dict[str, str] | None = None,
) -> tuple[int, dict, str]:
    url = f"{base_url}{path}"
    req_headers = dict(headers or {})
    data: bytes | None = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        req_headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10.0) as resp:
            text = resp.read().decode("utf-8")
            return int(resp.status), json.loads(text), text
    except urllib.error.HTTPError as exc:
        try:
            text = exc.read().decode("utf-8")
            return int(exc.code), json.loads(text), text
        finally:
            exc.close()


class _GatewayHarness:
    """Manages a RoomGateway + live loopback ThreadingHTTPServer for a test."""

    def __init__(
        self,
        *,
        require_token: bool = True,
        max_active_rooms: int = 6,
        idle_sleep_seconds: float = 300.0,
        ready_delay_seconds: float = 0.0,
        default_online_seats: int = 0,
        region: str = "cn-shenzhen",
        admin_key: str | None = "test-admin-secret",
        player_port_range: tuple[int, int] = (37100, 37199),
        web_port_range: tuple[int, int] = (38100, 38199),
    ) -> None:
        self.tmpdir = tempfile.TemporaryDirectory(prefix="h2t-m53-test-")
        self.root = Path(self.tmpdir.name)
        self.clock = _FakeClock()
        self.backend = MockProcessBackend(
            ready_delay_seconds=ready_delay_seconds,
            default_online_seats=default_online_seats,
            use_loopback_http=True,
        )
        self.gateway = RoomGateway(
            data_root=self.root / "gwdata",
            backend=self.backend,
            require_token=require_token,
            max_active_rooms=max_active_rooms,
            idle_sleep_seconds=idle_sleep_seconds,
            ready_timeout_seconds=10.0,
            ready_poll_interval_seconds=0.02,
            region=region,
            public_host="198.51.100.10",
            web_bind="127.0.0.1",
            player_port_range=player_port_range,
            web_port_range=web_port_range,
            admin_key=admin_key,
            clock=self.clock,
        )
        self.httpd = create_gateway_http_server(self.gateway, host="127.0.0.1", port=0)
        self.port = self.httpd.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": 0.05},
            daemon=True,
        )
        self.thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=3.0)
        self.gateway.close(sleep_active_rooms=True)
        self.tmpdir.cleanup()

    def __enter__(self) -> "_GatewayHarness":
        return self

    def __exit__(self, *args: object) -> None:
        self.close()


class TokenStoreTests(unittest.TestCase):
    def test_issue_hash_only_storage_and_verify(self) -> None:
        with tempfile.TemporaryDirectory(prefix="h2t-ts-") as tmp:
            db_path = Path(tmp) / "tokens.sqlite3"
            clock = _FakeClock()
            store = TokenStore(db_path, clock=clock)
            try:
                issued = store.issue_token(60.0, order_id="ORD-2026-001")
                self.assertTrue(issued.token.startswith("h2t_tk_"))
                self.assertGreaterEqual(len(issued.token), 35)
                self.assertAlmostEqual(issued.record.balance_minutes, 60.0)
                self.assertEqual(issued.record.status, "active")

                # Verify valid & invalid lookups
                verified = store.verify_token(issued.token)
                self.assertIsNotNone(verified)
                assert verified is not None
                self.assertEqual(verified.token_id, issued.record.token_id)
                self.assertIsNone(store.verify_token("h2t_tk_wrong_token"))

                # Duplicate active order_id is rejected
                with self.assertRaises(OrderConflictError):
                    store.issue_token(30.0, order_id="ORD-2026-001")
            finally:
                store.close()

            # Inspect raw SQLite bytes (main + WAL if any): plaintext & random body MUST NOT exist
            raw_bytes = db_path.read_bytes()
            for suffix in ("-wal", "-shm"):
                sidecar = Path(str(db_path) + suffix)
                if sidecar.is_file():
                    raw_bytes += sidecar.read_bytes()

            secret_part = issued.token[len("h2t_tk_") :].encode("utf-8")
            self.assertNotIn(issued.token.encode("utf-8"), raw_bytes)
            self.assertNotIn(secret_part, raw_bytes)
            # SHA-256 hash MUST be persisted
            self.assertIn(hash_token(issued.token).encode("utf-8"), raw_bytes)

    def test_deduction_low_balance_alert_and_hard_stop_loss(self) -> None:
        with tempfile.TemporaryDirectory(prefix="h2t-ts-") as tmp:
            clock = _FakeClock()
            store = TokenStore(Path(tmp) / "tokens.sqlite3", clock=clock)
            try:
                issued = store.issue_token(
                    10.0, order_id="ORD-BILL-1", low_balance_threshold_minutes=5.0
                )
                tid = issued.record.token_id

                # Deduct 4.0 min -> 6.0 min left (above threshold)
                r1 = store.deduct_minutes(tid, 4.0, room_id="rm_1")
                self.assertAlmostEqual(r1.balance_minutes, 6.0)
                self.assertFalse(r1.low_balance_alert_triggered)
                self.assertFalse(r1.low_balance_warning)
                self.assertFalse(r1.quota_exhausted)

                # Deduct 2.0 min -> 4.0 min left (crosses <= 5.0 threshold)
                r2 = store.deduct_minutes(tid, 2.0, room_id="rm_1")
                self.assertAlmostEqual(r2.balance_minutes, 4.0)
                self.assertTrue(r2.low_balance_alert_triggered)
                self.assertTrue(r2.low_balance_warning)
                self.assertFalse(r2.quota_exhausted)

                # Deduct 1.0 min -> 3.0 min left (warning stays True, alert event not duplicated)
                r3 = store.deduct_minutes(tid, 1.0, room_id="rm_1")
                self.assertAlmostEqual(r3.balance_minutes, 3.0)
                self.assertFalse(r3.low_balance_alert_triggered)
                self.assertTrue(r3.low_balance_warning)

                # Over-deduct 5.0 min -> clamped to 0.0, hard stop-loss triggered
                r4 = store.deduct_minutes(tid, 5.0, room_id="rm_1")
                self.assertAlmostEqual(r4.balance_minutes, 0.0)
                self.assertAlmostEqual(r4.deducted_minutes, 3.0)
                self.assertTrue(r4.quota_exhausted)
                self.assertEqual(r4.status, "quota_exhausted")

                # Subsequent lease acquisition MUST fail with QuotaExhaustedError
                with self.assertRaises(QuotaExhaustedError):
                    store.acquire_room_lease(issued.token)

                events = [e["eventType"] for e in store.get_audit_events(token_id=tid)]
                self.assertIn("low_balance_alert", events)
                self.assertEqual(events.count("low_balance_alert"), 1)
                self.assertIn("quota_exhausted", events)
            finally:
                store.close()

    def test_single_token_concurrent_mutual_exclusion(self) -> None:
        with tempfile.TemporaryDirectory(prefix="h2t-ts-") as tmp:
            clock = _FakeClock()
            store = TokenStore(Path(tmp) / "tokens.sqlite3", clock=clock)
            try:
                issued = store.issue_token(120.0)

                def _try_lease(idx: int):
                    return store.acquire_room_lease(
                        issued.token,
                        requested_room_id=f"room_attempt_{idx}",
                    )

                with ThreadPoolExecutor(max_workers=12) as pool:
                    results = list(pool.map(_try_lease, range(12)))

                room_ids = {r.room_id for r in results}
                self.assertEqual(len(room_ids), 1, "Single token must bind at most 1 active room")
                first_acquires = [r for r in results if not r.reused]
                reuses = [r for r in results if r.reused]
                self.assertEqual(len(first_acquires), 1)
                self.assertEqual(len(reuses), 11)
            finally:
                store.close()

    def test_reissue_by_order_transfers_balance_and_revokes_old_token(self) -> None:
        with tempfile.TemporaryDirectory(prefix="h2t-ts-") as tmp:
            clock = _FakeClock()
            store = TokenStore(Path(tmp) / "tokens.sqlite3", clock=clock)
            try:
                orig = store.issue_token(90.0, order_id="WX-ORDER-7788")
                store.deduct_minutes(orig.record.token_id, 17.5, reason="play_session")

                reissued = store.reissue_by_order("WX-ORDER-7788")
                self.assertNotEqual(reissued.token, orig.token)
                self.assertNotEqual(reissued.record.token_id, orig.record.token_id)
                self.assertAlmostEqual(reissued.record.balance_minutes, 72.5)
                self.assertEqual(
                    reissued.record.default_room_id, orig.record.default_room_id
                )

                # Old token is revoked and refused for leases
                old_rec = store.verify_token(orig.token)
                self.assertIsNotNone(old_rec)
                assert old_rec is not None
                self.assertEqual(old_rec.status, "revoked")
                with self.assertRaises(TokenRevokedError):
                    store.acquire_room_lease(orig.token)

                # New token acquires seamlessly
                lease = store.acquire_room_lease(reissued.token)
                self.assertEqual(lease.room_id, orig.record.default_room_id)
                self.assertAlmostEqual(lease.balance_minutes, 72.5)

                # Unknown order fails cleanly
                with self.assertRaises(OrderNotFoundError):
                    store.reissue_by_order("NON-EXISTENT-ORDER")
            finally:
                store.close()

    def test_join_code_isolation_and_expiry(self) -> None:
        with tempfile.TemporaryDirectory(prefix="h2t-ts-") as tmp:
            clock = _FakeClock(1_700_000_000.0)
            store = TokenStore(Path(tmp) / "tokens.sqlite3", clock=clock)
            try:
                issued = store.issue_token(60.0, order_id="ORD-JOIN-1")
                jc = store.create_join_code(
                    "room_alpha",
                    "203.0.113.5:27800",
                    token_id=issued.record.token_id,
                    steam_lobby_id="109775241000012345",
                    region="cn-hangzhou",
                    ttl_seconds=120.0,
                )
                resolved = store.resolve_join_code(jc.code.lower())
                self.assertIsNotNone(resolved)
                assert resolved is not None
                pub = resolved.to_public_dict()
                self.assertEqual(pub["endpoint"], "203.0.113.5:27800")
                self.assertEqual(pub["steamLobbyId"], "109775241000012345")
                self.assertEqual(pub["region"], "cn-hangzhou")
                serialized = json.dumps(pub)
                self.assertNotIn(issued.token, serialized)
                self.assertNotIn(issued.record.token_id, serialized)
                self.assertNotIn("ORD-JOIN-1", serialized)

                # Expired after TTL
                clock.advance(121.0)
                self.assertIsNone(store.resolve_join_code(jc.code))
            finally:
                store.close()

    def test_token_store_cli_issue_inspect_reissue_audit(self) -> None:
        from tools.headless import token_store as ts_mod
        import io
        from contextlib import redirect_stdout

        with tempfile.TemporaryDirectory(prefix="h2t-ts-cli-") as tmp:
            db_path = str(Path(tmp) / "cli.sqlite3")

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ts_mod.main(
                    ["--db", db_path, "issue", "--minutes", "45", "--order-id", "CLI-ORD-1"]
                )
            self.assertEqual(rc, 0)
            issued = json.loads(buf.getvalue())
            self.assertTrue(issued["token"].startswith("h2t_tk_"))
            self.assertAlmostEqual(issued["balanceMinutes"], 45.0)

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ts_mod.main(["--db", db_path, "inspect", "--order-id", "CLI-ORD-1"])
            self.assertEqual(rc, 0)
            inspected = json.loads(buf.getvalue())
            self.assertTrue(inspected["ok"])
            self.assertNotIn("token", inspected["token"])

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ts_mod.main(["--db", db_path, "reissue", "--order-id", "CLI-ORD-1"])
            self.assertEqual(rc, 0)
            reissued = json.loads(buf.getvalue())
            self.assertNotEqual(reissued["token"], issued["token"])
            self.assertAlmostEqual(reissued["balanceMinutes"], 45.0)

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = ts_mod.main(["--db", db_path, "audit", "--limit", "10"])
            self.assertEqual(rc, 0)
            audit = json.loads(buf.getvalue())
            self.assertTrue(audit["ok"])
            event_types = [e["eventType"] for e in audit["events"]]
            self.assertEqual(event_types, ["issue", "reissue_revoke", "reissue_mint"])


class RoomGatewayIntegrationTests(unittest.TestCase):
    def test_health_and_10way_concurrent_wake_coalescing(self) -> None:
        with _GatewayHarness(
            require_token=True,
            max_active_rooms=6,
            ready_delay_seconds=0.15,
            region="cn-shenzhen",
        ) as h:
            code, health, _ = _http_json(h.base_url, "GET", "/api/health")
            self.assertEqual(code, 200)
            self.assertEqual(health["region"], "cn-shenzhen")
            self.assertEqual(health["billingMode"], "token")
            self.assertEqual(health["maxActiveRooms"], 6)
            self.assertEqual(health["availableSlots"], 6)

            issued = h.gateway.token_store.issue_token(120.0, order_id="ORD-CONC-1")

            # Fire 10 simultaneous HTTP POST /api/rooms/wake requests for the same token
            def _wake(_i: int) -> tuple[int, dict, str]:
                return _http_json(
                    h.base_url,
                    "POST",
                    "/api/rooms/wake",
                    {"token": issued.token, "steamLobbyId": "109775241999999"},
                )

            with ThreadPoolExecutor(max_workers=10) as pool:
                responses = list(pool.map(_wake, range(10)))

            for status, payload, _ in responses:
                self.assertEqual(status, 200, payload)
                self.assertTrue(payload["ok"])
                self.assertEqual(payload["state"], "running")

            # Must have spawned EXACTLY 1 process!
            self.assertEqual(h.backend.spawn_count, 1)
            room_ids = {p["roomId"] for _, p, _ in responses}
            endpoints = {p["endpoint"] for _, p, _ in responses}
            web_ports = {p["webPort"] for _, p, _ in responses}
            join_codes = {p["joinCode"] for _, p, _ in responses}
            self.assertEqual(len(room_ids), 1)
            self.assertEqual(len(endpoints), 1)
            self.assertEqual(len(web_ports), 1)
            self.assertEqual(len(join_codes), 1)

            first_resp = responses[0][1]
            # Anti-double-open: same token requesting a different roomId still returns the active room
            status2, resp2, _ = _http_json(
                h.base_url,
                "POST",
                "/api/rooms/wake",
                {"token": issued.token, "roomId": "sneaky_second_room"},
            )
            self.assertEqual(status2, 200)
            self.assertEqual(resp2["roomId"], first_resp["roomId"])
            self.assertTrue(resp2["reused"])
            self.assertEqual(h.backend.spawn_count, 1)

            # Verify isolated saved_games directory & join_code isolation
            self.assertIn(first_resp["roomId"], first_resp["savedGamesDir"])
            self.assertTrue(Path(first_resp["savedGamesDir"]).is_dir())
            self.assertNotIn("saved games", first_resp["savedGamesDir"].lower())

            j_status, j_payload, j_raw = _http_json(
                h.base_url, "GET", f"/api/join/{first_resp['joinCode']}"
            )
            self.assertEqual(j_status, 200)
            self.assertEqual(j_payload["endpoint"], first_resp["endpoint"])
            self.assertEqual(j_payload["steamLobbyId"], "109775241999999")
            self.assertEqual(j_payload["region"], "cn-shenzhen")
            # Host token, hash, order ID, balance, and internal webPort must never leak
            self.assertNotIn(issued.token, j_raw)
            self.assertNotIn(hash_token(issued.token), j_raw)
            self.assertNotIn("ORD-CONC-1", j_raw)
            self.assertNotIn("remainingMinutes", j_payload)
            self.assertNotIn("webPort", j_payload)

    def test_idle_sleep_saves_archives_and_rewake_restores_same_room_dir(self) -> None:
        with _GatewayHarness(
            require_token=True,
            idle_sleep_seconds=300.0,
            default_online_seats=1,
            region="cn-hangzhou",
        ) as h:
            issued = h.gateway.token_store.issue_token(100.0, order_id="ORD-IDLE-1")
            st, wake1, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"token": issued.token}
            )
            self.assertEqual(st, 200)
            room_id = wake1["roomId"]
            join_code1 = wake1["joinCode"]
            save_dir1 = Path(wake1["h2tSaveDir"])
            saved_games1 = Path(wake1["savedGamesDir"])

            # With 1 online player, advancing 10 minutes must NOT idle-sleep
            h.clock.advance(600.0)
            actions = h.gateway.reconcile_once()
            self.assertEqual(actions, [])
            st_r, room_info, _ = _http_json(h.base_url, "GET", f"/api/rooms/{room_id}")
            self.assertEqual(st_r, 200)
            self.assertEqual(room_info["room"]["state"], "running")
            self.assertEqual(room_info["room"]["onlineSeats"], 1)
            self.assertAlmostEqual(room_info["room"]["remainingMinutes"], 90.0, places=2)

            # Seed an initial h2tsave.cur so sleeping rotates .cur -> .prev and writes new .cur
            save_dir1.mkdir(parents=True, exist_ok=True)
            (save_dir1 / "h2tsave.cur").write_text(
                json.dumps({"version": 1, "kind": "h2tsave", "seq": 1}) + "\n",
                encoding="utf-8",
            )

            # All players disconnect -> onlineSeats = 0
            h.backend.set_online_seats(room_id, 0)
            h.gateway.reconcile_once()  # marks idle_since = now

            # Advance 299s -> still running
            h.clock.advance(299.0)
            h.gateway.reconcile_once()
            self.assertEqual(
                h.gateway.get_room(room_id)["room"]["state"], "running"
            )

            # Advance 2s more (301s idle >= 300s) -> auto-save + archive + sleep
            h.clock.advance(2.0)
            actions = h.gateway.reconcile_once()
            self.assertTrue(
                any(a.get("action") == "sleep" and a.get("reason") == "idle_timeout" for a in actions),
                actions,
            )

            # Verify h2tsave now was sent, archive contains .cur/.prev/manifest.json, and join code revoked
            self.assertIn((room_id, "h2tsave now"), h.backend.save_commands)
            archive_dir = save_dir1.parent.parent / "archive"
            self.assertTrue((archive_dir / "h2tsave.cur").is_file())
            self.assertTrue((archive_dir / "h2tsave.prev").is_file())
            manifest = json.loads((archive_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertTrue(manifest["hasSave"])
            self.assertIn("h2tsave.cur", manifest["files"])
            self.assertIn("h2tsave.prev", manifest["files"])
            self.assertEqual(manifest["reason"], "idle_timeout")

            # Room is sleeping, slots freed, old join code returns 404
            self.assertEqual(h.gateway.get_room(room_id)["room"]["state"], "sleeping")
            self.assertEqual(h.gateway.health()["activeRooms"], 0)
            j_st, _, _ = _http_json(h.base_url, "GET", f"/api/join/{join_code1}")
            self.assertEqual(j_st, 404)

            # Verify exact billing deduction (~15.0167 min out of 100.0 -> ~84.9833 min)
            rec = h.gateway.token_store.verify_token(issued.token)
            self.assertIsNotNone(rec)
            assert rec is not None
            self.assertIsNone(rec.active_room_id)
            self.assertAlmostEqual(rec.balance_minutes, 100.0 - (901.0 / 60.0), places=3)

            # Second wake with the same token restores the EXACT SAME roomId & save directory
            st2, wake2, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"token": issued.token}
            )
            self.assertEqual(st2, 200)
            self.assertEqual(wake2["roomId"], room_id)
            self.assertEqual(Path(wake2["savedGamesDir"]), saved_games1)
            self.assertEqual(Path(wake2["h2tSaveDir"]), save_dir1)
            self.assertTrue((Path(wake2["h2tSaveDir"]) / "h2tsave.cur").is_file())
            self.assertTrue((Path(wake2["h2tSaveDir"]) / "h2tsave.prev").is_file())
            self.assertEqual(h.backend.spawn_count, 2)

    def test_zero_balance_triggers_low_alert_then_forced_save_sleep_and_402(self) -> None:
        with _GatewayHarness(
            require_token=True,
            idle_sleep_seconds=3600.0,
            default_online_seats=2,
        ) as h:
            issued = h.gateway.token_store.issue_token(
                6.0, order_id="ORD-HARDSTOP-1", low_balance_threshold_minutes=5.0
            )
            st, wake, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"token": issued.token}
            )
            self.assertEqual(st, 200)
            room_id = wake["roomId"]

            # Advance 2.0 minutes -> 4.0 minutes remaining -> low_balance_alert emitted, room still up
            h.clock.advance(120.0)
            actions1 = h.gateway.reconcile_once()
            self.assertTrue(
                any(a.get("type") == "low_balance_alert" and a.get("roomId") == room_id for a in actions1),
                actions1,
            )
            room_state = h.gateway.get_room(room_id)["room"]
            self.assertEqual(room_state["state"], "running")
            self.assertTrue(room_state["lowBalanceWarning"])
            self.assertAlmostEqual(room_state["remainingMinutes"], 4.0, places=3)

            # Advance 4.5 minutes -> hits 0.0 -> forced H2TSave + graceful sleep despite 2 online players!
            h.clock.advance(270.0)
            actions2 = h.gateway.reconcile_once()
            self.assertTrue(
                any(
                    a.get("action") == "sleep" and a.get("reason") == "quota_exhausted"
                    for a in actions2
                ),
                actions2,
            )
            self.assertIn((room_id, "h2tsave now"), h.backend.save_commands)
            self.assertEqual(h.gateway.get_room(room_id)["room"]["state"], "sleeping")
            self.assertEqual(h.gateway.get_room(room_id)["room"]["remainingMinutes"], 0.0)

            # Trying to wake again MUST be refused with HTTP 402 Payment Required
            st_fail, fail_body, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"token": issued.token}
            )
            self.assertEqual(st_fail, 402)
            self.assertEqual(fail_body["error"], "quota_exhausted")

    def test_manual_sleep_auth_and_reissue_via_admin_http(self) -> None:
        with _GatewayHarness(require_token=True, admin_key="adm-xyz") as h:
            # Issue via admin HTTP
            st_i, issued_a, _ = _http_json(
                h.base_url,
                "POST",
                "/api/admin/tokens/issue",
                {"minutes": 50.0, "orderId": "ORD-ADM-1"},
                headers={"X-Admin-Key": "adm-xyz"},
            )
            self.assertEqual(st_i, 200)
            tok_a = issued_a["token"]

            st_b, issued_b, _ = _http_json(
                h.base_url,
                "POST",
                "/api/admin/tokens/issue",
                {"minutes": 50.0, "orderId": "ORD-ADM-2"},
                headers={"X-Admin-Key": "adm-xyz"},
            )
            self.assertEqual(st_b, 200)
            tok_b = issued_b["token"]

            # Wake room A with tok_a
            st_w, wake_a, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"token": tok_a}
            )
            self.assertEqual(st_w, 200)
            room_a = wake_a["roomId"]

            # tok_b cannot sleep room A (403 Forbidden)
            st_forb, _, _ = _http_json(
                h.base_url,
                "POST",
                f"/api/rooms/{room_a}/sleep",
                {"token": tok_b},
            )
            self.assertEqual(st_forb, 403)

            # Reissue order ORD-ADM-1 while room A is running!
            st_re, reissued, _ = _http_json(
                h.base_url,
                "POST",
                "/api/admin/tokens/reissue",
                {"orderId": "ORD-ADM-1"},
                headers={"X-Admin-Key": "adm-xyz"},
            )
            self.assertEqual(st_re, 200)
            new_tok_a = reissued["token"]
            self.assertNotEqual(new_tok_a, tok_a)

            # Old token now gets 401 when attempting to sleep or wake
            st_old, _, _ = _http_json(
                h.base_url,
                "POST",
                f"/api/rooms/{room_a}/sleep",
                {"token": tok_a},
            )
            self.assertEqual(st_old, 401)

            # New replacement token seamlessly owns and sleeps room A
            h.clock.advance(60.0)
            st_ok, sleep_res, _ = _http_json(
                h.base_url,
                "POST",
                f"/api/rooms/{room_a}/sleep",
                {"token": new_tok_a},
            )
            self.assertEqual(st_ok, 200)
            self.assertEqual(sleep_res["state"], "sleeping")
            self.assertAlmostEqual(sleep_res["remainingMinutes"], 49.0, places=2)

    def test_no_billing_mode_and_max_active_rooms_capacity_limit(self) -> None:
        with _GatewayHarness(
            require_token=False,
            max_active_rooms=2,
            region="us-central1",
        ) as h:
            code, health, _ = _http_json(h.base_url, "GET", "/api/health")
            self.assertEqual(code, 200)
            self.assertEqual(health["billingMode"], "no-billing")
            self.assertEqual(health["region"], "us-central1")
            self.assertEqual(health["maxActiveRooms"], 2)

            # Wake room_a and room_b without any token
            st1, r1, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"roomId": "friends_alpha"}
            )
            st2, r2, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"roomId": "friends_beta"}
            )
            self.assertEqual(st1, 200)
            self.assertEqual(st2, 200)
            self.assertNotEqual(r1["playerPort"], r2["playerPort"])
            self.assertNotEqual(r1["webPort"], r2["webPort"])
            self.assertNotEqual(r1["instanceId"], r2["instanceId"])
            self.assertNotEqual(r1["savedGamesDir"], r2["savedGamesDir"])
            self.assertIsNone(r1["remainingMinutes"])

            # Third room rejected with 503 capacity_exceeded
            st3, err3, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"roomId": "friends_gamma"}
            )
            self.assertEqual(st3, 503)
            self.assertEqual(err3["error"], "capacity_exceeded")
            self.assertEqual(h.backend.spawn_count, 2)
            self.assertTrue(h.gateway.health()["capacityFull"])

            # Sleep room_a -> slot freed -> room_c now succeeds
            st_s, _, _ = _http_json(
                h.base_url, "POST", "/api/rooms/friends_alpha/sleep", {}
            )
            self.assertEqual(st_s, 200)
            self.assertFalse(h.gateway.health()["capacityFull"])

            st4, r4, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"roomId": "friends_gamma"}
            )
            self.assertEqual(st4, 200)
            self.assertEqual(r4["state"], "running")
            self.assertEqual(h.backend.spawn_count, 3)

            # Simulate unexpected crash of friends_gamma -> monitor cleans up and re-wake recovers
            h.backend.simulate_crash("friends_gamma")
            actions = h.gateway.reconcile_once()
            self.assertTrue(
                any(a.get("roomId") == "friends_gamma" and a.get("action") == "sleep_exited" for a in actions),
                actions,
            )
            self.assertEqual(h.gateway.get_room("friends_gamma")["room"]["state"], "sleeping")
            st5, r5, _ = _http_json(
                h.base_url, "POST", "/api/rooms/wake", {"roomId": "friends_gamma"}
            )
            self.assertEqual(st5, 200)
            self.assertEqual(r5["state"], "running")
            self.assertEqual(h.backend.spawn_count, 4)

    def test_safety_guards_launch_command_builder_and_no_utf8_bom(self) -> None:
        # 1. Saved Games safety guard
        with self.assertRaises(ValueError):
            assert_safe_data_root(Path(r"C:\Users\81946\Saved Games\Hades II"))
        with self.assertRaises(ValueError):
            assert_safe_data_root(Path("/tmp/Saved Games/h2t"))

        # 2. LaunchAuthorityBackend builds isolated BYO launch plan without spawning Hades2.exe
        with tempfile.TemporaryDirectory(prefix="h2t-cmd-") as tmp:
            room_dir = Path(tmp) / "rooms" / "rm_build"
            spec = AuthorityLaunchSpec(
                room_id="rm_build",
                instance_id="gw_rm_build",
                room_dir=room_dir,
                saved_games_dir=room_dir / "saved_games",
                profile_dir=room_dir / "profile",
                h2t_save_dir=room_dir / "profile" / "Hades2Together",
                player_port=27810,
                web_bind="127.0.0.1",
                web_port=28810,
                public_host="203.0.113.20",
                region="eu-west1",
            )
            backend = LaunchAuthorityBackend(ship_dir=Path(tmp) / "BYO_Ship")
            cmd, env = backend.build_launch_command(spec)
            self.assertEqual(env["H2T_INSTANCE_ID"], "gw_rm_build")
            self.assertEqual(env["H2T_SAVED_GAMES_DIR"], str(spec.saved_games_dir))
            self.assertEqual(env["H2T_HEADLESS"], "1")
            self.assertEqual(env["USERPROFILE"], str(spec.profile_dir))
            joined = " ".join(cmd)
            self.assertIn("27810", joined)
            self.assertIn("28810", joined)

        # 3. Strict UTF-8 no-BOM check on all D112 .py and .md deliverables
        deliverables = [
            REPO_ROOT / "tools" / "headless" / "__init__.py",
            REPO_ROOT / "tools" / "headless" / "token_store.py",
            REPO_ROOT / "tools" / "headless" / "room_gateway.py",
            REPO_ROOT / "tests" / "test_room_gateway.py",
            REPO_ROOT / "docs" / "research" / "headless-m53-gateway.md",
        ]
        for path in deliverables:
            self.assertTrue(path.is_file(), f"missing deliverable: {path}")
            raw = path.read_bytes()
            self.assertFalse(
                raw.startswith(b"\xef\xbb\xbf"),
                f"UTF-8 BOM forbidden in {path}",
            )


if __name__ == "__main__":
    unittest.main()
