-- Inventory of the retail scripts' resource gates (wallet research, D057).
--
-- Usage:
--   texlua tools/research/resource_gates.lua [<Content/Scripts>] [<out dir>]
--
-- Loads every retail *Data*.lua (no Debug/Test files) in a sandbox where any
-- unknown global is an inert stub, so the data tables come out exactly as
-- the game builds them at load time (OverwriteTableKeys and friends are the
-- real stock helpers). Then:
--
--   resource_costs.tsv    every table in the loaded data whose keys are all
--                         ResourceData names with numeric values, i.e. every
--                         price list, with the path where it sits, the owning
--                         entry, its shop family and its effective cost
--                         (InheritFrom resolved for named entries)
--   resource_prereqs.tsv  for each incantation (WorldUpgradeData) and each
--                         Silver Pool item (WeaponShopItemData): the other
--                         purchasable items and text lines its
--                         GameStateRequirements need (HasAll / PathTrue /
--                         NamedRequirements; HasAny listed separately) and
--                         the lifetime-resource thresholds it checks
--   resource_closure.tsv  for each seed in MAINLINE (the story / ending
--                         incantations), the transitive closure over
--                         purchasable items and text lines of the strict
--                         requirements, with the summed cost of the
--                         purchasable items it pulls in
--   resource_mentions.tsv for the resources in that closure, every script
--                         line that names the resource outside a price list
--                         (file, line, text): where it is gained
--
-- The classification into mainline / side / personal / cosmetic and into
-- world (C) / personal (A) is done by hand in
-- docs/research/per-seat-resources.md from these tables.

local SCRIPTS = arg[1] or "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"
local OUT = arg[2] or (arg[0]:gsub("[^/\\]+$", ""))
if OUT == "" then OUT = "." end

---------------------------------------------------------------------------
-- sandbox
local stub
local smt = {}
smt.__index = function() return stub end
smt.__call = function() return stub end
smt.__concat = function() return "" end
smt.__add = function() return 0 end
smt.__sub, smt.__mul, smt.__div, smt.__mod, smt.__pow = smt.__add, smt.__add, smt.__add, smt.__add, smt.__add
smt.__unm = function() return 0 end
smt.__lt = function() return false end
smt.__le = smt.__lt
smt.__len = function() return 0 end
smt.__newindex = function() end
stub = setmetatable({}, smt)
local function isstub(v) return type(v) == "table" and getmetatable(v) == smt end

local env = {}
setmetatable(env, { __index = function(_, k)
	local g = _G[k]
	if g ~= nil then return g end
	return stub
end })
env.pairs = function(t) if isstub(t) then return function() end end return pairs(t) end
env.ipairs = function(t) if isstub(t) then return function() end end return ipairs(t) end
-- the stock helpers that data files call at load time (UtilityLogic.lua)
env.OverwriteTableKeys = function(dst, src)
	if src == nil or isstub(dst) then return end
	for k, v in pairs(src) do if v == "nil" then dst[k] = nil else dst[k] = v end end
end
env.AddTableKeysCheckDupes = function(dst, src)
	if src == nil or isstub(dst) then return end
	for k, v in pairs(src) do dst[k] = v end
end
env.ToLookup = function(t)
	local r = {}
	if type(t) == "table" and not isstub(t) then for _, v in ipairs(t) do r[v] = true end end
	return r
end

