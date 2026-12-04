"""Offline unit tests for D110 AgentPlayer Async Hades II Wiki Lookup (tools/player/wiki_lookup.py).

100% offline deterministic test suite using mock HTTP openers/providers (zero external
network traffic required).
"""

from __future__ import annotations

import json
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
PLAYER_DIR = ROOT / "tools" / "player"
if str(PLAYER_DIR) not in sys.path:
    sys.path.insert(0, str(PLAYER_DIR))

import blackboard  # noqa: E402
import skills as player_skills  # noqa: E402
import wiki_lookup  # noqa: E402


def _make_mock_mediawiki_http(
    search_map: dict[str, list[str]],
    extracts_map: dict[str, str],
    *,
    parse_html_map: dict[str, str] | None = None,
    delay_sec: float = 0.0,
    gate: threading.Event | None = None,
    call_log: list[str] | None = None,
) -> wiki_lookup.HttpOpener:
    parse_map = parse_html_map or {}

    def _opener(url: str, headers: dict[str, str], timeout_sec: float) -> tuple[int, str]:
        del headers, timeout_sec
        if call_log is not None:
            call_log.append(url)
        if gate is not None:
            gate.wait(timeout=3.0)
        if delay_sec > 0:
            time.sleep(delay_sec)

        parsed = urllib.parse.urlparse(url)
        qs = urllib.parse.parse_qs(parsed.query)
        action = (qs.get("action") or [""])[0]

        if action == "query" and (qs.get("list") or [""])[0] == "search":
            srsearch = (qs.get("srsearch") or [""])[0].lower()
            hits: list[str] = []
            for key, titles in search_map.items():
                if key.lower() in srsearch:
                    hits = titles
                    break
            return 200, json.dumps({"query": {"search": [{"title": t} for t in hits]}})

        if action == "query" and "extracts" in (qs.get("prop") or [""])[0]:
            title = (qs.get("titles") or [""])[0]
            extract = extracts_map.get(title, "")
            return 200, json.dumps(
                {
                    "query": {
                        "pages": {
                            "42": {
                                "pageid": 42,
                                "title": title,
                                "fullurl": f"https://hades.fandom.com/wiki/{urllib.parse.quote(title.replace(' ', '_'))}",
                                "extract": extract,
                            }
                        }
                    }
                }
            )

        if action == "parse":
            page = (qs.get("page") or [""])[0]
            html_body = parse_map.get(page, "")
            return 200, json.dumps({"parse": {"title": page, "text": {"*": html_body}}})

        return 404, "{}"

    return _opener


