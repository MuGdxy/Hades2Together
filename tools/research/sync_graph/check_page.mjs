// Browser-free self-check of the graph page: node check_page.mjs <dir with graph.html + graph.json>
// - graph.json: unique ids, every edge's ends exist with the right kinds, action class = write-set rule
//   (display layer excluded), map-reach states only touched from their segment (D073)
// - violations (D076): known kind, nodes/edges exist, desc and trace present
// - graph.html: inline script compiles, no external URLs (no CDN), every element id the script uses exists
import { readFileSync } from "node:fs";
import { join } from "node:path";

const dir = process.argv[2] || ".";
const errs = [];
const g = JSON.parse(readFileSync(join(dir, "graph.json"), "utf8"));
const N = new Map();
for (const n of g.nodes) { if (N.has(n.id)) errs.push(`duplicate node ${n.id}`); N.set(n.id, n); }
const ENDS = { read: ["state", "action"], write: ["action", "state"], barrier: ["sync", "action"], conflict: ["action", "action"], fence: ["action", "action"] };
// D076: edges named by an out_of_bounds_write violation are the finding, not a malformed graph
const OOB = new Set((g.violations || []).filter(v => v.kind === "out_of_bounds_write").flatMap(v => v.edges || []));
const W = new Map([...N.values()].filter(n => n.kind === "action").map(n => [n.id, []]));
for (const e of g.edges) {
  const a = N.get(e.from), b = N.get(e.to);
  if (!a || !b) { errs.push(`edge ${e.id}: missing endpoint`); continue; }
  const want = ENDS[e.kind];
  if (!want || a.kind !== want[0] || b.kind !== want[1]) errs.push(`edge ${e.id}: ${e.kind} ${a.kind}->${b.kind}`);
  if (!e.desc) errs.push(`edge ${e.id}: no desc`);
  if (e.kind === "write" && b.layer !== "display") W.get(a.id).push(b);
  if (e.kind === "read" || e.kind === "write") {
    const [act, st] = e.kind === "read" ? [b, a] : [a, b];
    if (st.reach?.startsWith("map:") && act.segment !== st.reach.slice(4) && !OOB.has(e.id)) errs.push(`edge ${e.id}: ${st.id} reachable only in ${st.reach.slice(4)}, action in ${act.segment}`);
  }
}
for (const [id, ws] of W) {
  const world = ws.filter(s => s.partition === "world" || s.partition === "unknown");
  const cls = !world.length ? 1 : world.some(s => s.partition === "unknown" || s.merge === "exclusive") ? 3 : 2;
  if (N.get(id).class !== cls) errs.push(`${id}: class ${N.get(id).class}, write set gives ${cls}`);
  if (!N.get(id).serial) errs.push(`${id}: no serial reason`);
}
const EIDS = new Set(g.edges.map(e => e.id));
const VK = ["cycle", "out_of_bounds_write", "missing_barrier", "uncommitted_visible", "other"];
for (const v of g.violations || []) {
  if (!VK.includes(v.kind)) errs.push(`${v.id}: violation kind ${v.kind}`);
  for (const n of v.nodes || []) if (!N.has(n)) errs.push(`${v.id}: node ${n} missing`);
  for (const e of v.edges || []) if (!EIDS.has(e)) errs.push(`${v.id}: edge ${e} missing`);
  if (!v.desc || !Array.isArray(v.trace)) errs.push(`${v.id}: desc/trace`);
}
for (const n of N.values()) for (const f of ["label", "desc"]) if (typeof n[f] !== "string") errs.push(`${n.id}: ${f}`);

const html = readFileSync(join(dir, "graph.html"), "utf8");
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)];
if (scripts.some(m => /src=/.test(m[1] || ""))) errs.push("graph.html loads an external script");
if (/(href|src)=["']https?:/i.test(html) || /@import|url\(\s*["']?https?:/i.test(html)) errs.push("graph.html references an external URL");
for (const m of scripts) { try { new Function(m[2]); } catch (e) { errs.push(`script syntax: ${e.message}`); } }
const ids = new Set([...html.matchAll(/\sid="([^"]+)"/g)].map(m => m[1]));
for (const m of html.matchAll(/getElementById\("([^"]+)"\)/g)) if (!ids.has(m[1])) errs.push(`getElementById("${m[1]}") has no element`);
const opens = (html.match(/<(div|aside|header|fieldset|svg|g|main|section)\b/g) || []).length;
const closes = (html.match(/<\/(div|aside|header|fieldset|svg|g|main|section)>/g) || []).length;
// template strings in the script also contain tags; compare only the static markup outside <script>
const markup = html.replace(/<script[\s\S]*?<\/script>/g, "");
const o2 = (markup.match(/<(div|aside|header|fieldset|svg|g|section)\b/g) || []).length;
const c2 = (markup.match(/<\/(div|aside|header|fieldset|svg|g|section)>/g) || []).length;
if (o2 !== c2) errs.push(`markup: ${o2} opening vs ${c2} closing container tags`);

const c = g.meta?.counts || {};
for (const e of errs) console.log("ERROR", e);
console.log(`${dir}: ${errs.length ? errs.length + " errors" : "OK"} (${c.action} actions, ${c.state} states, ${c.sync} sync, ${g.edges.length} edges, ` +
  `${g.edges.filter(e => e.kind === "conflict").length} conflict, ${(g.violations || []).length} violations, sample=${!!g.meta?.sample}; scripts=${scripts.length}, opens/closes=${opens}/${closes})`);
process.exit(errs.length ? 1 : 0);
