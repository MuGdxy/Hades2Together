"""Launcher UI Local Management Bridge & HTTP API for H2T Memory Workspace (D113).

Pure-stdlib management service (`MemoryManagerService`) and loopback HTTP server
(`create_memory_manager_server`) intended for future web/desktop launcher UIs:
- List / read / save / delete Markdown & JSON notes strictly inside `root_dir`
- Structured `add_memory` entry creation
- Startup scan preview (`promptBlock` + `manifest` + `usageRatio` / `usagePct`)
- Verified `.zip` memory pack export & Zip-Slip-safe import (`merge` | `replace`)
- Self-hosted Git repo init, status, and lossless conflict-preserving sync

CLI usage:
    python -m tools.player.memory_manager_api --dir D:\\H2T_Memory\\xingguang --port 8795
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
import zipfile
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable
from urllib.parse import parse_qs, urlparse

try:
    from tools.player.memory_workspace import (
        DEFAULT_MAX_RECENT_RUNS,
        DEFAULT_MAX_STARTUP_CHARS,
        MAX_IMPORT_TOTAL_BYTES,
        MemorySecurityError,
        MemoryWorkspace,
    )
except Exception:
    from memory_workspace import (  # type: ignore[no-redef]
        DEFAULT_MAX_RECENT_RUNS,
        DEFAULT_MAX_STARTUP_CHARS,
        MAX_IMPORT_TOTAL_BYTES,
        MemorySecurityError,
        MemoryWorkspace,
    )

MAX_HTTP_JSON_BYTES: int = 2 * 1024 * 1024
MAX_HTTP_ZIP_BYTES: int = 25 * 1024 * 1024


# ------------------------------------------------------- Management Service --


class MemoryManagerService:
    """In-process & HTTP-backed facade for launcher UI management of a MemoryWorkspace."""

    def __init__(
        self,
        workspace: MemoryWorkspace | str | Path,
        *,
        max_startup_chars: int = DEFAULT_MAX_STARTUP_CHARS,
        max_recent_runs: int = DEFAULT_MAX_RECENT_RUNS,
        on_event: Callable[[dict[str, Any]], Any] | None = None,
    ) -> None:
        if isinstance(workspace, MemoryWorkspace):
            self.workspace = workspace
        else:
            self.workspace = MemoryWorkspace(
                workspace,
                max_startup_chars=max_startup_chars,
                max_recent_runs=max_recent_runs,
            )
        self.on_event = on_event

    def health(self) -> dict[str, Any]:
        return {
            "ok": True,
            "workspace": str(self.workspace.root),
            "exists": self.workspace.root.is_dir(),
            "maxStartupChars": self.workspace.max_startup_chars,
            "maxRecentRuns": self.workspace.max_recent_runs,
        }

    def list_notes(self) -> dict[str, Any]:
        return self.workspace.list_notes()

    def read_note(
        self,
        rel_path: str,
        *,
        max_chars: int = 20000,
        zh_safe: bool = False,
    ) -> dict[str, Any]:
        return self.workspace.read_note(rel_path, max_chars=max_chars, zh_safe=zh_safe)

    def save_note(self, rel_path: str, content: str) -> dict[str, Any]:
        return self.workspace.save_note(rel_path, content)

    def delete_note(self, rel_path: str) -> dict[str, Any]:
        return self.workspace.delete_note(rel_path)

    def add_memory(
        self,
        category: str,
        title: str,
        content: str,
        *,
        dedupe_key: str | None = None,
        source: str = "launcher-ui",
    ) -> dict[str, Any]:
        return self.workspace.add_memory(
            category=category,
            title=title,
            content=content,
            dedupe_key=dedupe_key,
            source=source,
        )

    def preview_startup_scan(
        self,
        *,
        persona: str | None = None,
        seat_name: str | None = None,
        partner_name: str | None = None,
        max_chars: int | None = None,
        zh_safe: bool = False,
    ) -> dict[str, Any]:
        """Return startup `<long_term_memory>` preview plus manifest & budget utilization metrics."""
        res = self.workspace.scan_for_startup(
            persona=persona,
            seat_name=seat_name,
            partner_name=partner_name,
            max_chars=max_chars,
            zh_safe=zh_safe,
        )
        chars = int(res["chars"])
        budget = max(1, int(res["maxChars"]))
        ratio = round(chars / budget, 4)
        pct = round(chars / budget * 100.0, 2)
        res["usageRatio"] = ratio
        res["usagePct"] = pct
        res["manifest"]["chars"] = chars
        res["manifest"]["maxChars"] = budget
        res["manifest"]["usageRatio"] = ratio
        res["manifest"]["usagePct"] = pct
        return res

    def export_pack(self, zip_path: str | Path, *, include_archive: bool = False) -> dict[str, Any]:
        return self.workspace.export_zip(zip_path, include_archive=include_archive)

    def export_pack_bytes(self, *, include_archive: bool = False) -> tuple[bytes, dict[str, Any]]:
        with tempfile.TemporaryDirectory() as td:
            out_zip = Path(td) / "memory_pack.zip"
            meta = self.workspace.export_zip(out_zip, include_archive=include_archive)
            raw = out_zip.read_bytes()
        return raw, meta

    def import_pack(self, zip_path: str | Path, *, mode: str = "merge") -> dict[str, Any]:
        return self.workspace.import_zip(zip_path, mode=mode)

    def import_pack_bytes(self, zip_bytes: bytes, *, mode: str = "merge") -> dict[str, Any]:
        if not zip_bytes:
            raise ValueError("Empty zip upload body")
        if len(zip_bytes) > min(MAX_HTTP_ZIP_BYTES, MAX_IMPORT_TOTAL_BYTES):
            raise ValueError("Uploaded zip pack exceeds maximum allowed size")
        with tempfile.TemporaryDirectory() as td:
            in_zip = Path(td) / "upload.zip"
            in_zip.write_bytes(zip_bytes)
            return self.workspace.import_zip(in_zip, mode=mode)

    def git_init(
        self,
        *,
        remote_url: str | None = None,
        branch: str = "main",
        remote_name: str = "origin",
    ) -> dict[str, Any]:
        return self.workspace.git_init(remote_url=remote_url, branch=branch, remote_name=remote_name)

    def git_status(self, *, remote_name: str = "origin") -> dict[str, Any]:
        return self.workspace.git_status(remote_name=remote_name)

    def git_sync(
        self,
        *,
        auto_commit: bool = True,
        push: bool = False,
        pull: bool = True,
        commit_message: str | None = None,
        remote_name: str = "origin",
        branch: str | None = None,
        on_event: Callable[[dict[str, Any]], Any] | None = None,
    ) -> dict[str, Any]:
        return self.workspace.git_sync(
            auto_commit=auto_commit,
            push=push,
            pull=pull,
            commit_message=commit_message,
            remote_name=remote_name,
            branch=branch,
            on_event=on_event if on_event is not None else self.on_event,
        )

    def git_push_pr(
        self,
        *,
        branch: str | None = None,
        base_branch: str = "main",
        title: str | None = None,
        body: str | None = None,
        create_pr: bool = True,
        remote_name: str = "origin",
        return_to_base: bool = False,
        github_remote: bool | None = None,
        gh_bin: str | None = None,
        on_event: Callable[[dict[str, Any]], Any] | None = None,
    ) -> dict[str, Any]:
        return self.workspace.git_push_pr(
            branch=branch,
            base_branch=base_branch,
            title=title,
            body=body,
            create_pr=create_pr,
            remote_name=remote_name,
            return_to_base=return_to_base,
            github_remote=github_remote,
            gh_bin=gh_bin,
            on_event=on_event if on_event is not None else self.on_event,
        )


# ------------------------------------------------------- Loopback HTTP Server --


def _parse_bool_flag(raw: str | None, default: bool = False) -> bool:
    if raw is None:
        return default
    return str(raw).strip().lower() in ("1", "true", "yes", "on")


def _make_handler_class(
    service: MemoryManagerService,
    *,
    auth_token: str | None = None,
    quiet: bool = True,
) -> type[BaseHTTPRequestHandler]:
    class MemoryManagerHTTPHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            if not quiet:
                super().log_message(format, *args)

        def _send_cors_headers(self) -> None:
            origin = self.headers.get("Origin")
            if origin and (
                origin.startswith("http://127.0.0.1")
                or origin.startswith("http://localhost")
                or origin.startswith("https://127.0.0.1")
                or origin.startswith("https://localhost")
            ):
                self.send_header("Access-Control-Allow-Origin", origin)
                self.send_header("Vary", "Origin")
                self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
                self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization, X-H2T-Token")

        def _check_auth(self) -> bool:
            if not auth_token:
                return True
            token_hdr = (self.headers.get("X-H2T-Token") or "").strip()
            auth_hdr = (self.headers.get("Authorization") or "").strip()
            bearer = auth_hdr[7:].strip() if auth_hdr.lower().startswith("bearer ") else ""
            if token_hdr == auth_token or bearer == auth_token:
                return True
            self._send_json(HTTPStatus.UNAUTHORIZED, {"ok": False, "error": "Unauthorized"})
            return False

        def _send_json(self, status: int, payload: Any) -> None:
            body = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
            self.send_response(int(status))
            self._send_cors_headers()
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _send_bytes(self, status: int, content_type: str, data: bytes, *, filename: str | None = None) -> None:
            self.send_response(int(status))
            self._send_cors_headers()
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            if filename:
                self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
            self.end_headers()
            self.wfile.write(data)

        def _read_body(self, max_bytes: int) -> bytes:
            length_raw = self.headers.get("Content-Length")
            if not length_raw:
                return b""
            try:
                length = int(length_raw)
            except ValueError as exc:
                raise ValueError("Invalid Content-Length header") from exc
            if length < 0 or length > max_bytes:
                raise ValueError(f"Request body exceeds limit ({length} > {max_bytes})")
            return self.rfile.read(length) if length > 0 else b""

        def _read_json_body(self) -> dict[str, Any]:
            raw = self._read_body(MAX_HTTP_JSON_BYTES)
            if not raw.strip():
                return {}
            try:
                parsed = json.loads(raw.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                raise ValueError(f"Invalid JSON body: {exc}") from exc
            if not isinstance(parsed, dict):
                raise ValueError("JSON request body must be an object")
            return parsed

        def _handle_exception(self, exc: Exception) -> None:
            if isinstance(exc, MemorySecurityError):
                self._send_json(HTTPStatus.FORBIDDEN, {"ok": False, "error": str(exc)})
            elif isinstance(exc, FileNotFoundError):
                self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": str(exc)})
            elif isinstance(exc, (ValueError, zipfile.BadZipFile)):
                self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": str(exc)})
            else:
                self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"ok": False, "error": str(exc)})

        def do_OPTIONS(self) -> None:
            self.send_response(HTTPStatus.NO_CONTENT)
            self._send_cors_headers()
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self) -> None:
            if not self._check_auth():
                return
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/") or "/"
            qs = parse_qs(parsed.query, keep_blank_values=True)

            def _q(name: str, default: str | None = None) -> str | None:
                vals = qs.get(name)
                return vals[0] if vals else default

            try:
                if path == "/api/memory/health":
                    self._send_json(HTTPStatus.OK, service.health())
                elif path == "/api/memory/notes":
                    self._send_json(HTTPStatus.OK, service.list_notes())
                elif path == "/api/memory/note":
                    rel = _q("path")
                    if not rel:
                        raise ValueError("Missing query parameter 'path'")
                    max_chars = int(_q("max_chars") or 20000)
                    zh_safe = _parse_bool_flag(_q("zh_safe"), False)
                    self._send_json(
                        HTTPStatus.OK,
                        service.read_note(rel, max_chars=max_chars, zh_safe=zh_safe),
                    )
                elif path == "/api/memory/scan":
                    max_chars_raw = _q("max_chars")
                    max_chars_val = int(max_chars_raw) if max_chars_raw else None
                    res = service.preview_startup_scan(
                        persona=_q("persona") or None,
                        seat_name=_q("seat_name") or None,
                        partner_name=_q("partner_name") or None,
                        max_chars=max_chars_val,
                        zh_safe=_parse_bool_flag(_q("zh_safe"), False),
                    )
                    self._send_json(HTTPStatus.OK, res)
                elif path == "/api/memory/git/status":
                    self._send_json(HTTPStatus.OK, service.git_status())
                else:
                    self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": f"Unknown endpoint: {path}"})
            except Exception as exc:
                self._handle_exception(exc)

        def do_PUT(self) -> None:
            if not self._check_auth():
                return
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/") or "/"
            try:
                if path == "/api/memory/note":
                    body = self._read_json_body()
                    rel = body.get("path") or body.get("relPath")
                    if not isinstance(rel, str) or not rel.strip():
                        raise ValueError("Missing string field 'path'")
                    if "content" not in body or not isinstance(body["content"], str):
                        raise ValueError("Missing string field 'content'")
                    self._send_json(HTTPStatus.OK, service.save_note(rel, body["content"]))
                else:
                    self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": f"Unknown endpoint: {path}"})
            except Exception as exc:
                self._handle_exception(exc)

        def do_DELETE(self) -> None:
            if not self._check_auth():
                return
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/") or "/"
            qs = parse_qs(parsed.query, keep_blank_values=True)
            try:
                if path == "/api/memory/note":
                    vals = qs.get("path")
                    rel = vals[0] if vals else ""
                    if not rel:
                        raise ValueError("Missing query parameter 'path'")
                    self._send_json(HTTPStatus.OK, service.delete_note(rel))
                else:
                    self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": f"Unknown endpoint: {path}"})
            except Exception as exc:
                self._handle_exception(exc)

        def do_POST(self) -> None:
            if not self._check_auth():
                return
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/") or "/"
            qs = parse_qs(parsed.query, keep_blank_values=True)

            def _q(name: str, default: str | None = None) -> str | None:
                vals = qs.get(name)
                return vals[0] if vals else default

            try:
                if path == "/api/memory/add":
                    body = self._read_json_body()
                    res = service.add_memory(
                        category=str(body.get("category") or "note"),
                        title=str(body.get("title") or ""),
                        content=str(body.get("content") or ""),
                        dedupe_key=str(body["dedupeKey"]) if body.get("dedupeKey") is not None else None,
                    )
                    self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)
                elif path == "/api/memory/export":
                    ctype = (self.headers.get("Content-Type") or "").lower()
                    body = self._read_json_body() if "application/json" in ctype else {}
                    include_archive = bool(body.get("includeArchive", False))
                    out_path = body.get("outPath")
                    if isinstance(out_path, str) and out_path.strip():
                        res = service.export_pack(out_path.strip(), include_archive=include_archive)
                        self._send_json(HTTPStatus.OK, res)
                    else:
                        raw_zip, _ = service.export_pack_bytes(include_archive=include_archive)
                        self._send_bytes(
                            HTTPStatus.OK,
                            "application/zip",
                            raw_zip,
                            filename="h2t-memory-pack.zip",
                        )
                elif path == "/api/memory/import":
                    ctype = (self.headers.get("Content-Type") or "").lower()
                    if "application/json" in ctype:
                        body = self._read_json_body()
                        zpath = body.get("zipPath")
                        if not isinstance(zpath, str) or not zpath.strip():
                            raise ValueError("Missing string field 'zipPath'")
                        mode = str(body.get("mode") or _q("mode") or "merge")
                        res = service.import_pack(zpath.strip(), mode=mode)
                        self._send_json(HTTPStatus.OK, res)
                    else:
                        raw_zip = self._read_body(MAX_HTTP_ZIP_BYTES)
                        mode = str(_q("mode") or "merge")
                        res = service.import_pack_bytes(raw_zip, mode=mode)
                        self._send_json(HTTPStatus.OK, res)
                elif path == "/api/memory/git/init":
                    body = self._read_json_body()
                    remote_url = body.get("remoteUrl")
                    branch = str(body.get("branch") or "main")
                    res = service.git_init(
                        remote_url=str(remote_url) if remote_url else None,
                        branch=branch,
                    )
                    self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)
                elif path == "/api/memory/git/sync":
                    body = self._read_json_body()
                    res = service.git_sync(
                        auto_commit=bool(body.get("autoCommit", True)),
                        push=bool(body.get("push", False)),
                        pull=bool(body.get("pull", True)),
                        commit_message=str(body["commitMessage"]) if body.get("commitMessage") else None,
                    )
                    self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)
                elif path == "/api/memory/git/push-pr":
                    body = self._read_json_body()
                    res = service.git_push_pr(
                        branch=str(body["branch"]) if body.get("branch") else None,
                        base_branch=str(body.get("baseBranch") or "main"),
                        title=str(body["title"]) if body.get("title") else None,
                        body=str(body["body"]) if body.get("body") else None,
                        create_pr=bool(body.get("createPr", True)),
                        return_to_base=bool(body.get("returnToBase", False)),
                    )
                    self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)
                else:
                    self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": f"Unknown endpoint: {path}"})
            except Exception as exc:
                self._handle_exception(exc)

    return MemoryManagerHTTPHandler


def create_memory_manager_server(
    root_dir: str | Path | MemoryWorkspace,
    *,
    host: str = "127.0.0.1",
    port: int = 0,
    auth_token: str | None = None,
    quiet: bool = True,
) -> tuple[ThreadingHTTPServer, MemoryManagerService]:
    """Create a loopback `ThreadingHTTPServer` bound to `(host, port)` for launcher UI access."""
    service = MemoryManagerService(root_dir)
    handler_cls = _make_handler_class(service, auth_token=auth_token, quiet=quiet)
    server = ThreadingHTTPServer((host, int(port)), handler_cls)
    return server, service


def main(argv: list[str] | None = None) -> int:
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    parser = argparse.ArgumentParser(
        prog="python -m tools.player.memory_manager_api",
        description="H2T AgentPlayer Memory Workspace Local Management HTTP Bridge (D113)",
    )
    parser.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8795, help="Bind port (default: 8795)")
    parser.add_argument("--token", default=None, help="Optional auth token (X-H2T-Token / Bearer)")
    args = parser.parse_args(argv)

    server, service = create_memory_manager_server(
        args.dir,
        host=args.host,
        port=args.port,
        auth_token=args.token,
        quiet=False,
    )
    actual_host, actual_port = server.server_address[:2]
    print(
        json.dumps(
            {
                "ok": True,
                "url": f"http://{actual_host}:{actual_port}/api/memory/health",
                "workspace": str(service.workspace.root),
            },
            ensure_ascii=False,
        ),
        flush=True,
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
