-- The room owns the actor. Only the input connection follows roster changes.
local Guest = {}
local Actions = import("protocol/actions.lua")
local Session = import("protocol/session.lua")
local Aim = import("hack/aim.lua")
local Transition = import("hack/guest_transition.lua")

assert(type(Transition.capture) == "function" and type(Transition.arrive) == "function"
  and type(Transition.isDown) == "function" and type(Transition.deadStatus) == "string",
  "hack/guest_transition.lua is incomplete")

function Guest.states(game)
  game.guestInputs = game.guestInputs or {}
  return game.guestInputs
end

function Guest.supports(native, seat)
  return native and native.h2t_guest_owner and (native.h2t_guest_capacity or seat == 2)
end

-- The previous DLL exposed a single guest and expects the old argument count.
local function call(native, seat, name, ...)
  if not native.h2t_guest_capacity then return native[name](...) end
  local args = table.pack(...)
  args[args.n + 1] = seat
  return native[name](table.unpack(args, 1, args.n + 1))
end

function Guest.actor(native, seat)
  if native and native.h2t_guest_actor and (native.h2t_guest_capacity or seat == 2) then
    return call(native, seat, "h2t_guest_actor")
  end
end

-- The roster seats that have (or keep) a guest unit: every seat but the
-- stock seat (the retail player unit is that seat's unit).
function Guest.seats(stockSeat, slots, retained)
  local ids = {}
  for id in pairs(slots or {}) do
    if id ~= stockSeat then ids[#ids + 1] = id end
  end
  for id in pairs(retained or {}) do
    if not slots or not slots[id] then ids[#ids + 1] = id end
  end
  table.sort(ids)
  return ids
end

local function checkStaff(game, state)
  local ok, result = pcall(game.EquipGuestStaff, game, state)
  state.staffStatus = ok and result or ("guest staff setup failed: " .. tostring(result))
  state.staffPublication = state.publication
  return state.staffStatus == "equipped"
end

local function sync(state, slot)
  local generation = slot and (slot.connectionGeneration or 1)
  local down = Transition.isDown(state.actor)
  local eligible = slot and Session.slotOnline(slot) and state.actor and not down
  if state.token and (not eligible or generation ~= state.connectionGeneration) then
    if not call(state.native, state.seatId, "h2t_guest_connection", state.load, state.publication, state.token, false) then
      state.reason = "secondary disconnect pending"
      return false
    end
    state.token, state.sequence, state.ready = nil, nil, false
  end
  if not eligible then
    state.reason = down and Transition.deadStatus
      or (slot and Session.slotOnline(slot) and "secondary actor unavailable" or "offline")
    return false
  end
  if not state.token then
    local token = math.max(generation, (state.lastToken or 0) + 1)
    if not call(state.native, state.seatId, "h2t_guest_connection", state.load, state.publication, token, true) then
      state.reason = "secondary connection refused"
      return false
    end
    state.token, state.lastToken, state.connectionGeneration, state.ready = token, token, generation, false
  end
  if not state.ready then state.reason = "waiting for secondary neutral batch" end
  return true
end

local function updateSeat(game, native, seat)
  if not native or not native.h2t_guest_owner then return end
  local state = Guest.states(game)[seat]
  local slot = game.session and game.session.slots[seat]
  local room, hero, load = game:SeatWorld()
  local run = game:GuestCombatRun(room)
  local health
  if state and state.betweenRooms and state.session == game.session and state.slot == slot then
    if not load or not game:LoadedRoom(room) then return end
    health = Transition.arrive(state, run, room, load)
    if health and health.dead then
      state.reason = Transition.deadStatus
      return
    end
    state = nil
  end
  if state and not state.betweenRooms and not state.run
    and load == state.load and room == state.room and hero == state.hero then
    state.run = run -- Adopt a live state retained by plugin reload.
  end
  if state and (state.retiring or state.session ~= game.session or not slot or slot ~= state.slot or load ~= state.load
    or room ~= state.room or hero ~= state.hero or (run and state.run ~= run)) then
    local keep = state.session == game.session and slot ~= nil and state.slot == slot
    state.retiring = true
    local result
    if native.h2t_guest_capacity then
      result = native.h2t_guest_owner(0, state.load, 0, false, 0, seat, keep)
    else
      result = native.h2t_guest_owner(0, state.load, 0, false, 0)
    end
    state.ready, state.sequence, state.id = false, nil, nil
    state.token, state.offlineBatch = nil, nil
    state.reason = result.status or "retirement pending"
    if result.epoch == 0 then
      if state.spawnMarker then game:ReleaseGuestSpawnPoint(state) end
      if keep and native.h2t_guest_capacity then
        -- The Lua table survives the native registry release. Read its final
        -- values after retirement even if stock unloaded the map first.
        health = Transition.capture(game:GuestCombatRun(state.room), state)
        game.guestInputs[seat] = { betweenRooms=true, seatId=seat, session=game.session,
          slot=slot, load=state.load, room=state.room, run=state.run, health=health,
          reason=health and health.dead and Transition.deadStatus or "waiting for room" }
      else
        game.guestInputs[seat] = nil
      end
    end
    return
  end
  if not slot or not load then return end
  if not state then
    state = { seatId = seat, session = game.session, slot = slot, load = load, room = room,
      hero = hero, native = native, run = run, health = health }
    game.guestInputs[seat] = state
  end
  if state.health and state.health.dead then
    state.reason = Transition.deadStatus
    return
  end
  local down = Transition.isDown(state.actor)
  local point
  -- A guest unit spawns once the retail player unit's sampler took its pad
  -- lane in this room (native input return order; the sampler binds also
  -- while the stock seat is offline).
  if not down and not state.sawOwner and not state.pendingSpawn and game:LoadedRoom(room) and game.hostInput
      and game.hostInput.load == load and game.hostInput.bound and not game.hostInput.failure then
    if not game.guestResource then
      native.register_file_redirect("Maps/bin/H2TGuest.thing_bin", _PLUGIN.plugins_mod_folder_path .. "/hack/H2TGuest.bin")
      game.guestResource = true
    end
    point = game:GuestSpawnPoint(hero.ObjectId, state)
  end
  local result = call(native, seat, "h2t_guest_owner", hero.ObjectId, load, point or 0, true, slot.connectionGeneration or 1)
  state.pendingSpawn = result.status == "waiting for original input return" and (state.pendingSpawn or point) or nil
  if down then
    -- The dead Unit may still be readable. Keep only its original binding,
    -- and wait for a room change if the native owner removes it.
    if result.id ~= state.id or result.publication ~= state.publication then
      state.id, state.token, state.sequence = nil, nil, nil
    elseif not result.inputBound then
      state.token, state.sequence = nil, nil
    end
    state.ready, state.reason, state.offlineBatch = false, Transition.deadStatus, nil
    if state.token then sync(state, slot) end
    return
  end
  if not result.id then
    -- Keep the last attached Lua table for retirement, including a dead Unit
    -- already removed from the native world. A missing id revokes the binding.
    state.id, state.sequence, state.token, state.ready = nil, nil, nil, false
    if result.status == "empty" then
      state.reason = state.sawOwner and "original guest retired" or "waiting for a clear room spawn point"
    else
      state.reason = result.status
    end
    return
  end
  if state.spawnMarker then game:ReleaseGuestSpawnPoint(state) end
  state.id, state.sawOwner, state.publication = result.id, true, result.publication
  local attached, reason = game:EnsureGuestActor(state)
  if not attached then
    state.ready, state.reason = false, reason or "waiting for original attached hero table"
    return
  end
  if state.staffPublication ~= state.publication or not state.staffStatus then checkStaff(game, state) end
  if not result.inputBound then
    state.token, state.ready, state.sequence = nil, false, nil
    state.reason = "waiting for original handler"
    return
  end
  state.offlineBatch = nil
  if not sync(state, slot) then
    if not Session.slotOnline(slot) and not state.token then state.offlineBatch = result.idleBatch end
    return
  end
  if not state.ready then state.ready = call(native, seat, "h2t_guest_clear", state.publication, state.token) end
  if state.ready then state.reason, state.sequence = "ready", result.sequence end
end

function Guest.update(game, native)
  local slots = game.session and game.session.slots
  for _, seat in ipairs(Guest.seats(game:StockSeat(), slots, Guest.states(game))) do
    if Guest.supports(native, seat) then updateSeat(game, native, seat) end
  end
end

function Guest.check(game)
  for seat, state in pairs(Guest.states(game)) do
    local slot = game.session and game.session.slots[seat]
    if state.id and state.token then
      sync(state, game.session == state.session and slot == state.slot and slot or nil)
    end
  end
end

function Guest.submit(game, frame)
  local seat = frame.playerId
  local state = Guest.states(game)[seat]
  local slot = game.session and game.session.slots[seat]
  local room, hero, load = game:SeatWorld()
  if not state or not state.id or not slot or slot ~= state.slot or load ~= state.load
      or room ~= state.room or hero ~= state.hero then return false, state and state.reason or "guest owner unavailable" end
  if not sync(state, slot) or not state.ready then return false, state.reason end
  if frame.buttons > 3 then return false, "guest sampler supports movement, Attack1 and Attack2 (Use is Game:SeatUse)" end
  -- Aim (hack/aim.lua): this seat's unit turns to it before stock samples the
  -- press; the native guest sampler itself gets aim 0.
  local sample, angle, aimError = Aim.prepare(frame)
  if not sample then return false, aimError end
  -- Blocks are per seat (hack/seat_block.lua): Game:SubmitInput already made a
  -- blocked seat's sample neutral; the engine's global IsInputAllowed is
  -- another seat's state and is not read here (combat-risk R2).
  if sample.buttons >= Actions.bit("Attack2") and state.staffStatus ~= "equipped" and not checkStaff(game, state) then
    return false, state.staffStatus
  end
  if angle then game:FaceUnit(state.id, angle) end
  if not call(state.native, seat, "h2t_guest_submit", load, state.publication, state.token, sample.seq, sample.moveX, sample.moveY,
      sample.aimX, sample.aimY, sample.buttons) then return false, "secondary sample refused" end
  return true
end

return Guest
