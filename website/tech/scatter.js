// Module E: Bounded Flood-Fill + Constrained Quadratic Optimization Scatter + A* & LOS Simulator
// Pure zero-dependency ES module isomorphic to Hades2Together D123 (src/authority/nav_scatter.lua).

export const GRID_COLS = 36;
export const GRID_ROWS = 24;
export const CELL_UNITS = 64; // cellSize = 64px (Hades II world units)

export const DEFAULT_PARAMS = {
  floodRadius: 5.0, // maxRadius = 320px (5 * 64px) -> pi * 5^2 <= 80 cells (<100 cell hard budget)
  dMin: 2.05, // cells (~131px minimum pairwise spacing)
  rWall: 1.28, // cells (~82px obstacle clearance from nearest wall center)
  wAnchor: 1.0,
  wInertia: 0.28,
  wSep: 15.0,
  wWall: 11.0,
  iterations: 48,
};

const SEAT_PALETTE = [
  "#52e5a8", // S1 mint
  "#68b5ff", // S2 azure
  "#f4b860", // S3 gold
  "#f28599", // S4 rose
  "#b497ff", // S5 violet
  "#4fd4d4", // S6 cyan
  "#ff9b66", // S7 amber-coral
  "#a3e06c", // S8 lime
  "#ff87d0", // S9 magenta
  "#80d4ff", // S10 sky
  "#ffd970", // S11 warm gold
  "#96f0c8", // S12 seafoam
];

// ------------------------------------------------------------------ Three-Tier Cache (MapLoads-keyed)

export class ScatterCache {
  constructor({ l2Cap = 16, l3Cap = 32 } = {}) {
    this.l2Cap = l2Cap;
    this.l3Cap = l3Cap;
    this.mapLoads = 1;
    this.l1 = new Map(); // cellIdx -> 0 | 1 (static obstacle cache replacing repeated IsLocationBlocked FFI)
    this.l2 = new Map(); // "c:r:rad" -> local domain + SDF (LRU)
    this.l3 = new Map(); // "qx:qy:n:prevSig" -> { seats, rawPaths, smoothPaths } (LRU)
    this.totals = {
      l1Hits: 0,
      l1Ffi: 0,
      l2Hits: 0,
      l2Misses: 0,
      l3Hits: 0,
      l3Misses: 0,
    };
  }

  invalidate(bumpMapLoads = true) {
    if (bumpMapLoads) this.mapLoads++;
    this.l1.clear();
    this.l2.clear();
    this.l3.clear();
    this.totals.l1Hits = 0;
    this.totals.l1Ffi = 0;
    this.totals.l2Hits = 0;
    this.totals.l2Misses = 0;
    this.totals.l3Hits = 0;
    this.totals.l3Misses = 0;
  }

  _lruGet(map, key) {
    if (!map.has(key)) return undefined;
    const val = map.get(key);
    map.delete(key);
    map.set(key, val);
    return val;
  }

  _lruSet(map, key, val, cap) {
    if (map.has(key)) map.delete(key);
    map.set(key, val);
    if (map.size > cap) {
      const oldest = map.keys().next().value;
      map.delete(oldest);
    }
  }

  queryBlocked(grid, c, r, runCounters) {
    if (!inBounds(c, r)) return true;
    const idx = cellIndex(c, r);
    if (this.l1.has(idx)) {
      this.totals.l1Hits++;
      if (runCounters) runCounters.l1Hits++;
      return this.l1.get(idx) !== 0;
    }
    // Simulated engine FFI call: IsLocationBlocked(x, y)
    const blocked = grid[idx] !== 0 ? 1 : 0;
    this.l1.set(idx, blocked);
    this.totals.l1Ffi++;
    if (runCounters) runCounters.l1Ffi++;
    return blocked !== 0;
  }

  getL2(key) {
    const val = this._lruGet(this.l2, key);
    if (val !== undefined) this.totals.l2Hits++;
    else this.totals.l2Misses++;
    return val;
  }

  setL2(key, val) {
    this._lruSet(this.l2, key, val, this.l2Cap);
  }

  getL3(key) {
    const val = this._lruGet(this.l3, key);
    if (val !== undefined) this.totals.l3Hits++;
    else this.totals.l3Misses++;
    return val;
  }

  setL3(key, val) {
    this._lruSet(this.l3, key, val, this.l3Cap);
  }
}

// ------------------------------------------------------------------ Terrain Presets

function createEmptyGrid(fillBlocked = false) {
  const grid = new Uint8Array(GRID_COLS * GRID_ROWS);
  if (fillBlocked) grid.fill(1);
  for (let c = 0; c < GRID_COLS; c++) {
    grid[c] = 1;
    grid[(GRID_ROWS - 1) * GRID_COLS + c] = 1;
  }
  for (let r = 0; r < GRID_ROWS; r++) {
    grid[r * GRID_COLS] = 1;
    grid[r * GRID_COLS + (GRID_COLS - 1)] = 1;
  }
  return grid;
}

function setRect(grid, c0, r0, c1, r1, val) {
  const x0 = Math.max(1, Math.min(GRID_COLS - 2, c0));
  const y0 = Math.max(1, Math.min(GRID_ROWS - 2, r0));
  const x1 = Math.max(1, Math.min(GRID_COLS - 2, c1));
  const y1 = Math.max(1, Math.min(GRID_ROWS - 2, r1));
  for (let r = y0; r <= y1; r++) {
    for (let c = x0; c <= x1; c++) {
      grid[r * GRID_COLS + c] = val;
    }
  }
}

function buildArena() {
  const grid = createEmptyGrid(false);
  for (let r = 1; r <= 5; r++) {
    for (let c = 1; c <= 6 - r; c++) {
      grid[r * GRID_COLS + c] = 1;
      grid[r * GRID_COLS + (GRID_COLS - 1 - c)] = 1;
      grid[(GRID_ROWS - 1 - r) * GRID_COLS + c] = 1;
      grid[(GRID_ROWS - 1 - r) * GRID_COLS + (GRID_COLS - 1 - c)] = 1;
    }
  }
  return { grid, anchor: { x: 18.0, y: 12.0 } };
}

function buildCorridor() {
  const grid = createEmptyGrid(true);
  setRect(grid, 2, 10, 33, 12, 0);
  setRect(grid, 2, 7, 6, 15, 0);
  setRect(grid, 29, 7, 33, 15, 0);
  return { grid, anchor: { x: 18.0, y: 11.5 } };
}

function buildLHallway() {
  const grid = createEmptyGrid(true);
  setRect(grid, 4, 15, 24, 18, 0);
  setRect(grid, 21, 3, 24, 18, 0);
  setRect(grid, 24, 3, 28, 6, 0);
  return { grid, anchor: { x: 21.4, y: 15.6 } };
}

function buildThinWall() {
  const grid = createEmptyGrid(false);
  for (let r = 1; r < GRID_ROWS - 1; r++) {
    grid[r * GRID_COLS + 18] = 1;
  }
  setRect(grid, 6, 5, 7, 6, 1);
  setRect(grid, 6, 17, 7, 18, 1);
  setRect(grid, 28, 5, 29, 6, 1);
  setRect(grid, 28, 17, 29, 18, 1);
  return { grid, anchor: { x: 17.75, y: 12.0 } };
}

function buildPillars() {
  const grid = createEmptyGrid(false);
  const blocks = [
    [15, 11, 16, 12],
    [20, 11, 21, 12],
    [17, 8, 18, 9],
    [17, 14, 18, 15],
    [11, 7, 12, 8],
    [24, 7, 25, 8],
    [11, 15, 12, 16],
    [24, 15, 25, 16],
    [7, 11, 8, 12],
    [28, 11, 29, 12],
  ];
  for (const [c0, r0, c1, r1] of blocks) {
    setRect(grid, c0, r0, c1, r1, 1);
  }
  return { grid, anchor: { x: 18.5, y: 12.0 } };
}

function buildAlcove() {
  const grid = createEmptyGrid(true);
  setRect(grid, 3, 9, 32, 21, 0);
  setRect(grid, 16, 2, 18, 9, 0);
  setRect(grid, 10, 14, 11, 15, 1);
  setRect(grid, 24, 14, 25, 15, 1);
  return { grid, anchor: { x: 17.5, y: 5.8 } };
}

export const PRESETS = [
  { id: "arena", build: buildArena },
  { id: "corridor", build: buildCorridor },
  { id: "l_hallway", build: buildLHallway },
  { id: "thin_wall", build: buildThinWall },
  { id: "pillars", build: buildPillars },
  { id: "alcove", build: buildAlcove },
];

export function cellIndex(c, r) {
  return r * GRID_COLS + c;
}

export function inBounds(c, r) {
  return c >= 0 && c < GRID_COLS && r >= 0 && r < GRID_ROWS;
}

export function isBlockedCell(grid, c, r) {
  if (!inBounds(c, r)) return true;
  return grid[cellIndex(c, r)] !== 0;
}

function snapAnchorCell(grid, ax, ay, cache = null, runCounters = null) {
  const sc = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(ax)));
  const sr = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(ay)));
  const blockedStart = cache ? cache.queryBlocked(grid, sc, sr, runCounters) : isBlockedCell(grid, sc, sr);
  if (!blockedStart) {
    return { c: sc, r: sr, x: ax, y: ay, snapped: false };
  }
  let best = null;
  let bestD2 = Infinity;
  for (let r = 0; r < GRID_ROWS; r++) {
    for (let c = 0; c < GRID_COLS; c++) {
      const blk = cache ? cache.queryBlocked(grid, c, r, runCounters) : isBlockedCell(grid, c, r);
      if (blk) continue;
      const dx = c + 0.5 - ax;
      const dy = r + 0.5 - ay;
      const d2 = dx * dx + dy * dy;
      if (d2 < bestD2) {
        bestD2 = d2;
        best = { c, r, x: c + 0.5, y: r + 0.5, snapped: true };
      }
    }
  }
  return best;
}

/**
 * Stage 1: Bounded 4-connected Flood-Fill walkable domain (<= 80 cells at R=5c / 320px)
 * + local-window exact multi-source BFS Obstacle SDF.
 */
