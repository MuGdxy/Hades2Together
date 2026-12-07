-- D125 / D126: Declarative Canonical Action Basis (规范动作基) & H2T CLI
-- operation registry:
--   legible       Class A — Canonical Action Basis (basis = true, {I} a {I}):
--                 orthogonal player-facing / showcase-safe atomic actions that
--                 preserve global state invariant I (CanonicalInvariant.check)
--                 and the 5-dimension legibility contract (animation, physical
--                 velocity, VFX/SFX, facing, input-lock state).
--   staging_only  Class B — Pre-record / offline test setup primitives that
--                 MUST NOT be triggered on camera during human-facing demos.
--   readback      Class R — Read-only inspection / telemetry commands (zero
--                 world effect; safe at any point).
--
-- Used by tools/testpkg/seatnav.lua, tools/testpkg/init.lua, and offline tests.
-- Reference specification: docs/design/d125-human-legible-actions.md.

local Legible = {}

Legible.CLASSES = {
  legible = "A: Canonical Action Basis ({I} a {I}, 5D legible, showcase-safe)",
  staging_only = "B: Pre-record / offline debug staging only (never on camera)",
  readback = "R: Read-only diagnostics / status query",
}

-- Canonical registry keyed by "<head>" or "<head> <subcommand>".
Legible.REGISTRY = {
  -- ---------------------------------------- Class A: Canonical Action Basis
  ["input"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; target seat unlocked (seatInputBlock=none) on open walkable path",
    postcondition = "I holds; hero moved/acted with real physics velocity, zero lock leak, synced within posEps/angleEps",
    anim = "MelinoeRun / retail weapon & dash clips driven by real PlayerUnit velocity",
    velocity = "Physical stick velocity on open walkable path (no wall grinding)",
    fx = "Retail footsteps, weapon trails, dash VFX/SFX",
    facing = "Matches travel or explicit aim vector",
    lock = "Unlocked (seatInputBlock=none)",
  },
  ["use"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; interactable target in range of seat hero",
    postcondition = "I holds; interact presentation completed and retail input lock cleanly released",
    anim = "Retail interact / pickup / exit presentation",
    velocity = "Stationary or retail scripted approach",
    fx = "Retail interact glow, pickup VFX/SFX",
    facing = "Faces interact target",
    lock = "Unlocked before press; retail lock during presentation",
  },
  ["reward take"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; room reward present and interactable for seat",
    postcondition = "I holds once menu closes (or scoped menu lock active on claiming seat only)",
    anim = "Retail boon/reward pickup presentation",
    velocity = "Zero during pickup/menu",
    fx = "Olympian light pillar, boon VFX/SFX",
    facing = "Faces reward",
    lock = "Per-seat menu/pickup block",
  },
  ["reward choose"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Seat has open boon/reward selection menu with valid choice index",
    postcondition = "I holds; boon granted to seat, menu closed, per-seat lock released",
    anim = "Retail boon selection & close animation",
    velocity = "Zero while menu open",
    fx = "Boon accept flash & god chime",
    facing = "Preserved",
    lock = "Releases per-seat menu lock on close",
  },
  ["boon"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Seat has open boon selection menu with valid slot",
    postcondition = "I holds; boon granted to seat and per-seat menu lock released",
    anim = "Scoped form of reward choose",
    velocity = "Zero while menu open",
    fx = "Boon accept flash & god chime",
    facing = "Preserved",
    lock = "Releases per-seat menu lock on close",
  },
  ["exit start"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; exit door unlocked and ReadyToUse",
    postcondition = "I holds; exit vote active without holding movement locks",
    anim = "Retail exit vote UI + countdown",
    velocity = "Free until consensus/timeout",
    fx = "Door highlight + vote chime",
    facing = "Faces door on interact",
    lock = "Unlocked during vote; seatNav/room lock on leave",
  },
  ["exit confirm"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; active exit vote pending for seat",
    postcondition = "I holds after room entry; GatherAtDoor walk/VFX fallback and room transition locks cleared",
    anim = "Consensus walk/gather + LeaveRoom door transition",
    velocity = "Real physical A* walk (SeatNavMove) when gathering",
    fx = "Door open VFX/SFX + TeleportAction if distant fallback",
    facing = "Faces travel/door",
    lock = "seatNav lock during gather, room transition lock on leave",
  },
  ["exit cancel"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Active exit vote pending",
    postcondition = "I holds; vote cancelled and all seats remain unlocked",
    anim = "Vote overlay dismissed",
    velocity = "Free",
    fx = "UI cancel SFX",
    facing = "Preserved",
    lock = "Unlocked",
  },
  ["talk use"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; eligible NPC interactable in room",
    postcondition = "I holds upon dialogue completion; talk lock scoped and released on end",
    anim = "Retail NPC dialogue presentation & portraits",
    velocity = "Zero during dialogue",
    fx = "Portrait + speech audio/subtitles",
    facing = "Faces NPC",
    lock = "talk lock on participating seat(s)",
  },
  ["talk advance"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Shared dialogue active on participating seat",
    postcondition = "I holds when dialogue closes; talk lock cleanly released",
    anim = "Advances retail dialogue line",
    velocity = "Zero",
    fx = "Voice cue / UI click",
    facing = "Faces NPC",
    lock = "talk lock until dialogue ends",
  },
  ["talk vote"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Mainline dialogue choice prompt active",
    postcondition = "I holds once choice resolves and dialogue closes; talk lock released",
    anim = "Mainline dialogue choice vote",
    velocity = "Zero",
    fx = "Choice highlight & confirm SFX",
    facing = "Faces NPC",
    lock = "talk lock until resolved",
  },
  ["cutscene skip"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Locking cutscene barrier active",
    postcondition = "I holds once consensus reached; cutsceneBarrier lock cleared across all seats",
    anim = "Retail Skip Cutscene confirmation / barrier exit",
    velocity = "Zero",
    fx = "UI skip feedback",
    facing = "Preserved",
    lock = "cutsceneBarrier (combat-only) -> released on consensus",
  },
  ["cutscene done"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Locking cutscene barrier active",
    postcondition = "I holds once all online seats report done; cutsceneBarrier lock cleared",
    anim = "Natural cutscene completion",
    velocity = "Zero",
    fx = "Retail cutscene outro",
    facing = "Preserved",
    lock = "cutsceneBarrier -> released when all seats done",
  },
  ["runclear close"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "RunClear victory screen open",
    postcondition = "I holds; RunClear closed and menu lock released",
    anim = "Dismisses retail RunClear victory screen",
    velocity = "Zero",
    fx = "UI close SFX",
    facing = "Preserved",
    lock = "Menu lock -> released",
  },
  ["buy start"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; co-op world upgrade station available",
    postcondition = "I holds after buy resolves or cancels; purchase prompt clean",
    anim = "Co-op world upgrade consensus prompt",
    velocity = "Zero during prompt",
    fx = "Cauldron / purchase UI SFX",
    facing = "Faces station",
    lock = "Menu/vote prompt",
  },
  ["buy confirm"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Pending co-op world upgrade prompt with sufficient per-seat resources",
    postcondition = "I holds; world upgrade applied and all locks released",
    anim = "Completes world upgrade purchase",
    velocity = "Zero",
    fx = "Retail cauldron incantation VFX/SFX",
    facing = "Faces station",
    lock = "Released on finish",
  },
  ["buy cancel"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "Pending co-op world upgrade prompt",
    postcondition = "I holds; prompt dismissed and all seats unlocked",
    anim = "Cancels purchase prompt",
    velocity = "Free",
    fx = "UI cancel SFX",
    facing = "Preserved",
    lock = "Unlocked",
  },
  ["gift"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; giftable NPC in range with gift currency available",
    postcondition = "I holds; gift presentation finished and talk lock released",
    anim = "Retail NPC gift presentation",
    velocity = "Zero during gift",
    fx = "Gift icon & affinity VFX/SFX",
    facing = "Faces NPC",
    lock = "talk / presentation lock",
  },
  ["appearance"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; valid seat and costume/tint/ring spec",
    postcondition = "I holds; visual costume/tint/ring synced without altering locks or physics",
    anim = "D120 per-seat costume/tint/ring update",
    velocity = "Preserved",
    fx = "GrannyTexture costume + outline + seat ring",
    facing = "Preserved",
    lock = "Unlocked",
  },
  ["seatnav overlap"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; >= 2 online heroes in connected walkable room domain",
    postcondition = "I holds; heroes dispersed to connected scatter spots, facing aligned, seatNav lock & H2TSeatNav phasing cleared, dual-window synced & still",
    anim = "Both authority and guest run with real MelinoeRun velocity (zero slide)",
    velocity = "Closed-loop A* steering (authority) + 60Hz localPad / Move/Stop (guest)",
    fx = "Footsteps + temporary H2TSeatNav phasing; TeleportAction only on fallback",
    facing = "Matches physical velocity direction; aligns on settle within heading jitter",
    lock = "Unified seatInputBlock=seatNav during dispersal; released on arrival",
  },
  ["seatnav gather"] = {
    class = "legible",
    basis = true,
    invariant = "I",
    precondition = "I holds; exit door exists and approachDist == 0 (no pre-staging teleport)",
    postcondition = "I holds; heroes gathered at door facing exit, seatNav lock & H2TSeatNav phasing cleared, dual-window synced & still",
    anim = "Real MelinoeRun A* walk to exit door scatter spots (approachDist=0 only)",
    velocity = "Closed-loop A* steering (authority) + 60Hz localPad / Move/Stop (guest)",
    fx = "Footsteps; TeleportAction.run (3-stage VFX+SFX) if distant fallback",
    facing = "Matches physical velocity direction; aligns toward exit door on settle",
    lock = "Unified seatInputBlock=seatNav during walk; released on arrival",
  },

  -- -------------------------------------------------- Class B: Staging Only
  ["seatnav spawnoverlap"] = {
    class = "staging_only",
    reason = "Teleports all seats to exact 0px overlap on room spawn for pre-record setup",
  },
  ["seatnav stage-gather"] = {
    class = "staging_only",
    reason = "Pre-record staging teleport to a target distance from the exit door",
  },
  ["teleport"] = {
    class = "staging_only",
    reason = "Arbitrary CLI coordinate teleport (uses TeleportAction.run VFX/SFX, still staging-only unless explicitly demonstrating D100 teleport)",
  },
  ["npc spawn"] = { class = "staging_only", reason = "Spawns arbitrary NPC for dialogue pre-state" },
  ["npc queue"] = { class = "staging_only", reason = "Forces NPC next text lines for pre-state" },
  ["npc play"] = { class = "staging_only", reason = "Forces room-event dialogue playback" },
  ["npc bring"] = { class = "staging_only", reason = "Teleports seat next to NPC (now via TeleportAction.run)" },
  ["mainline"] = { class = "staging_only", reason = "Overrides mainline choice classification for tests" },
  ["env kill-all"] = { class = "staging_only", reason = "Instant-kills all hostiles to clear room for staging" },
  ["env keep-one"] = { class = "staging_only", reason = "Instant-kills all but one hostile for staging" },
  ["env cage"] = { class = "staging_only", reason = "Force-opens Fields reward cage for staging" },
  ["env wheel"] = { class = "staging_only", reason = "Force-uses ship wheel without vote for staging" },
  ["enemy lock"] = { class = "staging_only", reason = "Locks enemy position, knockback, and AI/attacks as a stationary combat test target" },
  ["enemy unlock"] = { class = "staging_only", reason = "Restores locked enemy AI, movement, and knockback" },
  ["enemy spawn"] = { class = "staging_only", reason = "Spawns an enemy unit in the loaded room for combat testing" },
  ["enter"] = { class = "staging_only", reason = "Direct map load without run progression" },
  ["reset"] = { class = "staging_only", reason = "Hard room/run reset & preset injection" },
  ["state"] = { class = "staging_only", reason = "Direct Lua state set/apply for milestone pre-states" },
  ["god"] = { class = "staging_only", reason = "Invulnerability cheat for test harness" },
  ["godkeep"] = { class = "staging_only", reason = "Persistent invulnerability toggle for test harness" },
  ["weapon"] = { class = "staging_only", reason = "Direct weapon equip for pre-state" },
  ["trait"] = { class = "staging_only", reason = "Direct boon/trait grant or removal for pre-state" },
  ["wallet set"] = { class = "staging_only", reason = "Direct currency injection for pre-state" },
  ["burn"] = { class = "staging_only", reason = "Direct status stack injection for parity test" },
  ["mana"] = { class = "staging_only", reason = "Direct mana delta injection for parity test" },
  ["rerolls"] = { class = "staging_only", reason = "Direct reroll injection for parity test" },
  ["seatfield"] = { class = "staging_only", reason = "Direct per-seat field mutation for P4 test" },
  ["seatblock"] = { class = "staging_only", reason = "Synthetic input block injection for P7 test" },
  ["fault"] = { class = "staging_only", reason = "Synthetic script fault injection for shotiso test" },
  ["effect"] = { class = "staging_only", reason = "Direct effect injection for bossmp test" },
  ["boss"] = { class = "staging_only", reason = "Boss phase/HP jump for milestone tests" },
  ["runclear open"] = { class = "staging_only", reason = "Forces RunClear screen open without clearing run" },
  ["story initiator"] = { class = "staging_only", reason = "Sets flashback initiator seat for pre-state" },
  ["perseat"] = { class = "staging_only", reason = "Direct checkpoint save/load test controls" },
  ["cutscene start"] = { class = "staging_only", reason = "Synthetic cutscene barrier trigger" },
  ["presdemo"] = { class = "staging_only", reason = "Synthetic D099 presentation mirror test emitter" },
  ["serialtrace"] = { class = "staging_only", reason = "Runtime serializability trace & fault injection" },
  ["aggro force"] = { class = "staging_only", reason = "Forces enemy aggro target for P5 test" },
  ["player add"] = { class = "staging_only", reason = "Adds synthetic fake seat" },
  ["player remove"] = { class = "staging_only", reason = "Marks seat offline" },

  -- ------------------------------------------------------ Class R: Readback
  ["help"] = { class = "readback" },
  ["enemy list"] = { class = "readback" },
  ["status"] = { class = "readback" },
  ["players"] = { class = "readback" },
  ["player list"] = { class = "readback" },
  ["config"] = { class = "readback" },
  ["reward list"] = { class = "readback" },
  ["exit status"] = { class = "readback" },
  ["runclear status"] = { class = "readback" },
  ["cutscene status"] = { class = "readback" },
  ["talk status"] = { class = "readback" },
  ["seatctx status"] = { class = "readback" },
  ["seatctx integrity"] = { class = "readback" },
  ["use list"] = { class = "readback" },
  ["aggro status"] = { class = "readback" },
  ["scale status"] = { class = "readback" },
  ["wallet"] = { class = "readback" },
  ["buy status"] = { class = "readback" },
  ["gift status"] = { class = "readback" },
  ["h2tsave status"] = { class = "readback" },
  ["h2tsave digests"] = { class = "readback" },
  ["appearance status"] = { class = "readback" },
  ["npc list"] = { class = "readback" },
  ["seatnav status"] = { class = "readback" },
  ["seatnav actions"] = { class = "readback" },
  ["seatnav invariant"] = { class = "readback" },
  ["bossmp status"] = { class = "readback" },
}

