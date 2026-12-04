"""Injected Skill discovery, frontmatter parser, role filter, and XML renderer (D094).

Scans `<skills_dir>/*/SKILL.md` (default `tools/player/skills/`), parses YAML-like
frontmatter (`name`, `description`, `applies_to: [fast, slow]`) with zero external
dependencies, filters by brain role (`fast` or `slow`), and formats a compact
`<injected_skills>` block meant to be injected ONCE at the start of each warm ACP
session (reusing Prompt Cache across turns).
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

DEFAULT_SKILLS_DIR = Path(__file__).resolve().parent / "skills"


@dataclass(frozen=True)
class SkillDoc:
    name: str
    description: str
    applies_to: tuple[str, ...]
    body: str
    path: Path


def _parse_frontmatter(raw: str) -> tuple[dict[str, object], str]:
    """Parse minimal YAML frontmatter delimited by leading/closing `---` lines."""
    text = raw.lstrip("\ufeff")
    if not text.startswith("---"):
        return {}, text.strip()
    lines = text.splitlines()
    end_idx = None
    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            end_idx = i
            break
    if end_idx is None:
        return {}, text.strip()

    meta: dict[str, object] = {}
    for line in lines[1:end_idx]:
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or ":" not in stripped:
            continue
        key, val = stripped.split(":", 1)
        key = key.strip().lower()
        val = val.strip()
        if val.startswith("[") and val.endswith("]"):
            inner = val[1:-1].strip()
            items = [x.strip().strip('"').strip("'").lower() for x in inner.split(",") if x.strip()]
            meta[key] = items
        else:
            meta[key] = val.strip('"').strip("'")
    body = "\n".join(lines[end_idx + 1 :]).strip()
    return meta, body


def load_skills(
    skills_dir: str | Path | None = None,
    role: str | None = None,
    exclude_names: Iterable[str] | None = None,
) -> list[SkillDoc]:
    """Load all `*/SKILL.md` files under `skills_dir`, optionally filtered by `role` (`fast`|`slow`)
    and excluding any skill names in `exclude_names` (e.g. withholding lore encyclopedia from a rookie seat)."""
    root = Path(skills_dir) if skills_dir is not None else DEFAULT_SKILLS_DIR
    if not root.is_dir():
        return []
    wanted_role = role.strip().lower() if isinstance(role, str) and role.strip() else None
    excluded = {str(n).strip().lower() for n in (exclude_names or ()) if str(n).strip()}

    docs: list[SkillDoc] = []
    for skill_file in sorted(root.glob("*/SKILL.md"), key=lambda p: p.parent.name.lower()):
        try:
            raw = skill_file.read_text(encoding="utf-8")
        except OSError:
            continue
        meta, body = _parse_frontmatter(raw)
        name = str(meta.get("name") or skill_file.parent.name).strip()
        if excluded and (name.lower() in excluded or skill_file.parent.name.lower() in excluded):
            continue
        desc = str(meta.get("description") or "").strip()
        applies_raw = meta.get("applies_to")
        if isinstance(applies_raw, list) and applies_raw:
            applies = tuple(str(x).strip().lower() for x in applies_raw if str(x).strip())
        elif isinstance(applies_raw, str) and applies_raw.strip():
            applies = tuple(
                x.strip().lower() for x in re.split(r"[,\s]+", applies_raw.strip()) if x.strip()
            )
        else:
            applies = ("fast", "slow")
        if wanted_role and wanted_role not in applies:
            continue
        docs.append(
            SkillDoc(
                name=name,
                description=desc,
                applies_to=applies,
                body=body,
                path=skill_file.resolve(),
            )
        )
    return docs


def render_injected_skills(skills: Iterable[SkillDoc], role: str = "slow") -> str:
    """Format loaded skills into a deterministic `<injected_skills>` prompt block."""
    items = list(skills)
    if not items:
        return ""
    out = [f'<injected_skills role="{role}" count="{len(items)}">']
    for sk in items:
        out.append(f'<skill name="{sk.name}" description="{sk.description}">')
        out.append(sk.body)
        out.append("</skill>")
    out.append("</injected_skills>")
    return "\n".join(out)


def skill_names(skills: Iterable[SkillDoc]) -> list[str]:
    return [sk.name for sk in skills]