export function buildDomain(grid, anchor, floodRadius = DEFAULT_PARAMS.floodRadius, cache = null, runCounters = null) {
  const now = () => (typeof performance !== "undefined" ? performance.now() : Date.now());
  const tFlood0 = now();
  const size = GRID_COLS * GRID_ROWS;
  const domainMask = new Uint8Array(size);
  const floodDist = new Int16Array(size);
  floodDist.fill(-1);

  const snapped = snapAnchorCell(grid, anchor.x, anchor.y, cache, runCounters);
  const cells = [];

  const query = (c, r) => (cache ? cache.queryBlocked(grid, c, r, runCounters) : isBlockedCell(grid, c, r));

  // Local bounding box for both Flood-Fill and SDF so work strictly scales with <100-cell radius
  const padWin = Math.ceil(floodRadius) + 2;
  const minC = snapped ? Math.max(0, snapped.c - padWin) : 0;
  const maxC = snapped ? Math.min(GRID_COLS - 1, snapped.c + padWin) : GRID_COLS - 1;
  const minR = snapped ? Math.max(0, snapped.r - padWin) : 0;
  const maxR = snapped ? Math.min(GRID_ROWS - 1, snapped.r + padWin) : GRID_ROWS - 1;

  if (snapped) {
    const startIdx = cellIndex(snapped.c, snapped.r);
    const qC = new Int16Array(size);
    const qR = new Int16Array(size);
    let head = 0;
    let tail = 0;

    domainMask[startIdx] = 1;
    floodDist[startIdx] = 0;
    qC[tail] = snapped.c;
    qR[tail] = snapped.r;
    tail++;

    const dirs4 = [
      [1, 0],
      [-1, 0],
      [0, 1],
      [0, -1],
    ];
    const r2Max = floodRadius * floodRadius;

    while (head < tail) {
      const c = qC[head];
      const r = qR[head];
      head++;
      const idx = cellIndex(c, r);
      const d = floodDist[idx];
      cells.push({ c, r, idx, x: c + 0.5, y: r + 0.5, stepDist: d });

      for (let k = 0; k < 4; k++) {
        const nc = c + dirs4[k][0];
        const nr = r + dirs4[k][1];
        if (!inBounds(nc, nr)) continue;
        const nIdx = cellIndex(nc, nr);
        if (domainMask[nIdx]) continue;
        const dx = nc + 0.5 - snapped.x;
        const dy = nr + 0.5 - snapped.y;
        if (dx * dx + dy * dy > r2Max) continue;
        if (query(nc, nr)) continue;
        domainMask[nIdx] = 1;
        floodDist[nIdx] = d + 1;
        qC[tail] = nc;
        qR[tail] = nr;
        tail++;
      }
    }
  }
  const floodMs = now() - tFlood0;

  // Local-window multi-source obstacle SDF (exact nearest blocked cell propagation inside local window)
  const tSdf0 = now();
  const nearX = new Int16Array(size);
  const nearY = new Int16Array(size);
  const sdf = new Float32Array(size);
  nearX.fill(-1);
  nearY.fill(-1);
  sdf.fill(padWin + 2);

  for (let r = minR; r <= maxR; r++) {
    for (let c = minC; c <= maxC; c++) {
      const idx = cellIndex(c, r);
      if (domainMask[idx] === 1) continue;
      if (query(c, r)) {
        nearX[idx] = c;
        nearY[idx] = r;
        sdf[idx] = 0;
      }
    }
  }

  const relax = (c, r, nc, nr) => {
    if (nc < minC || nc > maxC || nr < minR || nr > maxR) return;
    const nIdx = cellIndex(nc, nr);
    const ox = nearX[nIdx];
    if (ox < 0) return;
    const oy = nearY[nIdx];
    const dist = Math.hypot(c - ox, r - oy);
    const idx = cellIndex(c, r);
    if (dist < sdf[idx]) {
      sdf[idx] = dist;
      nearX[idx] = ox;
      nearY[idx] = oy;
    }
  };

  for (let r = minR; r <= maxR; r++) {
    for (let c = minC; c <= maxC; c++) {
      if (sdf[cellIndex(c, r)] === 0) continue;
      relax(c, r, c - 1, r);
      relax(c, r, c, r - 1);
      relax(c, r, c - 1, r - 1);
      relax(c, r, c + 1, r - 1);
    }
  }
  for (let r = maxR; r >= minR; r--) {
    for (let c = maxC; c >= minC; c--) {
      if (sdf[cellIndex(c, r)] === 0) continue;
      relax(c, r, c + 1, r);
      relax(c, r, c, r + 1);
      relax(c, r, c + 1, r + 1);
      relax(c, r, c - 1, r + 1);
    }
  }
  for (let r = minR; r <= maxR; r++) {
    for (let c = minC; c <= maxC; c++) {
      if (sdf[cellIndex(c, r)] === 0) continue;
      relax(c, r, c - 1, r);
      relax(c, r, c, r - 1);
      relax(c, r, c - 1, r - 1);
      relax(c, r, c + 1, r - 1);
    }
  }

  let maxSdf = 1;
  for (let i = 0; i < cells.length; i++) {
    const v = sdf[cells[i].idx];
    if (v > maxSdf) maxSdf = v;
  }
  const sdfMs = now() - tSdf0;

  return {
    grid,
    floodRadius,
    anchor: snapped
      ? { x: snapped.x, y: snapped.y, c: snapped.c, r: snapped.r }
      : { x: anchor.x, y: anchor.y, c: -1, r: -1 },
    domainMask,
    floodDist,
    cells,
    sdf,
    nearX,
    nearY,
    maxSdf,
    buildTimings: { floodMs, sdfMs },
  };
}

function sampleSdfAndGrad(domain, x, y) {
  const c = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(x)));
  const r = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(y)));
  const idx = cellIndex(c, r);
  const ox = domain.nearX[idx];
  const oy = domain.nearY[idx];
  if (ox < 0) {
    return { dist: domain.sdf[idx], gx: 0, gy: 0 };
  }
  const dx = x - (ox + 0.5);
  const dy = y - (oy + 0.5);
  const dist = Math.hypot(dx, dy);
  if (dist < 1e-4) {
    return { dist: 0, gx: 0, gy: 0 };
  }
  return { dist, gx: dx / dist, gy: dy / dist };
}

function projectToDomain(domain, x, y) {
  const c = Math.floor(x);
  const r = Math.floor(y);
  if (inBounds(c, r) && domain.domainMask[cellIndex(c, r)] === 1) {
    let px = x;
    let py = y;
    const pad = 0.22;
    if (isBlockedCell(domain.grid, c - 1, r)) px = Math.max(px, c + pad);
    if (isBlockedCell(domain.grid, c + 1, r)) px = Math.min(px, c + 1 - pad);
    if (isBlockedCell(domain.grid, c, r - 1)) py = Math.max(py, r + pad);
    if (isBlockedCell(domain.grid, c, r + 1)) py = Math.min(py, r + 1 - pad);
    return { x: px, y: py };
  }
  let bestX = domain.anchor.x;
  let bestY = domain.anchor.y;
  let bestD2 = Infinity;
  const cells = domain.cells;
  for (let i = 0; i < cells.length; i++) {
    const cell = cells[i];
    const pad = 0.22;
    const minX = isBlockedCell(domain.grid, cell.c - 1, cell.r) ? cell.c + pad : cell.c + 0.05;
    const maxX = isBlockedCell(domain.grid, cell.c + 1, cell.r) ? cell.c + 1 - pad : cell.c + 0.95;
    const minY = isBlockedCell(domain.grid, cell.c, cell.r - 1) ? cell.r + pad : cell.r + 0.05;
    const maxY = isBlockedCell(domain.grid, cell.c, cell.r + 1) ? cell.r + 1 - pad : cell.r + 0.95;
    const cx = Math.max(minX, Math.min(maxX, x));
    const cy = Math.max(minY, Math.min(maxY, y));
    const dx = cx - x;
    const dy = cy - y;
    const d2 = dx * dx + dy * dy;
    if (d2 < bestD2) {
      bestD2 = d2;
      bestX = cx;
      bestY = cy;
    }
  }
  return { x: bestX, y: bestY };
}

/**
 * Stage 2: Constrained Quadratic Optimization (Projected Gauss-Seidel / Active-Set QP)
 * for arbitrary N seats strictly inside Omega_walk(x_0).
 */
export function solveScatter(domain, count, prevPositions = null, opts = {}) {
  const cfg = { ...DEFAULT_PARAMS, ...opts };
  const N = Math.max(1, Math.floor(count));
  if (!domain.cells.length) return [];

  const cur = new Array(N);
  const pos = new Array(N);

  const ranked = domain.cells.slice().sort((a, b) => {
    const da = Math.hypot(a.x - domain.anchor.x, a.y - domain.anchor.y) - 0.55 * Math.min(domain.sdf[a.idx], cfg.rWall * 1.5);
    const db = Math.hypot(b.x - domain.anchor.x, b.y - domain.anchor.y) - 0.55 * Math.min(domain.sdf[b.idx], cfg.rWall * 1.5);
    if (Math.abs(da - db) > 1e-6) return da - db;
    return a.idx - b.idx;
  });

  const chosenSeeds = [];
  for (let i = 0; i < N; i++) {
    if (prevPositions && prevPositions[i]) {
      const proj = projectToDomain(domain, prevPositions[i].x, prevPositions[i].y);
      cur[i] = { x: proj.x, y: proj.y };
      pos[i] = { x: proj.x, y: proj.y };
      continue;
    }
    const poolLen = Math.min(ranked.length, Math.max(N * 6, 36));
    let bestCell = ranked[i % ranked.length];
    let bestScore = -Infinity;
    for (let k = 0; k < poolLen; k++) {
      const cand = ranked[k];
      let minD = Infinity;
      for (let m = 0; m < chosenSeeds.length; m++) {
        const d = Math.hypot(cand.x - chosenSeeds[m].x, cand.y - chosenSeeds[m].y);
        if (d < minD) minD = d;
      }
      const distAnchor = Math.hypot(cand.x - domain.anchor.x, cand.y - domain.anchor.y);
      const wallBonus = Math.min(domain.sdf[cand.idx], cfg.rWall * 1.4);
      const spacingTerm = chosenSeeds.length === 0 ? 0 : Math.min(minD, cfg.dMin * 1.15) * 2.2;
      const score = spacingTerm + 0.55 * wallBonus - 0.35 * distAnchor;
      if (score > bestScore + 1e-9) {
        bestScore = score;
        bestCell = cand;
      }
    }
    const angle = (2 * Math.PI * i) / N;
    const jitter = chosenSeeds.some((s) => s.idx === bestCell.idx) ? 0.16 : 0.0;
    const sx = bestCell.x + jitter * Math.cos(angle);
    const sy = bestCell.y + jitter * Math.sin(angle);
    const proj = projectToDomain(domain, sx, sy);
    chosenSeeds.push({ idx: bestCell.idx, x: proj.x, y: proj.y });
    cur[i] = { x: proj.x, y: proj.y };
    pos[i] = { x: proj.x, y: proj.y };
  }

  const wa = cfg.wAnchor;
  const wm = prevPositions ? cfg.wInertia : cfg.wInertia * 0.25;
  const ws = cfg.wSep;
  const wb = cfg.wWall;
  const dMin = cfg.dMin;
  const rWall = cfg.rWall;

  for (let iter = 0; iter < cfg.iterations; iter++) {
    const omega = iter < cfg.iterations * 0.65 ? 0.78 : 0.55;
    for (let i = 0; i < N; i++) {
      const pi = pos[i];
      let gx = wa * (domain.anchor.x - pi.x) + wm * (cur[i].x - pi.x);
      let gy = wa * (domain.anchor.y - pi.y) + wm * (cur[i].y - pi.y);
      let h = wa + wm;

      for (let j = 0; j < N; j++) {
        if (i === j) continue;
        const dx = pi.x - pos[j].x;
        const dy = pi.y - pos[j].y;
        let dist = Math.hypot(dx, dy);
        if (dist < dMin) {
          let ux;
          let uy;
          if (dist < 1e-5) {
            const ang = (2 * Math.PI * (i + 0.37 * j)) / Math.max(N, 2);
            ux = Math.cos(ang);
            uy = Math.sin(ang);
            dist = 0;
          } else {
            ux = dx / dist;
            uy = dy / dist;
          }
          const pen = dMin - dist;
          gx += ws * pen * ux;
          gy += ws * pen * uy;
          h += ws;
        }
      }

      const wall = sampleSdfAndGrad(domain, pi.x, pi.y);
      if (wall.dist < rWall) {
        const pen = rWall - wall.dist;
        gx += wb * pen * wall.gx;
        gy += wb * pen * wall.gy;
        h += wb;
      }

      const stepX = (gx / h) * omega;
      const stepY = (gy / h) * omega;
      const clampedMag = Math.hypot(stepX, stepY);
      const maxStep = 0.65;
      const scale = clampedMag > maxStep ? maxStep / clampedMag : 1.0;
      const next = projectToDomain(domain, pi.x + stepX * scale, pi.y + stepY * scale);
      pi.x = next.x;
      pi.y = next.y;
    }
  }

  return pos.map((p, idx) => {
    const proj = projectToDomain(domain, p.x, p.y);
    const wall = sampleSdfAndGrad(domain, proj.x, proj.y);
    return {
      seat: idx + 1,
      x: proj.x,
      y: proj.y,
      c: Math.floor(proj.x),
      r: Math.floor(proj.y),
      wallDist: wall.dist,
      color: SEAT_PALETTE[idx % SEAT_PALETTE.length],
    };
  });
}