-- Classifies a command string or token list: returns class ("legible" |
-- "staging_only" | "readback" | "unknown"), matchedKey, spec.
function Legible.classify(wordsOrLine)
  local words = wordsOrLine
  if type(wordsOrLine) == "string" then
    words = {}
    for w in wordsOrLine:gmatch("%S+") do words[#words + 1] = w end
  end
  if type(words) ~= "table" or #words == 0 then return "unknown", nil, nil end
  local head = words[1]
  local sub = words[2]
  -- Special rule: `seatnav gather <timeout> <approachDist>` with approachDist > 0
  -- performs a pre-staging teleport before walking, so it is staging_only!
  if head == "seatnav" and sub == "gather" then
    local approachDist = tonumber(words[4] or "")
    if approachDist and approachDist > 0 then
      return "staging_only", "seatnav gather (approachDist>0)", {
        class = "staging_only",
        reason = "approachDist>0 teleports heroes before GatherAtDoor; split into pre-record `seatnav stage-gather` + on-camera `seatnav gather`",
      }
    end
  end
  if sub then
    local pair = head .. " " .. sub
    local entry = Legible.REGISTRY[pair]
    if entry then return entry.class, pair, entry end
  end
  local single = Legible.REGISTRY[head]
  if single then return single.class, head, single end
  return "unknown", head, nil
end

function Legible.isCameraSafe(wordsOrLine)
  local cls = Legible.classify(wordsOrLine)
  return cls == "legible" or cls == "readback"
end

function Legible.isCanonicalBasis(wordsOrLine)
  local cls, _, spec = Legible.classify(wordsOrLine)
  return cls == "legible" and type(spec) == "table" and spec.basis == true
end

function Legible.listByClass(wantClass)
  local keys = {}
  for k, v in pairs(Legible.REGISTRY) do
    if not wantClass or v.class == wantClass then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  return keys
end

return Legible