class TestQueryNormalization(unittest.TestCase):
    def test_chinese_english_and_internal_id_normalization(self) -> None:
        n_boon = wiki_lookup.normalize_query("DemeterWeaponBoon")
        self.assertEqual(n_boon.topic, "boon")
        self.assertIn("Ice Strike", n_boon.normalized_query)
        self.assertIn("Demeter", n_boon.normalized_query)

        n_zh_boss = wiki_lookup.normalize_query("赫卡忒")
        n_en_boss = wiki_lookup.normalize_query("  Hecate  ")
        self.assertEqual(n_zh_boss.topic, "boss")
        self.assertEqual(n_en_boss.topic, "boss")
        self.assertEqual(n_zh_boss.cache_key, n_en_boss.cache_key)
        self.assertEqual(n_zh_boss.cache_key, "boss:hecate")
        self.assertIn("Combat", n_zh_boss.search_query)

        n_chronos_zh = wiki_lookup.normalize_query("克洛诺斯")
        n_chronos_en = wiki_lookup.normalize_query("Chronos")
        self.assertEqual(n_chronos_zh.cache_key, n_chronos_en.cache_key)
        self.assertEqual(n_chronos_zh.topic, "boss")

        n_duo = wiki_lookup.normalize_query("双重祝福 德墨忒尔 阿波罗")
        self.assertEqual(n_duo.topic, "duo")
        self.assertIn("Demeter", n_duo.normalized_query)
        self.assertIn("Apollo", n_duo.normalized_query)
        self.assertIn("Duo Boons", n_duo.normalized_query)

        n_weapon = wiki_lookup.normalize_query("巫师法杖")
        n_weapon_id = wiki_lookup.normalize_query("WeaponStaffSwing")
        self.assertEqual(n_weapon.topic, "weapon")
        self.assertEqual(n_weapon.cache_key, n_weapon_id.cache_key)

    def test_optional_game_text_sjson_loader(self) -> None:
        # Missing directory degrades cleanly
        self.assertEqual(wiki_lookup.load_game_text_aliases(Path("/nonexistent/hades2/text")), ({}, {}))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "en").mkdir()
            (root / "zh-CN").mkdir()
            (root / "en" / "TraitText.en.sjson").write_text(
                '{\n  Texts = [\n    { Id = "CustomMoonBoon"\n      DisplayName = "{#Bold}Lunar Surge{#Prev}" }\n  ]\n}\n',
                encoding="utf-8",
            )
            (root / "zh-CN" / "TraitText.zh-CN.sjson").write_text(
                '{\n  Texts = [\n    { Id = "CustomMoonBoon"\n      DisplayName = "月潮涌动" }\n  ]\n}\n',
                encoding="utf-8",
            )
            id_map, zh_map = wiki_lookup.load_game_text_aliases(root)
            self.assertEqual(id_map.get("custommoonboon"), "Lunar Surge")
            self.assertEqual(zh_map.get("月潮涌动"), "Lunar Surge")

            norm = wiki_lookup.normalize_query("月潮涌动", extra_id_to_en=id_map, extra_zh_to_en=zh_map)
            self.assertEqual(norm.normalized_query, "Lunar Surge")


class TestMediaWikiExtractionAndCleaning(unittest.TestCase):
    def test_search_ranking_html_cleaning_and_budget_truncation(self) -> None:
        raw_extract = (
            "Hecate is the Guardian of Erebus {{Stub|Hades II}} [[File:Hecate.png]] [1].\n"
            "== Quotes ==\n"
            "\"You have much to learn, Melinoe.\" Lots of lore dialogue that should be ignored.\n"
            "== Combat ==\n"
            "Hecate has three phases[edit]. Phase 1 casts Crossed Flames expanding rings; dash through the ring edge. "
            "Phase 2 summons Dark Side clones and a homing morph hex that turns you into a sheep 🐑.\n"
            "== Strategy ==\n"
            + ("Keep moving laterally and save Cast for witch add waves. " * 25)
        )
        calls: list[str] = []
        opener = _make_mock_mediawiki_http(
            search_map={"hecate": ["Hecate/Quotes", "Hecate", "Hecate/Combat"]},
            extracts_map={"Hecate/Combat": raw_extract},
            call_log=calls,
        )
        provider = wiki_lookup.MediaWikiProvider(
            name="hades_wiki",
            api_url="https://hades.fandom.com/api.php",
            http_get=opener,
            max_summary_chars=320,
        )
        norm = wiki_lookup.normalize_query("赫卡忒", topic="boss")
        res = provider.lookup(norm, timeout_sec=3.0)
        self.assertIsNotNone(res)
        assert res is not None
        self.assertTrue(res.ok)
        self.assertEqual(res.title, "Hecate/Combat")
        self.assertIn("https://hades.fandom.com/wiki/Hecate/Combat", res.url)
        self.assertLessEqual(len(res.summary), 320)
        self.assertIn("Crossed Flames", res.summary)
        self.assertNotIn("{{Stub", res.summary)
        self.assertNotIn("[[File:", res.summary)
        self.assertNotIn("[edit]", res.summary)
        self.assertNotIn("🐑", res.summary)
        self.assertNotIn("Lots of lore dialogue", res.summary)

    def test_parse_html_fallback_and_custom_search_provider(self) -> None:
        html_body = (
            "<style>.infobox{display:none}</style>"
            "<p><b>Freezer Burn</b> is a Duo Boon of Demeter &amp; Hestia.</p>"
            "<h2>Requirements</h2><p>Requires a core Freeze boon and a Scorch boon [edit].</p>"
            "<script>alert(1)</script>"
        )
        opener = _make_mock_mediawiki_http(
            search_map={"demeter": ["Freezer Burn"]},
            extracts_map={"Freezer Burn": ""},
            parse_html_map={"Freezer Burn": html_body},
        )
        provider = wiki_lookup.MediaWikiProvider(http_get=opener, max_summary_chars=400)
        res = provider.lookup(wiki_lookup.normalize_query("Demeter Hestia Duo", topic="duo"), timeout_sec=3.0)
        self.assertIsNotNone(res)
        assert res is not None
        self.assertTrue(res.ok)
        self.assertIn("Freezer Burn", res.summary)
        self.assertIn("Demeter & Hestia", res.summary)
        self.assertNotIn("<script>", res.summary)
        self.assertNotIn("alert(1)", res.summary)

        def _custom_http(url: str, headers: dict[str, str], timeout_sec: float) -> tuple[int, str]:
            del url, timeout_sec
            self.assertEqual(headers.get("Authorization"), "Bearer secret-key")
            return 200, json.dumps(
                {
                    "results": [
                        {
                            "title": "Chronos Strategy",
                            "url": "https://example.invalid/chronos",
                            "summary": "<p>Stand inside the glowing safe zone during phase 2 wipe.</p>",
                        }
                    ]
                }
            )

        custom = wiki_lookup.CustomSearchProvider(
            "https://search.example.invalid/api",
            api_key="secret-key",
            http_get=_custom_http,
        )
        cres = custom.lookup(wiki_lookup.normalize_query("Chronos", topic="boss"), timeout_sec=3.0)
        self.assertIsNotNone(cres)
        assert cres is not None
        self.assertEqual(cres.source, "custom_search")
        self.assertIn("glowing safe zone", cres.summary)