export function hasClearLOS(domain, x0, y0, x1, y1, requireDomain = true) {
  const dx = x1 - x0;
  const dy = y1 - y0;
  const dist = Math.hypot(dx, dy);
  if (dist < 1e-5) return true;

  const steps = Math.max(2, Math.ceil(dist * 6));
  const clearance = 0.16;
  const nx = (-dy / dist) * clearance;
  const ny = (dx / dist) * clearance;

  for (let s = 0; s <= steps; s++) {
    const t = s / steps;
    const px = x0 + dx * t;
    const py = y0 + dy * t;
    const samples =
      s === 0 || s === steps
        ? [[px, py]]
        : [
            [px, py],
            [px + nx, py + ny],
            [px - nx, py - ny],
          ];
    for (let k = 0; k < samples.length; k++) {
      const c = Math.floor(samples[k][0]);
      const r = Math.floor(samples[k][1]);
      if (isBlockedCell(domain.grid, c, r)) return false;
      if (requireDomain && domain.domainMask[cellIndex(c, r)] !== 1) return false;
    }
  }
  return true;
}

function segmentHitsWall(grid, x0, y0, x1, y1) {
  const dx = x1 - x0;
  const dy = y1 - y0;
  const dist = Math.hypot(dx, dy);
  const steps = Math.max(4, Math.ceil(dist * 8));
  for (let s = 1; s <= steps; s++) {
    const t = s / steps;
    const c = Math.floor(x0 + dx * t);
    const r = Math.floor(y0 + dy * t);
    if (isBlockedCell(grid, c, r)) return true;
  }
  return false;
}

export function evalLegacyRing(domain, count) {
  const N = Math.max(1, Math.floor(count));
  const ringR = Math.min(3.2, 2.35 + Math.max(0, N - 4) * 0.11);
  const points = [];
  let blockedErrors = 0;
  let crossWallErrors = 0;

  for (let i = 0; i < N; i++) {
    const ang = (2 * Math.PI * i) / N;
    const x = domain.anchor.x + ringR * Math.cos(ang);
    const y = domain.anchor.y + ringR * Math.sin(ang);
    const c = Math.floor(x);
    const r = Math.floor(y);
    let status = "ok";
    if (isBlockedCell(domain.grid, c, r)) {
      status = "blocked";
      blockedErrors++;
    } else if (domain.domainMask[cellIndex(c, r)] !== 1 || segmentHitsWall(domain.grid, domain.anchor.x, domain.anchor.y, x, y)) {
      status = "cross_wall";
      crossWallErrors++;
    }
    points.push({ seat: i + 1, x, y, status });
  }

  return {
    radius: ringR,
    points,
    blockedErrors,
    crossWallErrors,
    totalErrors: blockedErrors + crossWallErrors,
  };
}

export function findPathAStar(domain, startPt, goalPt) {
  const sc = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(startPt.x)));
  const sr = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(startPt.y)));
  const gc = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(goalPt.x)));
  const gr = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(goalPt.y)));

  const startIdx = cellIndex(sc, sr);
  const goalIdx = cellIndex(gc, gr);

  if (startIdx === goalIdx) {
    return [
      { x: startPt.x, y: startPt.y, c: sc, r: sr },
      { x: goalPt.x, y: goalPt.y, c: gc, r: gr },
    ];
  }

  const size = GRID_COLS * GRID_ROWS;
  const gScore = new Float32Array(size);
  gScore.fill(Infinity);
  const fScore = new Float32Array(size);
  fScore.fill(Infinity);
  const cameFrom = new Int32Array(size);
  cameFrom.fill(-1);
  const closed = new Uint8Array(size);

  const octile = (c, r) => {
    const dx = Math.abs(c - gc);
    const dy = Math.abs(r - gr);
    return Math.max(dx, dy) + (Math.SQRT2 - 1) * Math.min(dx, dy);
  };

  const heap = [];
  const pushHeap = (idx) => {
    heap.push(idx);
    let i = heap.length - 1;
    while (i > 0) {
      const p = (i - 1) >> 1;
      if (fScore[heap[p]] <= fScore[heap[i]]) break;
      const tmp = heap[p];
      heap[p] = heap[i];
      heap[i] = tmp;
      i = p;
    }
  };
  const popHeap = () => {
    const top = heap[0];
    const last = heap.pop();
    if (heap.length > 0) {
      heap[0] = last;
      let i = 0;
      const len = heap.length;
      while (true) {
        let smallest = i;
        const l = 2 * i + 1;
        const r = 2 * i + 2;
        if (l < len && fScore[heap[l]] < fScore[heap[smallest]]) smallest = l;
        if (r < len && fScore[heap[r]] < fScore[heap[smallest]]) smallest = r;
        if (smallest === i) break;
        const tmp = heap[i];
        heap[i] = heap[smallest];
        heap[smallest] = tmp;
        i = smallest;
      }
    }
    return top;
  };

  gScore[startIdx] = 0;
  fScore[startIdx] = octile(sc, sr);
  pushHeap(startIdx);

  const dirs8 = [
    [1, 0, 1.0],
    [-1, 0, 1.0],
    [0, 1, 1.0],
    [0, -1, 1.0],
    [1, 1, Math.SQRT2],
    [1, -1, Math.SQRT2],
    [-1, 1, Math.SQRT2],
    [-1, -1, Math.SQRT2],
  ];

  let found = false;
  while (heap.length > 0) {
    const cur = popHeap();
    if (closed[cur]) continue;
    if (cur === goalIdx) {
      found = true;
      break;
    }
    closed[cur] = 1;
    const cc = cur % GRID_COLS;
    const cr = Math.floor(cur / GRID_COLS);

    for (let k = 0; k < 8; k++) {
      const dc = dirs8[k][0];
      const dr = dirs8[k][1];
      const cost = dirs8[k][2];
      const nc = cc + dc;
      const nr = cr + dr;
      if (!inBounds(nc, nr)) continue;
      const nIdx = cellIndex(nc, nr);
      if (closed[nIdx] || domain.domainMask[nIdx] !== 1) continue;

      if (dc !== 0 && dr !== 0) {
        if (isBlockedCell(domain.grid, cc + dc, cr) || isBlockedCell(domain.grid, cc, cr + dr)) {
          continue;
        }
      }

      const tentativeG = gScore[cur] + cost;
      if (tentativeG < gScore[nIdx]) {
        cameFrom[nIdx] = cur;
        gScore[nIdx] = tentativeG;
        fScore[nIdx] = tentativeG + octile(nc, nr);
        pushHeap(nIdx);
      }
    }
  }

  if (!found) {
    return [
      { x: startPt.x, y: startPt.y, c: sc, r: sr },
      { x: goalPt.x, y: goalPt.y, c: gc, r: gr },
    ];
  }

  const raw = [];
  let cur = goalIdx;
  while (cur !== -1) {
    const c = cur % GRID_COLS;
    const r = Math.floor(cur / GRID_COLS);
    raw.push({ x: c + 0.5, y: r + 0.5, c, r });
    cur = cameFrom[cur];
  }
  raw.reverse();
  raw[0] = { x: startPt.x, y: startPt.y, c: sc, r: sr };
  raw[raw.length - 1] = { x: goalPt.x, y: goalPt.y, c: gc, r: gr };
  return raw;
}

export function smoothPathLOS(domain, rawPath) {
  if (!rawPath || rawPath.length <= 2) return rawPath ? rawPath.slice() : [];
  const smoothed = [rawPath[0]];
  let anchorIdx = 0;
  while (anchorIdx < rawPath.length - 1) {
    let furthest = anchorIdx + 1;
    for (let j = rawPath.length - 1; j > anchorIdx + 1; j--) {
      if (hasClearLOS(domain, rawPath[anchorIdx].x, rawPath[anchorIdx].y, rawPath[j].x, rawPath[j].y, true)) {
        furthest = j;
        break;
      }
    }
    smoothed.push(rawPath[furthest]);
    anchorIdx = furthest;
  }
  return smoothed;
}

/**
 * Full pipeline run with per-stage timing (Flood-Fill/SDF, QP, A*+LOS, Total)
 * and optional MapLoads-keyed 3-tier cache (L1 Grid FFI -> L2 Domain/SDF LRU -> L3 Scatter Solution).
 */