local function listdir(dir)
	-- texlua ships LuaFileSystem; fall back to `dir /b` for a plain Lua
	local files = {}
	if lfs then
		for f in lfs.dir(dir) do if f ~= "." and f ~= ".." then files[#files + 1] = f end end
	else
		local p = io.popen('dir /b "' .. dir:gsub("/", "\\") .. '"')
		for f in p:lines() do files[#files + 1] = f end
		p:close()
	end
	table.sort(files)
	return files
end

local allfiles = listdir(SCRIPTS)
-- `X = X or {}` would otherwise bind X to the stub (every unknown global is
-- one), so create those tables first.
for _, f in ipairs(allfiles) do
	if f:match("%.lua$") then
		local h = io.open(SCRIPTS .. "/" .. f, "rb")
		if h then
			for line in h:lines() do
				local n, m = line:match("^%s*([%a_][%w_]*)%s*=%s*([%a_][%w_]*)%s+or%s+{%s*}")
				if n and n == m and rawget(env, n) == nil then rawset(env, n, {}) end
			end
			h:close()
		end
	end
end
-- The engine runs RoomLogic.lua, whose `Import "X.lua"` lines (and those of
-- the files they import) load everything else depth-first; the order matters
-- because later files extend earlier tables (OverwriteTableKeys) or define
-- them (`ScreenData = {...}` must come before `ScreenData.MarketScreen = ...`).
-- Logic files run too (they mostly define functions); a top-level error in one
-- is recorded and its remaining imports are lost, so data files that were not
-- reached are loaded afterwards in name order.
local loaded, failed, done = {}, {}, {}
local function import(f)
	if done[f] then return end
	done[f] = true
	if f:match("^Debug") or f:match("^Test") then return end
	local chunk, err = loadfile(SCRIPTS .. "/" .. f, "t", env)
	if not chunk then failed[#failed + 1] = f .. ": " .. tostring(err); return end
	local ok, e = pcall(chunk)
	if ok then loaded[#loaded + 1] = f else failed[#failed + 1] = f .. ": " .. tostring(e) end
end
env.Import = import
import("RoomLogic.lua")
local late = 0
for _, f in ipairs(allfiles) do
	if f:match("Data.*%.lua$") and not done[f] then late = late + 1; import(f) end
end
io.stderr:write(("data files not reached through Import: %d\n"):format(late))
-- a data file that read a table another file defines later: run it again now
local retry = failed
failed = {}
for _, line in ipairs(retry) do
	local f = line:match("^([^:]+%.lua):")
	local chunk, err = loadfile(SCRIPTS .. "/" .. f, "t", env)
	local ok, e = false, err
	if chunk then ok, e = pcall(chunk) end
	if ok then loaded[#loaded + 1] = f else failed[#failed + 1] = f .. ": " .. tostring(e) end
end
io.stderr:write(("loaded %d data files, %d failed\n"):format(#loaded, #failed))
for _, f in ipairs(failed) do io.stderr:write("  FAILED " .. f .. "\n") end

local ResourceData = rawget(env, "ResourceData")
assert(type(ResourceData) == "table", "ResourceData did not load")

---------------------------------------------------------------------------
-- helpers
local function sortedkeys(t)
	local ks = {}
	for k in pairs(t) do ks[#ks + 1] = k end
	table.sort(ks, function(a, b) return tostring(a) < tostring(b) end)
	return ks
end

local function iscost(t)
	if type(t) ~= "table" or isstub(t) then return false end
	local n = 0
	for k, v in pairs(t) do
		if type(k) ~= "string" or ResourceData[k] == nil or type(v) ~= "number" then return false end
		n = n + 1
	end
	return n > 0
end

local function coststr(t)
	if not t then return "" end
	local parts = {}
	for _, k in ipairs(sortedkeys(t)) do parts[#parts + 1] = k .. "=" .. tostring(t[k]) end
	return table.concat(parts, " ")
end

local function esc(s) return (tostring(s or ""):gsub("[\t\r\n]", " ")) end

-- effective field through InheritFrom (named entries inside one data table)
local function effective(tbl, name, field, seen)
	seen = seen or {}
	if seen[name] then return nil end
	seen[name] = true
	local e = tbl[name]
	if type(e) ~= "table" then return nil end
	if e[field] ~= nil then return e[field], name end
	if type(e.InheritFrom) == "table" then
		for _, p in ipairs(e.InheritFrom) do
			local v, from = effective(tbl, p, field, seen)
			if v ~= nil then return v, from end
		end
	end
	return nil
end

---------------------------------------------------------------------------
-- shop families: which screen / category lists an entry
local category = {}   -- [table][name] = category label
local function addcat(tname, name, label)
	category[tname] = category[tname] or {}
	if not category[tname][name] then category[tname][name] = label end
end
local ScreenData = rawget(env, "ScreenData") or {}
local function catlists(screen, tname, prefix)
	local s = ScreenData[screen]
	if type(s) ~= "table" or type(s.ItemCategories) ~= "table" then return end
	for ck, cat in pairs(s.ItemCategories) do
		local label = prefix .. ":" .. tostring(cat.Name or ck)
		for _, item in ipairs(cat) do
			if type(item) == "string" then addcat(tname, item, label) end
		end
	end
end
catlists("GhostAdmin", "WorldUpgradeData", "Cauldron")
catlists("CosmeticsShop", "WorldUpgradeData", "Cosmetics")
catlists("FamiliarCostumeShop", "WorldUpgradeData", "FamiliarCostume")
catlists("WeaponShop", "WeaponShopItemData", "SilverPool")
catlists("MusicPlayer", "WorldUpgradeData", "MusicPlayer")

---------------------------------------------------------------------------
-- 1. every price list in the loaded data
local costs = {}
local visited = {}
local function walk(t, path, depth)
	if depth > 14 or visited[t] then return end
	visited[t] = true
	for _, k in ipairs(sortedkeys(t)) do
		local v = t[k]
		if type(v) == "table" and not isstub(v) then
			local p = path .. "." .. tostring(k)
			if iscost(v) then
				costs[#costs + 1] = { path = p, key = tostring(k), cost = v }
			else
				walk(v, p, depth + 1)
			end
		end
	end
end
local roots = {}
for k, v in pairs(env) do
	if type(k) == "string" and type(v) == "table" and not isstub(v) and k ~= "ResourceData" then roots[#roots + 1] = k end
end
table.sort(roots)
for _, r in ipairs(roots) do walk(env[r], r, 0) end

-- inherited costs that the walk sees only on the parent
local namedTables = { "WorldUpgradeData", "WeaponShopItemData", "FamiliarShopItemData", "MetaUpgradeCardData" }
local inherited = {}
for _, tname in ipairs(namedTables) do
	local tbl = rawget(env, tname)
	if type(tbl) == "table" then
		for _, name in ipairs(sortedkeys(tbl)) do
			local e = tbl[name]
			if type(e) == "table" and e.Cost == nil and type(e.InheritFrom) == "table" then
				local v, from = effective(tbl, name, "Cost")
				if iscost(v) then
					inherited[#inherited + 1] = { path = tname .. "." .. name .. ".Cost", key = "Cost", cost = v, from = from }
				end
			end
		end
	end
end
for _, c in ipairs(inherited) do costs[#costs + 1] = c end

local function family(path)
	local root, rest = path:match("^([^.]+)%.?(.*)$")
	local entry = rest:match("^([^.]+)") or ""
	if entry:match("^Default") then return "Template:" .. root, entry end
	if root == "WorldUpgradeData" then
		local cat = category.WorldUpgradeData and category.WorldUpgradeData[entry]
		if cat then return cat, entry end
		if entry:match("^Cosmetic_") then return "Cosmetics:?", entry end
		if entry:match("^FamiliarCostume_") then return "FamiliarCostume:?", entry end
		if entry:match("^Song") then return "MusicPlayer:?", entry end
		return "Cauldron:?", entry
	elseif root == "WeaponShopItemData" then
		return (category.WeaponShopItemData and category.WeaponShopItemData[entry]) or "SilverPool:?", entry
	elseif root == "ScreenData" then
		local screen = entry
		local item = path:match("ItemCategories%.[^.]+%.([^.]+)")
		return "Screen:" .. screen, item or ""
	elseif root == "UnitSetData" or root == "EnemyData" then
		local tl = path:match("([%w_]+)%.Cost$")
		local sets = path:match("%.([%w_]+TextLineSets)%.")
		return "NPC:" .. (sets or "?"), (path:match("^[^.]+%.[^.]+%.([^.]+)") or "") .. "/" .. (tl or "")
	end
	return root, entry
end

table.sort(costs, function(a, b) return a.path < b.path end)
local f = assert(io.open(OUT .. "/resource_costs.tsv", "wb"))
f:write("family\tentry\tkey\tcost\tinherited_from\tpath\n")
local famcount = {}
for _, c in ipairs(costs) do
	local fam, entry = family(c.path)
	c.family, c.entry = fam, entry
	famcount[fam] = (famcount[fam] or 0) + 1
	f:write(table.concat({ fam, esc(entry), c.key, coststr(c.cost), c.from or "", c.path }, "\t"), "\n")
end
f:close()

---------------------------------------------------------------------------
-- 2. requirements of purchasable items
local TL = {}       -- text line name -> table (first seen)
local tlvisited = {}
local function indexTL(t, depth)
	if depth > 10 or tlvisited[t] then return end
	tlvisited[t] = true
	for k, v in pairs(t) do
		if type(v) == "table" and not isstub(v) then
			if type(k) == "string" and k:match("TextLineSets$") then
				for name, line in pairs(v) do
					if type(name) == "string" and type(line) == "table" and TL[name] == nil then TL[name] = line end
				end
			end
			indexTL(v, depth + 1)
		end
	end
end
for _, r in ipairs(roots) do indexTL(env[r], 0) end

local WU = rawget(env, "WorldUpgradeData") or {}
local WS = rawget(env, "WeaponShopItemData") or {}
local NR = rawget(env, "NamedRequirementsData") or {}

local function kindOf(name)
	if WU[name] then return "WU" end
	if WS[name] then return "WS" end
	if TL[name] then return "TL" end
	return nil
end

-- strict deps (all needed), any-of groups, resource thresholds
local function reqsOf(reqs, out, seenNR)
	out = out or { all = {}, any = {}, res = {}, other = {} }
	seenNR = seenNR or {}
	if type(reqs) ~= "table" or isstub(reqs) then return out end
	for _, r in ipairs(reqs) do
		if type(r) == "table" then
			if type(r.PathTrue) == "table" then
				local last = r.PathTrue[#r.PathTrue]
				if type(last) == "string" and kindOf(last) then out.all[last] = true end
			end
			if type(r.Path) == "table" then
				local p2 = r.Path[2]
				if type(r.HasAll) == "table" then
					for _, n in ipairs(r.HasAll) do if kindOf(n) then out.all[n] = true end end
				end
				if type(r.HasAny) == "table" then
					local g = {}
					for _, n in ipairs(r.HasAny) do if kindOf(n) then g[#g + 1] = n end end
					if #g > 0 then out.any[#out.any + 1] = g end
				end
				if (p2 == "LifetimeResourcesGained" or p2 == "LifetimeResourcesSpent" or p2 == "Resources") and r.Comparison then
					out.res[#out.res + 1] = table.concat(r.Path, ".") .. r.Comparison .. tostring(r.Value)
				end
				if r.Comparison == nil and r.HasAll == nil and r.HasAny == nil and r.HasNone == nil and r.IsNone == nil
					and r.CountOf == nil and r.SumOf == nil then
					local last = r.Path[#r.Path]
					if type(last) == "string" and kindOf(last) and (r.IsAny == nil) then out.all[last] = true end
				end
			end
			if type(r.NamedRequirements) == "table" then
				for _, n in ipairs(r.NamedRequirements) do
					if not seenNR[n] and type(NR[n]) == "table" then seenNR[n] = true; reqsOf(NR[n], out, seenNR) end
				end
			end
			if r.Path == nil and r.PathTrue == nil and r.NamedRequirements == nil then
				-- nested list of requirements (OR-blocks etc.)
				if #r > 0 then reqsOf(r, out, seenNR) end
			end
		end
	end
	return out
end
local function reqTableOf(name)
	local e = WU[name] or WS[name] or TL[name]
	if not e then return {} end
	local out = { all = {}, any = {}, res = {}, other = {} }
	for _, field in ipairs({ "GameStateRequirements", "UnlockGameStateRequirements", "PurchaseRequirements" }) do
		if type(e[field]) == "table" then reqsOf(e[field], out) end
	end
	return out
end

local function costOf(name)
	if WU[name] then return (effective(WU, name, "Cost")) end
	if WS[name] then return (effective(WS, name, "Cost")) end
	return nil
end

f = assert(io.open(OUT .. "/resource_prereqs.tsv", "wb"))
f:write("kind\tname\tcategory\tcost\trequires_all\trequires_any\tresource_thresholds\n")
local function dumpPrereq(kind, tbl, cname)
	for _, name in ipairs(sortedkeys(tbl)) do
		local e = tbl[name]
		if type(e) == "table" and not e.DebugOnly then
			local r = reqTableOf(name)
			local any = {}
			for _, g in ipairs(r.any) do any[#any + 1] = "(" .. table.concat(g, "|") .. ")" end
			f:write(table.concat({ kind, name, (category[cname] and category[cname][name]) or "", coststr(costOf(name)),
				table.concat(sortedkeys(r.all), " "), table.concat(any, " "), table.concat(r.res, " ") }, "\t"), "\n")
		end
	end
end
dumpPrereq("WU", WU, "WorldUpgradeData")
dumpPrereq("WS", WS, "WeaponShopItemData")
f:close()

---------------------------------------------------------------------------
-- 3. closure of the mainline incantations
local MAINLINE = {
	"WorldUpgradeAltRunDoor", "WorldUpgradeQuestLog", "WorldUpgradeMorosUnlock",
	"WorldUpgradeSurfacePenaltyCure", "WorldUpgradeStormStop", "WorldUpgradeTimeStop",
}
local closureRes = {}
f = assert(io.open(OUT .. "/resource_closure.tsv", "wb"))
f:write("seed\tkind\tname\tdepth\tcost\n")
for _, seed in ipairs(MAINLINE) do
	local seen, order, queue = { [seed] = 0 }, {}, { seed }
	while #queue > 0 do
		local n = table.remove(queue, 1)
		order[#order + 1] = n
		for dep in pairs(reqTableOf(n).all) do
			if seen[dep] == nil then seen[dep] = seen[n] + 1; queue[#queue + 1] = dep end
		end
	end
	table.sort(order, function(a, b) if seen[a] ~= seen[b] then return seen[a] < seen[b] end return a < b end)
	local total, ntl = {}, 0
	for _, n in ipairs(order) do
		local k = kindOf(n)
		local c = costOf(n)
		if k == "TL" then ntl = ntl + 1 end
		if c then for rn, a in pairs(c) do total[rn] = (total[rn] or 0) + a; closureRes[rn] = true end end
		f:write(table.concat({ seed, k or "?", n, tostring(seen[n]), coststr(c) }, "\t"), "\n")
	end
	f:write(table.concat({ seed, "TOTAL", ("%d items, %d text lines"):format(#order - ntl, ntl), "", coststr(total) }, "\t"), "\n")
end
f:close()

-- 3b. the whole priced path of the main story and the ending, by hand from
-- the requirements above and docs/campaign-route.md (text-line gates are not
-- priced). Each entry: name, stage, why it is on the path.
local MAINLINE_PATH = {
	{ "WorldUpgradeToolsShop", "story", "opens the Silver Pool tool tab (WeaponShop_Tools requires it)" },
	{ "ToolPickaxe", "story", "silver for the Spade; ore for later items" },
	{ "ToolShovel", "story", "Thalamus seed comes only from Chaos dig points (ShovelPointData)" },
	{ "WorldUpgradeGarden", "story", "grows the Thalamus seed into PlantChaosThalamus" },
	{ "WorldUpgradeMixerShadow", "story", "the only source of MixerShadow for the ward" },
	{ "WorldUpgradeAltRunDoor", "story", "opens the surface route" },
	{ "WorldUpgradeQuestLog", "story", "Fated List; viewing QuestUnlockMoros is a Moros gate" },
	{ "WorldUpgradeMorosUnlock", "story", "Moros at the Crossroads, then MorosGrantsSurfacePenaltyCure01" },
	{ "WorldUpgradeSurfacePenaltyCure", "story", "lifts the surface curse" },
	{ "WorldUpgradeStormStop", "story", "Typhon with Storm Stop drops the single MixerMythic" },
	{ "WorldUpgradeTimeStop", "story", "true ending" },
	{ "WorldUpgradeTaverna", "epilogue", "Hecate/Moros Taverna gift lines (HecateGift08 needs HecateTaverna02)" },
	{ "WorldUpgradeBathHouse", "epilogue", "HecateBathHouse02 for HecateFishing02" },
	{ "ToolFishingRod", "epilogue", "needed by WorldUpgradeFishingPoint" },
	{ "WorldUpgradeFishingPoint", "epilogue", "HecateFishing02 for the relationship activities" },
}
f = assert(io.open(OUT .. "/resource_mainline.tsv", "wb"))
f:write("stage\tname\tcost\twhy\n")
local mainTotal = { story = {}, epilogue = {} }
for _, row in ipairs(MAINLINE_PATH) do
	local c = costOf(row[1])
	assert(c, "no price for " .. row[1])
	for rn, a in pairs(c) do mainTotal[row[2]][rn] = (mainTotal[row[2]][rn] or 0) + a; closureRes[rn] = true end
	f:write(table.concat({ row[2], row[1], coststr(c), row[3] }, "\t"), "\n")
end
f:write(table.concat({ "story", "TOTAL", coststr(mainTotal.story), "" }, "\t"), "\n")
f:write(table.concat({ "epilogue", "TOTAL", coststr(mainTotal.epilogue), "gift lines not included" }, "\t"), "\n")
f:close()

---------------------------------------------------------------------------
-- 4. where the closure's resources are named outside price lists
local resnames = sortedkeys(closureRes)
f = assert(io.open(OUT .. "/resource_mentions.tsv", "wb"))
f:write("resource\tfile\tline\ttext\n")
for _, file in ipairs(allfiles) do
	if file:match("%.lua$") and not file:match("^Debug") and not file:match("^Test") then
		local h = io.open(SCRIPTS .. "/" .. file, "rb")
		if h then
			local ln = 0
			local prev = ""
			for line in h:lines() do
				ln = ln + 1
				for _, rn in ipairs(resnames) do
					local s = line:find(rn, 1, true)
					if s then
						local after = line:sub(s + #rn, s + #rn + 1)
						-- skip a price-list row "Name = 3," and longer names that only share a prefix
						local isPrice = line:match("^%s*" .. rn .. "%s*=%s*[%d.]+,?%s*$") ~= nil
						if not isPrice and not after:match("^[%w_]") then
							f:write(table.concat({ rn, file, tostring(ln), esc(line:gsub("^%s+", "")) }, "\t"), "\n")
						end
					end
				end
				prev = line
			end
			h:close()
		end
	end
end
f:close()


---------------------------------------------------------------------------
-- 5. who touches the per-seat candidates: code lines (GameState.<field>
-- and the ResourceLogic API) with the enclosing function, and data
-- requirement paths { "GameState", <field>, ... }
local FIELDS = {
	-- wallet
	Resources = "wallet", LifetimeResourcesGained = "wallet", LifetimeResourcesSpent = "wallet",
	ResourcesInEscrow = "wallet", UnviewedLastResourceGained = "wallet", ResourcesViewed = "wallet",
	-- the stock loadout (BountyLogic.lua StoredGameStateInit / RestorePackagedBountyGameState)
	PrimaryWeaponName = "loadout", LastWeaponUpgradeName = "loadout", LastAwardTrait = "loadout",
	EquippedFamiliar = "loadout", MetaUpgradeState = "loadout", ShrineUpgrades = "loadout", ActiveShrineBounty = "loadout",
	-- personal unlocks and their settings
	WeaponsUnlocked = "unlock", WeaponsTouched = "unlock", MetaUpgradeCardLayout = "unlock",
	CurrentMetaUpgradeLayout = "unlock", MetaUpgradeLimitLevel = "unlock", SavedMetaUpgradeLayouts = "unlock",
	PrevMetaUpgradeLayout = "unlock", MetaUpgradeLayoutsArt = "unlock", KeepsakeChambers = "unlock",
	SaveFirstKeepsakeName = "unlock", NewKeepsakeItem = "unlock", FamiliarsUnlocked = "unlock",
	FamiliarUpgrades = "unlock", FamiliarCostumes = "unlock", FamiliarStatus = "unlock", BadgeRank = "unlock",
	StoreItemPins = "unlock", StoreItemPinsPurchased = "unlock",
}
local API = { "AddResources", "AddResource", "SpendResources", "SpendResource", "HasResources", "HasResource",
	"HasResourceCost", "GetResourceAmount" }
f = assert(io.open(OUT .. "/resource_access.tsv", "wb"))
f:write("group\tfield\tfile\tline\tfunction\taccess\ttext\n")
local accessCount = {}
local function bump(key) accessCount[key] = (accessCount[key] or 0) + 1 end
for _, file in ipairs(allfiles) do
	if file:match("%.lua$") and not file:match("^Debug") and not file:match("^Test") then
		local h = io.open(SCRIPTS .. "/" .. file, "rb")
		if h then
			local ln, fn = 0, ""
			local isData = file:match("Data") ~= nil and not file:match("Logic")
			for line in h:lines() do
				ln = ln + 1
				local name = line:match("^function%s+([%w_.:]+)")
				if name then fn = name end
				local code = line:gsub("%-%-.*$", "")
				for field in code:gmatch("GameState%.([%a_][%w_]*)") do
					local g = FIELDS[field]
					if g then
						local access = code:match("GameState%." .. field .. "[^=]-[^=~<>]=[^=]") and "write" or "read"
						f:write(table.concat({ g, field, file, tostring(ln), fn, access, esc(code:gsub("^%s+", "")) }, "\t"), "\n")
						bump("code|" .. g .. "|" .. field .. "|" .. access)
					end
				end
				for field in code:gmatch('"GameState",%s*"([%a_][%w_]*)"') do
					local g = FIELDS[field]
					if g then
						f:write(table.concat({ g, field, file, tostring(ln), isData and "(data)" or fn, "path", esc(code:gsub("^%s+", "")) }, "\t"), "\n")
						bump("path|" .. g .. "|" .. field .. "|path")
					end
				end
				if file ~= "ResourceLogic.lua" then
					for _, api in ipairs(API) do
						if code:find("%f[%w_]" .. api .. "%s*%(") then
							f:write(table.concat({ "api", api, file, tostring(ln), fn, "call", esc(code:gsub("^%s+", "")) }, "\t"), "\n")
							bump("api|api|" .. api .. "|call")
						end
					end
				end
			end
			h:close()
		end
	end
end
f:close()
---------------------------------------------------------------------------
-- summary on stdout
print(("data files loaded: %d, failed: %d"):format(#loaded, #failed))
print(("price lists: %d"):format(#costs))
for _, k in ipairs(sortedkeys(famcount)) do print(("  %-48s %d"):format(k, famcount[k])) end
for _, k in ipairs(sortedkeys(accessCount)) do print(("  access %-60s %d"):format(k, accessCount[k])) end
for _, st in ipairs({ "story", "epilogue" }) do print(("mainline %s total: %s"):format(st, coststr(mainTotal[st]))) end
print(("text lines indexed: %d; incantations: %d; silver pool items: %d"):format(
	#sortedkeys(TL), #sortedkeys(WU), #sortedkeys(WS)))