class TestAsyncWikiLookupAndCaching(unittest.TestCase):
    def test_async_non_blocking_submit_on_result_and_blackboard_emitter(self) -> None:
        received: list[dict[str, Any]] = []
        done_ev = threading.Event()

        def _on_res(ev: dict[str, Any]) -> None:
            received.append(ev)
            done_ev.set()

        opener = _make_mock_mediawiki_http(
            search_map={"hecate": ["Hecate/Combat"]},
            extracts_map={"Hecate/Combat": "Hecate casts expanding flame rings and morph orbs in Erebus."},
            delay_sec=0.08,
        )
        provider = wiki_lookup.MediaWikiProvider(name="hades_wiki", http_get=opener)

        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(Path(td) / "bb")
            bb_emit = wiki_lookup.make_blackboard_emitter(bb)

            def _combined_cb(ev: dict[str, Any]) -> None:
                bb_emit(ev)
                _on_res(ev)

            with wiki_lookup.AsyncWikiLookup(
                cache_dir=Path(td) / "cache",
                providers=[provider],
                on_result=_combined_cb,
                rate_limit_burst=10,
            ) as lookup:
                t0 = time.perf_counter()
                ack = lookup.submit("赫卡忒", topic="boss", reason="Boss 阶段机制", room="F_Boss01")
                submit_ms = (time.perf_counter() - t0) * 1000.0
                # Non-blocking: returns far before the 80ms provider finishes
                self.assertLess(submit_ms, 50.0)
                self.assertTrue(ack["accepted"])
                self.assertFalse(ack["cached"])
                self.assertIsNone(ack["result"])
                self.assertTrue(done_ev.wait(timeout=3.0))

                ev = received[0]
                self.assertEqual(ev["kind"], "guide_result")
                self.assertEqual(ev["requestId"], ack["requestId"])
                self.assertEqual(ev["query"], "赫卡忒")
                self.assertEqual(ev["topic"], "boss")
                self.assertTrue(ev["ok"])
                self.assertEqual(ev["source"], "hades_wiki")
                self.assertFalse(ev["cached"])
                self.assertEqual(ev["title"], "Hecate/Combat")
                self.assertTrue(ev["url"].startswith("https://hades.fandom.com/wiki/"))
                self.assertIn("expanding flame rings", ev["summary"])
                self.assertGreater(ev["latencyMs"], 0.0)

                polled = lookup.poll_results()
                self.assertEqual(len(polled), 1)
                self.assertEqual(polled[0]["requestId"], ack["requestId"])

            bb_events = bb.read_events(consumer="slow", advance=True)
            self.assertEqual(len(bb_events), 1)
            self.assertEqual(bb_events[0]["kind"], "guide_result")
            self.assertEqual(bb_events[0]["data"]["title"], "Hecate/Combat")

    def test_memory_and_sqlite_disk_cache_hits_zero_http_under_10ms(self) -> None:
        calls: list[str] = []
        opener = _make_mock_mediawiki_http(
            search_map={"hecate": ["Hecate/Combat"]},
            extracts_map={"Hecate/Combat": "Hecate has three phases with flame rings and clones."},
            call_log=calls,
        )
        with tempfile.TemporaryDirectory() as td:
            cache_dir = Path(td) / "wiki-cache"
            # 1. Cold lookup populates L1 + L2
            with wiki_lookup.AsyncWikiLookup(
                cache_dir=cache_dir,
                providers=[wiki_lookup.MediaWikiProvider(http_get=opener)],
            ) as lookup1:
                ack1 = lookup1.submit("Hecate", topic="boss")
                self.assertFalse(ack1["cached"])
                self.assertTrue(lookup1.wait_idle(timeout=3.0))
                self.assertEqual(len(calls), 2)  # 1 search + 1 extract

                # 2. L1 memory hit using Chinese alias -> 0 extra HTTP calls, < 10ms
                t0 = time.perf_counter()
                ack2 = lookup1.submit("赫卡忒", topic="boss")
                dt_mem_ms = (time.perf_counter() - t0) * 1000.0
                self.assertTrue(ack2["accepted"])
                self.assertTrue(ack2["cached"])
                self.assertIsNotNone(ack2["result"])
                self.assertTrue(ack2["result"]["cached"])
                self.assertEqual(len(calls), 2)
                self.assertLess(dt_mem_ms, 10.0)

            # 3. New instance (empty L1 memory) hits L2 SQLite disk cache -> 0 extra HTTP calls
            with wiki_lookup.AsyncWikiLookup(
                cache_dir=cache_dir,
                providers=[wiki_lookup.MediaWikiProvider(http_get=opener)],
            ) as lookup2:
                t1 = time.perf_counter()
                ack3 = lookup2.submit("Hecate", topic="boss")
                dt_disk_ms = (time.perf_counter() - t1) * 1000.0
                self.assertTrue(ack3["cached"])
                self.assertEqual(ack3["result"]["title"], "Hecate/Combat")
                self.assertEqual(len(calls), 2)
                self.assertLess(dt_disk_ms, 20.0)

            # 4. TTL expiration triggers clean cache miss
            cache = wiki_lookup.TwoLevelWikiCache(cache_dir, ttl_sec=10.0)
            try:
                cache.put("boss:test_ttl", {"ok": True, "summary": "fresh"}, now=1000.0)
                self.assertIsNotNone(cache.get("boss:test_ttl", now=1005.0))
                cache.clear_memory()
                self.assertIsNotNone(cache.get("boss:test_ttl", now=1005.0))
                self.assertIsNone(cache.get("boss:test_ttl", now=1015.0))
            finally:
                cache.close()

    def test_inflight_coalescing_deduplicates_concurrent_queries(self) -> None:
        gate = threading.Event()
        calls: list[str] = []
        opener = _make_mock_mediawiki_http(
            search_map={"chronos": ["Chronos"]},
            extracts_map={"Chronos": "Chronos Phase 2 clock arena requires standing in the safe circle."},
            gate=gate,
            call_log=calls,
        )
        received: list[dict[str, Any]] = []
        lock = threading.Lock()

        def _cb(ev: dict[str, Any]) -> None:
            with lock:
                received.append(ev)

        with tempfile.TemporaryDirectory() as td:
            with wiki_lookup.AsyncWikiLookup(
                cache_dir=Path(td) / "cache",
                providers=[wiki_lookup.MediaWikiProvider(http_get=opener)],
                on_result=_cb,
                max_workers=2,
            ) as lookup:
                acks = [
                    lookup.submit("Chronos", topic="boss"),
                    lookup.submit("克洛诺斯", topic="boss"),
                    lookup.submit("  chronos ", topic="boss"),
                    lookup.submit("时间泰坦", topic="boss"),
                ]
                self.assertTrue(all(a["accepted"] for a in acks))
                self.assertTrue(acks[1].get("coalesced"))
                self.assertTrue(acks[2].get("coalesced"))
                self.assertTrue(acks[3].get("coalesced"))

                gate.set()
                self.assertTrue(lookup.wait_idle(timeout=3.0))

        # Only ONE upstream search + ONE extract across 4 simultaneous callers
        self.assertEqual(len(calls), 2)
        self.assertEqual(len(received), 4)
        self.assertEqual({ev["requestId"] for ev in received}, {a["requestId"] for a in acks})
        self.assertTrue(all(ev["ok"] and "safe circle" in ev["summary"] for ev in received))