export function runScatterPipeline(grid, anchor, seatCount, prevPositions = null, cache = null) {
  const now = () => (typeof performance !== "undefined" ? performance.now() : Date.now());
  const tStart = now();
  const rad = DEFAULT_PARAMS.floodRadius;

  const runCounters = { l1Hits: 0, l1Ffi: 0 };
  const l1SizeBefore = cache ? cache.l1.size : 0;
  const ac = Math.max(0, Math.min(GRID_COLS - 1, Math.floor(anchor.x)));
  const ar = Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(anchor.y)));
  const l2Key = `${ac}:${ar}:${rad}`;
  const qx = Math.round(anchor.x * 10);
  const qy = Math.round(anchor.y * 10);
  const prevSig = prevPositions ? "warm" : "fresh";
  const l3Key = `${qx}:${qy}:${seatCount}:${prevSig}`;

  let l2Hit = false;
  let l3Hit = false;
  let domain;
  let seats;
  let rawPaths;
  let smoothPaths;

  let floodMs = 0;
  let sdfMs = 0;
  let qpMs = 0;
  let astarMs = 0;

  // Stage 1: L2 Domain/SDF LRU lookup or bounded Flood-Fill + SDF build (using L1 FFI cache)
  if (cache) {
    const cachedDomain = cache.getL2(l2Key);
    if (cachedDomain) {
      l2Hit = true;
      domain = {
        ...cachedDomain,
        anchor: { x: anchor.x, y: anchor.y, c: cachedDomain.anchor.c, r: cachedDomain.anchor.r },
      };
    }
  }
  if (!domain) {
    domain = buildDomain(grid, anchor, rad, cache, runCounters);
    floodMs = domain.buildTimings?.floodMs || 0;
    sdfMs = domain.buildTimings?.sdfMs || 0;
    if (cache && domain.anchor.c >= 0) {
      cache.setL2(`${domain.anchor.c}:${domain.anchor.r}:${rad}`, domain);
    }
  }
  const floodSdfMs = floodMs + sdfMs;

  // Stage 2 & 3: L3 Scatter Solution lookup or QP + A* + LOS compute
  if (cache && !prevPositions) {
    const cachedSol = cache.getL3(l3Key);
    if (cachedSol) {
      l3Hit = true;
      seats = cachedSol.seats;
      rawPaths = cachedSol.rawPaths;
      smoothPaths = cachedSol.smoothPaths;
    }
  }

  if (!l3Hit) {
    const t2Start = now();
    seats = solveScatter(domain, seatCount, prevPositions);
    const t2End = now();
    qpMs = t2End - t2Start;

    const t3Start = now();
    rawPaths = [];
    smoothPaths = [];
    for (let i = 0; i < seats.length; i++) {
      const raw = findPathAStar(domain, domain.anchor, seats[i]);
      const smooth = smoothPathLOS(domain, raw);
      rawPaths.push(raw);
      smoothPaths.push(smooth);
    }
    const t3End = now();
    astarMs = t3End - t3Start;

    if (cache && !prevPositions) {
      cache.setL3(l3Key, { seats, rawPaths, smoothPaths });
    }
  }

  const totalMs = now() - tStart;
  const legacy = evalLegacyRing(domain, seatCount);

  let minPairDist = Infinity;
  for (let i = 0; i < seats.length; i++) {
    for (let j = i + 1; j < seats.length; j++) {
      const d = Math.hypot(seats[i].x - seats[j].x, seats[i].y - seats[j].y);
      if (d < minPairDist) minPairDist = d;
    }
  }
  if (!Number.isFinite(minPairDist)) minPairDist = 0;

  let worstWallMargin = Infinity;
  let d123Errors = 0;
  for (let i = 0; i < seats.length; i++) {
    const s = seats[i];
    if (s.wallDist < worstWallMargin) worstWallMargin = s.wallDist;
    if (isBlockedCell(grid, s.c, s.r) || domain.domainMask[cellIndex(s.c, s.r)] !== 1) {
      d123Errors++;
    }
  }
  if (!Number.isFinite(worstWallMargin)) worstWallMargin = 0;

  const tierHit = l3Hit
    ? "L3"
    : l2Hit
    ? "L2"
    : l1SizeBefore === 0
    ? "COLD"
    : runCounters.l1Hits > 0 && runCounters.l1Ffi === 0
    ? "L1"
    : runCounters.l1Hits > 0
    ? "L1_PARTIAL"
    : "COLD";

  return {
    domain,
    seats,
    rawPaths,
    smoothPaths,
    legacy,
    cacheInfo: cache
      ? {
          mapLoads: cache.mapLoads,
          tierHit,
          l1Hits: runCounters.l1Hits,
          l1Ffi: runCounters.l1Ffi,
          l1Entries: cache.l1.size,
          l2Hit,
          l2Entries: cache.l2.size,
          l2HitsTotal: cache.totals.l2Hits,
          l3Hit,
          l3Entries: cache.l3.size,
          l3HitsTotal: cache.totals.l3Hits,
        }
      : null,
    metrics: {
      walkableCells: domain.cells.length,
      floodMs,
      sdfMs,
      floodSdfMs,
      qpMs,
      astarMs,
      solveMs: totalMs,
      minPairDistCells: minPairDist,
      minPairDistUnits: minPairDist * CELL_UNITS,
      worstWallCells: worstWallMargin,
      worstWallUnits: worstWallMargin * CELL_UNITS,
      legacyErrors: legacy.totalErrors,
      legacyBlocked: legacy.blockedErrors,
      legacyCrossWall: legacy.crossWallErrors,
      d123Errors,
    },
  };
}

// ------------------------------------------------------------------ Interactive Canvas UI

const SIM_COPY = {
  en: {
    presets: {
      arena: "Open Arena",
      corridor: "Narrow Corridor",
      l_hallway: "L-Shaped Hallway",
      thin_wall: "Thin-Wall Partition",
      pillars: "Pillar Cluster",
      alcove: "Wall Doorway Alcove",
    },
    presetNotes: {
      arena: "Spacious octagonal arena: local 320px Flood-Fill caps domain to <=80 cells; QP settles into symmetric bubble-mesh packing around x₀.",
      corridor: "3-cell narrow corridor: fixed rings clip solid walls, while projected QP elongates gracefully into a staggered corridor queue.",
      l_hallway: "L-shaped corner: slots wrap naturally around the bend and 8-neighbor A* + LOS avoids diagonal corner-cutting.",
      thin_wall: "1-cell thin wall between two walkable rooms: legacy ring teleports seats across the wall (red ✕); bounded Flood-Fill locks to x₀'s chamber (0 errors).",
      pillars: "Dense pillar hall: QP distributes seats into high-clearance Voronoi pockets with smooth A* weaving around columns.",
      alcove: "Recessed doorway alcove (Hades II gate): seats spill cleanly out of the threshold into the main hall without jamming jambs.",
    },
    modeAnchor: "Move Anchor x₀",
    modeDraw: "Draw Wall",
    modeErase: "Erase Wall",
    btnReset: "Reset Terrain",
    btnPlay: "Play Scatter",
    btnPlaying: "Scattering…",
    btnClearCache: "Invalidate (MapLoads++)",
    lblFlood: "Flood-Fill Domain (R=320px, <=80c)",
    lblSdf: "Obstacle SDF Heatmap",
    lblLegacy: "Legacy Fixed Ring (Red ✕)",
    lblPaths: "A* + LOS Pulled Paths",
    seatsCount: (n) => `N = ${n}`,
    mCells: (n) => `${n} / <=80 cells`,
    mMs: (ms) => (ms < 0.01 ? "< 0.01 ms" : `${ms.toFixed(2)} ms`),
    mStageBreak: (f, sd, q, a) => `Flood ${f.toFixed(2)} · SDF ${sd.toFixed(2)} · QP ${q.toFixed(2)} · A* ${a.toFixed(2)} ms`,
    mDist: (u, c) => `${Math.round(u)}px (${c.toFixed(2)} c)`,
    mWall: (u, c) => `${Math.round(u)}px (${c.toFixed(2)} c)`,
    mErrLegacy: (total, cross, blk) =>
      total === 0 ? "Legacy 0" : `Legacy ${total} (${cross} cross-wall · ${blk} wall)`,
    mErrD123: (n) => `D123: ${n}`,
    cacheMapLoads: (n) => `MapLoads #${n}`,
    cacheL1: (info) =>
      info.l2Hit || info.l3Hit
        ? `L1 Grid: HIT (${info.l1Entries}c cached)`
        : info.l1Ffi === 0 && info.l1Hits > 0
        ? `L1 Grid: HIT (${info.l1Hits} FFI saved)`
        : info.l1Hits > 0
        ? `L1 Grid: ${info.l1Hits} hit / ${info.l1Ffi} FFI`
        : `L1 Grid: COLD MISS (${info.l1Ffi} FFI)`,
    cacheL2: (info) =>
      info.l2Hit
        ? `L2 Domain HIT (×${info.l2HitsTotal})`
        : `L2 Domain: COLD MISS (${info.l2Entries} LRU)`,
    cacheL3: (info) =>
      info.l3Hit
        ? `L3 Solution HIT <0.01ms (×${info.l3HitsTotal})`
        : `L3 Solution: COLD MISS (${info.l3Entries} LRU)`,
    cacheTipCold: "COLD MISS built & cached L1/L2/L3 — change N for L2 Domain HIT, or click Play Scatter / revisit N for L3 Solution HIT (<0.01ms)!",
    cacheTipL1: "L1 Grid cache absorbed repeated IsLocationBlocked FFI queries on overlapping cells; new anchor cell triggered L2/L3 COLD MISS.",
    cacheTipL2: "L2 Domain HIT! Flood-Fill + Obstacle SDF reused from LRU (~0ms) while solving fresh N.",
    cacheTipL3: "L3 Solution HIT! Full QP scatter & A* solution served directly from LRU cache (<0.01ms hot hit).",
    canvasTagUnreachable: "Unreachable / Out of 320px",
    canvasTagWall: "1-Cell Wall",
    canvasTagAnchor: "x₀ Anchor",
    hintAnchor: "Click/drag open cells to move x₀ · Change N for L2 HIT · Click Play Scatter for L3 HIT",
    hintDraw: "Click/drag to paint walls · Automatically increments MapLoads and invalidates L1/L2/L3 cache",
    hintErase: "Click/drag to erase walls · Breach the thin wall to watch Flood-Fill flow into the other room!",
  },
  "zh-CN": {
    presets: {
      arena: "开阔竞技场",
      corridor: "窄走廊",
      l_hallway: "L 型拐角通道",
      thin_wall: "薄墙隔断双室",
      pillars: "多立柱障碍厅",
      alcove: "靠墙门洞凹室",
    },
    presetNotes: {
      arena: "开阔八角竞技场：局部 320px Flood-Fill 将规模硬控在 <=80 格（<100 格），二次优化收敛为对称 Bubble Mesh 排布。",
      corridor: "3 格窄走廊：传统固定圆环直接卡入上下墙体，投影 QP 自动优雅退化为走廊错位纵队。",
      l_hallway: "L 型拐角通道：编队沿连通域顺拐角分布，8 邻域 A* + LOS 拉直严格禁止斜穿内墙角点。",
      thin_wall: "单格薄墙隔断双室：传统圆环会跨墙落入对面房间（红叉标记）；有界 Flood-Fill 严格锁定本侧连通域（0 错点）。",
      pillars: "多立柱障碍厅：二次优化把各席排入立柱间高余量 Voronoi 空腔，A* 自动绕柱寻路。",
      alcove: "靠墙门洞凹室（模拟《哈迪斯 II》出入口）：角色从狭窄门廊自然流散至主厅，绝不卡在门框墙角。",
    },
    modeAnchor: "移动锚点 x₀",
    modeDraw: "绘制墙体",
    modeErase: "擦除墙体",
    btnReset: "重置地形",
    btnPlay: "播放散开动画",
    btnPlaying: "散开演示中…",
    btnClearCache: "清空缓存（MapLoads++）",
    lblFlood: "Flood-Fill 连通域（R=320px，<=80 格）",
    lblSdf: "障碍距离场 SDF 热力",
    lblLegacy: "传统固定环对比（红叉）",
    lblPaths: "A* 寻路 + LOS 拉直",
    seatsCount: (n) => `N = ${n} 人`,
    mCells: (n) => `${n} / <=80 格`,
    mMs: (ms) => (ms < 0.01 ? "< 0.01 ms" : `${ms.toFixed(2)} ms`),
    mStageBreak: (f, sd, q, a) => `Flood ${f.toFixed(2)} · SDF ${sd.toFixed(2)} · QP ${q.toFixed(2)} · A* ${a.toFixed(2)} ms`,
    mDist: (u, c) => `${Math.round(u)}px (${c.toFixed(2)} 格)`,
    mWall: (u, c) => `${Math.round(u)}px (${c.toFixed(2)} 格)`,
    mErrLegacy: (total, cross, blk) =>
      total === 0 ? "传统环 0 错" : `传统环 ${total} 错（${cross} 跨墙 · ${blk} 嵌墙）`,
    mErrD123: (n) => `D123: ${n} 错`,
    cacheMapLoads: (n) => `MapLoads #${n}`,
    cacheL1: (info) =>
      info.l2Hit || info.l3Hit
        ? `L1 格点缓存 HIT（已缓存 ${info.l1Entries} 格）`
        : info.l1Ffi === 0 && info.l1Hits > 0
        ? `L1 格点缓存 HIT（省 ${info.l1Hits} 次 FFI）`
        : info.l1Hits > 0
        ? `L1 格点缓存：${info.l1Hits} 命中 / ${info.l1Ffi} FFI`
        : `L1 格点缓存：COLD MISS（${info.l1Ffi} 次 FFI）`,
    cacheL2: (info) =>
      info.l2Hit
        ? `L2 Domain HIT（×${info.l2HitsTotal}）`
        : `L2 Domain：COLD MISS（LRU ${info.l2Entries}）`,
    cacheL3: (info) =>
      info.l3Hit
        ? `L3 Solution HIT <0.01ms（×${info.l3HitsTotal}）`
        : `L3 Solution：COLD MISS（LRU ${info.l3Entries}）`,
    cacheTipCold: "COLD MISS 已完成冷构建并写入 L1/L2/L3 — 改人数 N 触发 L2 Domain HIT，点「播放散开动画」或复查同参数触发 L3 Solution HIT（<0.01ms）！",
    cacheTipL1: "L1 格点障碍缓存已复用重叠区域 FFI 结果；新锚点触发 L2/L3 COLD MISS 重建。",
    cacheTipL2: "L2 Domain HIT！局部 Flood-Fill 连通域与 SDF 直接命中 LRU（0ms），仅对新人数 N 执行轻量 QP。",
    cacheTipL3: "L3 Solution HIT！完整二次优化散射终点解与 A* 路径直接命中 LRU 缓存，热耗时压至微秒级（<0.01ms）！",
    canvasTagUnreachable: "不可达 / 超 320px 界",
    canvasTagWall: "1 格薄墙",
    canvasTagAnchor: "x₀ 锚点",
    hintAnchor: "点击/拖拽可行格移动锚点 x₀ · 改人数 N 观察 L2 命中 · 点「播放散开动画」观察 L3 命中",
    hintDraw: "按下拖拽绘制墙体 · 自动推进 MapLoads 并失效全部三级缓存",
    hintErase: "按下拖拽擦除墙体 · 试试擦开薄墙缺口，看 Flood-Fill 瞬间连通双室！",
  },
};

