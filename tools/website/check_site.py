#!/usr/bin/env python3
"""Zero-dependency validation script for Hades2Together website & optional local preview."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WEBSITE_DIR = ROOT / "website"
DEFAULT_VIDEOS_DIR = Path(
    r"C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\videos"
)
DEFAULT_PREVIEW_DIR = Path(
    r"C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\OtJhHdPVya_b\site\website-preview"
)
VIDEO_URL_PREFIX = "/site/Es3xLA5-iG7B/jnocuSjdodw8im0Rv7xpLD/h2t-videos/videos/"
INTERNAL_SITE_PREFIX = "/site/Es3xLA5-iG7B"
RELEASE_DOWNLOAD_PREFIX = "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/"

EXPECTED_CHAPTERS = [
    "s0", "s1", "s2",
    "s3", "s4", "s5",
    "s6", "s7", "s8", "s9", "s10", "s11",
    "x1-x5", "speechsync", "cutscenebarrier",
]
EXPECTED_TIERS = ["opening", "surface", "endgame", "coop"]
TEXT_SUFFIXES = {".html", ".css", ".js", ".json"}
JS_FILES = [
    "assets/site.js",
    "assets/spoilers.js",
    "launcher/launcher.js",
    "milestones/gallery.js",
    "tech/tech.js",
    "locales/en.js",
    "locales/zh-CN.js",
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def find_node() -> str | None:
    found = shutil.which("node")
    if found:
        return found
    candidate = Path(r"C:\Users\81946\tools\node-v24.22.1-win-x64\node.exe")
    return str(candidate) if candidate.exists() else None


def load_locale_js(path: Path, node_exe: str | None) -> dict[str, str]:
    if node_exe:
        script = (
            f"import mod from {json.dumps(path.as_uri())};"
            "console.log(JSON.stringify(mod));"
        )
        res = subprocess.run(
            [node_exe, "--input-type=module", "-e", script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
        )
        return json.loads(res.stdout)
    text = path.read_text(encoding="utf-8").strip()
    m = re.match(r"^export\s+default\s+(\{.*\})\s*;?$", text, re.S)
    if not m:
        raise ValueError(f"Cannot parse locale module without node: {path}")
    return json.loads(m.group(1))


def check_bom_and_utf8(errors: list[str]) -> int:
    count = 0
    for path in sorted(WEBSITE_DIR.rglob("*")):
        if not path.is_file() or path.suffix.lower() not in TEXT_SUFFIXES:
            continue
        count += 1
        raw = path.read_bytes()
        rel = path.relative_to(ROOT)
        if raw.startswith(b"\xef\xbb\xbf"):
            errors.append(f"UTF-8 BOM found in {rel}")
        try:
            raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            errors.append(f"Invalid UTF-8 in {rel}: {exc}")
    return count


def check_locales(node_exe: str | None, errors: list[str]) -> int:
    en_path = WEBSITE_DIR / "locales" / "en.js"
    zh_path = WEBSITE_DIR / "locales" / "zh-CN.js"
    en = load_locale_js(en_path, node_exe)
    zh = load_locale_js(zh_path, node_exe)

    en_keys = set(en.keys())
    zh_keys = set(zh.keys())
    only_en = sorted(en_keys - zh_keys)
    only_zh = sorted(zh_keys - en_keys)
    if only_en:
        errors.append(f"Locale keys missing in zh-CN.js: {only_en}")
    if only_zh:
        errors.append(f"Locale keys missing in en.js: {only_zh}")

    for lang_name, data in (("en.js", en), ("zh-CN.js", zh)):
        for k, v in data.items():
            if not isinstance(v, str) or not v.strip():
                errors.append(f"Empty or non-string locale value in {lang_name}: {k!r}")

    index_html = (WEBSITE_DIR / "index.html").read_text(encoding="utf-8")
    site_js = (WEBSITE_DIR / "assets" / "site.js").read_text(encoding="utf-8")
    referenced = sorted(set(re.findall(r'data-copy="([^"]+)"', index_html)))
    missing_refs = [k for k in referenced if k not in en_keys or k not in zh_keys]
    if missing_refs:
        errors.append(f"index.html references missing locale keys: {missing_refs}")

    unused_keys = sorted(k for k in en_keys if k not in referenced and k not in site_js)
    if unused_keys:
        errors.append(f"Unused locale keys not referenced in index.html or site.js: {unused_keys}")

    return len(en_keys)


def check_showcase_media(videos_dir: Path, errors: list[str]) -> tuple[bool, bool]:
    index_html = (WEBSITE_DIR / "index.html").read_text(encoding="utf-8")
    if INTERNAL_SITE_PREFIX in index_html:
        errors.append(f"website/index.html must not contain internal path {INTERNAL_SITE_PREFIX!r}")

    video_tags = re.findall(r"<video\b[^>]*>", index_html, re.S)
    if not video_tags or not any('id="showcase-video"' in t for t in video_tags):
        errors.append('website/index.html missing flagship <video id="showcase-video"> element')
        return False, False

    all_posters_ok = True
    all_videos_ok = True
    for idx, tag in enumerate(video_tags, start=1):
        m_id = re.search(r'\bid="([^"]+)"', tag)
        vid_label = m_id.group(1) if m_id else f"showcase-video-{idx}"
        if "playsinline" not in tag:
            errors.append(f"{vid_label} missing playsinline attribute for iOS Safari compatibility")
        if 'preload="metadata"' not in tag:
            errors.append(f'{vid_label} expected preload="metadata"')

        m_poster = re.search(r'poster="([^"]+)"', tag)
        if not m_poster:
            errors.append(f"{vid_label} missing poster attribute")
            all_posters_ok = False
        else:
            poster_rel = m_poster.group(1).split("?", 1)[0].split("#", 1)[0]
            poster_path = (WEBSITE_DIR / poster_rel).resolve()
            if not poster_path.is_file():
                errors.append(f"{vid_label} poster file missing: {poster_path}")
                all_posters_ok = False
            else:
                size = poster_path.stat().st_size
                if size <= 5120:
                    errors.append(f"{vid_label} poster too small ({size} bytes <= 5 KB): {poster_path}")
                    all_posters_ok = False

        m_asset = re.search(r'data-release-asset="([^"]+)"', tag)
        m_rel = re.search(r'data-release-url="([^"]+)"', tag)
        if not m_asset:
            errors.append(f"{vid_label} missing data-release-asset attribute")
            all_videos_ok = False
        if not m_rel:
            errors.append(f"{vid_label} missing data-release-url attribute")
            all_videos_ok = False
        if m_asset and m_rel:
            asset = m_asset.group(1).strip()
            rurl = m_rel.group(1).strip()
            expected_url = f"{RELEASE_DOWNLOAD_PREFIX}{asset}"
            if rurl != expected_url:
                errors.append(f"{vid_label} data-release-url expected {expected_url!r}, got {rurl!r}")
                all_videos_ok = False
            elif videos_dir.is_dir():
                real_video = videos_dir / asset
                if not real_video.is_file():
                    errors.append(f"{vid_label} MP4 missing on disk: {real_video}")
                    all_videos_ok = False

    site_js = (WEBSITE_DIR / "assets" / "site.js").read_text(encoding="utf-8")
    if "sitePeerPrefix" not in site_js or 'source.type = "video/mp4"' not in site_js:
        errors.append("website/assets/site.js missing /n/<peer> sitePeerPrefix or video/mp4 source setup")

    return all_posters_ok, all_videos_ok


def check_catalog(videos_dir: Path, errors: list[str]) -> tuple[int, int, int]:
    catalog_path = WEBSITE_DIR / "milestones" / "catalog.json"
    data = json.loads(catalog_path.read_text(encoding="utf-8"))

    tiers = data.get("tiers", [])
    tier_ids = [t.get("id") for t in tiers]
    if tier_ids != EXPECTED_TIERS:
        errors.append(f"Expected tiers {EXPECTED_TIERS}, got {tier_ids}")
    for t in tiers:
        for field in ("label", "shortLabel", "description"):
            obj = t.get(field)
            if not isinstance(obj, dict):
                errors.append(f"Tier {t.get('id')} missing bilingual object {field}")
                continue
            for lang in ("zh-CN", "en"):
                if not isinstance(obj.get(lang), str) or not obj[lang].strip():
                    errors.append(f"Tier {t.get('id')}.{field}.{lang} is empty")

    chapters = data.get("chapters", [])
    chapter_ids = [c.get("id") for c in chapters]
    if chapter_ids != EXPECTED_CHAPTERS:
        errors.append(f"Expected 15 chapters {EXPECTED_CHAPTERS}, got {chapter_ids}")

    photo_count = 0
    video_count = 0
    milestones_dir = WEBSITE_DIR / "milestones"

    for ch in chapters:
        cid = ch.get("id", "<unknown>")
        if ch.get("tier") not in EXPECTED_TIERS:
            errors.append(f"Chapter {cid} has invalid tier {ch.get('tier')!r}")
        if not isinstance(ch.get("badge"), str) or not ch["badge"].strip():
            errors.append(f"Chapter {cid} missing badge")
        if not isinstance(ch.get("durationSec"), (int, float)) or ch["durationSec"] <= 0:
            errors.append(f"Chapter {cid} invalid durationSec")

        for lang in ("zh-CN", "en"):
            loc = ch.get(lang)
            if not isinstance(loc, dict):
                errors.append(f"Chapter {cid} missing locale block {lang}")
                continue
            for field in ("title", "summary", "before", "action", "after"):
                if not isinstance(loc.get(field), str) or not loc[field].strip():
                    errors.append(f"Chapter {cid}.{lang}.{field} is empty")
            hl = loc.get("highlights")
            if not isinstance(hl, list) or not hl or not all(isinstance(x, str) and x.strip() for x in hl):
                errors.append(f"Chapter {cid}.{lang}.highlights must be a non-empty list of strings")

        media = ch.get("media", [])
        ch_photos = 0
        ch_videos = 0
        for item in media:
            kind = item.get("kind")
            for field in ("caption", "origin"):
                obj = item.get(field)
                if not isinstance(obj, dict) or not obj.get("zh-CN") or not obj.get("en"):
                    errors.append(f"Chapter {cid} media ({kind}) missing bilingual {field}")

            if kind == "photo":
                ch_photos += 1
                photo_count += 1
                src = item.get("src", "")
                if not src.startswith("./thumbs/"):
                    errors.append(f"Chapter {cid} photo src must start with ./thumbs/: {src!r}")
                else:
                    thumb_path = (milestones_dir / src).resolve()
                    if not thumb_path.is_file():
                        errors.append(f"Missing thumbnail file for {cid}: {thumb_path}")
                    else:
                        size = thumb_path.stat().st_size
                        if size <= 5120:
                            errors.append(f"Thumbnail too small ({size} bytes <= 5 KB): {thumb_path}")
            elif kind == "video":
                ch_videos += 1
                video_count += 1
                vurl = item.get("videoUrl", "")
                asset = item.get("releaseAsset", "")
                if not vurl.startswith(VIDEO_URL_PREFIX):
                    errors.append(f"Chapter {cid} videoUrl must start with {VIDEO_URL_PREFIX}: {vurl!r}")
                if not asset or not vurl.endswith(asset):
                    errors.append(f"Chapter {cid} releaseAsset {asset!r} does not match videoUrl {vurl!r}")
                if videos_dir.is_dir():
                    real_video = videos_dir / asset
                    if not real_video.is_file():
                        errors.append(f"Referenced video missing on disk for {cid}: {real_video}")
                poster = item.get("poster", "")
                if poster:
                    poster_path = (milestones_dir / poster).resolve()
                    if not poster_path.is_file():
                        errors.append(f"Video poster missing for {cid}: {poster_path}")
            else:
                errors.append(f"Chapter {cid} unknown media kind {kind!r}")

        if ch_photos < 1:
            errors.append(f"Chapter {cid} has no photos")
        if ch_videos != 1:
            errors.append(f"Chapter {cid} expected 1 video, found {ch_videos}")

    return len(chapters), photo_count, video_count


def check_tech_graph(errors: list[str]) -> tuple[int, int, int, int, int]:
    tech_dir = WEBSITE_DIR / "tech"
    for req in ("index.html", "tech.css", "tech.js", "graph.json", "visual-primitives.json"):
        if not (tech_dir / req).is_file():
            errors.append(f"Missing tech page asset: website/tech/{req}")
    graph_path = tech_dir / "graph.json"
    if not graph_path.is_file():
        return 0, 0, 0, 0, 0

    data = json.loads(graph_path.read_text(encoding="utf-8"))
    nodes = data.get("nodes")
    edges = data.get("edges")
    violations = data.get("violations", [])
    if not isinstance(nodes, list) or not nodes:
        errors.append("website/tech/graph.json has empty or invalid nodes")
        return 0, 0, 0, 0, 0
    if not isinstance(edges, list) or not edges:
        errors.append("website/tech/graph.json has empty or invalid edges")
        return len(nodes), 0, 0, 0, 0

    node_ids = {n.get("id") for n in nodes if isinstance(n, dict) and n.get("id")}
    if len(node_ids) != len(nodes):
        errors.append("website/tech/graph.json has duplicate or missing node IDs")
    edge_ids = set()
    for e in edges:
        eid = e.get("id")
        if not eid:
            errors.append("website/tech/graph.json has edge without id")
            continue
        edge_ids.add(eid)
        if e.get("from") not in node_ids or e.get("to") not in node_ids:
            errors.append(f"Edge {eid} references missing node(s): {e.get('from')} -> {e.get('to')}")

    for v in violations:
        vid = v.get("id", "<unknown>")
        for nid in v.get("nodes", []):
            if nid not in node_ids:
                errors.append(f"Violation {vid} references missing node {nid}")
        for eid in v.get("edges", []):
            if eid not in edge_ids:
                errors.append(f"Violation {vid} references missing edge {eid}")

    # Verify visual-primitives.json structure & bilingual symmetry
    vp_cats_count = 0
    vp_prims_count = 0
    vp_path = tech_dir / "visual-primitives.json"
    if vp_path.is_file():
        vp = json.loads(vp_path.read_text(encoding="utf-8"))
        scan = vp.get("scanStats", {})
        if (scan.get("scripts"), scan.get("luaFunctions"), scan.get("engineSymbols"), scan.get("categories")) != (479, 4275, 995, 7):
            errors.append(f"Unexpected scanStats in visual-primitives.json: {scan}")

        statuses = vp.get("statuses", [])
        status_ids = {s.get("id") for s in statuses if isinstance(s, dict)}
        if status_ids != {"shipped", "in_progress", "planned"}:
            errors.append(f"Unexpected status ids in visual-primitives.json: {sorted(status_ids)}")
        for s in statuses:
            for lang in ("zh-CN", "en"):
                if not isinstance(s.get(lang), str) or not s[lang].strip():
                    errors.append(f"visual-primitives.json status {s.get('id')} missing {lang}")

        cats = vp.get("categories", [])
        vp_cats_count = len(cats)
        if vp_cats_count != 7:
            errors.append(f"Expected 7 categories in visual-primitives.json, got {vp_cats_count}")
        cat_ids = set()
        for c in cats:
            cid = c.get("id")
            if not cid or cid in cat_ids:
                errors.append(f"Invalid or duplicate category id in visual-primitives.json: {cid!r}")
                continue
            cat_ids.add(cid)
            for lang in ("zh-CN", "en"):
                loc = c.get(lang)
                if not isinstance(loc, dict):
                    errors.append(f"Category {cid} missing {lang} block")
                    continue
                for f in ("name", "shortName", "summary"):
                    if not isinstance(loc.get(f), str) or not loc[f].strip():
                        errors.append(f"Category {cid}.{lang}.{f} is empty")

        prims = vp.get("primitives", [])
        vp_prims_count = len(prims)
        if vp_prims_count < 30:
            errors.append(f"Expected >= 30 primitives in visual-primitives.json, got {vp_prims_count}")
        prim_ids = set()
        for p in prims:
            pid = p.get("id")
            if not pid or pid in prim_ids:
                errors.append(f"Invalid or duplicate primitive id: {pid!r}")
                continue
            prim_ids.add(pid)
            if p.get("category") not in cat_ids:
                errors.append(f"Primitive {pid} references unknown category {p.get('category')!r}")
            if p.get("status") not in status_ids:
                errors.append(f"Primitive {pid} references unknown status {p.get('status')!r}")
            for f in ("symbols", "calls", "decision"):
                if not isinstance(p.get(f), str) or not p[f].strip():
                    errors.append(f"Primitive {pid} missing {f}")
            for lang in ("zh-CN", "en"):
                loc = p.get(lang)
                if not isinstance(loc, dict):
                    errors.append(f"Primitive {pid} missing {lang} block")
                    continue
                for f in ("role", "statusNote", "strategy"):
                    if not isinstance(loc.get(f), str) or not loc[f].strip():
                        errors.append(f"Primitive {pid}.{lang}.{f} is empty")

    # Verify all data-t keys referenced in website/tech/index.html exist in BOTH en and zh-CN of tech.js
    tech_html = (tech_dir / "index.html").read_text(encoding="utf-8")
    tech_js = (tech_dir / "tech.js").read_text(encoding="utf-8")
    referenced_t = sorted(set(re.findall(r'data-t="([^"]+)"', tech_html)))
    split_idx = tech_js.find('"zh-CN": {')
    if split_idx < 0:
        errors.append('Could not locate "zh-CN" copy block in website/tech/tech.js')
    else:
        en_block = tech_js[:split_idx]
        zh_block = tech_js[split_idx:]
        missing_en = [k for k in referenced_t if not re.search(rf'\b{re.escape(k)}\s*:', en_block)]
        missing_zh = [k for k in referenced_t if not re.search(rf'\b{re.escape(k)}\s*:', zh_block)]
        if missing_en:
            errors.append(f"website/tech/index.html references missing en keys in tech.js: {missing_en}")
        if missing_zh:
            errors.append(f"website/tech/index.html references missing zh-CN keys in tech.js: {missing_zh}")

    return len(nodes), len(edges), len(violations), vp_cats_count, vp_prims_count


def check_js_syntax(node_exe: str | None, errors: list[str]) -> int:
    if not node_exe:
        errors.append("Node.js not found; cannot run node --check")
        return 0
    checked = 0
    for rel in JS_FILES:
        path = WEBSITE_DIR / rel
        if not path.is_file():
            errors.append(f"Missing JS file: {path}")
            continue
        res = subprocess.run(
            [node_exe, "--check", str(path)],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        checked += 1
        if res.returncode != 0:
            errors.append(f"Syntax check failed for {rel}:\n{res.stderr.strip()}")
    return checked


def check_preview_sync(preview_dir: Path, errors: list[str]) -> int:
    if not preview_dir.is_dir():
        errors.append(f"Preview directory missing: {preview_dir}")
        return 0

    src_files = {
        p.relative_to(WEBSITE_DIR).as_posix(): p
        for p in WEBSITE_DIR.rglob("*")
        if p.is_file()
    }
    dst_files = {
        p.relative_to(preview_dir).as_posix(): p
        for p in preview_dir.rglob("*")
        if p.is_file()
    }

    missing = sorted(set(src_files) - set(dst_files))
    extra = sorted(set(dst_files) - set(src_files))
    if missing:
        errors.append(f"Preview directory missing files: {missing}")
    if extra:
        errors.append(f"Preview directory has extra stale files: {extra}")

    mismatched = []
    for rel in sorted(set(src_files) & set(dst_files)):
        if sha256_file(src_files[rel]) != sha256_file(dst_files[rel]):
            mismatched.append(rel)
    if mismatched:
        errors.append(f"Preview directory hash mismatch: {mismatched}")

    return len(src_files)


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate Hades2Together website and optional local preview.")
    parser.add_argument("--videos-dir", type=Path, default=DEFAULT_VIDEOS_DIR)
    parser.add_argument("--preview-dir", type=Path, default=None, help="Optional preview directory to compare against website/.")
    parser.add_argument("--skip-preview", action="store_true", help="Skip preview directory sync check.")
    args = parser.parse_args()

    errors: list[str] = []
    node_exe = find_node()

    text_count = check_bom_and_utf8(errors)
    locale_keys = check_locales(node_exe, errors)
    showcase_poster_ok, showcase_video_ok = check_showcase_media(args.videos_dir, errors)
    chapters, photos, videos = check_catalog(args.videos_dir, errors)
    graph_nodes, graph_edges, graph_viols, vp_cats, vp_prims = check_tech_graph(errors)
    js_checked = check_js_syntax(node_exe, errors)
    run_preview = args.preview_dir is not None and not args.skip_preview
    preview_count = check_preview_sync(args.preview_dir, errors) if run_preview else 0

    print(f"[1/7] UTF-8 / no-BOM check: {text_count} text files scanned")
    print(f"[2/7] Bilingual locales symmetry: {locale_keys} keys in en.js & zh-CN.js")
    print(f"[3/7] Showcase flagship media check: poster={'OK' if showcase_poster_ok else 'FAIL'}, video={'OK' if showcase_video_ok else 'FAIL'}")
    print(f"[4/7] Milestone catalog check: {chapters} chapters, {photos} thumbs, {videos} videos")
    print(f"[5/7] Tech assets check: {graph_nodes} nodes, {graph_edges} edges, {graph_viols} violations; {vp_cats} visual categories, {vp_prims} primitives")
    print(f"[6/7] JS syntax check (node --check): {js_checked}/{len(JS_FILES)} files checked")
    if not run_preview:
        reason = "--skip-preview" if args.skip_preview else "opt-in; pass --preview-dir to enable"
        print(f"[7/7] Preview sync check: skipped ({reason})")
    else:
        print(f"[7/7] Preview sync check: {preview_count} files compared against {args.preview_dir}")

    if errors:
        print(f"\nFAIL ({len(errors)} issue(s)):", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("\nALL CHECKS PASS (0 errors)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
