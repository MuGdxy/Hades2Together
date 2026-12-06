"""Test-only duo bot policy (docs/bots.md): target assignment and actions.

Pure functions, no I/O; tools/bots/bots.py feeds them authority snap2 data
and turns the results into stock inputs. Coordinates are world units, the
same frame as snap2 `x/y` and the input stick (`moveX/moveY`), which
tools/trace/fight.lua already drives toward enemies the same way.
"""

from __future__ import annotations

import itertools
import math
from dataclasses import dataclass, field


@dataclass
class Params:
    # Staff swing reach. ProjectileStaffSwing1/2 have Range 430 (Speed 4000,
    # STRAIGHT) and the third swing DamageRadius 240 (PlayerProjectiles.sjson),
    # but live (docs/bots.md) seat 1 swinging from 244-266 mostly missed while
    # hits landed from 150-240. Swing from 200, walk again past 250
    # (hysteresis so the hero does not alternate at the edge).
    attack_enter: float = 200.0
    attack_leave: float = 250.0
    # While swinging, a small stick deflection keeps the hero facing the
    # target (the swing fires along the facing; fight.lua uses 0.2).
    face_scale: float = 0.2
    # Aim gate: a new press starts only once the snapshot facing (snap2 `a`,
    # stock GetAngle) is within aim_tolerance degrees of the target
    # direction; until then the stick (face_scale) turns the hero. After
    # aim_wait_max seconds unaligned the press goes ahead anyway (counted in
    # Seat.unaligned) so a stuck facing cannot stall the seat. A hero
    # without a facing reading presses as before.
    aim_gate: bool = True
    aim_tolerance: float = 15.0
    aim_wait_max: float = 0.5
    # A wait longer than turn_after uses turn_scale instead of face_scale:
    # live (docs/bots.md) seat 2 once kept its facing for 1.8 s at 66-140
    # units while the small stick was held, and swung three times unaligned.
    turn_after: float = 0.2
    turn_scale: float = 0.6
    # WeaponStaffSwing* are not FullyAutomatic (one press per swing) and need
    # ChargeTime 0.06 / 0.11 / 0.36 with LockTriggerForCharge (Weapons
    # PlayerWeapons.sjson). Hold 0.2 s, release 0.2 s: one swing per 0.4 s;
    # 0.2 s is two own-input polls (0.1 s) so the guest sees every edge.
    press: float = 0.2
    release: float = 0.2
    # Assignment: keeping the current target costs this much less distance,
    # and a target is kept at least min_hold seconds unless it is gone.
    switch_margin: float = 200.0
    min_hold: float = 1.0
    # A duplicate target costs this much (only taken when enemies < seats).
    share_penalty: float = 100000.0
    # At most this many nearest enemies per seat enter the search.
    candidates: int = 6
    # Retreat below this HP fraction (0 = never; the live run uses god mode).
    retreat_hp: float = 0.0
    # Degrees the attack-mode stick turns away from the target (counter-
    # clockwise on screen). 0: face the target. With an aim (bots --aim
    # target) a nonzero skew makes the move direction differ from the aim.
    skew: float = 0.0


@dataclass
class Seat:
    target: str | None = None
    since: float = 0.0
    mode: str = "idle"  # idle | approach | attack | retreat
    press_until: float = -1.0
    next_press: float = -1.0
    presses: int = 0
    last_press: float | None = None
    switches: int = 0
    aim_waits: int = 0        # steps a due press waited for the facing
    unaligned: int = 0        # presses started after aim_wait_max unaligned
    wait_since: float | None = None
    extra: dict = field(default_factory=dict)


def distance(a, b) -> float:
    return math.hypot(b[0] - a[0], b[1] - a[1])


def screen_angle(a, b) -> float:
    """Degrees of the direction a -> b in the stock angle frame (GetAngle,
    projectile Angle): world y grows downward, so 90 is up the screen
    (world_view.lua moves projectiles by x + cos, y - sin)."""
    return math.degrees(math.atan2(-(b[1] - a[1]), b[0] - a[0])) % 360.0


def angle_diff(a: float, b: float) -> float:
    """Absolute difference of two angles in degrees, 0..180."""
    return abs((a - b + 180.0) % 360.0 - 180.0)


def enemies_of(ents) -> dict:
    """Alive enemy units of a snap2 entity list: key -> (x, y, hp, mhp, name)."""
    out = {}
    for e in ents or ():
        if e.get("c") != "unit" or e.get("al") is False:
            continue
        x, y, hp = e.get("x"), e.get("y"), e.get("hp")
        if not isinstance(x, (int, float)) or not isinstance(y, (int, float)):
            continue
        if isinstance(hp, (int, float)) and hp <= 0:
            continue
        out[e["k"]] = (float(x), float(y), hp, e.get("mhp"), e.get("n"))
    return out


def heroes_of(ents) -> dict:
    """Seat heroes of a snap2 entity list: seat -> (x, y, hp, mhp, facing).

    facing is snap2 `a` (stock GetAngle, degrees) or None."""
    out = {}
    for e in ents or ():
        if e.get("c") == "hero" and isinstance(e.get("s"), int) and isinstance(e.get("x"), (int, float)) \
                and isinstance(e.get("y"), (int, float)):
            a = e.get("a")
            out[e["s"]] = (float(e["x"]), float(e["y"]), e.get("hp"), e.get("mhp"),
                           float(a) if isinstance(a, (int, float)) else None)
    return out