let uiState = null;

function str() {
  const lang = uiState ? uiState.getLang() : "en";
  return SIM_COPY[lang] || SIM_COPY.en;
}

function loadPreset(presetId, { keepCount = true } = {}) {
  const preset = PRESETS.find((p) => p.id === presetId) || PRESETS[3];
  const built = preset.build();
  uiState.presetId = preset.id;
  uiState.grid = built.grid;
  uiState.anchor = { x: built.anchor.x, y: built.anchor.y };
  if (!keepCount) uiState.seatCount = 6;
  // Switching terrain mimics entering a new room (MapLoads++) -> invalidates L1/L2/L3 cache
  uiState.cache.invalidate(uiState.initialized);
  uiState.initialized = true;
  stopAnimation();
  recompute(null);
  syncPresetButtons();
  updateCopyLabels();
}

function recompute(prevPositions = null) {
  uiState.result = runScatterPipeline(uiState.grid, uiState.anchor, uiState.seatCount, prevPositions, uiState.cache);
  uiState.anchor = { x: uiState.result.domain.anchor.x, y: uiState.result.domain.anchor.y };
  updateTelemetry();
  drawSim();
}

function stopAnimation() {
  if (uiState && uiState.animRaf) {
    cancelAnimationFrame(uiState.animRaf);
    uiState.animRaf = 0;
  }
  if (uiState) {
    uiState.anim = null;
    updatePlayButton();
  }
}

function updatePlayButton() {
  const btn = document.getElementById("scatter-play-btn");
  if (!btn) return;
  const s = str();
  btn.textContent = uiState?.anim?.active ? s.btnPlaying : s.btnPlay;
  btn.setAttribute("aria-pressed", String(Boolean(uiState?.anim?.active)));
}

function startScatterAnimation() {
  if (!uiState || !uiState.result) return;
  stopAnimation();
  // Re-query through the 3-tier cache so replaying on the same terrain/anchor visibly demonstrates L3 HIT (~0ms)!
  recompute(null);

  const { domain, seats, smoothPaths } = uiState.result;
  const N = seats.length;

  const agents = seats.map((target, idx) => {
    const ang = (2 * Math.PI * idx) / Math.max(N, 1);
    const sx = domain.anchor.x + 0.08 * Math.cos(ang);
    const sy = domain.anchor.y + 0.08 * Math.sin(ang);
    const p0 = projectToDomain(domain, sx, sy);
    return {
      seat: target.seat,
      color: target.color,
      x: p0.x,
      y: p0.y,
      targetX: target.x,
      targetY: target.y,
      path: smoothPaths[idx] || [{ x: domain.anchor.x, y: domain.anchor.y }, { x: target.x, y: target.y }],
      wpIdx: 1,
      trail: [{ x: p0.x, y: p0.y }],
      done: false,
    };
  });

  uiState.anim = {
    active: true,
    agents,
    lastTs: performance.now(),
    elapsed: 0,
  };
  updatePlayButton();

  const tick = (now) => {
    if (!uiState || !uiState.anim || !uiState.anim.active) return;
    const dt = Math.min(0.05, Math.max(0.004, (now - uiState.anim.lastTs) / 1000));
    uiState.anim.lastTs = now;
    uiState.anim.elapsed += dt;

    const speed = 5.4;
    const avoidR = 1.05;
    let allDone = true;

    for (let i = 0; i < agents.length; i++) {
      const ag = agents[i];
      if (ag.done) continue;

      const wp = ag.path[Math.min(ag.wpIdx, ag.path.length - 1)];
      let dx = wp.x - ag.x;
      let dy = wp.y - ag.y;
      let dist = Math.hypot(dx, dy);

      while (dist < 0.14 && ag.wpIdx < ag.path.length - 1) {
        ag.wpIdx++;
        const nextWp = ag.path[ag.wpIdx];
        dx = nextWp.x - ag.x;
        dy = nextWp.y - ag.y;
        dist = Math.hypot(dx, dy);
      }

      if (ag.wpIdx >= ag.path.length - 1 && dist < 0.07) {
        ag.x = ag.targetX;
        ag.y = ag.targetY;
        ag.done = true;
        ag.trail.push({ x: ag.x, y: ag.y });
        continue;
      }

      allDone = false;
      let vx = dist > 1e-5 ? (dx / dist) * speed : 0;
      let vy = dist > 1e-5 ? (dy / dist) * speed : 0;

      const distFinal = Math.hypot(ag.targetX - ag.x, ag.targetY - ag.y);
      const steerScale = Math.min(1.0, distFinal / 1.2);
      if (steerScale > 0.05) {
        for (let j = 0; j < agents.length; j++) {
          if (i === j) continue;
          const ox = ag.x - agents[j].x;
          const oy = ag.y - agents[j].y;
          const od = Math.hypot(ox, oy);
          if (od < avoidR) {
            const push = ((avoidR - od) / avoidR) * 3.6 * steerScale;
            if (od > 1e-4) {
              vx += (ox / od) * push;
              vy += (oy / od) * push;
            } else {
              const ang = (2 * Math.PI * i) / Math.max(agents.length, 2);
              vx += Math.cos(ang) * push;
              vy += Math.sin(ang) * push;
            }
          }
        }
      }

      const vMag = Math.hypot(vx, vy);
      if (vMag > speed * 1.25) {
        vx = (vx / vMag) * speed * 1.25;
        vy = (vy / vMag) * speed * 1.25;
      }

      const stepDist = Math.hypot(vx * dt, vy * dt);
      let nx = ag.x + vx * dt;
      let ny = ag.y + vy * dt;
      if (ag.wpIdx >= ag.path.length - 1 && stepDist >= dist) {
        nx = ag.targetX;
        ny = ag.targetY;
      }
      const proj = projectToDomain(domain, nx, ny);
      ag.x = proj.x;
      ag.y = proj.y;

      const lastTrail = ag.trail[ag.trail.length - 1];
      if (!lastTrail || Math.hypot(ag.x - lastTrail.x, ag.y - lastTrail.y) > 0.14) {
        ag.trail.push({ x: ag.x, y: ag.y });
      }
    }

    drawSim();

    if (allDone || uiState.anim.elapsed > 7.5) {
      for (const ag of agents) {
        ag.x = ag.targetX;
        ag.y = ag.targetY;
        ag.done = true;
      }
      uiState.anim.active = false;
      uiState.animRaf = 0;
      updatePlayButton();
      drawSim();
      return;
    }

    uiState.animRaf = requestAnimationFrame(tick);
  };

  uiState.animRaf = requestAnimationFrame(tick);
}

