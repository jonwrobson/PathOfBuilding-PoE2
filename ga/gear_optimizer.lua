-- Full-build genetic algorithm: evolves passive tree, ascendancy, main skill supports
-- AND equipment (random rares built from PoB's real affix tables, plus every unique
-- PoB knows). Every candidate is scored by PoB's calculation engine.
--
-- Default fitness: DPS, multiplied by a defence score, with heavy penalties for
-- uncapped fire/cold/lightning resistances and unmet attribute requirements.
--
-- Run from PathOfBuilding-PoE2/src via run_gear.ps1 / run_gear.sh. --help for options.

io.stdout:setvbuf("no")
local scriptDir = (arg and arg[0] and arg[0]:match("^(.*)[/\\]")) or "."
local userCwd = os.getenv("GA_CWD")

local HELP = [[
Full-build GA (tree + ascendancy + supports + gear)

  --ascendancy NAME     e.g. "Smith of Kitava"
  --skill NAME          main skill gem, e.g. Sunder
  --level N             character level (default 90)
  --item-level N        item level for random rares (default 82)
  --weapons LIST        allowed weapon setups (default: from the skill's weapon types)
                        e.g. "Two Hand Mace,One Hand Mace+One Hand Mace,One Hand Mace+Shield"
  --no-uniques          only random rares
  --unique-rate P       chance a newly rolled slot is a unique (default 0.25)
  --defence METRIC      defence metric used in fitness (default TotalEHP)
  --defence-weight W    exponent on defence (default 0.5 -> DPS * sqrt(EHP))
  --res-cap N           required fire/cold/lightning resistance (default 75)
  --chaos-res N         required chaos resistance (default none)
  --pop N --gens N --time S --seed N --polish N   GA controls
  --out FILE            output (default best_gear_build.xml)
  --verbose
]]

local function parseArgs(argv)
	local o, i = { }, 1
	local flags = { ["no-uniques"] = true, help = true, verbose = true }
	while i <= #argv do
		local key = argv[i]:match("^%-%-(.+)$")
		if not key then error("Unexpected argument: " .. argv[i]) end
		if flags[key] then o[key] = true; i = i + 1
		else
			if argv[i + 1] == nil then error("Missing value for --" .. key) end
			o[key] = argv[i + 1]; i = i + 2
		end
	end
	return o
end
local opts = parseArgs(arg or { })
if opts.help or not opts.ascendancy or not opts.skill then print(HELP) os.exit(opts.help and 0 or 1) end
local function num(k, d) if opts[k] == nil then return d end return assert(tonumber(opts[k]), "--" .. k .. " expects a number") end
local function userPath(p)
	if p:match("^%a:[/\\]") or p:match("^[/\\]") or not userCwd then return p end
	return userCwd .. "/" .. p
end

if opts.verbose then GA_POB_VERBOSE = true end
dofile(scriptDir .. "/bootstrap.lua")
local calcs = build.calcsTab.calcs
local seed = num("seed", os.time())
math.randomseed(seed); for _ = 1, 10 do math.random() end
local rand = math.random
main.defaultItemAffixQuality = 1 -- uniques at their best rolls

local LEVEL = num("level", 90)
local ILVL = num("item-level", 82)
local RES_CAP = num("res-cap", 75)
local CHAOS_RES = opts["chaos-res"] and num("chaos-res")
local DEF_METRIC = opts.defence or "TotalEHP"
local DEF_W = num("defence-weight", 0.5)
local UNIQUE_RATE = opts["no-uniques"] and 0 or num("unique-rate", 0.25)

---------------------------------------------------------------------------
-- Character
---------------------------------------------------------------------------
newBuild()
local spec = build.spec
local tree = spec.tree
local asc = tree.ascendNameMap[opts.ascendancy]
if not asc then
	for name, v in pairs(tree.ascendNameMap) do if name:lower() == opts.ascendancy:lower() then asc = v end end
end
if not asc or asc.ascendClassId == 0 then error("Unknown ascendancy " .. opts.ascendancy) end
spec:SelectClass(asc.classId)
spec:SelectAscendClass(asc.ascendClassId)
build.characterLevel = LEVEL
build.characterLevelAutoMode = false
build.configTab:BuildModList()
local nodes = spec.nodes
local START, ASC_START = spec.curClass.startNodeId, spec.curAscendClass.startNodeId
local ASC_NAME = nodes[ASC_START].ascendancyName
local QUEST = build.acts[build.maxActs].questPoints
local BUDGET = num("points", LEVEL - 1 + QUEST)
local ASC_BUDGET = num("asc-points", 8)
local N_SUPPORTS = num("supports", 5)

-- Ascendancy-wide rules that restrict gear (detected from node text)
local normalBodyOnly = false
for _, n in pairs(nodes) do
	if n.ascendancyName == ASC_NAME and n.isFreeAllocate then
		for _, l in ipairs(n.sd or { }) do
			if l:find("Can only use a Normal Body Armour") then normalBodyOnly = true end
		end
	end
end

---------------------------------------------------------------------------
-- Skill
---------------------------------------------------------------------------
local skillsTab = build.skillsTab
local _, skillGd = skillsTab:FindSkillGem(opts.skill)
if not skillGd then error("Unknown skill " .. opts.skill) end
local skillWeaponTypes = skillGd.grantedEffect.weaponTypes

local mainGroup = { label = "GA main", enabled = true, gemList = { }, includeInFullDPS = true, set1 = true, set2 = true, set3 = true }
table.insert(skillsTab.socketGroupList, mainGroup)
local function selectMain()
	for i, g in ipairs(skillsTab.socketGroupList) do
		if g == mainGroup then build.mainSocketGroup = i; build.calcsTab.input.skill_number = i end
	end
	mainGroup.mainActiveSkill = 1; mainGroup.mainActiveSkillCalcs = 1
end
local function gemInst(gd)
	return { nameSpec = gd.name, gemId = gd.id, skillId = gd.grantedEffectId, level = gd.naturalMaxLevel or 1, quality = 0,
		enabled = true, enableGlobal1 = true, enableGlobal2 = true, count = 1 }
end
local function setGems(supports)
	local l = { gemInst(skillGd) }
	for _, id in ipairs(supports) do l[#l + 1] = gemInst(build.data.gems[id]) end
	mainGroup.gemList = l
	skillsTab:ProcessSocketGroup(mainGroup)
	selectMain()
end

---------------------------------------------------------------------------
-- Item generation
---------------------------------------------------------------------------
local itemsTab = build.itemsTab
local SLOTS = { "Weapon 1", "Weapon 2", "Helmet", "Body Armour", "Gloves", "Boots", "Amulet", "Ring 1", "Ring 2", "Belt" }
local SLOT_TYPE = { Helmet = "Helmet", ["Body Armour"] = "Body Armour", Gloves = "Gloves", Boots = "Boots",
	Amulet = "Amulet", ["Ring 1"] = "Ring", ["Ring 2"] = "Ring", Belt = "Belt" }

-- Weapon setups: list of { main type, off type or nil }
local weaponSetups = { }
if opts.weapons then
	for part in opts.weapons:gmatch("[^,]+") do
		local m, o = part:match("^%s*(.-)%s*%+%s*(.-)%s*$")
		weaponSetups[#weaponSetups + 1] = { m or part:match("^%s*(.-)%s*$"), o }
	end
else
	for wt in pairs(skillWeaponTypes or { }) do
		local info = data.weaponTypeInfo[wt]
		if info and info.oneHand then
			weaponSetups[#weaponSetups + 1] = { wt, wt }       -- dual wield
			weaponSetups[#weaponSetups + 1] = { wt, "Shield" } -- weapon + shield
		else
			weaponSetups[#weaponSetups + 1] = { wt }
		end
	end
end
if #weaponSetups == 0 then error("No weapon setups; pass --weapons") end

-- Best (highest-level <= ilvl) bases per type
local basesByType = { }
for name, b in pairs(data.itemBases) do
	if not b.hidden and (b.req.level or 0) <= ILVL and not name:find("Runeforged") then
		basesByType[b.type] = basesByType[b.type] or { }
		table.insert(basesByType[b.type], b)
	end
end
for t, list in pairs(basesByType) do
	table.sort(list, function(a, b) return (a.req.level or 0) > (b.req.level or 0) end)
	-- keep the top tier (bases within 15 levels of the best) so we don't waste time on starter bases
	local top = (list[1].req.level or 0) - 15
	local keep = { }
	for _, b in ipairs(list) do if (b.req.level or 0) >= top then keep[#keep + 1] = b end end
	basesByType[t] = keep
end

local uniquesByType = { }
if UNIQUE_RATE > 0 then
	for _, it in pairs(main.uniqueDB.list) do
		if (it.requirements.level or 0) <= LEVEL then
			uniquesByType[it.type] = uniquesByType[it.type] or { }
			table.insert(uniquesByType[it.type], it.raw)
		end
	end
end

-- Affix pools per base (cached), only the highest tier available per mod group
local affixPoolCache = { }
local function affixPools(item)
	local key = item.base.name
	if affixPoolCache[key] then return affixPoolCache[key] end
	local best = { }
	for id, m in pairs(item.affixes or { }) do
		if (m.type == "Prefix" or m.type == "Suffix") and (m.level or 1) <= ILVL and item:GetModSpawnWeight(m) > 0 then
			local g = m.group or id
			if not best[g] or (m.level or 0) > (best[g].mod.level or 0) then best[g] = { id = id, mod = m } end
		end
	end
	local pre, suf = { }, { }
	for g, e in pairs(best) do
		local entry = { id = e.id, group = g }
		if e.mod.type == "Prefix" then pre[#pre + 1] = entry else suf[#suf + 1] = entry end
	end
	table.sort(pre, function(a, b) return a.id < b.id end)
	table.sort(suf, function(a, b) return a.id < b.id end)
	affixPoolCache[key] = { pre = pre, suf = suf }
	return affixPoolCache[key]
end

-- Gene for an item: { kind = "rare"|"normal"|"unique", base = baseName, pre = {modIds}, suf = {modIds}, raw = uniqueRaw }
local function itemFromGene(gene)
	if gene.kind == "unique" then
		local it = new("Item"):Item(gene.raw, "UNIQUE", true)
		it:NormaliseQuality(); it:BuildModList()
		return it
	end
	local rarity = gene.kind == "normal" and "NORMAL" or "RARE"
	local it = new("Item"):Item("Rarity: " .. rarity .. "\nGA Item\n" .. gene.base .. "\nItem Level: " .. ILVL .. "\nQuality: 20\n", rarity)
	if gene.kind == "rare" then
		it.crafted = true
		local p, s = { limit = 3 }, { limit = 3 }
		for i = 1, 3 do p[i] = { modId = gene.pre[i] or "None", range = 1 } end
		for i = 1, 3 do s[i] = { modId = gene.suf[i] or "None", range = 1 } end
		it.prefixes, it.suffixes = p, s
		it:Craft()
	else
		it:BuildModList()
	end
	it.quality = 20
	it:BuildModList()
	return it
end

local function randomBase(itemType)
	local list = basesByType[itemType]
	if not list then return nil end
	return list[rand(#list)].name
end

local function pickAffixes(pool, n, existing)
	local out, used = { }, { }
	for _, id in ipairs(existing or { }) do
		if #out < n then
			local g = nil
			for _, e in ipairs(pool) do if e.id == id then g = e.group end end
			if g and not used[g] then used[g] = true; out[#out + 1] = id end
		end
	end
	local tries = 0
	while #out < n and tries < 60 and #pool > 0 do
		tries = tries + 1
		local e = pool[rand(#pool)]
		if not used[e.group] then used[e.group] = true; out[#out + 1] = e.id end
	end
	return out
end

local probeCache = { }
local function probeItem(baseName)
	if not probeCache[baseName] then
		probeCache[baseName] = new("Item"):Item("Rarity: RARE\nGA Item\n" .. baseName .. "\nItem Level: " .. ILVL .. "\n", "RARE")
	end
	return probeCache[baseName]
end

local function randomGene(itemType, slotName)
	local forceNormal = normalBodyOnly and itemType == "Body Armour"
	local uniques = uniquesByType[itemType]
	if not forceNormal and uniques and #uniques > 0 and rand() < UNIQUE_RATE then
		return { kind = "unique", raw = uniques[rand(#uniques)] }
	end
	local base = randomBase(itemType)
	if not base then return nil end
	if forceNormal then return { kind = "normal", base = base } end
	local pools = affixPools(probeItem(base))
	return { kind = "rare", base = base, pre = pickAffixes(pools.pre, 3), suf = pickAffixes(pools.suf, 3) }
end

local function mutateGene(gene, itemType)
	if gene.kind == "unique" or gene.kind == "normal" or rand() < 0.15 then
		if gene.kind == "normal" and rand() < 0.7 then
			return { kind = "normal", base = randomBase(itemType) }
		end
		return randomGene(itemType) or gene
	end
	local g = { kind = "rare", base = gene.base, pre = { }, suf = { } }
	for i, v in ipairs(gene.pre) do g.pre[i] = v end
	for i, v in ipairs(gene.suf) do g.suf[i] = v end
	if rand() < 0.15 then g.base = randomBase(itemType) end
	local pools = affixPools(probeItem(g.base))
	local list = rand() < 0.5 and "pre" or "suf"
	if #g[list] > 0 then table.remove(g[list], rand(#g[list])) end
	g.pre = pickAffixes(pools.pre, 3, g.pre)
	g.suf = pickAffixes(pools.suf, 3, g.suf)
	return g
end

local function copyGene(g)
	if not g then return nil end
	local c = { kind = g.kind, base = g.base, raw = g.raw }
	if g.pre then c.pre = { unpack(g.pre) } end
	if g.suf then c.suf = { unpack(g.suf) } end
	return c
end

local function geneKey(g)
	if not g then return "-" end
	if g.kind == "unique" then return "U:" .. g.raw:match("^[^\n]*") .. tostring(#g.raw) end
	if g.kind == "normal" then return "N:" .. g.base end
	local p, s = { unpack(g.pre) }, { unpack(g.suf) }
	table.sort(p); table.sort(s)
	return "R:" .. g.base .. ":" .. table.concat(p, ",") .. "/" .. table.concat(s, ",")
end

-- Equip a gear genome. Items are cached by gene so re-evaluating is cheap.
local itemCache = { }
local function getItem(gene)
	local k = geneKey(gene)
	local it = itemCache[k]
	if not it then
		local ok, res = pcall(itemFromGene, gene)
		if not ok or not res or not res.base then return nil end
		it = res
		itemsTab:AddItem(it, true)
		itemCache[k] = it
	end
	return it
end

local function equip(gear)
	for _, slot in ipairs(SLOTS) do
		local gene = gear[slot]
		local it = gene and getItem(gene)
		itemsTab.slots[slot]:SetSelItemId(it and it.id or 0)
	end
end

local function slotItemType(gear, slot)
	if slot == "Weapon 1" then return gear.setup[1] end
	if slot == "Weapon 2" then return gear.setup[2] end
	return SLOT_TYPE[slot]
end

local function randomGear(setupIdx)
	local gear = { setupIdx = setupIdx or rand(#weaponSetups) }
	gear.setup = weaponSetups[gear.setupIdx]
	for _, slot in ipairs(SLOTS) do
		local t = slotItemType(gear, slot)
		gear[slot] = t and randomGene(t, slot) or nil
	end
	return gear
end

---------------------------------------------------------------------------
-- Tree graph (same approach as optimizer.lua)
---------------------------------------------------------------------------
local function excluded(n)
	return n.isProxy or n.type == "OnlyImage" or n.type == "ClassStart" or n.type == "AscendClassStart"
		or n.variantRequirement or n.isFreeAllocate or n.isMultipleChoiceOption or n.isMultipleChoice
		or n.type == "Mastery" or n.type == "Socket" or not n.linked or #n.linked == 0
end
local mainElig, ascElig = { }, { }
for id, n in pairs(nodes) do
	if not excluded(n) then
		if not n.ascendancyName then mainElig[id] = true
		elseif n.ascendancyName == ASC_NAME then ascElig[id] = true end
	end
end
local function adjOf(elig, root)
	local adj = { }
	local function l(id)
		local r = { }
		for _, o in ipairs(nodes[id].linked) do if elig[o.id] or o.id == root then r[#r + 1] = o.id end end
		return r
	end
	for id in pairs(elig) do adj[id] = l(id) end
	adj[root] = l(root)
	return adj
end
local mainAdj, ascAdj = adjOf(mainElig, START), adjOf(ascElig, ASC_START)

local function countSet(s) local c = 0 for _ in pairs(s) do c = c + 1 end return c end
local function copySet(s) local c = { } for k, v in pairs(s) do c[k] = v end return c end
local function keys(s) local l = { } for k in pairs(s) do l[#l + 1] = k end return l end
local function isValuable(id) local t = nodes[id].type return t == "Notable" or t == "Keystone" end
local nodePower = { }
local function power(id) return nodePower[id] or 1 end

local function constraintOK(id, g)
	local uc = nodes[id].unlockConstraint
	if not uc then return true end
	for _, r in ipairs(uc.nodes) do if not (g.tree[r] or g.asc[r]) then return false end end
	return true
end
local function bfs(set, adj, root, g, maxD)
	local dist, parent, q, h = { [root] = 0 }, { }, { root }, 1
	for id in pairs(set) do dist[id] = 0; q[#q + 1] = id end
	while q[h] do
		local c = q[h]; h = h + 1
		if dist[c] < maxD then
			for _, nb in ipairs(adj[c] or { }) do
				if dist[nb] == nil and nb ~= root and constraintOK(nb, g) then dist[nb] = dist[c] + 1; parent[nb] = c; q[#q + 1] = nb end
			end
		end
	end
	return dist, parent
end
local function connectOnly(set, adj, root, g)
	local seen, q, h = { }, { root }, 1
	while q[h] do
		local c = q[h]; h = h + 1
		for _, nb in ipairs(adj[c] or { }) do
			if set[nb] and not seen[nb] and constraintOK(nb, g) then seen[nb] = true; q[#q + 1] = nb end
		end
	end
	for id in pairs(set) do if not seen[id] then set[id] = nil end end
end
local function pruneTo(set, budget, adj, root, keepW)
	local n = countSet(set)
	while n > budget do
		local leaves, ws, tot = { }, { }, 0
		for id in pairs(set) do
			local deg = 0
			for _, nb in ipairs(adj[id]) do if set[nb] or nb == root then deg = deg + 1 end end
			if deg <= 1 then
				local w = (isValuable(id) and 0.3 or 1) / power(id) * (keepW and keepW[id] or 1)
				leaves[#leaves + 1] = id; ws[#ws + 1] = w; tot = tot + w
			end
		end
		local v
		if #leaves == 0 then local a = keys(set); v = a[rand(#a)]
		else
			local r = rand() * tot
			for i, w in ipairs(ws) do r = r - w; if r <= 0 then v = leaves[i]; break end end
			v = v or leaves[#leaves]
		end
		set[v] = nil; n = n - 1
	end
end
local function addPath(set, parent, t)
	local c = t
	while c and not set[c] and parent[c] do set[c] = true; c = parent[c] end
end
local function fill(set, budget, adj, root, g, elig)
	local n, guard = countSet(set), 0
	while n < budget and guard < 200 do
		guard = guard + 1
		local dist, parent = bfs(set, adj, root, g, math.min(budget - n, 14))
		local c, ws, tot = { }, { }, 0
		for id, d in pairs(dist) do
			if d > 0 and elig[id] then
				local w = isValuable(id) and power(id) / d or (d == 1 and 0.08 * power(id) or nil)
				if w then c[#c + 1] = id; ws[#ws + 1] = w; tot = tot + w end
			end
		end
		if #c == 0 then break end
		local r, pick = rand() * tot, nil
		for i, w in ipairs(ws) do r = r - w; if r <= 0 then pick = c[i]; break end end
		addPath(set, parent, pick or c[#c])
		n = countSet(set)
	end
	if n > budget then pruneTo(set, budget, adj, root) end
end
local attrOpts = { }
for id in pairs(mainElig) do if nodes[id].isAttribute then attrOpts[id] = #nodes[id].options end end

---------------------------------------------------------------------------
-- Supports
---------------------------------------------------------------------------
local fam = { }
for id, gd in pairs(build.data.gems) do
	fam[id] = { }
	if type(gd.gemFamily) == "string" then fam[id][gd.gemFamily] = true end
end
local function clash(id, list, skip)
	for i, o in ipairs(list) do
		if i ~= skip then
			if o == id then return true end
			for f in pairs(fam[o] or { }) do if fam[id][f] then return true end end
		end
	end
	return false
end

---------------------------------------------------------------------------
-- Genome
---------------------------------------------------------------------------
local supportPool = { }
local function fixSupports(g)
	local kept = { }
	local inPool = { }
	for _, id in ipairs(supportPool) do inPool[id] = true end
	for _, id in ipairs(g.supports) do if inPool[id] and not clash(id, kept) and #kept < N_SUPPORTS then kept[#kept + 1] = id end end
	local t = 0
	while #kept < math.min(N_SUPPORTS, #supportPool) and t < 200 do
		t = t + 1
		local id = supportPool[rand(#supportPool)]
		if not clash(id, kept) then kept[#kept + 1] = id end
	end
	g.supports = kept
end

local function repair(g)
	connectOnly(g.asc, ascAdj, ASC_START, g)
	pruneTo(g.asc, ASC_BUDGET, ascAdj, ASC_START)
	fill(g.asc, ASC_BUDGET, ascAdj, ASC_START, g, ascElig)
	for _ = 1, 3 do
		connectOnly(g.tree, mainAdj, START, g)
		pruneTo(g.tree, BUDGET, mainAdj, START)
		connectOnly(g.tree, mainAdj, START, g)
		fill(g.tree, BUDGET, mainAdj, START, g, mainElig)
		connectOnly(g.tree, mainAdj, START, g)
		if countSet(g.tree) >= BUDGET then break end
	end
	for id in pairs(g.attr) do if not g.tree[id] then g.attr[id] = nil end end
	for id in pairs(g.tree) do if attrOpts[id] and not g.attr[id] then g.attr[id] = rand(attrOpts[id]) end end
	fixSupports(g)
	return g
end

local function cloneGear(gear)
	local c = { setupIdx = gear.setupIdx, setup = gear.setup }
	for _, s in ipairs(SLOTS) do c[s] = copyGene(gear[s]) end
	return c
end
local function clone(g)
	return { tree = copySet(g.tree), asc = copySet(g.asc), attr = copySet(g.attr), supports = { unpack(g.supports) }, gear = cloneGear(g.gear) }
end

local lastGrantSig
local function applyGenome(g)
	spec:ResetNodes(); spec.hashOverrides = { }
	for id in pairs(g.tree) do local n = nodes[id]; n.alloc = true; n.allocMode = 0; spec.allocNodes[id] = n end
	for id in pairs(g.asc) do local n = nodes[id]; n.alloc = true; n.allocMode = 0; spec.allocNodes[id] = n end
	for id, idx in pairs(g.attr) do if g.tree[id] then spec:SwitchAttributeNode(id, idx) end end
	spec:BuildAllDependsAndPaths()
	equip(g.gear)
	setGems(g.supports)
	-- Skills granted by passives/items only become socket groups in PoB's MAIN pass
	local sig = { }
	for id, n in pairs(spec.allocNodes) do if n.grantedSkills and #n.grantedSkills > 0 then sig[#sig + 1] = id end end
	table.sort(sig)
	for _, s in ipairs(SLOTS) do sig[#sig + 1] = geneKey(g.gear[s]) end
	sig = table.concat(sig, ",")
	if sig ~= lastGrantSig then
		lastGrantSig = sig
		build.buildFlag = true
		runCallback("OnFrame")
		selectMain()
	end
end

local function field(o, name)
	local v = o
	for p in name:gmatch("[^%.]+") do if type(v) ~= "table" then return 0 end v = v[p] end
	return tonumber(v) or 0
end
local function dps(o)
	local v = field(o, "CombinedDPS")
	if v <= 0 then v = field(o, "Minion.CombinedDPS") end
	return v
end

local function calcOutput()
	wipeGlobalCache()
	local env = calcs.initEnv(build, "CALCULATOR")
	calcs.perform(env)
	return env.player.output, env
end

local function score(o)
	local d, def = dps(o), math.max(field(o, DEF_METRIC), 1)
	if d <= 0 then return 0, { "no damage" } end
	local fit = d * def ^ DEF_W
	local pen = { }
	for _, e in ipairs({ "Fire", "Cold", "Lightning" }) do
		local r = field(o, e .. "Resist")
		if r < RES_CAP then
			fit = fit / (1 + (RES_CAP - r) / 25) ^ 2
			pen[#pen + 1] = string.format("%s %d%%", e, r)
		end
	end
	if CHAOS_RES then
		local r = field(o, "ChaosResist")
		if r < CHAOS_RES then fit = fit / (1 + (CHAOS_RES - r) / 25) ^ 2; pen[#pen + 1] = string.format("Chaos %d%%", r) end
	end
	for _, a in ipairs({ "Str", "Dex", "Int" }) do
		local req, have = field(o, "Req" .. a), field(o, a)
		if req > have then fit = fit * ((have + 1) / (req + 1)) ^ 4; pen[#pen + 1] = string.format("%s %d/%d", a, have, req) end
	end
	return fit, pen
end

local function genomeKey(g)
	local t = keys(g.tree); table.sort(t)
	local a = keys(g.asc); table.sort(a)
	local at = { }
	for _, id in ipairs(t) do at[#at + 1] = g.attr[id] or "" end
	local s = { unpack(g.supports) }; table.sort(s)
	local gk = { tostring(g.gear.setupIdx) }
	for _, sl in ipairs(SLOTS) do gk[#gk + 1] = geneKey(g.gear[sl]) end
	return table.concat(t, ",") .. "|" .. table.concat(a, ",") .. "|" .. table.concat(at) .. "|" .. table.concat(s, ",") .. "|" .. table.concat(gk, ";")
end

local evals, cache, errs = 0, { }, 0
local function evaluate(g)
	local k = genomeKey(g)
	local c = cache[k]
	if c then g.fitness, g.stats, g.pen = c.f, c.s, c.p; return g.fitness end
	evals = evals + 1
	local ok, err = pcall(function()
		applyGenome(g)
		local o = calcOutput()
		g.fitness, g.pen = score(o)
		g.stats = { DPS = dps(o), Def = field(o, DEF_METRIC), Life = field(o, "Life"), Armour = field(o, "Armour"),
			Fire = field(o, "FireResist"), Cold = field(o, "ColdResist"), Light = field(o, "LightningResist"), Chaos = field(o, "ChaosResist") }
	end)
	if not ok then
		g.fitness, g.stats, g.pen = 0, { }, { "error" }
		if errs < 5 then errs = errs + 1; io.stderr:write("[warn] " .. tostring(err) .. "\n") end
	end
	cache[k] = { f = g.fitness, s = g.stats, p = g.pen }
	return g.fitness
end

-- Cache can grow large; items too. Keep memory in check.
local function trimCaches()
	local n = 0
	for _ in pairs(cache) do n = n + 1 end
	if n > 20000 then cache = { } end
	local m = 0
	for _ in pairs(itemCache) do m = m + 1 end
	if m > 6000 then
		for k, it in pairs(itemCache) do itemsTab.items[it.id] = nil end
		itemsTab.itemOrderList = { }
		itemCache = { }
		lastGrantSig = nil
	end
end

---------------------------------------------------------------------------
-- Setup: support pool (scored on a sample of random gear) and node power
---------------------------------------------------------------------------
local function emptyGenome(gear)
	return { tree = { }, asc = { }, attr = { }, supports = { }, gear = gear or randomGear() }
end

print(string.format("%s / %s  skill %s  level %d  points %d+%d  setups: %d  normal-body-only: %s  uniques: %s",
	spec.curClassName, spec.curAscendClassName, skillGd.name, LEVEL, BUDGET, ASC_BUDGET, #weaponSetups, tostring(normalBodyOnly),
	UNIQUE_RATE > 0 and "yes" or "no"))
for i, s in ipairs(weaponSetups) do print(string.format("  weapon setup %d: %s%s", i, s[1], s[2] and (" + " .. s[2]) or "")) end

do
	-- reference gear: rare weapons with damage, for scoring supports and nodes
	local ref = emptyGenome(randomGear(1))
	ref.supports = { }
	applyGenome(ref)
	local _, env = calcOutput()
	local active
	for _, s in ipairs(env.player.activeSkillList) do if s.socketGroup == mainGroup then active = s end end
	if not active then error("PoB could not build " .. skillGd.name .. " with the generated weapon") end
	local scored, seen = { }, { }
	for id, sd in pairs(build.data.gems) do
		local ge = sd.grantedEffect
		if ge and ge.support and not ge.fromItem and not ge.fromTree and not ge.legacy and not ge.isLineage and not seen[sd.name] then
			local ok, can = pcall(calcLib.canGrantedEffectSupportActiveSkill, ge, active)
			if ok and can then
				seen[sd.name] = true
				setGems({ id })
				local o = calcOutput()
				scored[#scored + 1] = { id = id, s = dps(o) }
			end
		end
	end
	table.sort(scored, function(a, b) return a.s > b.s end)
	for i = 1, math.min(45, #scored) do supportPool[i] = scored[i].id end
	print(string.format("Support pool: %d of %d compatible supports", #supportPool, #scored))

	-- node power on a half tree
	ref = repair(ref)
	pruneTo(ref.tree, math.floor(BUDGET / 2), mainAdj, START)
	applyGenome(ref)
	local base = calcOutput()
	local function obj(o) return math.max(dps(o), 1e-6) * math.max(field(o, DEF_METRIC), 1) ^ DEF_W end
	local b0 = obj(base)
	local t0 = os.clock()
	for id in pairs(mainElig) do
		if not ref.tree[id] then
			local ok, o = pcall(function()
				wipeGlobalCache()
				local e = calcs.initEnv(build, "CALCULATOR", { addNodes = { [nodes[id]] = true } })
				calcs.perform(e)
				return e.player.output
			end)
			if ok then nodePower[id] = math.max(0.25, math.min(12, 1 + (obj(o) / b0 - 1) * 25)) end
		end
	end
	for id in pairs(ascElig) do
		if not ref.asc[id] then
			local ok, o = pcall(function()
				wipeGlobalCache()
				local e = calcs.initEnv(build, "CALCULATOR", { addNodes = { [nodes[id]] = true } })
				calcs.perform(e)
				return e.player.output
			end)
			if ok then nodePower[id] = math.max(0.25, math.min(12, 1 + (obj(o) / b0 - 1) * 15)) end
		end
	end
	print(string.format("Scored passives in %.0fs", os.clock() - t0))
end

---------------------------------------------------------------------------
-- Operators
---------------------------------------------------------------------------
local function randomGenome() return repair(emptyGenome()) end

local function mutateGear(gear)
	local r = rand()
	if r < 0.08 and #weaponSetups > 1 then
		local idx = rand(#weaponSetups)
		if idx ~= gear.setupIdx then
			gear.setupIdx = idx; gear.setup = weaponSetups[idx]
			gear["Weapon 1"] = randomGene(gear.setup[1])
			gear["Weapon 2"] = gear.setup[2] and randomGene(gear.setup[2]) or nil
			return
		end
	end
	local slot = SLOTS[rand(#SLOTS)]
	local t = slotItemType(gear, slot)
	if not t then return end
	gear[slot] = gear[slot] and mutateGene(gear[slot], t) or randomGene(t)
end

local function mutate(g)
	local r = rand()
	if r < 0.40 then
		for _ = 1, rand(1, 2) do mutateGear(g.gear) end
	elseif r < 0.62 then
		pruneTo(g.tree, countSet(g.tree) - rand(1, 4), mainAdj, START)
	elseif r < 0.72 then
		local dist, parent = bfs(g.tree, mainAdj, START, g, 12)
		local c = { }
		for id, d in pairs(dist) do if d > 0 and mainElig[id] and isValuable(id) then c[#c + 1] = id end end
		if #c > 0 then addPath(g.tree, parent, c[rand(#c)]) end
	elseif r < 0.80 then
		local a = keys(g.attr)
		for _ = 1, math.min(#a, rand(1, 3)) do local id = a[rand(#a)]; g.attr[id] = rand(attrOpts[id]) end
	elseif r < 0.90 then
		pruneTo(g.asc, countSet(g.asc) - rand(1, 2), ascAdj, ASC_START)
	else
		if #g.supports > 0 then
			local s = rand(#g.supports)
			for _ = 1, 30 do
				local id = supportPool[rand(#supportPool)]
				if not clash(id, g.supports, s) then g.supports[s] = id; break end
			end
		end
	end
	return repair(g)
end

local function crossover(a, b)
	local c = { tree = { }, asc = { }, attr = { }, supports = { } }
	local kw = { }
	for id in pairs(a.tree) do c.tree[id] = true end
	for id in pairs(b.tree) do c.tree[id] = true end
	for id in pairs(c.tree) do kw[id] = (a.tree[id] and b.tree[id]) and 0.15 or 1 end
	pruneTo(c.tree, BUDGET, mainAdj, START, kw)
	for id in pairs(a.asc) do c.asc[id] = true end
	for id in pairs(b.asc) do c.asc[id] = true end
	local ka = { }
	for id in pairs(c.asc) do ka[id] = (a.asc[id] and b.asc[id]) and 0.15 or 1 end
	pruneTo(c.asc, ASC_BUDGET, ascAdj, ASC_START, ka)
	for id in pairs(c.tree) do c.attr[id] = (rand() < 0.5 and a.attr[id] or b.attr[id]) or a.attr[id] or b.attr[id] end
	c.supports = { unpack((rand() < 0.5 and a or b).supports) }
	-- gear: uniform crossover per slot; weapons come together from one parent
	local wp = rand() < 0.5 and a or b
	c.gear = { setupIdx = wp.gear.setupIdx, setup = wp.gear.setup }
	for _, s in ipairs(SLOTS) do
		local src = (s == "Weapon 1" or s == "Weapon 2") and wp or (rand() < 0.5 and a or b)
		c.gear[s] = copyGene(src.gear[s])
	end
	return repair(c)
end

---------------------------------------------------------------------------
-- Reporting
---------------------------------------------------------------------------
local function fmt(v) v = v or 0; if v >= 1e6 then return string.format("%.2fM", v / 1e6) elseif v >= 1e4 then return string.format("%.1fk", v / 1e3) end return string.format("%.0f", v) end
local function describe(g)
	local s = g.stats or { }
	local txt = string.format("DPS %s  %s %s  Life %s  Res %d/%d/%d/%d", fmt(s.DPS), DEF_METRIC, fmt(s.Def), fmt(s.Life),
		s.Fire or 0, s.Cold or 0, s.Light or 0, s.Chaos or 0)
	local setup = g.gear.setup
	txt = txt .. "  [" .. setup[1] .. (setup[2] and (" + " .. setup[2]) or "") .. "]"
	if g.pen and #g.pen > 0 then txt = txt .. "  unmet: " .. table.concat(g.pen, ", ") end
	return txt
end

local OUT = userPath(opts.out or "best_gear_build.xml")
local function writeFile(p, t) local f = assert(io.open(p, "wb")); f:write(t); f:close() end

local function writeBest(g, final)
	applyGenome(g)
	-- remove every unused item so the saved build only contains what's equipped
	local keep = { }
	for _, s in ipairs(SLOTS) do local id = itemsTab.slots[s].selItemId; if id and id ~= 0 then keep[id] = true end end
	local removed = { }
	for id, it in pairs(itemsTab.items) do if not keep[id] then removed[id] = it end end
	for id in pairs(removed) do itemsTab.items[id] = nil end
	local order = itemsTab.itemOrderList
	itemsTab.itemOrderList = { }
	for _, id in ipairs(order) do if keep[id] then table.insert(itemsTab.itemOrderList, id) end end
	build.buildFlag = true
	runCallback("OnFrame"); selectMain()
	build.buildFlag = true
	runCallback("OnFrame")
	local xml = build:SaveDB("code")
	writeFile(OUT, xml)
	writeFile(OUT .. ".code.txt", (common.base64.encode(Deflate(xml)):gsub("+", "-"):gsub("/", "_")) .. "\n")
	-- restore the item pool
	for id, it in pairs(removed) do itemsTab.items[id] = it end
	itemsTab.itemOrderList = order
	lastGrantSig = nil
	if final then
		local L = { }
		local function add(f, ...) L[#L + 1] = string.format(f, ...) end
		add("%s / %s, level %d", spec.curClassName, spec.curAscendClassName, LEVEL)
		add("%s", describe(g))
		add("")
		add("Skill: %s", skillGd.name)
		for _, id in ipairs(g.supports) do add("  + %s", build.data.gems[id].name) end
		add("")
		add("Equipment:")
		for _, s in ipairs(SLOTS) do
			local id = itemsTab.slots[s].selItemId
			local it = id and itemsTab.items[id]
			if it then
				add("  %-12s %s%s", s, it.rarity == "UNIQUE" and (it.title .. ", ") or (it.rarity == "NORMAL" and "(normal) " or ""), it.baseName)
				if it.rarity ~= "UNIQUE" then
					for _, ml in ipairs(it.explicitModLines) do add("               %s", ml.line) end
				end
			end
		end
		add("")
		add("Ascendancy:")
		for id in pairs(g.asc) do add("  %s", nodes[id].dn) end
		add("")
		add("Notables / keystones:")
		local l = { }
		for id in pairs(g.tree) do if isValuable(id) then l[#l + 1] = (nodes[id].type == "Keystone" and "[K] " or "") .. nodes[id].dn end end
		table.sort(l)
		for _, x in ipairs(l) do add("  %s", x) end
		local mo = build.calcsTab.mainOutput or { }
		add("")
		add("PoB check: CombinedDPS %s  Life %s  Armour %s  EHP %s  Res %d/%d/%d/%d", fmt(dps(mo)), fmt(field(mo, "Life")), fmt(field(mo, "Armour")), fmt(field(mo, "TotalEHP")),
			field(mo, "FireResist"), field(mo, "ColdResist"), field(mo, "LightningResist"), field(mo, "ChaosResist"))
		writeFile(OUT .. ".summary.txt", table.concat(L, "\n") .. "\n")
		print(table.concat(L, "\n"))
	end
end

---------------------------------------------------------------------------
-- Evolution
---------------------------------------------------------------------------
local POP, GENS = num("pop", 60), num("gens", 200)
local ELITE, TOUR, PCROSS, STALL = num("elite", 4), num("tournament", 3), num("crossover", 0.6), num("stall", 25)
local TIME = opts.time and num("time")
local t0 = os.clock()

local pop = { }
-- make sure every weapon setup is represented at the start
for i = 1, POP do
	local g = repair(emptyGenome(randomGear(((i - 1) % #weaponSetups) + 1)))
	evaluate(g)
	pop[i] = g
end
local function sortPop() table.sort(pop, function(a, b) return a.fitness > b.fitness end) end
local function pick()
	local best
	for _ = 1, TOUR do local c = pop[rand(#pop)]; if not best or c.fitness > best.fitness then best = c end end
	return best
end
sortPop()
local best = clone(pop[1]); best.fitness, best.stats, best.pen = pop[1].fitness, pop[1].stats, pop[1].pen
local lastImp = 0
print(string.format("gen %3d  %s  (%d evals %.0fs)", 0, describe(best), evals, os.clock() - t0))

-- per-setup bests, so the user can see how the weapon choices compare
local setupBest = { }
local function trackSetup(g)
	local b = setupBest[g.gear.setupIdx]
	if not b or g.fitness > b.fitness then
		local c = clone(g); c.fitness, c.stats, c.pen = g.fitness, g.stats, g.pen
		setupBest[g.gear.setupIdx] = c
	end
end
for _, g in ipairs(pop) do trackSetup(g) end

for gen = 1, GENS do
	local nxt = { }
	for i = 1, ELITE do nxt[i] = pop[i] end
	while #nxt < POP do
		local child
		if rand() < PCROSS then
			child = crossover(pick(), pick())
			if rand() < 0.5 then child = mutate(child) end
		else
			child = mutate(clone(pick()))
		end
		evaluate(child)
		trackSetup(child)
		nxt[#nxt + 1] = child
	end
	pop = nxt
	sortPop()
	if pop[1].fitness > best.fitness * (1 + 1e-9) then
		best = clone(pop[1]); best.fitness, best.stats, best.pen = pop[1].fitness, pop[1].stats, pop[1].pen
		lastImp = gen
	end
	if gen - lastImp >= STALL then
		for i = math.floor(POP / 4) + 1, POP do
			local g
			if rand() < 0.6 then g = clone(best); for _ = 1, rand(3, 8) do g = mutate(g) end else g = randomGenome() end
			evaluate(g); trackSetup(g); pop[i] = g
		end
		sortPop(); lastImp = gen
		print("  (stalled - injected diversity)")
	end
	trimCaches()
	print(string.format("gen %3d  %s  (%d evals %.0fs)", gen, describe(best), evals, os.clock() - t0))
	if TIME and os.clock() - t0 > TIME then print("time limit reached") break end
end

-- Polish: greedy per-slot item search + supports
local POLISH = num("polish", 400)
if POLISH > 0 then
	print("Polishing...")
	for slot = 1, #best.supports do
		for _, id in ipairs(supportPool) do
			if not clash(id, best.supports, slot) then
				local g = clone(best); g.supports[slot] = id
				if evaluate(g) > best.fitness then best = g end
			end
		end
	end
	for _ = 1, POLISH do
		local g = clone(best)
		if rand() < 0.6 then mutateGear(g.gear) else g = mutate(g) end
		repair(g)
		if evaluate(g) > best.fitness then best = g end
	end
	print("after polish: " .. describe(best))
end

print("")
print("Best per weapon setup:")
for i, s in ipairs(weaponSetups) do
	local b = setupBest[i]
	print(string.format("  %-32s %s", s[1] .. (s[2] and (" + " .. s[2]) or ""), b and describe(b) or "-"))
end
print("")
writeBest(best, true)
print("")
print("Build written to " .. OUT .. " (import code in " .. OUT .. ".code.txt)")