def assign(heroes: dict, enemies: dict, seats: dict, now: float, p: Params) -> dict:
    """One target per present seat, distinct where possible.

    heroes: seat -> (x, y, ...); enemies: key -> (x, y, ...);
    seats: seat -> Seat (target/since are read and updated).
    Minimises the summed hero-target distance over all assignments of each
    seat to one of its nearest `candidates` enemies, with a `share_penalty`
    per seat that duplicates another's target, `switch_margin` off for a seat
    keeping its current target, and a seat whose current target is still alive
    and younger than `min_hold` pinned to it. Returns seat -> key (or None).
    """
    present = sorted(s for s in seats if s in heroes)
    result = {s: None for s in seats}
    if not enemies or not present:
        for s in seats:
            _set_target(seats[s], None, now)
        return result
    pinned = {s for s in present if seats[s].target in enemies and now - seats[s].since < p.min_hold}
    if len(enemies) >= len(present):
        # A pin never keeps two seats on one enemy while another is alive.
        shared = {s for s in pinned if any(o != s and seats[o].target == seats[s].target for o in present)}
        pinned -= shared
    options = {}
    for s in present:
        state = seats[s]
        hx, hy = heroes[s][0], heroes[s][1]
        if s in pinned:
            options[s] = [state.target]
            continue
        ranked = sorted(enemies, key=lambda k: (distance((hx, hy), enemies[k]), k))
        keep = ranked[: p.candidates]
        if state.target in enemies and state.target not in keep:
            keep.append(state.target)
        options[s] = keep
    best, best_cost = None, math.inf
    for combo in itertools.product(*(options[s] for s in present)):
        cost = 0.0
        for s, k in zip(present, combo):
            cost += distance(heroes[s], enemies[k])
            if k == seats[s].target:
                cost -= p.switch_margin
        cost += p.share_penalty * (len(combo) - len(set(combo)))
        if cost < best_cost - 1e-9:
            best, best_cost = combo, cost
    for s, k in zip(present, best):
        _set_target(seats[s], k, now)
        result[s] = k
    for s in seats:
        if s not in heroes:
            _set_target(seats[s], None, now)
    return result


def _set_target(state: Seat, key, now: float):
    if key != state.target:
        if state.target is not None and key is not None:
            state.switches += 1
        state.target, state.since = key, now


def decide(hero, target, state: Seat, now: float, p: Params) -> tuple[float, float, tuple[str, ...]]:
    """The movement vector and semantic intent tokens for one seat this step: (moveX, moveY, tokens).

    Walk at full speed toward the target until within attack_enter; then face
    it (face_scale) and emit semantic token ("attack",) for `press` seconds every
    `press + release` seconds; walk again once beyond attack_leave. With
    aim_gate, a due press waits (movement still turning the hero) until the
    hero's facing (hero[4]) is within aim_tolerance of the target direction,
    at most aim_wait_max seconds. With retreat_hp > 0 and the hero below it,
    walk straight away instead.
    """
    if hero is None or target is None:
        state.mode = "idle"
        state.press_until = -1.0
        return 0.0, 0.0, ()
    d = distance(hero, target)
    if d > 1e-6:
        dx, dy = (target[0] - hero[0]) / d, (target[1] - hero[1]) / d
    else:
        dx, dy = 0.0, 0.0
    hp, mhp = (hero[2], hero[3]) if len(hero) >= 4 else (None, None)
    if p.retreat_hp > 0 and isinstance(hp, (int, float)) and isinstance(mhp, (int, float)) and mhp > 0 \
            and hp / mhp < p.retreat_hp:
        state.mode = "retreat"
        state.press_until = -1.0
        return -dx, -dy, ()
    if state.mode == "attack":
        if d > p.attack_leave:
            state.mode = "approach"
    elif d <= p.attack_enter:
        state.mode = "attack"
        state.next_press = min(state.next_press, now) if state.next_press >= 0 else now
    else:
        state.mode = "approach"
    if state.mode == "approach":
        state.press_until = -1.0
        state.wait_since = None
        return dx, dy, ()
    if now >= state.next_press and now >= state.press_until:
        facing = hero[4] if len(hero) >= 5 else None
        aligned = facing is None or angle_diff(facing, screen_angle(hero, target)) <= p.aim_tolerance
        if p.aim_gate and not aligned:
            if state.wait_since is None:
                state.wait_since = now
            if now - state.wait_since < p.aim_wait_max:
                state.aim_waits += 1
                scale = p.turn_scale if now - state.wait_since >= p.turn_after else p.face_scale
                return dx * scale, dy * scale, ()
            state.unaligned += 1
        state.wait_since = None
        state.press_until = now + p.press
        state.next_press = state.press_until + p.release
        state.presses += 1
        state.last_press = now
    tokens: tuple[str, ...] = ("attack",) if now < state.press_until else ()
    fx, fy = dx, dy
    if p.skew:
        # y grows downward: counter-clockwise on screen is -skew in (x, y).
        r = math.radians(-p.skew)
        fx, fy = dx * math.cos(r) - dy * math.sin(r), dx * math.sin(r) + dy * math.cos(r)
    return fx * p.face_scale, fy * p.face_scale, tokens