function updateTelemetry() {
  if (!uiState || !uiState.result) return;
  const s = str();
  const m = uiState.result.metrics;
  const ci = uiState.result.cacheInfo;

  const setText = (id, text) => {
    const node = document.getElementById(id);
    if (node) node.textContent = text;
  };
  setText("scatter-m-cells", s.mCells(m.walkableCells));
  setText("scatter-m-ms", s.mMs(m.solveMs));
  setText("scatter-m-stages", s.mStageBreak(m.floodMs, m.sdfMs, m.qpMs, m.astarMs));
  setText("scatter-m-dist", s.mDist(m.minPairDistUnits, m.minPairDistCells));
  setText("scatter-m-wall", s.mWall(m.worstWallUnits, m.worstWallCells));

  const errLegacyEl = document.getElementById("scatter-m-err-legacy");
  if (errLegacyEl) {
    errLegacyEl.textContent = s.mErrLegacy(m.legacyErrors, m.legacyCrossWall, m.legacyBlocked);
    errLegacyEl.classList.toggle("bad", m.legacyErrors > 0);
    errLegacyEl.classList.toggle("ok", m.legacyErrors === 0);
  }
  const errD123El = document.getElementById("scatter-m-err-d123");
  if (errD123El) {
    errD123El.textContent = s.mErrD123(m.d123Errors);
  }

  // Update 3-tier Cache Telemetry Strip
  if (ci) {
    setText("scatter-cache-epoch", s.cacheMapLoads(ci.mapLoads));
    const l1El = document.getElementById("scatter-cache-l1");
    const l2El = document.getElementById("scatter-cache-l2");
    const l3El = document.getElementById("scatter-cache-l3");
    const tipEl = document.getElementById("scatter-cache-tip");

    if (l1El) {
      l1El.textContent = s.cacheL1(ci);
      l1El.dataset.state = ci.l2Hit || ci.l3Hit || (ci.l1Hits > 0 && ci.l1Ffi === 0) ? "hit" : ci.l1Hits > 0 ? "warm" : "miss";
    }
    if (l2El) {
      l2El.textContent = s.cacheL2(ci);
      l2El.dataset.state = ci.l2Hit ? "hit" : "miss";
    }
    if (l3El) {
      l3El.textContent = s.cacheL3(ci);
      l3El.dataset.state = ci.l3Hit ? "hit" : "miss";
    }
    if (tipEl) {
      tipEl.textContent =
        ci.tierHit === "L3"
          ? s.cacheTipL3
          : ci.tierHit === "L2"
          ? s.cacheTipL2
          : ci.tierHit === "L1" || ci.tierHit === "L1_PARTIAL"
          ? s.cacheTipL1
          : s.cacheTipCold;
    }
  }
}