class TestDegradationAndIdempotency(unittest.TestCase):
    def test_timeout_network_http_429_500_graceful_degradation(self) -> None:
        failures: list[Exception] = [
            TimeoutError("timed out"),
            urllib.error.URLError("DNS lookup failed"),
            urllib.error.HTTPError("https://hades.fandom.com/api.php", 429, "Too Many Requests", None, None),
            urllib.error.HTTPError("https://hades.fandom.com/api.php", 500, "Internal Server Error", None, None),
        ]
        for exc in failures:
            def _failing_http(url: str, headers: dict[str, str], timeout_sec: float, err: Exception = exc) -> tuple[int, str]:
                del url, headers, timeout_sec
                raise err

            # Case A: offline fallback enabled & known boss -> graceful offline_fallback ok=True
            with wiki_lookup.AsyncWikiLookup(
                use_disk_cache=False,
                providers=[wiki_lookup.MediaWikiProvider(http_get=_failing_http)],
                enable_offline_fallback=True,
                rate_limit_burst=10,
            ) as lookup_fb:
                lookup_fb.submit("Chronos", topic="boss")
                self.assertTrue(lookup_fb.wait_idle(timeout=3.0))
                evs = lookup_fb.poll_results()
                self.assertEqual(len(evs), 1)
                self.assertEqual(evs[0]["kind"], "guide_result")
                self.assertEqual(evs[0]["source"], "offline_fallback")
                self.assertTrue(evs[0]["ok"])
                self.assertTrue(evs[0].get("fallback"))
                self.assertIn("safe circle", evs[0]["summary"])
                self.assertTrue(evs[0].get("error"))

            # Case B: offline fallback disabled -> graceful ok=False event, never raises
            with wiki_lookup.AsyncWikiLookup(
                use_disk_cache=False,
                providers=[wiki_lookup.MediaWikiProvider(http_get=_failing_http)],
                enable_offline_fallback=False,
                rate_limit_burst=10,
            ) as lookup_no_fb:
                lookup_no_fb.submit("UnknownBossXYZ", topic="boss")
                self.assertTrue(lookup_no_fb.wait_idle(timeout=3.0))
                evs = lookup_no_fb.poll_results()
                self.assertEqual(len(evs), 1)
                self.assertFalse(evs[0]["ok"])
                self.assertEqual(evs[0]["source"], "offline_fallback")
                self.assertTrue(evs[0].get("error"))

    def test_rate_limiter_graceful_degradation(self) -> None:
        calls: list[str] = []
        opener = _make_mock_mediawiki_http(
            search_map={"hecate": ["Hecate/Combat"]},
            extracts_map={"Hecate/Combat": "Hecate flame rings."},
            call_log=calls,
        )
        with wiki_lookup.AsyncWikiLookup(
            use_disk_cache=False,
            providers=[wiki_lookup.MediaWikiProvider(http_get=opener)],
            rate_limit_per_sec=0.0,
            rate_limit_burst=1,
            max_session_queries=1,
            enable_offline_fallback=False,
        ) as lookup:
            lookup.submit("Hecate", topic="boss")
            self.assertTrue(lookup.wait_idle(timeout=3.0))
            ack2 = lookup.submit("Prometheus", topic="boss")
            self.assertTrue(ack2["accepted"])
            self.assertTrue(ack2.get("rateLimited"))
            self.assertFalse(ack2["result"]["ok"])
            self.assertIn("cap", ack2["result"]["error"])

    def test_handle_slow_plan_lookup_idempotency(self) -> None:
        calls: list[str] = []
        opener = _make_mock_mediawiki_http(
            search_map={"apollo": ["Apollo/Boons"]},
            extracts_map={"Apollo/Boons": "Nova Strike increases attack damage and AoE size."},
            call_log=calls,
        )
        emitted: list[dict[str, Any]] = []
        with wiki_lookup.AsyncWikiLookup(
            use_disk_cache=False,
            providers=[wiki_lookup.MediaWikiProvider(http_get=opener)],
        ) as lookup:
            plan_a = {
                "version": 7,
                "updatedAt": 1234.5,
                "wikiLookup": {
                    "requestId": "req-apollo-1",
                    "query": "ApolloWeaponBoon",
                    "topic": "boon",
                    "reason": "Check Nova Strike scaling",
                },
            }
            r1 = wiki_lookup.handle_slow_plan_lookup(plan_a, lookup, emit_event=emitted.append, room="F_Combat01")
            r2 = wiki_lookup.handle_slow_plan_lookup(plan_a, lookup, emit_event=emitted.append, room="F_Combat01")
            r3 = wiki_lookup.handle_slow_plan_lookup(plan_a, lookup, emit_event=emitted.append, room="F_Combat01")
            self.assertIsNotNone(r1)
            assert r1 is not None and r2 is not None and r3 is not None
            self.assertTrue(r1["accepted"])
            self.assertFalse(r2["accepted"])
            self.assertTrue(r2["duplicate"])
            self.assertTrue(r3["duplicate"])
            self.assertTrue(lookup.wait_idle(timeout=3.0))
            self.assertEqual(len(emitted), 1)
            self.assertEqual(len(calls), 2)

            # Without explicit requestId, repeated identical plan is still idempotent
            plan_b = {
                "version": 8,
                "updatedAt": 1240.0,
                "wikiLookup": {"query": "赫卡忒", "topic": "boss", "reason": "Check phases"},
            }
            b1 = wiki_lookup.handle_slow_plan_lookup(plan_b, lookup)
            b2 = wiki_lookup.handle_slow_plan_lookup(plan_b, lookup)
            assert b1 is not None and b2 is not None
            self.assertTrue(b1["accepted"])
            self.assertTrue(b2["duplicate"])

            # Plan without wikiLookup returns None cleanly
            self.assertIsNone(wiki_lookup.handle_slow_plan_lookup({"version": 9}, lookup))
            self.assertTrue(lookup.wait_idle(timeout=3.0))


