"""Standalone pure-player local Navigator for Hades2Together AgentPlayer.

Uses ONLY read-only local observations (hero x/y pose and target coordinates)
to build an online occupancy grid (traversed free cells vs blocked wall cells),
run bounded 8-connected A* pathfinding around discovered obstacles, and combine
blocked-heading taboo + sustained concave-corner escape + local taboo obstacle
repulsion into legal virtual-gamepad movement vectors (moveX, moveY).

Also maintains a recent trajectory buffer and continuous target-progress timer
so the upper Slow Brain (Gemini) can be woken up with a live screenshot +
trajectory coordinates if the hero remains stuck (~6s) despite local avoidance,
and can inject a temporary `navOverride` detour waypoint or heading.
"""

from __future__ import annotations

import heapq
import json
import math
import re
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any


DIRECTION_HEADING_DEG: dict[str, float] = {
    "east": 0.0,
    "e": 0.0,
    "right": 0.0,
    "se": 45.0,
    "southeast": 45.0,
    "south": 90.0,
    "s": 90.0,
    "down": 90.0,
    "sw": 135.0,
    "southwest": 135.0,
    "west": 180.0,
    "w": 180.0,
    "left": 180.0,
    "nw": 225.0,
    "northwest": 225.0,
    "north": 270.0,
    "n": 270.0,
    "up": 270.0,
    "ne": 315.0,
    "northeast": 315.0,
}

_DIAG = 0.7071067811865476
RADAR_DIR_VECS: dict[str, tuple[float, float]] = {
    "N": (0.0, -1.0),
    "NE": (_DIAG, -_DIAG),
    "E": (1.0, 0.0),
    "SE": (_DIAG, _DIAG),
    "S": (0.0, 1.0),
    "SW": (-_DIAG, _DIAG),
    "W": (-1.0, 0.0),
    "NW": (-_DIAG, -_DIAG),
}
RADAR_DIR_RAD: dict[str, float] = {
    k: math.atan2(v[1], v[0]) for k, v in RADAR_DIR_VECS.items()
}


def normalize_vec(dx: float, dy: float) -> tuple[float, float]:
    mag = math.hypot(dx, dy)
    if mag < 1e-6:
        return 0.0, 0.0
    return dx / mag, dy / mag


def wrap_angle_rad(ang: float) -> float:
    """Wrap angle in radians to (-pi, pi]."""
    while ang <= -math.pi:
        ang += 2.0 * math.pi
    while ang > math.pi:
        ang -= 2.0 * math.pi
    return ang


def angle_diff_rad(a: float, b: float) -> float:
    return abs(wrap_angle_rad(a - b))