function syncPresetButtons() {
  for (const btn of document.querySelectorAll("[data-scatter-preset]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.scatterPreset === uiState.presetId));
  }
}

function syncModeButtons() {
  for (const btn of document.querySelectorAll("[data-scatter-mode]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.scatterMode === uiState.mode));
  }
  const hint = document.getElementById("scatter-canvas-hint");
  if (hint) {
    const s = str();
    hint.textContent =
      uiState.mode === "draw" ? s.hintDraw : uiState.mode === "erase" ? s.hintErase : s.hintAnchor;
  }
}

function syncSeatButtons() {
  const slider = document.getElementById("scatter-n-slider");
  if (slider) slider.value = String(uiState.seatCount);
  const badge = document.getElementById("scatter-n-val");
  if (badge) badge.textContent = str().seatsCount(uiState.seatCount);
  for (const btn of document.querySelectorAll("[data-scatter-n]")) {
    btn.setAttribute("aria-pressed", String(Number(btn.dataset.scatterN) === uiState.seatCount));
  }
}

function updateCopyLabels() {
  if (!uiState) return;
  const s = str();
  for (const btn of document.querySelectorAll("[data-scatter-preset]")) {
    const pid = btn.dataset.scatterPreset;
    if (s.presets[pid]) btn.textContent = s.presets[pid];
  }
  const noteEl = document.getElementById("scatter-preset-note");
  if (noteEl) noteEl.textContent = s.presetNotes[uiState.presetId] || "";

  const mapText = [
    ["[data-scatter-mode='anchor']", s.modeAnchor],
    ["[data-scatter-mode='draw']", s.modeDraw],
    ["[data-scatter-mode='erase']", s.modeErase],
    ["#scatter-reset-btn", s.btnReset],
    ["#scatter-clear-cache-btn", s.btnClearCache],
    ["#scatter-lbl-flood", s.lblFlood],
    ["#scatter-lbl-sdf", s.lblSdf],
    ["#scatter-lbl-legacy", s.lblLegacy],
    ["#scatter-lbl-paths", s.lblPaths],
  ];
  for (const [sel, val] of mapText) {
    const node = document.querySelector(sel);
    if (node) node.textContent = val;
  }
  syncSeatButtons();
  syncModeButtons();
  updatePlayButton();
  updateTelemetry();
  drawSim();
}

function resizeSimCanvas() {
  if (!uiState || !uiState.canvas) return;
  const wrap = uiState.canvas.parentElement;
  if (!wrap) return;
  const rect = wrap.getBoundingClientRect();
  const w = Math.max(300, Math.floor(rect.width));
  const h = Math.max(220, Math.round((w * GRID_ROWS) / GRID_COLS));
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  uiState.canvas.style.height = `${h}px`;
  uiState.canvas.width = Math.round(w * dpr);
  uiState.canvas.height = Math.round(h * dpr);
  uiState.cssW = w;
  uiState.cssH = h;
  uiState.dpr = dpr;
  drawSim();
}

function drawSim() {
  if (!uiState || !uiState.ctx || !uiState.result) return;
  const { ctx, cssW, cssH, dpr, result, layers, hoverCell, anim } = uiState;
  const { domain, seats, rawPaths, smoothPaths, legacy } = result;
  const s = str();

  ctx.save();
  ctx.scale(dpr, dpr);

  const cellW = cssW / GRID_COLS;
  const cellH = cssH / GRID_ROWS;
  const scale = Math.min(cellW, cellH);

  // 1. Base recessed dark floor
  ctx.fillStyle = "#0c1115";
  ctx.fillRect(0, 0, cssW, cssH);

  // Track unreachable right-chamber centroid for Thin-Wall badge
  let rightUnreachSumX = 0;
  let rightUnreachSumY = 0;
  let rightUnreachCount = 0;

  // Pass 1A: Draw all walkable floor cells (reachable road vs unreachable floor)
  for (let r = 0; r < GRID_ROWS; r++) {
    for (let c = 0; c < GRID_COLS; c++) {
      const idx = cellIndex(c, r);
      if (domain.grid[idx] !== 0) continue;

      const x = c * cellW;
      const y = r * cellH;
      const inDomain = domain.domainMask[idx] === 1;

      if (!inDomain) {
        // Recessed flat floor outside Flood-Fill domain / across thin wall
        ctx.fillStyle = "#10161c";
        ctx.fillRect(x, y, cellW + 0.5, cellH + 0.5);
        ctx.strokeStyle = "rgba(154, 174, 192, 0.09)";
        ctx.lineWidth = 0.85;
        ctx.beginPath();
        ctx.moveTo(x + 1, y + cellH - 1);
        ctx.lineTo(x + cellW - 1, y + 1);
        ctx.stroke();
        if (uiState.presetId === "thin_wall" && c > 18) {
          rightUnreachSumX += c + 0.5;
          rightUnreachSumY += r + 0.5;
          rightUnreachCount++;
        }
      } else {
        // Walkable road inside Flood-Fill connected domain Ω_walk:
        // keep recessed dark ground clearly readable, with subtle translucent floor tint
        ctx.fillStyle = "#0e1714";
        ctx.fillRect(x, y, cellW + 0.5, cellH + 0.5);

        if (layers.sdf) {
          const norm = Math.min(1, domain.sdf[idx] / Math.max(3.2, domain.maxSdf * 0.8));
          const alpha = layers.flood ? 0.07 + 0.21 * norm : 0.05 + 0.17 * norm;
          ctx.fillStyle = `rgba(54, 214, 160, ${alpha.toFixed(3)})`;
          ctx.fillRect(x, y, cellW + 0.5, cellH + 0.5);
        } else if (layers.flood) {
          ctx.fillStyle = "rgba(58, 206, 154, 0.13)";
          ctx.fillRect(x, y, cellW + 0.5, cellH + 0.5);
        }
      }

      // Subtle flat floor tile grid
      ctx.strokeStyle = inDomain ? "rgba(164, 228, 198, 0.08)" : "rgba(160, 180, 196, 0.055)";
      ctx.lineWidth = 0.6;
      ctx.strokeRect(x + 0.3, y + 0.3, cellW - 0.6, cellH - 0.6);

      // Soft cast drop-shadow onto floor below/right of raised walls
      const wallAbove = r > 0 && domain.grid[cellIndex(c, r - 1)] !== 0;
      const wallLeft = c > 0 && domain.grid[cellIndex(c - 1, r)] !== 0;
      if (wallAbove) {
        const sh = Math.min(6, cellH * 0.28);
        const grad = ctx.createLinearGradient(x, y, x, y + sh);
        grad.addColorStop(0, "rgba(0, 0, 0, 0.58)");
        grad.addColorStop(1, "rgba(0, 0, 0, 0)");
        ctx.fillStyle = grad;
        ctx.fillRect(x, y, cellW + 0.5, sh);
      }
      if (wallLeft) {
        const sw = Math.min(6, cellW * 0.28);
        const grad = ctx.createLinearGradient(x, y, x + sw, y);
        grad.addColorStop(0, "rgba(0, 0, 0, 0.45)");
        grad.addColorStop(1, "rgba(0, 0, 0, 0)");
        ctx.fillStyle = grad;
        ctx.fillRect(x, y, sw, cellH + 0.5);
      }

      // Crisp Flood-Fill domain perimeter border where reachable meets unreachable floor
      if (inDomain && layers.flood) {
        ctx.strokeStyle = "rgba(104, 224, 178, 0.72)";
        ctx.lineWidth = 1.65;
        if (r > 0 && domain.domainMask[cellIndex(c, r - 1)] === 0 && domain.grid[cellIndex(c, r - 1)] === 0) {
          ctx.beginPath();
          ctx.moveTo(x, y + 0.8);
          ctx.lineTo(x + cellW, y + 0.8);
          ctx.stroke();
        }
        if (r < GRID_ROWS - 1 && domain.domainMask[cellIndex(c, r + 1)] === 0 && domain.grid[cellIndex(c, r + 1)] === 0) {
          ctx.beginPath();
          ctx.moveTo(x, y + cellH - 0.8);
          ctx.lineTo(x + cellW, y + cellH - 0.8);
          ctx.stroke();
        }
        if (c > 0 && domain.domainMask[cellIndex(c - 1, r)] === 0 && domain.grid[cellIndex(c - 1, r)] === 0) {
          ctx.beginPath();
          ctx.moveTo(x + 0.8, y);
          ctx.lineTo(x + 0.8, y + cellH);
          ctx.stroke();
        }
        if (c < GRID_COLS - 1 && domain.domainMask[cellIndex(c + 1, r)] === 0 && domain.grid[cellIndex(c + 1, r)] === 0) {
          ctx.beginPath();
          ctx.moveTo(x + cellW - 0.8, y);
          ctx.lineTo(x + cellW - 0.8, y + cellH);
          ctx.stroke();
        }
      }
    }
  }

  // Pass 1B: Draw all raised solid stone/masonry walls on top of floor
  for (let r = 0; r < GRID_ROWS; r++) {
    for (let c = 0; c < GRID_COLS; c++) {
      const idx = cellIndex(c, r);
      if (domain.grid[idx] === 0) continue;

      const x = c * cellW;
      const y = r * cellH;

      // Solid stone block body (warm cool-slate masonry, clearly elevated & distinct from dark floor)
      ctx.fillStyle = "#48535c";
      ctx.fillRect(x, y, cellW + 0.5, cellH + 0.5);

      // Subtle brick/masonry mortar seams so walls read instantly as solid blocks
      ctx.strokeStyle = "rgba(18, 24, 29, 0.42)";
      ctx.lineWidth = 0.85;
      const midY = y + cellH * 0.5;
      ctx.beginPath();
      ctx.moveTo(x, midY);
      ctx.lineTo(x + cellW, midY);
      const seamX1 = x + ((r % 2 === 0) ? cellW * 0.5 : cellW * 0.25);
      const seamX2 = x + ((r % 2 === 0) ? cellW * 0.18 : cellW * 0.72);
      ctx.moveTo(seamX1, y);
      ctx.lineTo(seamX1, midY);
      ctx.moveTo(seamX2, midY);
      ctx.lineTo(seamX2, y + cellH);
      ctx.stroke();

      // Subtle top highlight inside each masonry block
      ctx.fillStyle = "rgba(225, 236, 244, 0.08)";
      ctx.fillRect(x + 1, y + 1, cellW - 2, Math.max(2, cellH * 0.22));

      // Crisp stone coping & bevel only on exposed edges facing walkable floor
      const openTop = r > 0 && domain.grid[cellIndex(c, r - 1)] === 0;
      const openBottom = r < GRID_ROWS - 1 && domain.grid[cellIndex(c, r + 1)] === 0;
      const openLeft = c > 0 && domain.grid[cellIndex(c - 1, r)] === 0;
      const openRight = c < GRID_COLS - 1 && domain.grid[cellIndex(c + 1, r)] === 0;

      if (openTop) {
        ctx.fillStyle = "#b8c9d4";
        ctx.fillRect(x, y, cellW + 0.5, 2.2);
      }
      if (openLeft) {
        ctx.fillStyle = "#9fb3c0";
        ctx.fillRect(x, y, 2.0, cellH + 0.5);
      }
      if (openBottom) {
        ctx.fillStyle = "#222a30";
        ctx.fillRect(x, y + cellH - 2.6, cellW + 0.5, 2.6);
        ctx.fillStyle = "#8da2b0";
        ctx.fillRect(x, y + cellH - 3.6, cellW + 0.5, 1.0);
      }
      if (openRight) {
        ctx.fillStyle = "#263038";
        ctx.fillRect(x + cellW - 2.4, y, 2.4, cellH + 0.5);
        ctx.fillStyle = "#8da2b0";
        ctx.fillRect(x + cellW - 3.4, y, 1.0, cellH + 0.5);
      }
    }
  }

  // Bounded 320px (5-cell) Flood-Fill radius guide ring
  if (layers.flood) {
    ctx.save();
    ctx.strokeStyle = "rgba(104, 218, 174, 0.34)";
    ctx.lineWidth = 1.25;
    ctx.setLineDash([6, 4]);
    ctx.beginPath();
    ctx.ellipse(
      domain.anchor.x * cellW,
      domain.anchor.y * cellH,
      domain.floodRadius * cellW,
      domain.floodRadius * cellH,
      0,
      0,
      Math.PI * 2,
    );
    ctx.stroke();
    ctx.restore();
  }

  // Unreachable opposite chamber label on Thin-Wall preset
  if (layers.flood && rightUnreachCount > 30) {
    const ux = (rightUnreachSumX / rightUnreachCount) * cellW;
    const uy = (rightUnreachSumY / rightUnreachCount) * cellH;
    ctx.font = `600 ${Math.max(10, Math.round(scale * 0.54))}px system-ui, sans-serif`;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    const label = s.canvasTagUnreachable;
    const tw = ctx.measureText(label).width + 14;
    ctx.fillStyle = "rgba(16, 22, 24, 0.82)";
    ctx.strokeStyle = "rgba(150, 165, 175, 0.35)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    if (typeof ctx.roundRect === "function") {
      ctx.roundRect(ux - tw / 2, uy - 11, tw, 22, 999);
    } else {
      ctx.rect(ux - tw / 2, uy - 11, tw, 22);
    }
    ctx.fill();
    ctx.stroke();
    ctx.fillStyle = "#9fb0b8";
    ctx.fillText(label, ux, uy + 0.5);
  }

  // Partition wall label on Thin-Wall preset so wall vs floor reads at a glance
  if (uiState.presetId === "thin_wall" && domain.grid[cellIndex(18, 3)] !== 0 && domain.grid[cellIndex(18, 4)] !== 0) {
    const wx = 18.5 * cellW;
    const wy = 3.2 * cellH;
    ctx.save();
    ctx.font = `700 ${Math.max(10, Math.round(scale * 0.48))}px system-ui, sans-serif`;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    const wLabel = s.canvasTagWall;
    const wTw = ctx.measureText(wLabel).width + 14;
    ctx.fillStyle = "rgba(32, 40, 46, 0.94)";
    ctx.strokeStyle = "#b8c9d4";
    ctx.lineWidth = 1.2;
    ctx.beginPath();
    if (typeof ctx.roundRect === "function") {
      ctx.roundRect(wx - wTw / 2, wy - 10, wTw, 20, 999);
    } else {
      ctx.rect(wx - wTw / 2, wy - 10, wTw, 20);
    }
    ctx.fill();
    ctx.stroke();
    ctx.fillStyle = "#e6eff5";
    ctx.fillText(wLabel, wx, wy + 0.5);
    ctx.restore();
  }

  // 2. Legacy Fixed-Ring Comparison Overlay
  if (layers.legacy) {
    const ax = domain.anchor.x * cellW;
    const ay = domain.anchor.y * cellH;
    ctx.save();
    ctx.strokeStyle = "rgba(239, 94, 91, 0.42)";
    ctx.lineWidth = 1.4;
    ctx.setLineDash([5, 5]);
    ctx.beginPath();
    ctx.ellipse(ax, ay, legacy.radius * cellW, legacy.radius * cellH, 0, 0, Math.PI * 2);
    ctx.stroke();
    ctx.setLineDash([]);

    for (const lp of legacy.points) {
      const lx = lp.x * cellW;
      const ly = lp.y * cellH;
      if (lp.status !== "ok") {
        ctx.strokeStyle = lp.status === "cross_wall" ? "rgba(255, 86, 86, 0.55)" : "rgba(239, 128, 71, 0.45)";
        ctx.lineWidth = 1.25;
        ctx.setLineDash([3, 3]);
        ctx.beginPath();
        ctx.moveTo(ax, ay);
        ctx.lineTo(lx, ly);
        ctx.stroke();
        ctx.setLineDash([]);

        const sz = Math.max(5.5, scale * 0.3);
        ctx.fillStyle = "rgba(58, 18, 20, 0.88)";
        ctx.beginPath();
        ctx.arc(lx, ly, sz + 3, 0, Math.PI * 2);
        ctx.fill();
        ctx.strokeStyle = "#ff5b57";
        ctx.lineWidth = 2.2;
        ctx.beginPath();
        ctx.moveTo(lx - sz, ly - sz);
        ctx.lineTo(lx + sz, ly + sz);
        ctx.moveTo(lx + sz, ly - sz);
        ctx.lineTo(lx - sz, ly + sz);
        ctx.stroke();
      } else {
        ctx.strokeStyle = "rgba(239, 94, 91, 0.45)";
        ctx.lineWidth = 1.3;
        ctx.beginPath();
        ctx.arc(lx, ly, Math.max(3.5, scale * 0.18), 0, Math.PI * 2);
        ctx.stroke();
      }
    }
    ctx.restore();
  }

  // 3. A* Raw Grid Hints & LOS Pulled Trajectories
  if (layers.paths) {
    for (let i = 0; i < seats.length; i++) {
      const raw = rawPaths[i];
      const smooth = smoothPaths[i];
      const seat = seats[i];

      if (raw && raw.length > 1) {
        ctx.save();
        ctx.strokeStyle = "rgba(184, 232, 198, 0.18)";
        ctx.lineWidth = 1.1;
        ctx.setLineDash([2, 3]);
        ctx.beginPath();
        ctx.moveTo(raw[0].x * cellW, raw[0].y * cellH);
        for (let k = 1; k < raw.length; k++) {
          ctx.lineTo(raw[k].x * cellW, raw[k].y * cellH);
        }
        ctx.stroke();
        ctx.restore();
      }

      if (smooth && smooth.length > 1) {
        ctx.save();
        ctx.strokeStyle = seat.color;
        ctx.globalAlpha = 0.72;
        ctx.lineWidth = 2.1;
        ctx.lineCap = "round";
        ctx.lineJoin = "round";
        ctx.beginPath();
        ctx.moveTo(smooth[0].x * cellW, smooth[0].y * cellH);
        for (let k = 1; k < smooth.length; k++) {
          ctx.lineTo(smooth[k].x * cellW, smooth[k].y * cellH);
        }
        ctx.stroke();

        ctx.fillStyle = seat.color;
        for (let k = 1; k < smooth.length - 1; k++) {
          ctx.beginPath();
          ctx.arc(smooth[k].x * cellW, smooth[k].y * cellH, 2.6, 0, Math.PI * 2);
          ctx.fill();
        }
        ctx.restore();
      }
    }
  }

  // 4. Anchor x_0 crosshair
  {
    const ax = domain.anchor.x * cellW;
    const ay = domain.anchor.y * cellH;
    const ar = Math.max(7, scale * 0.38);
    ctx.save();
    ctx.strokeStyle = "#e4bd84";
    ctx.fillStyle = "rgba(228, 189, 132, 0.2)";
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.arc(ax, ay, ar, 0, Math.PI * 2);
    ctx.fill();
    ctx.stroke();
    ctx.beginPath();
    ctx.moveTo(ax - ar - 4, ay);
    ctx.lineTo(ax + ar + 4, ay);
    ctx.moveTo(ax, ay - ar - 4);
    ctx.lineTo(ax, ay + ar + 4);
    ctx.stroke();

    ctx.font = `700 ${Math.max(10, Math.round(scale * 0.48))}px system-ui, sans-serif`;
    ctx.textAlign = "center";
    ctx.textBaseline = "bottom";
    ctx.fillStyle = "#f2ddb3";
    ctx.fillText(s.canvasTagAnchor, ax, ay - ar - 4);
    ctx.restore();
  }

  // 5. Target slot rings & trails during scatter playback
  if (anim && anim.agents) {
    for (const seat of seats) {
      const sx = seat.x * cellW;
      const sy = seat.y * cellH;
      const sr = Math.max(7, scale * 0.38);
      ctx.save();
      ctx.strokeStyle = seat.color;
      ctx.globalAlpha = 0.5;
      ctx.lineWidth = 1.5;
      ctx.setLineDash([3, 3]);
      ctx.beginPath();
      ctx.arc(sx, sy, sr, 0, Math.PI * 2);
      ctx.stroke();
      ctx.restore();
    }
    for (const ag of anim.agents) {
      if (ag.trail.length < 2) continue;
      ctx.save();
      ctx.strokeStyle = ag.color;
      ctx.globalAlpha = 0.42;
      ctx.lineWidth = 3.2;
      ctx.lineCap = "round";
      ctx.beginPath();
      ctx.moveTo(ag.trail[0].x * cellW, ag.trail[0].y * cellH);
      for (let k = 1; k < ag.trail.length; k++) {
        ctx.lineTo(ag.trail[k].x * cellW, ag.trail[k].y * cellH);
      }
      ctx.stroke();
      ctx.restore();
    }
  }

  // 6. Seats
  const renderList = anim && anim.agents ? anim.agents : seats;
  const seatR = Math.max(8, scale * 0.42);
  for (const item of renderList) {
    const sx = item.x * cellW;
    const sy = item.y * cellH;
    ctx.save();
    ctx.fillStyle = item.color;
    ctx.globalAlpha = 0.22;
    ctx.beginPath();
    ctx.arc(sx, sy, seatR + 4.5, 0, Math.PI * 2);
    ctx.fill();

    ctx.globalAlpha = 1;
    ctx.fillStyle = "#0e1713";
    ctx.strokeStyle = item.color;
    ctx.lineWidth = 2.4;
    ctx.beginPath();
    ctx.arc(sx, sy, seatR, 0, Math.PI * 2);
    ctx.fill();
    ctx.stroke();

    ctx.fillStyle = "#f2eee3";
    ctx.font = `750 ${Math.max(9, Math.round(scale * 0.44))}px system-ui, sans-serif`;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText(`S${item.seat}`, sx, sy + 0.5);
    ctx.restore();
  }

  // 7. Hover cell indicator
  if (hoverCell && inBounds(hoverCell.c, hoverCell.r)) {
    const hx = hoverCell.c * cellW;
    const hy = hoverCell.r * cellH;
    ctx.save();
    ctx.strokeStyle =
      uiState.mode === "draw"
        ? "rgba(240, 125, 71, 0.85)"
        : uiState.mode === "erase"
        ? "rgba(104, 218, 174, 0.85)"
        : "rgba(228, 189, 132, 0.85)";
    ctx.lineWidth = 1.8;
    ctx.strokeRect(hx + 1, hy + 1, cellW - 2, cellH - 2);
    ctx.restore();
  }

  ctx.restore();
}

function getGridPointFromEvent(ev) {
  const rect = uiState.canvas.getBoundingClientRect();
  const x = ((ev.clientX - rect.left) / rect.width) * GRID_COLS;
  const y = ((ev.clientY - rect.top) / rect.height) * GRID_ROWS;
  return {
    x: Math.max(0.5, Math.min(GRID_COLS - 0.5, x)),
    y: Math.max(0.5, Math.min(GRID_ROWS - 0.5, y)),
    c: Math.max(0, Math.min(GRID_COLS - 1, Math.floor(x))),
    r: Math.max(0, Math.min(GRID_ROWS - 1, Math.floor(y))),
  };
}

function applyPointerAction(ev, isDrag) {
  const pt = getGridPointFromEvent(ev);
  uiState.hoverCell = { c: pt.c, r: pt.r };

  if (uiState.mode === "anchor") {
    if (!isBlockedCell(uiState.grid, pt.c, pt.r)) {
      stopAnimation();
      const prev = uiState.result ? uiState.result.seats : null;
      uiState.anchor = { x: pt.x, y: pt.y };
      recompute(prev);
    }
    return;
  }

  if (pt.c <= 0 || pt.c >= GRID_COLS - 1 || pt.r <= 0 || pt.r >= GRID_ROWS - 1) return;
  const idx = cellIndex(pt.c, pt.r);
  const newVal = uiState.mode === "draw" ? 1 : 0;
  if (uiState.grid[idx] === newVal) return;

  if (newVal === 1) {
    let openCount = 0;
    for (let i = 0; i < uiState.grid.length; i++) {
      if (uiState.grid[i] === 0) openCount++;
      if (openCount >= 2) break;
    }
    if (openCount < 2) return;
  }

  stopAnimation();
  uiState.grid[idx] = newVal;
  // Mutating terrain topology increments MapLoads and invalidates all 3 cache tiers
  uiState.cache.invalidate(true);
  const prev = !isDrag && uiState.result ? uiState.result.seats : null;
  recompute(prev);
}

export function refreshScatterLanguage() {
  if (!uiState) return;
  updateCopyLabels();
}

export function initScatterDemo(getLang) {
  const canvas = document.getElementById("scatter-canvas");
  if (!canvas) return;

  uiState = {
    getLang,
    canvas,
    ctx: canvas.getContext("2d"),
    cssW: 720,
    cssH: 480,
    dpr: 1,
    initialized: false,
    presetId: "thin_wall",
    grid: null,
    anchor: { x: 17.75, y: 12.0 },
    seatCount: 6,
    mode: "anchor",
    cache: new ScatterCache({ l2Cap: 16, l3Cap: 32 }),
    layers: {
      flood: true,
      sdf: true,
      legacy: true,
      paths: true,
    },
    result: null,
    hoverCell: null,
    pointerDown: false,
    anim: null,
    animRaf: 0,
  };

  for (const btn of document.querySelectorAll("[data-scatter-preset]")) {
    btn.addEventListener("click", () => loadPreset(btn.dataset.scatterPreset, { keepCount: true }));
  }

  for (const btn of document.querySelectorAll("[data-scatter-n]")) {
    btn.addEventListener("click", () => {
      uiState.seatCount = Number(btn.dataset.scatterN);
      stopAnimation();
      syncSeatButtons();
      recompute(null);
    });
  }

  const slider = document.getElementById("scatter-n-slider");
  if (slider) {
    slider.addEventListener("input", () => {
      uiState.seatCount = Math.max(2, Math.min(12, Number(slider.value) || 4));
      stopAnimation();
      syncSeatButtons();
      recompute(null);
    });
  }

  for (const btn of document.querySelectorAll("[data-scatter-mode]")) {
    btn.addEventListener("click", () => {
      uiState.mode = btn.dataset.scatterMode;
      syncModeButtons();
    });
  }

  const resetBtn = document.getElementById("scatter-reset-btn");
  if (resetBtn) {
    resetBtn.addEventListener("click", () => loadPreset(uiState.presetId, { keepCount: true }));
  }

  const clearCacheBtn = document.getElementById("scatter-clear-cache-btn");
  if (clearCacheBtn) {
    clearCacheBtn.addEventListener("click", () => {
      stopAnimation();
      uiState.cache.invalidate(true);
      recompute(null);
    });
  }

  const playBtn = document.getElementById("scatter-play-btn");
  if (playBtn) {
    playBtn.addEventListener("click", () => startScatterAnimation());
  }

  const layerBindings = [
    ["scatter-chk-flood", "flood"],
    ["scatter-chk-sdf", "sdf"],
    ["scatter-chk-legacy", "legacy"],
    ["scatter-chk-paths", "paths"],
  ];
  for (const [id, key] of layerBindings) {
    const chk = document.getElementById(id);
    if (chk) {
      chk.checked = uiState.layers[key];
      chk.addEventListener("change", () => {
        uiState.layers[key] = chk.checked;
        drawSim();
      });
    }
  }

  canvas.addEventListener("pointerdown", (ev) => {
    uiState.pointerDown = true;
    canvas.setPointerCapture(ev.pointerId);
    applyPointerAction(ev, false);
  });
  canvas.addEventListener("pointermove", (ev) => {
    if (uiState.pointerDown) {
      applyPointerAction(ev, true);
    } else {
      const pt = getGridPointFromEvent(ev);
      uiState.hoverCell = { c: pt.c, r: pt.r };
      drawSim();
    }
  });
  canvas.addEventListener("pointerup", (ev) => {
    uiState.pointerDown = false;
    if (canvas.hasPointerCapture(ev.pointerId)) canvas.releasePointerCapture(ev.pointerId);
  });
  canvas.addEventListener("pointerleave", () => {
    uiState.pointerDown = false;
    uiState.hoverCell = null;
    drawSim();
  });

  window.addEventListener("resize", resizeSimCanvas);

  loadPreset("thin_wall", { keepCount: true });
  resizeSimCanvas();
}