class TestWebWikiGuideSkillAndFileHygiene(unittest.TestCase):
    def test_skill_exists_no_bom_and_slow_only_role(self) -> None:
        skill_path = ROOT / "tools" / "player" / "skills" / "web-wiki-guide" / "SKILL.md"
        self.assertTrue(skill_path.is_file(), f"Missing {skill_path}")

        for p in (
            skill_path,
            ROOT / "tools" / "player" / "wiki_lookup.py",
            Path(__file__).resolve(),
        ):
            raw_bytes = p.read_bytes()
            self.assertFalse(raw_bytes.startswith(b"\xef\xbb\xbf"), f"UTF-8 BOM found in {p}")

        slow_skills = player_skills.load_skills(role="slow")
        fast_skills = player_skills.load_skills(role="fast")
        slow_names = player_skills.skill_names(slow_skills)
        fast_names = player_skills.skill_names(fast_skills)
        self.assertIn("web-wiki-guide", slow_names)
        self.assertNotIn("web-wiki-guide", fast_names)

        doc = next(sk for sk in slow_skills if sk.name == "web-wiki-guide")
        self.assertEqual(doc.applies_to, ("slow",))
        self.assertIn("wikiLookup", doc.body)
        self.assertIn("guide_result", doc.body)


if __name__ == "__main__":
    unittest.main()