@dataclass
class LocalNavigator:
    """Online occupancy-grid + A* + sector-taboo + corner-escape navigator."""

    CELL_SIZE: float = 75.0
    FREE_CELL_TTL: float = 45.0
    BLOCKED_CELL_TTL: float = 28.0
    ASTAR_MAX_EXPANSIONS: int = 420
    ASTAR_STATIC_MAX_EXPANSIONS: int = 3200
    ASTAR_MARGIN_CELLS: int = 10

    STALL_WINDOW_SEC: float = 0.60
    ESCAPE_STALL_WINDOW_SEC: float = 0.45
    STALL_MIN_PROJ: float = 20.0
    STALL_MIN_MOVED: float = 32.0
    HEADING_TABOO_TTL: float = 7.5
    HEADING_TABOO_HALF_RAD: float = math.radians(38.0)
    SPOT_TABOO_TTL: float = 10.5
    SPOT_TABOO_RADIUS: float = 200.0
    MAX_TABOO_ENTRIES: int = 14

    TRAIL_SAMPLE_SEC: float = 0.40
    TRAIL_MAX_POINTS: int = 24
    PROGRESS_IMPROVE_PX: float = 55.0
    EXPECTED_RUN_SPEED_PX_S: float = 280.0
    ETA_MOVE_WINDOW_SEC: float = 3.0
    RADAR_TTL: float = 1.5
    RADAR_BLOCKED_CELL_TTL: float = 6.0
    RADAR_SECTOR_HALF_RAD: float = math.radians(34.0)
    FORBIDDEN_DOOR_RADIUS: float = 220.0
    FORBIDDEN_DOOR_MARGIN: float = 95.0

    room_key: str | None = None
    win_start_t: float | None = None
    win_start_x: float = 0.0
    win_start_y: float = 0.0
    cmd_sum_x: float = 0.0
    cmd_sum_y: float = 0.0
    cmd_samples: int = 0
    last_cmd_x: float = 0.0
    last_cmd_y: float = 0.0
    last_cmd_t: float = -10.0

    # Online occupancy grid: cell (gx, gy) -> expire_at
    free_cells: dict[tuple[int, int], float] = field(default_factory=dict)
    blocked_cells: dict[tuple[int, int], float] = field(default_factory=dict)

    # Short-term sector & local coordinate taboo memory
    blocked_headings: list[tuple[float, float, float, float]] = field(default_factory=list)
    taboo_spots: list[tuple[float, float, float]] = field(default_factory=list)

    # Sustained dead-end / concave corner escape state
    escape_until: float = -1.0
    escape_dir: tuple[float, float] | None = None
    escape_origin: tuple[float, float] = (0.0, 0.0)
    escape_level: int = 0
    escape_sign: int = 1
    escape_count: int = 0

    # Recent trajectory and continuous goal-progress stagnation tracker (for ~6s slow-brain nav_stuck wakeup)
    trail: list[tuple[float, float, float]] = field(default_factory=list)
    last_trail_t: float = -10.0
    stuck_target_key: str | None = None
    stuck_best_dist: float | None = None
    stuck_anchor_x: float | None = None
    stuck_anchor_y: float | None = None
    stuck_progress_at: float | None = None
    last_astar_path_len: int = 0
    # Rolling ~3s movement-efficiency samples: (t, x, y, commanded_moving)
    move_samples: list[tuple[float, float, float, bool]] = field(default_factory=list)
    last_eta_move: float = 1.0
    dash_blocked_count: int = 0
    # D107 live 8-direction nearbyClearance radar state
    radar_blocked: set[str] = field(default_factory=set)
    radar_open: set[str] = field(default_factory=set)
    radar_free_dist: dict[str, float] = field(default_factory=dict)
    radar_target_los: bool | None = None
    radar_at: float = -10.0
    # D107b: Viewport non-target transition / AutoActivate door forbidden avoidance zones: (x, y, radius, label)
    forbidden_zones: list[tuple[float, float, float, str]] = field(default_factory=list)
    # D108 MOBA/RTS whole-room static terrain 2D grid (IsLocationBlocked CheckUnits=false, disk-cached per room)
    static_room: str | None = None
    static_walkable: set[tuple[int, int]] = field(default_factory=set)
    static_blocked: set[tuple[int, int]] = field(default_factory=set)
    static_bounds: tuple[int, int, int, int] | None = None
    static_component: set[tuple[int, int]] = field(default_factory=set)
    static_explore_target: tuple[float, float] | None = None
    static_explore_dir: tuple[float, float] | None = None
    static_loaded: bool = False
    static_cache_dir: Path | None = None
    last_string_pulled_dist: float = 0.0

    def _to_cell(self, x: float, y: float) -> tuple[int, int]:
        return int(math.floor(x / self.CELL_SIZE)), int(math.floor(y / self.CELL_SIZE))

    def _cell_center(self, cell: tuple[int, int]) -> tuple[float, float]:
        return (cell[0] + 0.5) * self.CELL_SIZE, (cell[1] + 0.5) * self.CELL_SIZE

    def reset_window(self, hx: float | None = None, hy: float | None = None, now: float | None = None) -> None:
        if hx is not None and hy is not None and now is not None:
            self.win_start_t = now
            self.win_start_x = hx
            self.win_start_y = hy
        else:
            self.win_start_t = None
        self.cmd_sum_x = 0.0
        self.cmd_sum_y = 0.0
        self.cmd_samples = 0

    def reset_progress_timer(self, now: float | None = None) -> None:
        self.stuck_best_dist = None
        self.stuck_anchor_x = None
        self.stuck_anchor_y = None
        self.stuck_progress_at = now

    def reset_room(self, room_key: str) -> None:
        self.room_key = room_key
        self.reset_window()
        self.free_cells.clear()
        self.blocked_cells.clear()
        self.blocked_headings.clear()
        self.taboo_spots.clear()
        self.escape_until = -1.0
        self.escape_dir = None
        self.escape_level = 0
        self.escape_count = 0
        self.trail.clear()
        self.last_trail_t = -10.0
        self.stuck_target_key = None
        self.reset_progress_timer(None)
        self.last_astar_path_len = 0
        self.move_samples.clear()
        self.last_eta_move = 1.0
        self.radar_blocked.clear()
        self.radar_open.clear()
        self.radar_free_dist.clear()
        self.radar_target_los = None
        self.radar_at = -10.0
        self.forbidden_zones.clear()
        self.static_room = None
        self.static_walkable.clear()
        self.static_blocked.clear()
        self.static_bounds = None
        self.static_component.clear()
        self.static_explore_target = None
        self.static_explore_dir = None
        self.static_loaded = False
        self.last_string_pulled_dist = 0.0

    def load_static_grid(
        self,
        grid_path: str | Path | None,
        room_name: str | None,
        cache_dir: str | Path | None = None,
    ) -> bool:
        """D108: Load whole-room static terrain 2D grid (with disk cache reuse per room name, 0ms on hit)."""
        rname = str(room_name or "").strip()
        if not rname:
            return False
        if self.static_loaded and self.static_room == rname and self.static_walkable:
            return True
        if cache_dir is not None:
            self.static_cache_dir = Path(cache_dir)
        safe_room = re.sub(r"[^A-Za-z0-9_-]", "_", rname)
        candidates: list[Path] = []
        if grid_path:
            candidates.append(Path(grid_path))
        if self.static_cache_dir is not None:
            candidates.append(self.static_cache_dir / f"nav-grid-{safe_room}.json")
        src_path: Path | None = None
        for cand in candidates:
            try:
                if cand.is_file() and cand.stat().st_size > 32:
                    src_path = cand
                    break
            except OSError:
                continue
        if src_path is None:
            return False
        try:
            raw_text = src_path.read_text(encoding="utf-8")
            data = json.loads(raw_text)
        except Exception:
            return False
        if not isinstance(data, dict) or not isinstance(data.get("grid"), str):
            return False
        try:
            cell_size = float(data.get("cellSize") or 75.0)
            min_gx = int(data["minGx"])
            min_gy = int(data["minGy"])
        except Exception:
            return False
        walkable: set[tuple[int, int]] = set()
        blocked: set[tuple[int, int]] = set()
        for ry, line in enumerate(data["grid"].splitlines()):
            gy = min_gy + ry
            for rx, ch in enumerate(line):
                gx = min_gx + rx
                if ch == ".":
                    walkable.add((gx, gy))
                elif ch == "#":
                    blocked.add((gx, gy))
        if len(walkable) < 16 or len(blocked) < 8:
            return False
        xs = [c[0] for c in walkable]
        ys = [c[1] for c in walkable]
        self.CELL_SIZE = cell_size
        self.static_room = rname
        self.static_walkable = walkable
        self.static_blocked = blocked
        self.static_bounds = (min(xs), max(xs), min(ys), max(ys))
        self.static_component.clear()
        self.static_explore_target = None
        self.static_explore_dir = None
        self.static_loaded = True
        # Mirror into temp cache_dir (never touching Saved Games) for instant 0ms reuse across seats/runs
        if self.static_cache_dir is not None:
            cache_file = self.static_cache_dir / f"nav-grid-{safe_room}.json"
            if src_path.resolve() != cache_file.resolve() and not cache_file.is_file():
                try:
                    self.static_cache_dir.mkdir(parents=True, exist_ok=True)
                    tmp_c = cache_file.with_suffix(".json.tmp")
                    tmp_c.write_text(raw_text, encoding="utf-8")
                    tmp_c.replace(cache_file)
                except Exception:
                    pass
        return True

    def _snap_to_walkable(
        self,
        cell: tuple[int, int],
        max_ring: int = 5,
        *,
        reachable: set[tuple[int, int]] | None = None,
        prefer_unblocked: bool = False,
        target_xy: tuple[float, float] | None = None,
    ) -> tuple[int, int]:
        """Snap a doorway/spawn-lip/wall-edge cell to the nearest walkable cell in the static 2D terrain grid."""
        if not self.static_loaded:
            return cell
        valid_set = reachable if reachable else self.static_walkable
        if not valid_set:
            return cell

        def _is_valid(cand: tuple[int, int]) -> bool:
            if cand not in valid_set:
                return False
            if prefer_unblocked and cand in self.blocked_cells:
                return False
            return True

        if _is_valid(cell):
            return cell

        cx, cy = cell
        tx_w = target_xy[0] if target_xy is not None else (cx + 0.5) * self.CELL_SIZE
        ty_w = target_xy[1] if target_xy is not None else (cy + 0.5) * self.CELL_SIZE
        best: tuple[int, int] | None = None
        best_d2 = 1e18
        for r in range(1, max_ring + 1):
            for ox in range(-r, r + 1):
                for oy in range(-r, r + 1):
                    if max(abs(ox), abs(oy)) != r:
                        continue
                    cand = (cx + ox, cy + oy)
                    if _is_valid(cand):
                        wx, wy = self._cell_center(cand)
                        d2 = (wx - tx_w) ** 2 + (wy - ty_w) ** 2
                        if d2 < best_d2:
                            best_d2 = d2
                            best = cand
            if best is not None:
                return best

        for cand in valid_set:
            if prefer_unblocked and cand in self.blocked_cells:
                continue
            wx, wy = self._cell_center(cand)
            d2 = (wx - tx_w) ** 2 + (wy - ty_w) ** 2
            if d2 < best_d2:
                best_d2 = d2
                best = cand
        if best is not None:
            return best
        if prefer_unblocked:
            return self._snap_to_walkable(
                cell,
                max_ring=max_ring,
                reachable=reachable,
                prefer_unblocked=False,
                target_xy=target_xy,
            )
        return cell

    def _is_cell_static_blocked(self, c: tuple[int, int]) -> bool:
        if not self.static_loaded:
            return False
        return (c in self.static_blocked) or (c not in self.static_walkable)

    def _line_clear(
        self,
        x0: float,
        y0: float,
        x1: float,
        y1: float,
        start_forb_d: list[float],
    ) -> bool:
        """Return True if straight segment (x0,y0)->(x1,y1) stays clear of static walls, blocked cells & forbidden disks."""
        dx = x1 - x0
        dy = y1 - y0
        dist = math.hypot(dx, dy)
        if dist < 1e-3:
            return True
        step_px = max(24.0, self.CELL_SIZE * 0.42)
        steps = max(2, int(math.ceil(dist / step_px)))
        start_cell = self._to_cell(x0, y0)
        end_cell = self._to_cell(x1, y1)
        for i in range(1, steps + 1):
            t = i / steps
            px = x0 + dx * t
            py = y0 + dy * t
            c = self._to_cell(px, py)
            if c != start_cell and c != end_cell:
                if self.static_loaded and self._is_cell_static_blocked(c):
                    return False
                if c in self.blocked_cells:
                    return False
                # Keep subtle half-cell wall clearance during long straight pulls so we don't clip lamp posts
                if self.static_loaded and i < steps:
                    for ox, oy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                        nc = (c[0] + ox, c[1] + oy)
                        if nc in self.static_blocked:
                            ncx, ncy = self._cell_center(nc)
                            if math.hypot(px - ncx, py - ncy) < self.CELL_SIZE * 0.72:
                                return False
            for idx, (zx, zy, rad, _) in enumerate(self.forbidden_zones):
                d = math.hypot(px - zx, py - zy)
                if d < rad + 18.0:
                    if not (start_forb_d[idx] < rad and d > start_forb_d[idx] + 20.0):
                        return False
            for sx, sy, _ in self.taboo_spots:
                if math.hypot(px - sx, py - sy) < self.SPOT_TABOO_RADIUS * 0.72:
                    return False
        return True

    def _string_pull_waypoint(
        self,
        hx: float,
        hy: float,
        path: list[tuple[int, int]],
        start_forb_d: list[float],
        use_static: bool = True,
    ) -> tuple[float, float]:
        """RTS string-pulling: pick the farthest waypoint along A* path with clear straight-line LOS (static terrain mode)."""
        if use_static and self.static_loaded:
            max_idx = min(len(path) - 1, 18)
            for idx in range(max_idx, 0, -1):
                wx, wy = self._cell_center(path[idx])
                if self._line_clear(hx, hy, wx, wy, start_forb_d):
                    self.last_string_pulled_dist = round(math.hypot(wx - hx, wy - hy), 1)
                    return wx, wy
        look_idx = min(len(path) - 1, 2)
        wx, wy = self._cell_center(path[look_idx])
        self.last_string_pulled_dist = round(math.hypot(wx - hx, wy - hy), 1)
        return wx, wy

    def _hero_in_static_bounds(self, hx: float, hy: float) -> bool:
        if not self.static_loaded or self.static_bounds is None:
            return False
        gx, gy = self._to_cell(hx, hy)
        min_x, max_x, min_y, max_y = self.static_bounds
        return (min_x - 4) <= gx <= (max_x + 4) and (min_y - 4) <= gy <= (max_y + 4)

    def _get_static_component(self, start_cell: tuple[int, int]) -> set[tuple[int, int]]:
        """Return the BFS-reachable connected component in static_walkable containing start_cell (O(1) cached)."""
        seed = self._snap_to_walkable(start_cell, max_ring=4)
        if seed in self.static_component:
            return self.static_component
        if seed not in self.static_walkable:
            return self.static_walkable
        comp: set[tuple[int, int]] = {seed}
        q: deque[tuple[int, int]] = deque([seed])
        walk = self.static_walkable
        while q:
            cx, cy = q.popleft()
            for ox, oy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                nb = (cx + ox, cy + oy)
                if nb in walk and nb not in comp:
                    comp.add(nb)
                    q.append(nb)
        self.static_component = comp
        return comp

    def _pick_static_explore_target(
        self,
        hx: float,
        hy: float,
        nx: float,
        ny: float,
    ) -> tuple[float, float] | None:
        """Pick a hysteresis-locked, open-walkway goal from the hero's BFS-reachable static connected component."""
        if not self._hero_in_static_bounds(hx, hy) or not self.static_walkable:
            return None
        # Target hysteresis lock: keep the locked far-corridor target while still >300px away and direction unchanged
        if self.static_explore_target is not None and self.static_explore_dir is not None:
            tx, ty = self.static_explore_target
            dir_dot = nx * self.static_explore_dir[0] + ny * self.static_explore_dir[1]
            tdist = math.hypot(tx - hx, ty - hy)
            tcell = self._to_cell(tx, ty)
            in_forb_locked = any(
                math.hypot(tx - zx, ty - zy) < rad + self.FORBIDDEN_DOOR_MARGIN
                for zx, zy, rad, _ in self.forbidden_zones
            )
            if dir_dot >= 0.85 and tdist >= 300.0 and tcell not in self.blocked_cells and not in_forb_locked:
                return self.static_explore_target

        comp = self._get_static_component(self._to_cell(hx, hy))
        best_pt: tuple[float, float] | None = None
        best_score = -1e18
        for c in comp:
            if c in self.blocked_cells:
                continue
            cx, cy = self._cell_center(c)
            dx = cx - hx
            dy = cy - hy
            d = math.hypot(dx, dy)
            if d < 250.0 or d > 4500.0:
                continue
            dot = (dx * nx + dy * ny) / d
            if dot < 0.50:
                continue
            in_forb = False
            for zx, zy, rad, _ in self.forbidden_zones:
                if math.hypot(cx - zx, cy - zy) < rad + self.FORBIDDEN_DOOR_MARGIN:
                    in_forb = True
                    break
            if in_forb:
                continue
            # Score open-space clearance to avoid dead-end tents/alcoves:
            # 8-neighbor count in comp + cardinal wall adjacency penalty.
            open_nb = 0
            card_walls = 0
            for ox in (-1, 0, 1):
                for oy in (-1, 0, 1):
                    if ox == 0 and oy == 0:
                        continue
                    nb = (c[0] + ox, c[1] + oy)
                    if nb in comp and nb not in self.blocked_cells:
                        open_nb += 1
                    elif abs(ox) + abs(oy) == 1:
                        card_walls += 1
            if card_walls >= 3 or open_nb <= 3:
                open_mult = 0.30  # dead-end pocket / tent corner
            elif card_walls == 2 or open_nb <= 5:
                open_mult = 0.68  # tight corner
            elif card_walls == 1:
                open_mult = 0.90  # corridor edge
            else:
                open_mult = 1.15  # wide open stone walkway centerline
            score = d * (dot ** 1.6) * open_mult
            if score > best_score:
                best_score = score
                best_pt = (cx, cy)
        if best_pt is not None:
            self.static_explore_target = best_pt
            self.static_explore_dir = (nx, ny)
        return best_pt

    def set_forbidden_zones(self, zones: list[tuple[float, float, float, str]] | None) -> None:
        """D107b: Refresh active viewport forbidden avoidance disks (e.g., non-target return/AutoActivate doors)."""
        if not zones:
            self.forbidden_zones.clear()
            return
        cleaned: list[tuple[float, float, float, str]] = []
        for z in zones:
            if len(z) >= 3 and isinstance(z[0], (int, float)) and isinstance(z[1], (int, float)):
                rad = max(80.0, float(z[2]))
                lbl = str(z[3]) if len(z) >= 4 else "forbidden"
                cleaned.append((float(z[0]), float(z[1]), rad, lbl))
        self.forbidden_zones = cleaned

    def needs_unstuck(self, now: float) -> bool:
        """D107b: Return True only when local A* navigation is genuinely stalled and needs FastBrain unstuck rescue."""
        if self.escape_dir is not None and now < self.escape_until:
            return True
        if self.stuck_seconds(now) >= 1.8:
            return True
        eff = self.movement_efficiency(now)
        if eff["expectedDisplacementPx"] >= 120.0 and eff["etaMove"] < 0.42:
            return True
        return False

    def _heading_forbidden_penalty(self, ang: float, hx: float, hy: float) -> float:
        """D107b: Strong penalty for moving into or closer to any non-target transition / AutoActivate door."""
        if not self.forbidden_zones:
            return 0.0
        ux, uy = math.cos(ang), math.sin(ang)
        pen = 0.0
        for zx, zy, rad, _ in self.forbidden_zones:
            cur_d = math.hypot(hx - zx, hy - zy)
            if cur_d < rad + self.FORBIDDEN_DOOR_MARGIN + 220.0:
                if cur_d <= rad + 20.0:
                    # Hero is inside or right on the boundary (e.g. Hub_PreRun spawn beside 421119):
                    # strongly reward stepping strictly away, forbid stepping toward it.
                    if cur_d > 1e-3:
                        out_x, out_y = (hx - zx) / cur_d, (hy - zy) / cur_d
                        dot_out = ux * out_x + uy * out_y
                        if dot_out < 0.15:
                            pen += 45.0 * (0.35 - dot_out)
                        else:
                            pen -= 4.0 * dot_out
                for probe_d, w in ((95.0, 1.0), (175.0, 0.75)):
                    px = hx + ux * probe_d
                    py = hy + uy * probe_d
                    pd = math.hypot(px - zx, py - zy)
                    if pd < rad:
                        # Only allow if hero is already inside and strictly increasing distance out of the disk
                        if not (cur_d < rad and pd > cur_d + 25.0):
                            pen += 36.0 * w * (1.0 + (rad - pd) / max(1.0, rad))
                    elif pd < rad + self.FORBIDDEN_DOOR_MARGIN and pd < cur_d:
                        pen += 14.0 * w * ((rad + self.FORBIDDEN_DOOR_MARGIN - pd) / max(1.0, self.FORBIDDEN_DOOR_MARGIN))
        return pen

    def ingest_radar(
        self,
        hx: float | None,
        hy: float | None,
        nearby_clearance: dict[str, Any] | None,
        now: float,
    ) -> None:
        """D107: Consume 8-direction nearbyClearance radar and update live occupancy grid."""
        if not isinstance(nearby_clearance, dict):
            return
        if not isinstance(hx, (int, float)) or not isinstance(hy, (int, float)):
            return
        hx_f, hy_f = float(hx), float(hy)
        hero_cell = self._to_cell(hx_f, hy_f)
        blk_in = {str(d).upper() for d in (nearby_clearance.get("blocked") or []) if str(d).upper() in RADAR_DIR_VECS}
        opn_in = {str(d).upper() for d in (nearby_clearance.get("open") or []) if str(d).upper() in RADAR_DIR_VECS}
        fdist_raw = nearby_clearance.get("freeDistPx") if isinstance(nearby_clearance.get("freeDistPx"), dict) else {}
        fdist: dict[str, float] = {}
        for k, v in fdist_raw.items():
            ku = str(k).upper()
            if ku in RADAR_DIR_VECS and isinstance(v, (int, float)):
                fdist[ku] = float(v)
                if float(v) < 220.0:
                    blk_in.add(ku)
                elif ku not in blk_in:
                    opn_in.add(ku)
        self.radar_blocked = blk_in
        self.radar_open = opn_in - blk_in
        self.radar_free_dist = fdist
        los = nearby_clearance.get("targetProjectileLos")
        self.radar_target_los = los if isinstance(los, bool) else None
        self.radar_at = now

        exp_blk = now + self.RADAR_BLOCKED_CELL_TTL
        exp_free = now + self.FREE_CELL_TTL
        for d in self.radar_blocked:
            ux, uy = RADAR_DIR_VECS[d]
            fd = fdist.get(d, 0.0)
            if fd >= 95.0:
                fcell = self._to_cell(hx_f + ux * 95.0, hy_f + uy * 95.0)
                self.free_cells[fcell] = exp_free
            probe_ds = (95.0, 155.0) if fd < 60.0 else (185.0,)
            for probe_d in probe_ds:
                cell = self._to_cell(hx_f + ux * probe_d, hy_f + uy * probe_d)
                if cell != hero_cell:
                    self.blocked_cells[cell] = max(self.blocked_cells.get(cell, 0.0), exp_blk)
        for d in self.radar_open:
            ux, uy = RADAR_DIR_VECS[d]
            fd = fdist.get(d, 220.0)
            open_probes = (100.0, 200.0, 300.0) if fd >= 320.0 else (100.0, 190.0)
            for op_d in open_probes:
                cell = self._to_cell(hx_f + ux * op_d, hy_f + uy * op_d)
                self.free_cells[cell] = exp_free
                if cell in self.blocked_cells and self.blocked_cells[cell] <= exp_blk + 0.1:
                    self.blocked_cells.pop(cell, None)
            if 200.0 <= fd < 320.0:
                bcell = self._to_cell(hx_f + ux * 310.0, hy_f + uy * 310.0)
                if bcell != hero_cell:
                    self.blocked_cells[bcell] = max(self.blocked_cells.get(bcell, 0.0), exp_blk)

    def _heading_radar_penalty(self, ang: float, now: float) -> float:
        """Penalty for steering/dashing into radar-blocked directions; slight bonus for open directions."""
        if (now - self.radar_at) > self.RADAR_TTL or (not self.radar_blocked and not self.radar_open):
            return 0.0
        pen = 0.0
        for d, r_ang in RADAR_DIR_RAD.items():
            diff = angle_diff_rad(ang, r_ang)
            if diff <= self.RADAR_SECTOR_HALF_RAD:
                w = 1.0 - 0.35 * (diff / self.RADAR_SECTOR_HALF_RAD)
                if d in self.radar_blocked:
                    fd = self.radar_free_dist.get(d, 0.0)
                    pen += (26.0 if fd < 60.0 else 12.0) * w
                elif d in self.radar_open:
                    pen -= 1.2 * w
        return pen

    def best_open_strafe_dir(
        self,
        target_dx: float,
        target_dy: float,
        now: float,
        strafe_sign: int = 1,
    ) -> tuple[float, float] | None:
        """Pick an open radar direction perpendicular to target vector (to clear stump/pillar projectile LOS)."""
        if (now - self.radar_at) > self.RADAR_TTL or not self.radar_open:
            return None
        nx, ny = normalize_vec(target_dx, target_dy)
        if abs(nx) < 1e-6 and abs(ny) < 1e-6:
            return None
        pref_x, pref_y = (-ny * strafe_sign, nx * strafe_sign)
        best_d: str | None = None
        best_score = -1e9
        for d in self.radar_open:
            ux, uy = RADAR_DIR_VECS[d]
            perp_align = ux * pref_x + uy * pref_y
            fwd_align = ux * nx + uy * ny
            score = perp_align * 1.4 + (0.25 * fwd_align if fwd_align >= -0.2 else -0.5)
            if score > best_score:
                best_score = score
                best_d = d
        return RADAR_DIR_VECS[best_d] if best_d else None

    def sync_room(self, room_key: str) -> None:
        if room_key != self.room_key:
            self.reset_room(room_key)

    def _prune(self, now: float) -> None:
        self.blocked_headings = [(a, bx, by, exp) for a, bx, by, exp in self.blocked_headings if exp > now]
        self.taboo_spots = [(sx, sy, exp) for sx, sy, exp in self.taboo_spots if exp > now]
        if self.blocked_cells:
            self.blocked_cells = {c: exp for c, exp in self.blocked_cells.items() if exp > now}
        if self.free_cells and len(self.free_cells) > 512:
            self.free_cells = {c: exp for c, exp in self.free_cells.items() if exp > now}

    def observe_pose(
        self,
        hx: float | None,
        hy: float | None,
        now: float,
        *,
        target_key: str | None = None,
        target_dist: float | None = None,
        actively_navigating: bool = False,
    ) -> None:
        """Record traversed free cell, append trajectory ring buffer, and update stagnation timer."""
        if not isinstance(hx, (int, float)) or not isinstance(hy, (int, float)):
            return
        hx_f, hy_f = float(hx), float(hy)
        cell = self._to_cell(hx_f, hy_f)
        self.free_cells[cell] = now + self.FREE_CELL_TTL
        # If the hero actually entered a cell previously thought blocked, clear it
        self.blocked_cells.pop(cell, None)

        if (now - self.last_trail_t) >= self.TRAIL_SAMPLE_SEC or not self.trail:
            self.trail.append((round(now, 2), round(hx_f, 1), round(hy_f, 1)))
            if len(self.trail) > self.TRAIL_MAX_POINTS:
                self.trail = self.trail[-self.TRAIL_MAX_POINTS :]
            self.last_trail_t = now

        self.move_samples.append((now, hx_f, hy_f, bool(actively_navigating)))
        cutoff = now - self.ETA_MOVE_WINDOW_SEC - 0.5
        if len(self.move_samples) > 48:
            self.move_samples = [s for s in self.move_samples if s[0] >= cutoff]

        if not actively_navigating:
            self.reset_progress_timer(now)
            return

        if target_key != self.stuck_target_key:
            self.stuck_target_key = target_key
            self.stuck_best_dist = target_dist
            self.stuck_anchor_x = hx_f
            self.stuck_anchor_y = hy_f
            self.stuck_progress_at = now
            return

        if self.stuck_progress_at is None:
            self.stuck_progress_at = now
            self.stuck_best_dist = target_dist
            self.stuck_anchor_x = hx_f
            self.stuck_anchor_y = hy_f
            return

        made_progress = False
        if target_dist is not None:
            if self.stuck_best_dist is None or target_dist < self.stuck_best_dist - self.PROGRESS_IMPROVE_PX:
                self.stuck_best_dist = target_dist
                made_progress = True
        elif self.stuck_anchor_x is not None and self.stuck_anchor_y is not None:
            if math.hypot(hx_f - self.stuck_anchor_x, hy_f - self.stuck_anchor_y) >= 85.0:
                made_progress = True

        if made_progress:
            self.stuck_progress_at = now
            self.stuck_anchor_x = hx_f
            self.stuck_anchor_y = hy_f

    def movement_efficiency(self, now: float, window_sec: float | None = None) -> dict[str, float]:
        """Compute objective movement efficiency eta_move = net_disp / expected_disp over recent window."""
        win = float(window_sec if window_sec is not None else self.ETA_MOVE_WINDOW_SEC)
        recent = [s for s in self.move_samples if (now - s[0]) <= win and s[3]]
        if len(recent) < 2:
            return {"netDisplacementPx": 0.0, "expectedDisplacementPx": 0.0, "etaMove": 1.0, "windowSec": 0.0}
        t0, x0, y0, _ = recent[0]
        t1, x1, y1, _ = recent[-1]
        dt = max(0.0, t1 - t0)
        net_disp = math.hypot(x1 - x0, y1 - y0)
        if dt < 0.35:
            return {
                "netDisplacementPx": round(net_disp, 1),
                "expectedDisplacementPx": round(dt * self.EXPECTED_RUN_SPEED_PX_S, 1),
                "etaMove": 1.0,
                "windowSec": round(dt, 2),
            }
        expected = max(1.0, dt * self.EXPECTED_RUN_SPEED_PX_S)
        eta = max(0.0, min(1.0, net_disp / expected))
        self.last_eta_move = eta
        return {
            "netDisplacementPx": round(net_disp, 1),
            "expectedDisplacementPx": round(expected, 1),
            "etaMove": round(eta, 3),
            "windowSec": round(dt, 2),
        }

    def is_heading_blocked(self, dx: float, dy: float, hx: float | None, hy: float | None, now: float) -> bool:
        """Return True if moving/dashing along (dx, dy) points into a known blocked sector or blocked grid cell."""
        if not isinstance(hx, (int, float)) or not isinstance(hy, (int, float)):
            return False
        nx, ny = normalize_vec(dx, dy)
        if abs(nx) < 1e-6 and abs(ny) < 1e-6:
            return False
        self._prune(now)
        hx_f, hy_f = float(hx), float(hy)
        ang = math.atan2(ny, nx)
        # D107: Strictly forbid dashing into any radar-blocked direction or non-target door forbidden zone
        if self._heading_forbidden_penalty(ang, hx_f, hy_f) >= 8.0:
            return True
        if self._heading_radar_penalty(ang, now) >= 6.0:
            return True
        if self._heading_taboo_penalty(ang, hx_f, hy_f, now) >= 4.0:
            return True
        for probe_d in (self.CELL_SIZE * 0.72, self.CELL_SIZE * 1.30):
            cell = self._to_cell(hx_f + nx * probe_d, hy_f + ny * probe_d)
            if cell in self.blocked_cells:
                return True
        return False

    def filter_dash(
        self,
        hx: float | None,
        hy: float | None,
        dx: float,
        dy: float,
        tokens: tuple[str, ...] | list[str] | str | None,
        now: float,
    ) -> tuple[str, ...]:
        """Strip semantic 'dash' token if the commanded heading points into a blocked wall/stump sector."""
        if tokens is None:
            norm: tuple[str, ...] = ()
        elif isinstance(tokens, str):
            norm = tuple(t.strip() for t in tokens.split(",") if t.strip() and t.strip() != "none")
        else:
            norm = tuple(str(t).strip() for t in tokens if str(t).strip() and str(t).strip() != "none")
        if "dash" not in norm:
            return norm
        if self.is_heading_blocked(dx, dy, hx, hy, now):
            self.dash_blocked_count += 1
            return tuple(t for t in norm if t != "dash")
        return norm

    def stuck_seconds(self, now: float) -> float:
        if self.stuck_progress_at is None:
            return 0.0
        return max(0.0, now - self.stuck_progress_at)

    def telemetry(
        self,
        now: float,
        hx: float | None,
        hy: float | None,
        target_x: float | None = None,
        target_y: float | None = None,
        target_label: str = "goal",
    ) -> dict[str, Any]:
        """Objective navigation & efficiency telemetry for Fast Brain self-diagnosis."""
        self._prune(now)
        eff = self.movement_efficiency(now)
        return {
            "stuckForSec": round(self.stuck_seconds(now), 2),
            "netDisplacementPx": eff["netDisplacementPx"],
            "expectedDisplacementPx": eff["expectedDisplacementPx"],
            "etaMove": eff["etaMove"],
            "targetLabel": target_label,
            "heroPos": [round(float(hx), 1), round(float(hy), 1)] if isinstance(hx, (int, float)) and isinstance(hy, (int, float)) else None,
            "targetPos": [round(float(target_x), 1), round(float(target_y), 1)] if isinstance(target_x, (int, float)) and isinstance(target_y, (int, float)) else None,
            "blockedCellsCount": len(self.blocked_cells),
            "forbiddenZonesCount": len(self.forbidden_zones),
            "staticGridLoaded": self.static_loaded,
            "staticWalkableCount": len(self.static_walkable),
            "astarPathLen": self.last_astar_path_len,
            "escapeAttempts": self.escape_count,
            "dashBlockedCount": self.dash_blocked_count,
            "radarOpen": sorted(self.radar_open) if (now - self.radar_at) <= self.RADAR_TTL else [],
            "radarBlocked": sorted(self.radar_blocked) if (now - self.radar_at) <= self.RADAR_TTL else [],
            "targetProjectileLos": self.radar_target_los if (now - self.radar_at) <= self.RADAR_TTL else None,
            "blockedHeadingsDeg": [round(math.degrees(a) % 360.0, 1) for a, _, _, _ in self.blocked_headings[-6:]],
            "tabooSpots": [[round(sx, 1), round(sy, 1)] for sx, sy, _ in self.taboo_spots[-6:]],
            "recentTrail": [[x, y] for _, x, y in self.trail[-8:]],
        }

    def stuck_report(
        self,
        now: float,
        hx: float | None,
        hy: float | None,
        target_x: float | None = None,
        target_y: float | None = None,
        target_label: str = "goal",
    ) -> dict[str, Any]:
        """Alias for telemetry() preserving backward compatibility."""
        return self.telemetry(now, hx, hy, target_x=target_x, target_y=target_y, target_label=target_label)

    def _mark_blocked_ahead(self, hx: float, hy: float, ux: float, uy: float, now: float) -> None:
        """Mark the grid cell(s) directly ahead of a stalled hero as blocked obstacles."""
        hero_cell = self._to_cell(hx, hy)
        exp = now + self.BLOCKED_CELL_TTL
        for probe_d in (self.CELL_SIZE * 0.72, self.CELL_SIZE * 1.35):
            bx = hx + ux * probe_d
            by = hy + uy * probe_d
            cell = self._to_cell(bx, by)
            if cell != hero_cell:
                self.blocked_cells[cell] = exp

    def _add_blocked_heading(self, ang: float, hx: float, hy: float, now: float) -> None:
        ang = wrap_angle_rad(ang)
        exp = now + self.HEADING_TABOO_TTL
        for idx, (old_a, old_x, old_y, _) in enumerate(self.blocked_headings):
            if angle_diff_rad(old_a, ang) < math.radians(22.0) and math.hypot(hx - old_x, hy - old_y) < 160.0:
                self.blocked_headings[idx] = (ang, hx, hy, exp)
                return
        self.blocked_headings.append((ang, hx, hy, exp))
        if len(self.blocked_headings) > self.MAX_TABOO_ENTRIES:
            self.blocked_headings = self.blocked_headings[-self.MAX_TABOO_ENTRIES :]

    def _add_taboo_spot(self, hx: float, hy: float, now: float) -> None:
        exp = now + self.SPOT_TABOO_TTL
        for idx, (sx, sy, _) in enumerate(self.taboo_spots):
            if math.hypot(hx - sx, hy - sy) < 85.0:
                self.taboo_spots[idx] = ((sx + hx) * 0.5, (sy + hy) * 0.5, exp)
                return
        self.taboo_spots.append((hx, hy, exp))
        if len(self.taboo_spots) > self.MAX_TABOO_ENTRIES:
            self.taboo_spots = self.taboo_spots[-self.MAX_TABOO_ENTRIES :]

    def _heading_taboo_penalty(self, ang: float, hx: float, hy: float, now: float) -> float:
        pen = 0.0
        for b_ang, bx, by, exp in self.blocked_headings:
            decay = max(0.25, min(1.0, (exp - now) / self.HEADING_TABOO_TTL))
            dist = math.hypot(hx - bx, hy - by)
            if dist <= 240.0:
                spatial = 1.0
            elif dist >= 460.0:
                spatial = 0.12
            else:
                spatial = 1.0 - 0.88 * ((dist - 240.0) / 220.0)
            weight = decay * spatial
            diff = angle_diff_rad(ang, b_ang)
            if diff <= self.HEADING_TABOO_HALF_RAD:
                pen += 12.0 * weight * (1.0 - 0.35 * (diff / self.HEADING_TABOO_HALF_RAD))
            elif diff <= self.HEADING_TABOO_HALF_RAD * 1.55:
                pen += 2.5 * weight * (1.0 - (diff - self.HEADING_TABOO_HALF_RAD) / (self.HEADING_TABOO_HALF_RAD * 0.55))
        return pen

    def _spot_probe_penalty(self, hx: float, hy: float, ang: float, now: float, probe_dist: float = 140.0) -> float:
        px = hx + math.cos(ang) * probe_dist
        py = hy + math.sin(ang) * probe_dist
        pen = 0.0
        for sx, sy, exp in self.taboo_spots:
            d = math.hypot(px - sx, py - sy)
            if d < self.SPOT_TABOO_RADIUS:
                decay = max(0.25, min(1.0, (exp - now) / self.SPOT_TABOO_TTL))
                pen += 4.5 * decay * ((self.SPOT_TABOO_RADIUS - d) / self.SPOT_TABOO_RADIUS)
        # Also penalize heading straight into a known blocked occupancy cell
        probe_cell = self._to_cell(hx + math.cos(ang) * self.CELL_SIZE, hy + math.sin(ang) * self.CELL_SIZE)
        if probe_cell in self.blocked_cells:
            pen += 8.0
        return pen

    def _astar_lookahead(
        self,
        hx: float,
        hy: float,
        gx: float,
        gy: float,
        now: float,
    ) -> tuple[float, float] | None:
        """Bounded 8-connected A* over static 2D terrain grid + online occupancy grid, with RTS string-pulling."""
        static_loaded = self._hero_in_static_bounds(hx, hy)
        if not static_loaded and not self.blocked_cells and not self.taboo_spots and not self.forbidden_zones:
            self.last_astar_path_len = 0
            return None

        start = (
            self._snap_to_walkable(self._to_cell(hx, hy), max_ring=3, target_xy=(hx, hy))
            if static_loaded
            else self._to_cell(hx, hy)
        )
        raw_goal = self._to_cell(gx, gy)
        goal_xy = (gx, gy)
        dx_g, dy_g = gx - hx, gy - hy
        dist_g = math.hypot(dx_g, dy_g)
        horizon_limit = 4500.0 if static_loaded else 1500.0
        if dist_g > horizon_limit:
            ux, uy = dx_g / dist_g, dy_g / dist_g
            hx_lim = hx + ux * (horizon_limit * 0.85)
            hy_lim = hy + uy * (horizon_limit * 0.85)
            raw_goal = self._to_cell(hx_lim, hy_lim)
            goal_xy = (hx_lim, hy_lim)
        reachable = self._get_static_component(start) if static_loaded else None
        goal = (
            self._snap_to_walkable(raw_goal, max_ring=8, reachable=reachable, prefer_unblocked=True, target_xy=goal_xy)
            if static_loaded
            else raw_goal
        )
        if start == goal:
            self.last_astar_path_len = 0
            return None

        margin = 16 if static_loaded else self.ASTAR_MARGIN_CELLS
        min_x = min(start[0], goal[0]) - margin
        max_x = max(start[0], goal[0]) + margin
        min_y = min(start[1], goal[1]) - margin
        max_y = max(start[1], goal[1]) + margin

        blocked = self.blocked_cells
        free = self.free_cells
        taboo = self.taboo_spots
        forb = self.forbidden_zones
        static_walk = self.static_walkable
        static_blk = self.static_blocked
        start_forb_d = [math.hypot(hx - zx, hy - zy) for zx, zy, _, _ in forb]

        def is_forbidden_cell(c: tuple[int, int]) -> bool:
            if not forb or c == goal:
                return False
            cx, cy = self._cell_center(c)
            for idx, (zx, zy, rad, _) in enumerate(forb):
                d = math.hypot(cx - zx, cy - zy)
                if d < rad:
                    # Allow stepping strictly outward only if hero spawned inside this forbidden disk
                    if start_forb_d[idx] < rad and d > start_forb_d[idx] + 20.0:
                        continue
                    return True
            return False

        def is_blocked_cell(c: tuple[int, int]) -> bool:
            if c == goal:
                return False
            if static_loaded and (c in static_blk or c not in static_walk):
                return True
            if c in blocked:
                return True
            return is_forbidden_cell(c)

        def cell_extra_cost(c: tuple[int, int]) -> float:
            cost = 0.0 if (static_loaded or c in free) else 0.15
            cx, cy = self._cell_center(c)
            # Soft clearance inflation near walls so hero glides down open walkway centerlines
            for ox, oy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                nb = (c[0] + ox, c[1] + oy)
                if (static_loaded and nb in static_blk) or nb in blocked:
                    cost += 2.8
                    break
            # Strong clearance ring around non-target transition / AutoActivate doors
            for zx, zy, rad, _ in forb:
                d = math.hypot(cx - zx, cy - zy)
                if d < rad + self.FORBIDDEN_DOOR_MARGIN:
                    cost += 22.0 * ((rad + self.FORBIDDEN_DOOR_MARGIN - d) / max(1.0, self.FORBIDDEN_DOOR_MARGIN))
            # Strong repulsion inside active local taboo dead-end zones so A* arcs cleanly around concave pockets
            for sx, sy, exp in taboo:
                d = math.hypot(cx - sx, cy - sy)
                if d < self.SPOT_TABOO_RADIUS:
                    decay = max(0.25, min(1.0, (exp - now) / self.SPOT_TABOO_TTL))
                    cost += 14.0 * decay * ((self.SPOT_TABOO_RADIUS - d) / self.SPOT_TABOO_RADIUS)
            return cost

        def h_octile(a: tuple[int, int], b: tuple[int, int]) -> float:
            dx = abs(a[0] - b[0])
            dy = abs(a[1] - b[1])
            return max(dx, dy) + (1.4142135623730951 - 1.0) * min(dx, dy)

        open_heap: list[tuple[float, float, tuple[int, int]]] = [(h_octile(start, goal), 0.0, start)]
        g_score: dict[tuple[int, int], float] = {start: 0.0}
        came_from: dict[tuple[int, int], tuple[int, int]] = {}
        closed: set[tuple[int, int]] = set()
        best_node = start
        best_h = h_octile(start, goal)

        neighbors = (
            (1, 0, 1.0),
            (-1, 0, 1.0),
            (0, 1, 1.0),
            (0, -1, 1.0),
            (1, 1, 1.4142135623730951),
            (1, -1, 1.4142135623730951),
            (-1, 1, 1.4142135623730951),
            (-1, -1, 1.4142135623730951),
        )

        max_exp = self.ASTAR_STATIC_MAX_EXPANSIONS if static_loaded else self.ASTAR_MAX_EXPANSIONS
        expansions = 0
        reached = False
        while open_heap and expansions < max_exp:
            _, cur_g, cur = heapq.heappop(open_heap)
            if cur in closed:
                continue
            closed.add(cur)
            expansions += 1
            cur_h = h_octile(cur, goal)
            if cur_h < best_h:
                best_h = cur_h
                best_node = cur
            if cur == goal:
                best_node = cur
                reached = True
                break

            cx, cy = cur
            for ox, oy, step_len in neighbors:
                nc = (cx + ox, cy + oy)
                if nc in closed:
                    continue
                if nc[0] < min_x or nc[0] > max_x or nc[1] < min_y or nc[1] > max_y:
                    continue
                if is_blocked_cell(nc):
                    continue
                # Prevent corner-cutting diagonally past any blocked orthogonal cell
                if ox != 0 and oy != 0:
                    if is_blocked_cell((cx + ox, cy)) or is_blocked_cell((cx, cy + oy)):
                        continue
                tentative_g = cur_g + step_len + cell_extra_cost(nc)
                if tentative_g < g_score.get(nc, 1e18):
                    g_score[nc] = tentative_g
                    came_from[nc] = cur
                    heapq.heappush(open_heap, (tentative_g + h_octile(nc, goal), tentative_g, nc))

        if not reached and best_node == start:
            self.last_astar_path_len = 0
            return None

        # Reconstruct path from start -> best_node
        path: list[tuple[int, int]] = []
        node = best_node
        while node in came_from:
            path.append(node)
            node = came_from[node]
        path.reverse()
        self.last_astar_path_len = len(path)
        if not path:
            return None

        # RTS string-pulling: simplify A* cell chain to the farthest directly visible waypoint
        wx, wy = self._string_pull_waypoint(hx, hy, path, start_forb_d, use_static=static_loaded)
        return normalize_vec(wx - hx, wy - hy)

    def _pick_escape_heading(self, base_ang: float, hx: float, hy: float, now: float) -> tuple[float, float, float]:
        """Search +-60, +-105, +-150, 180 deg for the clearest sustained escape heading."""
        sign = self.escape_sign
        candidates_deg = (
            60.0 * sign,
            -60.0 * sign,
            105.0 * sign,
            -105.0 * sign,
            150.0 * sign,
            -150.0 * sign,
            180.0,
        )
        best_ang = wrap_angle_rad(base_ang + math.radians(candidates_deg[0]))
        best_abs_deg = abs(candidates_deg[0])
        best_score = -1e9
        for deg in candidates_deg:
            cand = wrap_angle_rad(base_ang + math.radians(deg))
            taboo_pen = self._heading_taboo_penalty(cand, hx, hy, now)
            radar_pen = self._heading_radar_penalty(cand, now)
            forb_pen = self._heading_forbidden_penalty(cand, hx, hy)
            spot_pen = self._spot_probe_penalty(hx, hy, cand, now, probe_dist=145.0)
            turn_pen = (abs(deg) / 180.0) * 0.65
            score = -taboo_pen - radar_pen - forb_pen - spot_pen - turn_pen
            if score > best_score:
                best_score = score
                best_ang = cand
                best_abs_deg = abs(deg)

        if best_abs_deg <= 70.0:
            dur = 0.80
        elif best_abs_deg <= 115.0:
            dur = 0.95
        elif best_abs_deg <= 160.0:
            dur = 1.10
        else:
            dur = 1.20
        return math.cos(best_ang), math.sin(best_ang), dur

    def _apply_taboo_steering(self, des_x: float, des_y: float, hx: float, hy: float, now: float) -> tuple[float, float]:
        """Steer desired heading smoothly around active local taboo zones and blocked sectors."""
        nx, ny = normalize_vec(des_x, des_y)
        if abs(nx) < 1e-6 and abs(ny) < 1e-6:
            return 0.0, 0.0

        steer_x, steer_y = nx, ny
        for sx, sy, exp in self.taboo_spots:
            dx = hx - sx
            dy = hy - sy
            d = math.hypot(dx, dy)
            reach = self.SPOT_TABOO_RADIUS + 30.0
            if d < reach:
                decay = max(0.25, min(1.0, (exp - now) / self.SPOT_TABOO_TTL))
                w = ((reach - d) / reach) * decay
                if d > 1e-3:
                    rx, ry = dx / d, dy / d
                else:
                    rx, ry = -nx, -ny
                t1x, t1y = -ry, rx
                t2x, t2y = ry, -rx
                dot1 = t1x * nx + t1y * ny
                dot2 = t2x * nx + t2y * ny
                if abs(dot1 - dot2) < 0.08:
                    tx, ty = (t1x, t1y) if self.escape_sign >= 0 else (t2x, t2y)
                elif dot1 > dot2:
                    tx, ty = t1x, t1y
                else:
                    tx, ty = t2x, t2y
                steer_x += rx * (0.95 * w) + tx * (1.25 * w)
                steer_y += ry * (0.95 * w) + ty * (1.25 * w)

        sx, sy = normalize_vec(steer_x, steer_y)
        if abs(sx) < 1e-6 and abs(sy) < 1e-6:
            sx, sy = nx, ny

        cur_ang = math.atan2(sy, sx)
        if (
            self._heading_taboo_penalty(cur_ang, hx, hy, now)
            + self._heading_radar_penalty(cur_ang, now)
            + self._heading_forbidden_penalty(cur_ang, hx, hy)
        ) >= 4.0:
            sign = self.escape_sign
            best_ang = cur_ang
            best_score = -1e9
            for deg in (0.0, 45.0 * sign, -45.0 * sign, 75.0 * sign, -75.0 * sign, 110.0 * sign, -110.0 * sign, 145.0 * sign, -145.0 * sign, 180.0):
                cand = wrap_angle_rad(cur_ang + math.radians(deg))
                align = math.cos(cand) * nx + math.sin(cand) * ny
                score = (
                    align * 2.2
                    - self._heading_taboo_penalty(cand, hx, hy, now)
                    - self._heading_radar_penalty(cand, now)
                    - self._heading_forbidden_penalty(cand, hx, hy)
                    - self._spot_probe_penalty(hx, hy, cand, now)
                )
                if score > best_score:
                    best_score = score
                    best_ang = cand
            return math.cos(best_ang), math.sin(best_ang)
        return sx, sy

    def resolve_nav_override(
        self,
        nav_override: dict[str, Any] | None,
        hx: float | None,
        hy: float | None,
        now: float,
    ) -> tuple[float, float, float | None, float | None] | None:
        """Parse an active slow-brain navOverride into (des_x, des_y, target_x, target_y) if still valid."""
        if not isinstance(nav_override, dict):
            return None
        expires_at = nav_override.get("expiresAt")
        if isinstance(expires_at, (int, float)) and now >= float(expires_at):
            return None
        wp = nav_override.get("detourWaypoint")
        if (
            isinstance(wp, (list, tuple))
            and len(wp) >= 2
            and isinstance(wp[0], (int, float))
            and isinstance(wp[1], (int, float))
            and isinstance(hx, (int, float))
            and isinstance(hy, (int, float))
        ):
            wx, wy = float(wp[0]), float(wp[1])
            if math.hypot(wx - float(hx), wy - float(hy)) <= 125.0:
                return None  # Reached detour waypoint
            dx, dy = normalize_vec(wx - float(hx), wy - float(hy))
            return dx, dy, wx, wy

        deg = nav_override.get("detourHeadingDeg")
        if isinstance(deg, (int, float)):
            rad = math.radians(float(deg))
            return math.cos(rad), math.sin(rad), None, None

        direction = str(nav_override.get("detourDirection") or "").strip().lower()
        if direction in DIRECTION_HEADING_DEG:
            rad = math.radians(DIRECTION_HEADING_DEG[direction])
            return math.cos(rad), math.sin(rad), None, None
        return None

    def steer(
        self,
        hx: float | None,
        hy: float | None,
        des_x: float,
        des_y: float,
        now: float,
        *,
        target_x: float | None = None,
        target_y: float | None = None,
        nav_override: dict[str, Any] | None = None,
        allow_escape: bool = True,
    ) -> tuple[float, float, bool, bool]:
        """Update online occupancy grid + stall detection and return (moveX, moveY, escaping, escape_just_started)."""
        nx, ny = normalize_vec(des_x, des_y)
        if not isinstance(hx, (int, float)) or not isinstance(hy, (int, float)):
            self.reset_window()
            return nx, ny, False, False

        hx_f, hy_f = float(hx), float(hy)
        self._prune(now)
        self.free_cells[self._to_cell(hx_f, hy_f)] = now + self.FREE_CELL_TTL
        self.blocked_cells.pop(self._to_cell(hx_f, hy_f), None)

        # Apply active slow-brain navOverride (if present and not yet reached/expired)
        ov = self.resolve_nav_override(nav_override, hx_f, hy_f, now)
        if ov is not None:
            nx, ny, ov_tx, ov_ty = ov
            if ov_tx is not None and ov_ty is not None:
                target_x, target_y = ov_tx, ov_ty

        if abs(nx) < 1e-6 and abs(ny) < 1e-6:
            self.reset_window()
            return 0.0, 0.0, False, False

        if self.win_start_t is None or (now - self.last_cmd_t) > 1.5:
            self.reset_window(hx_f, hy_f, now)

        in_escape = allow_escape and self.escape_dir is not None and now < (self.escape_until - 1e-6)

        if self.escape_dir is not None and now >= (self.escape_until - 1e-6):
            pulled_clear = math.hypot(hx_f - self.escape_origin[0], hy_f - self.escape_origin[1]) >= 65.0
            self.escape_dir = None
            self.escape_until = -1.0
            if pulled_clear:
                self.escape_level = 0
            self.reset_window(hx_f, hy_f, now)
            in_escape = False

        dt = now - (self.win_start_t if self.win_start_t is not None else now)
        disp_x = hx_f - self.win_start_x
        disp_y = hy_f - self.win_start_y
        moved = math.hypot(disp_x, disp_y)

        if self.cmd_samples > 0:
            ux, uy = normalize_vec(self.cmd_sum_x, self.cmd_sum_y)
        elif abs(self.last_cmd_x) > 1e-6 or abs(self.last_cmd_y) > 1e-6:
            ux, uy = normalize_vec(self.last_cmd_x, self.last_cmd_y)
        else:
            ux, uy = nx, ny

        proj = disp_x * ux + disp_y * uy
        win_limit = self.ESCAPE_STALL_WINDOW_SEC if in_escape else self.STALL_WINDOW_SEC
        min_proj = 16.0 if in_escape else self.STALL_MIN_PROJ
        min_moved = 26.0 if in_escape else self.STALL_MIN_MOVED

        escape_just_started = False
        if dt >= (win_limit - 1e-6) and (self.cmd_samples > 0 or dt >= (win_limit - 1e-6)):
            if proj < min_proj and moved < min_moved:
                blocked_ang = math.atan2(uy, ux)
                self._mark_blocked_ahead(hx_f, hy_f, ux, uy, now)
                self._add_blocked_heading(blocked_ang, hx_f, hy_f, now)
                self._add_taboo_spot(hx_f, hy_f, now)
                # D108: When the whole-room static terrain grid is loaded, prefer immediate A*
                # local rerouting around the newly marked temporary blocked cell instead of
                # blind reverse (-105°/180°) circling escape!
                rerouted_by_astar = False
                if self._hero_in_static_bounds(hx_f, hy_f):
                    self.static_explore_target = None
                    if isinstance(target_x, (int, float)) and isinstance(target_y, (int, float)):
                        rerouted_by_astar = self._astar_lookahead(hx_f, hy_f, float(target_x), float(target_y), now) is not None
                    else:
                        exp_reroute = self._pick_static_explore_target(hx_f, hy_f, nx, ny)
                        if exp_reroute is not None:
                            rerouted_by_astar = self._astar_lookahead(hx_f, hy_f, exp_reroute[0], exp_reroute[1], now) is not None
                if allow_escape and not rerouted_by_astar:
                    self.escape_count += 1
                    self.escape_level += 1
                    if self.escape_level % 2 == 0:
                        self.escape_sign = -self.escape_sign
                    goal_ang = math.atan2(ny, nx)
                    ex, ey, dur = self._pick_escape_heading(goal_ang, hx_f, hy_f, now)
                    self.escape_dir = (ex, ey)
                    self.escape_until = now + dur
                    self.escape_origin = (hx_f, hy_f)
                    in_escape = True
                    escape_just_started = True
                self.reset_window(hx_f, hy_f, now)
            elif proj >= min_proj + 10.0 or moved >= min_moved + 12.0:
                self.reset_window(hx_f, hy_f, now)

        if in_escape and self.escape_dir is not None:
            out_x, out_y = self.escape_dir
        else:
            # Prefer continuous online/static 2D grid A* + RTS string-pulling around walls & forbidden doors
            # (both for locked viewport targets and whole-room exploration when target is outside viewport).
            plan_x, plan_y = nx, ny
            if isinstance(target_x, (int, float)) and isinstance(target_y, (int, float)):
                astar_dir = self._astar_lookahead(hx_f, hy_f, float(target_x), float(target_y), now)
                if astar_dir is not None:
                    plan_x, plan_y = astar_dir
            elif self.static_loaded:
                exp_pt = self._pick_static_explore_target(hx_f, hy_f, nx, ny)
                if exp_pt is not None:
                    astar_dir = self._astar_lookahead(hx_f, hy_f, exp_pt[0], exp_pt[1], now)
                    if astar_dir is not None:
                        plan_x, plan_y = astar_dir
            elif self.blocked_cells or self.taboo_spots or self.forbidden_zones:
                astar_dir = self._astar_lookahead(hx_f, hy_f, hx_f + nx * 650.0, hy_f + ny * 650.0, now)
                if astar_dir is not None:
                    plan_x, plan_y = astar_dir
            out_x, out_y = self._apply_taboo_steering(plan_x, plan_y, hx_f, hy_f, now)

        self.cmd_sum_x += out_x
        self.cmd_sum_y += out_y
        self.cmd_samples += 1
        self.last_cmd_x = out_x
        self.last_cmd_y = out_y
        self.last_cmd_t = now
        return out_x, out_y, in_escape, escape_just_started
