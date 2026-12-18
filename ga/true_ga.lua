-- A canonical genetic algorithm for Path of Building (PoE2) builds.
--
--  * Fixed-length chromosome of real-valued genes in [0,1).
--  * A deterministic DECODER turns any chromosome into a legal build:
--      - passive tree / ascendancy: one priority gene per node; points are spent
--        greedily on the highest-priority node adjacent to the current tree
--      - gear: per slot, genes pick unique-vs-rare, the base, 6 affixes and their rolls
--      - supports: one gene per support slot, indexing every compatible support gem
--      - attribute passives: one gene each (Str/Dex/Int)
--    The decoder never rewrites the chromosome; invalid choices are simply skipped.
--  * Random initial population (no seeding, no pre-scoring, no heuristics).
--  * Fitness from PoB's own calculations. Lexicographic via penalties: any build
--    with uncapped resistances / unmet attributes scores below every valid build.
--  * Tournament selection, uniform crossover, per-gene mutation (rate ~1/L),
--    elitism. Nothing else (no hill climbing, no repair operators).

io.stdout:setvbuf("no")
local scriptDir = (arg and arg[0] and arg[0]:match("^(.*)[/\\]")) or "."
local userCwd = os.getenv("GA_CWD")

local HELP = [[
Canonical GA for PoE2 builds (Path of Building calculations)

  --ascendancy NAME       e.g. "Smith of Kitava"            (required)
  --skill NAME            main skill gem, e.g. Sunder        (required)
  --level N               character level (default 90)
  --item-level N          item level for rares (default 82)
  --no-uniques            rares only
  --res-cap N             fire/cold/lightning target (default 75)
  --chaos-res N           chaos resistance target (default: not required)
  --defence METRIC        PoB output used as defence (default TotalEHP)
  --defence-weight W      fitness = DPS * Defence^W for valid builds (default 1)
  --pop N                 population size (default 200)
  --gens N                generations (default 400)
  --time S                stop after S seconds
  --elite N               elites copied each generation (default 2)
  --tournament K          tournament size (default 3)
  --crossover P           crossover probability (default 0.9)
  --mutation P            per-gene mutation probability (default 1/genome length)
  --seed N                random seed
  --out FILE              output build (default ga_build.xml)
  --log FILE              CSV of best/mean fitness per generation
  --workers N             parallel PoB evaluator processes (default: CPU threads - 2; 1 = serial)
  --status FILE           every generation, atomically write a Lua status table (for the PoB GUI "GA" tab);
                          also saves the best build to --out whenever it improves (at most every 10 s)
  --stop-file FILE        stop cleanly (saving the best build) when FILE appears (default with --status: FILE.stop)
  --watch-pid PID         stop cleanly when process PID exits (used by the PoB GUI)
  --verbose
]]

local function parseArgs(argv)
	local o, i = { }, 1
	local flags = { ["no-uniques"] = true, help = true, verbose = true, worker = true }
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

-- Optional live status for the PoB GUI "GA" tab. Nothing here runs unless --status / --stop-file is given.
local STATUS = (not opts.worker) and opts.status and userPath(opts.status) or nil
local STOP_FILE = (not opts.worker) and (opts["stop-file"] and userPath(opts["stop-file"]) or (STATUS and STATUS .. ".stop")) or nil
local function luaLiteral(v)
	local t = type(v)
	if t == "number" then
		if v ~= v then return "(0/0)" elseif v == math.huge then return "1e309" elseif v == -math.huge then return "-1e309" end
		return string.format("%.17g", v)
	elseif t == "string" then return string.format("%q", v)
	elseif t == "boolean" then return tostring(v)
	elseif t == "table" then
		local parts, n = { }, #v
		for i = 1, n do parts[#parts + 1] = luaLiteral(v[i]) end
		local keys = { }
		for k in pairs(v) do if type(k) == "string" then keys[#keys + 1] = k end end
		table.sort(keys)
		for _, k in ipairs(keys) do parts[#parts + 1] = "[" .. string.format("%q", k) .. "]=" .. luaLiteral(v[k]) end
		return "{" .. table.concat(parts, ",") .. "}"
	end
	return "nil"
end
local statusSeq, statusPid = 0, nil
if STATUS then
	local ffiS = require("ffi")
	pcall(ffiS.cdef, "unsigned long GetCurrentProcessId(void);")
	statusPid = tonumber(ffiS.C.GetCurrentProcessId())
end
-- Never fatal: a reader may briefly hold the file open, in which case this update is skipped.
local function writeStatusFile(t)
	if not STATUS then return end
	statusSeq = statusSeq + 1
	t.seq, t.wall, t.pid = statusSeq, os.time(), statusPid
	local text = "return " .. luaLiteral(t) .. "\n"
	pcall(function()
		local tmp = STATUS .. ".tmp"
		local f = io.open(tmp, "wb")
		if not f then return end
		f:write(text); f:close()
		if not os.rename(tmp, STATUS) then os.remove(STATUS); os.rename(tmp, STATUS) end
	end)
end
-- --watch-pid P: also stop when process P exits (the PoB GUI passes its own pid, so closing PoB
-- doesn't leave a hidden GA running).
local WATCH_PID = (not opts.worker) and opts["watch-pid"] and tonumber(opts["watch-pid"]) or nil
local watchHandle
if WATCH_PID then
	local ffiW = require("ffi")
	pcall(ffiW.cdef, [[
		void* OpenProcess(unsigned long access, int inherit, unsigned long pid);
		int GetExitCodeProcess(void* h, unsigned long* code);
	]])
	watchHandle = ffiW.C.OpenProcess(0x1000, 0, WATCH_PID) -- PROCESS_QUERY_LIMITED_INFORMATION
	if watchHandle == nil then -- NULL cdata: could not open (already gone?) -> don't watch
		io.stderr:write("[warn] --watch-pid: cannot open process " .. WATCH_PID .. "\n")
		watchHandle = nil
	end
end
local function watchedProcessGone()
	if not watchHandle then return false end
	local code = require("ffi").new("unsigned long[1]")
	if require("ffi").C.GetExitCodeProcess(watchHandle, code) == 0 then return false end
	return code[0] ~= 259 -- STILL_ACTIVE
end
local function stopRequested()
	if watchedProcessGone() then return true end
	if not STOP_FILE then return false end
	local f = io.open(STOP_FILE, "rb")
	if f then f:close(); return true end
	return false
end
if STOP_FILE then os.remove(STOP_FILE) end
writeStatusFile({ state = "booting", ascendancy = opts.ascendancy, skill = opts.skill })

if opts.verbose then GA_POB_VERBOSE = true end
dofile(scriptDir .. "/bootstrap.lua")
local calcs = build.calcsTab.calcs
local SEED = num("seed", os.time())
math.randomseed(SEED); for _ = 1, 10 do math.random() end
local rand = math.random

local LEVEL = num("level", 90)
local ILVL = num("item-level", 82)
local RES_CAP = num("res-cap", 75)
local CHAOS_RES = opts["chaos-res"] and num("chaos-res")
local DEF_METRIC = opts.defence or "TotalEHP"
local DEF_W = num("defence-weight", 1)
local USE_UNIQUES = not opts["no-uniques"]

---------------------------------------------------------------------------
-- Character
---------------------------------------------------------------------------
newBuild()
local spec = build.spec
local tree = spec.tree
local asc = tree.ascendNameMap[opts.ascendancy]
if not asc then for n, v in pairs(tree.ascendNameMap) do if n:lower() == opts.ascendancy:lower() then asc = v end end end
if not asc or asc.ascendClassId == 0 then error("Unknown ascendancy " .. opts.ascendancy) end
spec:SelectClass(asc.classId)
spec:SelectAscendClass(asc.ascendClassId)
build.characterLevel = LEVEL
build.characterLevelAutoMode = false
build.configTab:BuildModList()
local nodes = spec.nodes
local START, ASC_START = spec.curClass.startNodeId, spec.curAscendClass.startNodeId
local ASC_NAME = nodes[ASC_START].ascendancyName
local BUDGET = num("points", LEVEL - 1 + build.acts[build.maxActs].questPoints)
local ASC_BUDGET = num("asc-points", 8)
local N_SUPPORTS = num("supports", 5)

local normalBodyOnly = false
for _, n in pairs(nodes) do
	if n.ascendancyName == ASC_NAME and n.isFreeAllocate then
		for _, l in ipairs(n.sd or { }) do if l:find("Can only use a Normal Body Armour") then normalBodyOnly = true end end
	end
end

---------------------------------------------------------------------------
-- Gene index lists (sorted so the encoding is stable)
---------------------------------------------------------------------------
local function excluded(n)
	return n.isProxy or n.type == "OnlyImage" or n.type == "ClassStart" or n.type == "AscendClassStart"
		or n.variantRequirement or n.isFreeAllocate or n.isMultipleChoiceOption or n.isMultipleChoice
		or n.type == "Mastery" or n.type == "Socket" or not n.linked or #n.linked == 0
end
local treeNodes, ascNodes = { }, { }
for id, n in pairs(nodes) do
	if not excluded(n) then
		if not n.ascendancyName then treeNodes[#treeNodes + 1] = id
		elseif n.ascendancyName == ASC_NAME then ascNodes[#ascNodes + 1] = id end
	end
end
table.sort(treeNodes); table.sort(ascNodes)
local eligible = { }
for _, id in ipairs(treeNodes) do eligible[id] = true end
for _, id in ipairs(ascNodes) do eligible[id] = true end
local attrNodes = { }
for _, id in ipairs(treeNodes) do if nodes[id].isAttribute then attrNodes[#attrNodes + 1] = id end end

-- Skill and supports
local skillsTab = build.skillsTab
local _, skillGd = skillsTab:FindSkillGem(opts.skill)
if not skillGd then error("Unknown skill " .. opts.skill) end

-- Gear
local itemsTab = build.itemsTab
local SLOTS = { "Weapon 1", "Weapon 2", "Helmet", "Body Armour", "Gloves", "Boots", "Amulet", "Ring 1", "Ring 2", "Belt" }
local SLOT_TYPE = { Helmet = "Helmet", ["Body Armour"] = "Body Armour", Gloves = "Gloves", Boots = "Boots",
	Amulet = "Amulet", ["Ring 1"] = "Ring", ["Ring 2"] = "Ring", Belt = "Belt" }

-- Weapon options for Weapon 1: every base whose type the skill can use.
-- Weapon 2 options: anything that can legally go with it (decided per decode).
local weaponTypes = { }
for wt in pairs(skillGd.grantedEffect.weaponTypes or { }) do weaponTypes[wt] = true end

local baseByName = { }
for _, b in pairs(data.itemBases) do baseByName[b.name] = b end
local basesByType = { }
for name, b in pairs(data.itemBases) do
	if not b.hidden and (b.req.level or 0) <= ILVL then
		basesByType[b.type] = basesByType[b.type] or { }
		table.insert(basesByType[b.type], b.name)
	end
end
for _, l in pairs(basesByType) do table.sort(l) end
local function concatBases(types)
	local out = { }
	for _, t in ipairs(types) do for _, n in ipairs(basesByType[t] or { }) do out[#out + 1] = n end end
	return out
end
local wtList = { }
for wt in pairs(weaponTypes) do wtList[#wtList + 1] = wt end
table.sort(wtList)
local weapon1Bases = concatBases(wtList)
local offhandTypes = { }
for _, wt in ipairs(wtList) do
	local info = data.weaponTypeInfo[wt]
	if info and info.oneHand then offhandTypes[#offhandTypes + 1] = wt end
end
offhandTypes[#offhandTypes + 1] = "Shield"
local weapon2Bases = concatBases(offhandTypes)

local uniquesByType = { }
if USE_UNIQUES then
	local names = { }
	for name in pairs(main.uniqueDB.list) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		local it = main.uniqueDB.list[name]
		if (it.requirements.level or 0) <= LEVEL then
			uniquesByType[it.type] = uniquesByType[it.type] or { }
			table.insert(uniquesByType[it.type], it.raw)
		end
	end
end

local uniqueTwoHand = { }
for _, list in pairs(uniquesByType) do
	for _, raw in ipairs(list) do
		local it = new("Item"):Item(raw, "UNIQUE")
		uniqueTwoHand[raw] = it.base and it.base.tags and it.base.tags.twohand or false
	end
end
local slotBaseList, slotUniqueList = { }, { }
for _, s in ipairs(SLOTS) do
	if s == "Weapon 1" then
		slotBaseList[s] = weapon1Bases
		slotUniqueList[s] = { }
		for _, wt in ipairs(wtList) do for _, r in ipairs(uniquesByType[wt] or { }) do table.insert(slotUniqueList[s], r) end end
	elseif s == "Weapon 2" then
		slotBaseList[s] = weapon2Bases
		slotUniqueList[s] = { }
		for _, wt in ipairs(offhandTypes) do for _, r in ipairs(uniquesByType[wt] or { }) do table.insert(slotUniqueList[s], r) end end
	else
		slotBaseList[s] = basesByType[SLOT_TYPE[s]] or { }
		slotUniqueList[s] = (normalBodyOnly and s == "Body Armour") and { } or (uniquesByType[SLOT_TYPE[s]] or { })
	end
end

---------------------------------------------------------------------------
-- Chromosome layout
---------------------------------------------------------------------------
local L = 0
local function alloc(n) local s = L + 1; L = L + n; return s end
local G_TREE = alloc(#treeNodes)
local G_ASC = alloc(#ascNodes)
local G_ATTR = alloc(#attrNodes)
local G_SUP = alloc(N_SUPPORTS)
local GEAR_GENES = 15 -- [1] use-weapon2, [2] unique?, [3] unique index, [4] base, [5..10] affix picks, [11..15] spare roll genes
local G_GEAR = { }
for i, s in ipairs(SLOTS) do G_GEAR[s] = alloc(GEAR_GENES) end
-- roll genes: one per affix
local G_ROLL = { }
for _, s in ipairs(SLOTS) do G_ROLL[s] = alloc(6) end

local function pickIdx(gene, n) return math.min(n, math.floor(gene * n) + 1) end

---------------------------------------------------------------------------
-- Decoder: chromosome -> build
---------------------------------------------------------------------------
local function constraintOK(id, alloced)
	local uc = nodes[id].unlockConstraint
	if not uc then return true end
	for _, r in ipairs(uc.nodes) do if not alloced[r] then return false end end
	return true
end

-- Grow from root, each step taking the frontier node with highest priority.
local function decodeTree(chrom, base, list, root, budget)
	local prio = { }
	for i, id in ipairs(list) do prio[id] = chrom[base + i - 1] end
	local alloced, frontier = { }, { }
	local function expand(id)
		for _, o in ipairs(nodes[id].linked) do
			local oid = o.id
			if prio[oid] and not alloced[oid] then frontier[oid] = true end
		end
	end
	expand(root)
	local count = 0
	while count < budget do
		local best, bestP
		for id in pairs(frontier) do
			if constraintOK(id, alloced) and (not bestP or prio[id] > bestP or (prio[id] == bestP and id < best)) then best, bestP = id, prio[id] end
		end
		if not best then break end
		frontier[best] = nil
		alloced[best] = true
		count = count + 1
		expand(best)
	end
	return alloced
end

-- Affix pools per base (all tiers allowed at this item level)
local affixCache = { }
local function affixPools(baseName)
	local c = affixCache[baseName]
	if c then return c end
	local probe = new("Item"):Item("Rarity: RARE\nGA\n" .. baseName .. "\nItem Level: " .. ILVL .. "\n", "RARE")
	local pre, suf = { }, { }
	if probe.base then
		local ids = { }
		for id in pairs(probe.affixes or { }) do ids[#ids + 1] = id end
		table.sort(ids)
		for _, id in ipairs(ids) do
			local m = probe.affixes[id]
			if (m.type == "Prefix" or m.type == "Suffix") and (m.level or 1) <= ILVL and probe:GetModSpawnWeight(m) > 0 then
				local e = { id = id, group = m.group or id }
				if m.type == "Prefix" then pre[#pre + 1] = e else suf[#suf + 1] = e end
			end
		end
	end
	c = { pre = pre, suf = suf, valid = probe.base ~= nil }
	affixCache[baseName] = c
	return c
end

-- Decode one gear slot to an item "spec" (pure data, used as a cache key)
local function decodeSlot(chrom, slot, mainIsTwoHand)
	local g = G_GEAR[slot]
	if slot == "Weapon 2" then
		if mainIsTwoHand then return nil end
		if chrom[g] < 0.15 then return nil end -- allow an empty off-hand
	end
	local uniques = slotUniqueList[slot]
	if #uniques > 0 and chrom[g + 1] < 0.2 then
		return { kind = "unique", raw = uniques[pickIdx(chrom[g + 2], #uniques)] }
	end
	local bases = slotBaseList[slot]
	if #bases == 0 then return nil end
	local base = bases[pickIdx(chrom[g + 3], #bases)]
	if normalBodyOnly and slot == "Body Armour" then return { kind = "normal", base = base } end
	local pools = affixPools(base)
	local spec = { kind = "rare", base = base, pre = { }, suf = { }, rolls = { } }
	local usedGroups = { }
	-- genes 5..7 pick prefixes, 8..10 pick suffixes; duplicates in a mod group are skipped
	for k = 0, 5 do
		local list = k < 3 and pools.pre or pools.suf
		if #list > 0 then
			local e = list[pickIdx(chrom[g + 4 + k], #list)]
			if not usedGroups[e.group] then
				usedGroups[e.group] = true
				local tgt = k < 3 and spec.pre or spec.suf
				tgt[#tgt + 1] = e.id
				spec.rolls[e.id] = chrom[G_ROLL[slot] + k]
			end
		end
	end
	return spec
end

local function specKey(s)
	if not s then return "-" end
	if s.kind == "unique" then return "U" .. s.raw end
	if s.kind == "normal" then return "N" .. s.base end
	local parts = { s.base }
	for _, id in ipairs(s.pre) do parts[#parts + 1] = id .. string.format("%.2f", s.rolls[id]) end
	for _, id in ipairs(s.suf) do parts[#parts + 1] = id .. string.format("%.2f", s.rolls[id]) end
	return "R" .. table.concat(parts, ",")
end

local itemCache, itemCacheSize = { }, 0
local function buildItem(s)
	local key = specKey(s)
	local it = itemCache[key]
	if it then return it end
	if s.kind == "unique" then
		it = new("Item"):Item(s.raw, "UNIQUE", true)
		-- unique rolls are not genes: use the mid roll (what you'd typically find)
		for _, ml in ipairs(it.explicitModLines) do ml.range = 0.5 end
		it:BuildModList()
	else
		local rarity = s.kind == "normal" and "NORMAL" or "RARE"
		it = new("Item"):Item("Rarity: " .. rarity .. "\nGA Item\n" .. s.base .. "\nItem Level: " .. ILVL .. "\n", rarity)
		if s.kind == "rare" and it.base then
			it.crafted = true
			local p, q = { limit = 3 }, { limit = 3 }
			for i = 1, 3 do p[i] = { modId = s.pre[i] or "None", range = s.pre[i] and s.rolls[s.pre[i]] or 0 } end
			for i = 1, 3 do q[i] = { modId = s.suf[i] or "None", range = s.suf[i] and s.rolls[s.suf[i]] or 0 } end
			it.prefixes, it.suffixes = p, q
			it:Craft()
		end
		if it.base then it:BuildModList() end
	end
	if not it.base then return nil end
	itemsTab:AddItem(it, true)
	itemCache[key] = it
	itemCacheSize = itemCacheSize + 1
	return it
end

local function gemInst(gd)
	return { nameSpec = gd.name, gemId = gd.id, skillId = gd.grantedEffectId, level = gd.naturalMaxLevel or 1, quality = 0,
		enabled = true, enableGlobal1 = true, enableGlobal2 = true, count = 1 }
end
local mainGroup = { label = "GA main", enabled = true, gemList = { gemInst(skillGd) }, includeInFullDPS = true, set1 = true, set2 = true, set3 = true }
table.insert(skillsTab.socketGroupList, mainGroup)
local function selectMain()
	for i, g in ipairs(skillsTab.socketGroupList) do
		if g == mainGroup then build.mainSocketGroup = i; build.calcsTab.input.skill_number = i end
	end
	mainGroup.mainActiveSkill = 1; mainGroup.mainActiveSkillCalcs = 1
end

-- Every support gem that can support the skill (determined once, from PoB's rules)
local supportList = { }
do
	skillsTab:ProcessSocketGroup(mainGroup); selectMain()
	-- give it a legal weapon so weapon-restricted supports are evaluated correctly
	local w = new("Item"):Item("Rarity: NORMAL\nGA\n" .. weapon1Bases[1] .. "\n", "NORMAL")
	itemsTab:AddItem(w, true)
	itemsTab.slots["Weapon 1"]:SetSelItemId(w.id)
	build.buildFlag = true; runCallback("OnFrame"); selectMain()
	local env = calcs.initEnv(build, "CALCULATOR"); calcs.perform(env)
	local active
	for _, s in ipairs(env.player.activeSkillList) do if s.socketGroup == mainGroup then active = s end end
	if not active then error("PoB could not create " .. skillGd.name) end
	local ids, seen = { }, { }
	for id in pairs(build.data.gems) do ids[#ids + 1] = id end
	table.sort(ids)
	for _, id in ipairs(ids) do
		local sd = build.data.gems[id]
		local ge = sd.grantedEffect
		if ge and ge.support and not ge.fromItem and not ge.fromTree and not seen[sd.name] then
			local ok, can = pcall(calcLib.canGrantedEffectSupportActiveSkill, ge, active)
			if ok and can then seen[sd.name] = true; supportList[#supportList + 1] = id end
		end
	end
	itemsTab.slots["Weapon 1"]:SetSelItemId(0)
	itemsTab.items[w.id] = nil
end
-- Exclusivity: a support can't be socketed twice, nor with another of the same gem family
-- (from both the gem and its granted effect), and only one lineage support is allowed.
local gemFam, isLineage = { }, { }
for _, id in ipairs(supportList) do
	local gd = build.data.gems[id]
	local f = { }
	if type(gd.gemFamily) == "string" then f[#f + 1] = gd.gemFamily end
	for _, x in ipairs(type(gd.grantedEffect.gemFamily) == "table" and gd.grantedEffect.gemFamily or { }) do f[#f + 1] = x end
	if #f == 0 then f[1] = id end
	gemFam[id] = f
	isLineage[id] = gd.grantedEffect.isLineage and true or false
end

local function decodeSupports(chrom)
	local out, used, lineage = { }, { }, false
	for i = 0, N_SUPPORTS - 1 do
		local id = supportList[pickIdx(chrom[G_SUP + i], #supportList)]
		local ok = not (isLineage[id] and lineage)
		for _, f in ipairs(gemFam[id]) do if used[f] then ok = false end end
		if ok then
			for _, f in ipairs(gemFam[id]) do used[f] = true end
			if isLineage[id] then lineage = true end
			out[#out + 1] = id
		end
	end
	return out
end

local function decode(chrom)
	local d = { }
	d.tree = decodeTree(chrom, G_TREE, treeNodes, START, BUDGET)
	d.asc = decodeTree(chrom, G_ASC, ascNodes, ASC_START, ASC_BUDGET)
	d.attr = { }
	for i, id in ipairs(attrNodes) do
		if d.tree[id] then d.attr[id] = pickIdx(chrom[G_ATTR + i - 1], #nodes[id].options) end
	end
	d.supports = decodeSupports(chrom)
	d.gear = { }
	d.gear["Weapon 1"] = decodeSlot(chrom, "Weapon 1")
	local mainTwoHand = false
	local w1 = d.gear["Weapon 1"]
	if w1 then
		if w1.kind == "unique" then mainTwoHand = uniqueTwoHand[w1.raw]
		else local b = baseByName[w1.base]; mainTwoHand = b and b.tags and b.tags.twohand or false end
	end
	for _, s in ipairs(SLOTS) do
		if s ~= "Weapon 1" then d.gear[s] = decodeSlot(chrom, s, mainTwoHand) end
	end
	return d
end

---------------------------------------------------------------------------
-- Apply + evaluate
---------------------------------------------------------------------------
local lastGrantSig
local function apply(d)
	spec:ResetNodes(); spec.hashOverrides = { }
	for id in pairs(d.tree) do local n = nodes[id]; n.alloc = true; n.allocMode = 0; spec.allocNodes[id] = n end
	for id in pairs(d.asc) do local n = nodes[id]; n.alloc = true; n.allocMode = 0; spec.allocNodes[id] = n end
	for id, idx in pairs(d.attr) do spec:SwitchAttributeNode(id, idx) end
	spec:BuildAllDependsAndPaths()
	local sig = { }
	for _, s in ipairs(SLOTS) do
		local it = d.gear[s] and buildItem(d.gear[s])
		itemsTab.slots[s]:SetSelItemId(it and it.id or 0)
		if it and it.grantedSkills and #it.grantedSkills > 0 then sig[#sig + 1] = s .. it.id end
	end
	local l = { gemInst(skillGd) }
	for _, id in ipairs(d.supports) do l[#l + 1] = gemInst(build.data.gems[id]) end
	mainGroup.gemList = l
	skillsTab:ProcessSocketGroup(mainGroup)
	selectMain()
	for id, n in pairs(spec.allocNodes) do if n.grantedSkills and #n.grantedSkills > 0 then sig[#sig + 1] = id end end
	table.sort(sig, function(a, b) return tostring(a) < tostring(b) end)
	sig = table.concat(sig, ",")
	if sig ~= lastGrantSig then
		-- passive/item granted skills become socket groups only in a MAIN-mode setup pass
		lastGrantSig = sig
		wipeGlobalCache()
		calcs.initEnv(build, "MAIN")
		selectMain()
	end
end

local function field(o, name)
	local v = o
	for p in name:gmatch("[^%.]+") do if type(v) ~= "table" then return 0 end v = v[p] end
	return tonumber(v) or 0
end
-- Sustained DPS. Skills flagged "show average damage instead of DPS" (e.g. Sunder) report
-- their average hit as CombinedDPS, which ignores attack speed and DPS multipliers, so for
-- those rebuild DPS the way PoB does for normal skills: hit DPS + impale x rate + DoT DPS.
local function dps(o, skill)
	if skill and skill.skillData and skill.skillData.showAverage and field(o, "TotalDPS") > 0 then
		local rate = o.HitSpeed or o.Speed or 0
		local v = field(o, "TotalDPS") + field(o, "ImpaleDPS") * rate + field(o, "TotalDotDPS")
		return v * math.max(field(o, "CullMultiplier"), 1) * (o.ReservationDpsMultiplier or 1)
	end
	local v = field(o, "CombinedDPS")
	if v <= 0 then v = field(o, "Minion.CombinedDPS") end
	return v
end

-- Valid builds score >= 1; invalid builds score in (0,1) by how close they are to valid.
-- Independent check that the allocated passives form a legal tree in PoB:
-- every node connected to the class/ascendancy start, unlock constraints met, budget respected.
local function treeProblems()
	local probs = { }
	local used, ascUsed = spec:CountAllocNodes()
	if used > BUDGET then probs[#probs + 1] = string.format("%d/%d points", used, BUDGET) end
	if ascUsed > ASC_BUDGET then probs[#probs + 1] = string.format("%d/%d asc points", ascUsed, ASC_BUDGET) end
	local disconnected = 0
	for id, n in pairs(spec.allocNodes) do
		if n.type ~= "ClassStart" and n.type ~= "AscendClassStart" and not n.isFreeAllocate then
			if not n.connectedToStart or not constraintOK(id, spec.allocNodes) then disconnected = disconnected + 1 end
		end
	end
	if disconnected > 0 then probs[#probs + 1] = disconnected .. " disconnected nodes" end
	return probs, disconnected
end

local function fitnessOf(o, skill)
	local deficit = 0
	local unmet = { }
	local tp, disc = treeProblems()
	for _, p in ipairs(tp) do unmet[#unmet + 1] = p end
	deficit = deficit + disc * 50 + (#tp > 0 and 50 or 0)
	for _, e in ipairs({ "Fire", "Cold", "Lightning" }) do
		local r = field(o, e .. "Resist")
		if r < RES_CAP then deficit = deficit + (RES_CAP - r); unmet[#unmet + 1] = string.format("%s %d%%", e, r) end
	end
	if CHAOS_RES then
		local r = field(o, "ChaosResist")
		if r < CHAOS_RES then deficit = deficit + (CHAOS_RES - r); unmet[#unmet + 1] = string.format("Chaos %d%%", r) end
	end
	for _, a in ipairs({ "Str", "Dex", "Int" }) do
		local req, have = field(o, "Req" .. a), field(o, a)
		if req > have then deficit = deficit + (req - have); unmet[#unmet + 1] = string.format("%s %d/%d", a, have, req) end
	end
	local d, def = dps(o, skill), math.max(field(o, DEF_METRIC), 1)
	if deficit > 0 then
		-- ranked by closeness to validity, with a small tie-break on quality
		local q = math.log(1 + d * def ^ DEF_W) / 100
		return 1 / (1 + deficit) * (0.5 + math.min(q, 0.49)), unmet
	end
	return 1 + d * def ^ DEF_W, unmet
end

local evals, errs = 0, 0
local function evaluate(ind)
	evals = evals + 1
	local ok, err = pcall(function()
		local d = decode(ind.chrom)
		apply(d)
		wipeGlobalCache()
		local env = calcs.initEnv(build, "CALCULATOR")
		calcs.perform(env)
		local o = env.player.output
		ind.fitness, ind.unmet = fitnessOf(o, env.player.mainSkill)
		ind.valid = #ind.unmet == 0
		ind.stats = { DPS = dps(o, env.player.mainSkill), AvgHit = field(o, "AverageDamage"), Def = field(o, DEF_METRIC), Life = field(o, "Life"),
			Fire = field(o, "FireResist"), Cold = field(o, "ColdResist"), Light = field(o, "LightningResist"), Chaos = field(o, "ChaosResist") }
	end)
	if not ok then
		ind.fitness, ind.valid, ind.unmet, ind.stats = 0, false, { "error" }, { }
		if errs < 5 then errs = errs + 1; io.stderr:write("[warn] " .. tostring(err) .. "\n") end
	end
	if itemCacheSize > 8000 then
		for _, it in pairs(itemCache) do itemsTab.items[it.id] = nil end
		itemsTab.itemOrderList = { }
		itemCache, itemCacheSize, lastGrantSig = { }, 0, nil
		collectgarbage()
	end
	return ind.fitness
end

---------------------------------------------------------------------------
-- Parallel evaluation: N worker processes, each a full headless PoB.
-- Master writes a batch of chromosomes to a job file per worker; each worker
-- evaluates its batch and writes a result file. Files are written to a temp name
-- then renamed so readers never see partial data.
---------------------------------------------------------------------------
local function writeAtomic(path, text)
	local tmp = path .. ".tmp"
	local f = assert(io.open(tmp, "wb")); f:write(text); f:close()
	os.remove(path)
	assert(os.rename(tmp, path))
end
local function readAll(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local t = f:read("*a"); f:close()
	return t
end
local function encodeChrom(c)
	local parts = { }
	for i = 1, L do parts[i] = string.format("%.6f", c[i]) end
	return table.concat(parts, " ")
end
local function decodeChrom(line)
	local c, i = { }, 0
	for v in line:gmatch("%S+") do i = i + 1; c[i] = tonumber(v) end
	assert(i == L, "chromosome length mismatch: " .. i .. " vs " .. L)
	return c
end
local function encodeResult(ind)
	local s = ind.stats or { }
	return string.format("%.17g|%d|%.10g|%.10g|%.10g|%.10g|%.10g|%.10g|%.10g|%s", ind.fitness or 0, ind.valid and 1 or 0,
		s.DPS or 0, s.Def or 0, s.Life or 0, s.Fire or 0, s.Cold or 0, s.Light or 0, s.Chaos or 0,
		table.concat(ind.unmet or { }, ";"):gsub("[|\n]", " "))
end
local function decodeResult(line, ind)
	local f = { }
	for v in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = v end
	ind.fitness = tonumber(f[1]) or 0
	ind.valid = f[2] == "1"
	ind.stats = { DPS = tonumber(f[3]), Def = tonumber(f[4]), Life = tonumber(f[5]), Fire = tonumber(f[6]),
		Cold = tonumber(f[7]), Light = tonumber(f[8]), Chaos = tonumber(f[9]) }
	ind.unmet = { }
	for u in (f[10] or ""):gmatch("[^;]+") do ind.unmet[#ind.unmet + 1] = u end
end

local function sleepMs(ms)
	local ffi = require("ffi")
	if not GA_SLEEP_DEFINED then
		pcall(ffi.cdef, "void Sleep(unsigned long ms);")
		GA_SLEEP_DEFINED = true
	end
	ffi.C.Sleep(ms)
end

local JOBDIR = opts.jobdir
if opts.worker then
	-- Worker: loop forever on job files for this worker id
	local wid = assert(opts.wid, "--wid required")
	local seq = 0
	writeAtomic(JOBDIR .. "/ready_" .. wid, "ok")
	while true do
		seq = seq + 1
		local jobPath = JOBDIR .. "/job_" .. wid .. "_" .. seq
		local text
		while true do
			text = readAll(jobPath)
			if text then break end
			if readAll(JOBDIR .. "/stop") then os.exit(0) end
			sleepMs(5)
		end
		os.remove(jobPath)
		local out = { }
		for line in text:gmatch("[^\n]+") do
			local ind = { chrom = decodeChrom(line) }
			evaluate(ind)
			out[#out + 1] = encodeResult(ind)
		end
		writeAtomic(JOBDIR .. "/res_" .. wid .. "_" .. seq, table.concat(out, "\n") .. "\n")
	end
end

local NWORK = num("workers", 30)
local workerSeq = 0
local function startWorkers()
	if NWORK <= 1 then return end
	JOBDIR = os.getenv("TEMP") and (os.getenv("TEMP"):gsub("\\", "/") .. "/poe2ga_" .. SEED .. "_" .. os.time()) or ("ga_jobs_" .. os.time())
	os.execute('mkdir "' .. JOBDIR:gsub("/", "\\") .. '" 2>nul')
	-- forward the same configuration so every worker builds an identical genome layout
	local fwd = { }
	for k, v in pairs(opts) do
		if k ~= "workers" and k ~= "log" and k ~= "out" and k ~= "time" and k ~= "status" and k ~= "stop-file" and k ~= "watch-pid" and k ~= "status-top" then
			if v == true then fwd[#fwd + 1] = "--" .. k else fwd[#fwd + 1] = "--" .. k .. ' "' .. tostring(v) .. '"' end
		end
	end
	fwd[#fwd + 1] = "--seed " .. SEED
	local script = (arg[0]):gsub("/", "\\")
	for w = 1, NWORK do
		local cmd = string.format('start "" /B luajit "%s" --worker --wid %d --jobdir "%s" %s', script, w, JOBDIR, table.concat(fwd, " "))
		os.execute(cmd)
	end
	-- wait for all workers to finish their setup
	local t = os.clock()
	for w = 1, NWORK do
		while not readAll(JOBDIR .. "/ready_" .. w) do
			sleepMs(50)
			if os.clock() - t > 600 then error("workers failed to start (see " .. JOBDIR .. ")") end
		end
	end
	print(string.format("%d worker processes ready", NWORK))
end
local function stopWorkers()
	if NWORK > 1 and JOBDIR then writeAtomic(JOBDIR .. "/stop", "1") end
end

-- Evaluate a list of individuals, in parallel when workers are running
local function evaluateAll(list)
	if NWORK <= 1 then
		for _, ind in ipairs(list) do evaluate(ind) end
		return
	end
	workerSeq = workerSeq + 1
	local per = { }
	for i, ind in ipairs(list) do
		local w = ((i - 1) % NWORK) + 1
		per[w] = per[w] or { }
		table.insert(per[w], i)
	end
	for w = 1, NWORK do
		local lines = { }
		for _, i in ipairs(per[w] or { }) do lines[#lines + 1] = encodeChrom(list[i].chrom) end
		writeAtomic(JOBDIR .. "/job_" .. w .. "_" .. workerSeq, table.concat(lines, "\n") .. "\n")
	end
	for w = 1, NWORK do
		local path = JOBDIR .. "/res_" .. w .. "_" .. workerSeq
		local text
		while true do text = readAll(path); if text then break end sleepMs(2) end
		os.remove(path)
		local k = 0
		for line in text:gmatch("[^\n]+") do
			k = k + 1
			local idx = per[w] and per[w][k]
			if idx then decodeResult(line, list[idx]) end
		end
	end
	evals = evals + #list
end

---------------------------------------------------------------------------
-- GA
---------------------------------------------------------------------------
local POP = num("pop", 200)
local GENS = num("gens", 400)
local ELITE = num("elite", 2)
local TOUR = num("tournament", 3)
local PC = num("crossover", 0.9)
local PM = num("mutation", 1 / L)
local TIME = opts.time and num("time")

local function randomChrom() local c = { } for i = 1, L do c[i] = rand() end return c end
local function tournament(pop)
	local best
	for _ = 1, TOUR do local c = pop[rand(#pop)]; if not best or c.fitness > best.fitness then best = c end end
	return best
end
local function uniformCrossover(a, b)
	local c1, c2 = { }, { }
	for i = 1, L do
		if rand() < 0.5 then c1[i], c2[i] = a[i], b[i] else c1[i], c2[i] = b[i], a[i] end
	end
	return c1, c2
end
local function mutate(c)
	for i = 1, L do
		if rand() < PM then
			if rand() < 0.5 then
				c[i] = rand() -- random reset
			else
				-- gaussian creep (Box-Muller), wrapped into [0,1)
				local z = math.sqrt(-2 * math.log(1 - rand())) * math.cos(2 * math.pi * rand())
				c[i] = (c[i] + 0.1 * z) % 1
			end
		end
	end
	return c
end

print(string.format("%s / %s, skill %s, level %d, %d+%d points", spec.curClassName, spec.curAscendClassName, skillGd.name, LEVEL, BUDGET, ASC_BUDGET))
print(string.format("Genome: %d genes (%d tree, %d ascendancy, %d attribute, %d support, %d gear). Supports available: %d. Uniques: %s",
	L, #treeNodes, #ascNodes, #attrNodes, N_SUPPORTS, #SLOTS * (GEAR_GENES + 6), #supportList, USE_UNIQUES and "yes" or "no"))
print(string.format("Normal body armour only: %s. GA: pop %d, gens %d, elite %d, tournament %d, crossover %.2f, mutation %.5f/gene, seed %d",
	tostring(normalBodyOnly), POP, GENS, ELITE, TOUR, PC, PM, SEED))

local function fmt(v) v = v or 0; if v >= 1e6 then return string.format("%.2fM", v / 1e6) elseif v >= 1e4 then return string.format("%.1fk", v / 1e3) end return string.format("%.0f", v) end
local function describe(ind)
	local s = ind.stats or { }
	local t = string.format("%s DPS %s %s %s Life %s Res %d/%d/%d/%d", ind.valid and "VALID  " or "invalid", fmt(s.DPS), DEF_METRIC, fmt(s.Def), fmt(s.Life),
		s.Fire or 0, s.Cold or 0, s.Light or 0, s.Chaos or 0)
	if not ind.valid and ind.unmet then t = t .. "  (" .. table.concat(ind.unmet, ", ") .. ")" end
	return t
end

local logFile = opts.log and assert(io.open(userPath(opts.log), "w"))
if logFile then logFile:write("generation,evaluations,seconds,best_fitness,mean_fitness,valid_fraction,best_dps,best_defence\n") end

local ffiT = require("ffi")
pcall(ffiT.cdef, "unsigned long GetTickCount(void);")
local function now() return ffiT.C.GetTickCount() / 1000 end
local t0 = now()
local pop = { }
startWorkers()
writeStatusFile({ state = "evaluating", ascendancy = opts.ascendancy, skill = skillGd.name, jobdir = JOBDIR or "",
	pop = POP, workers = NWORK, gens = GENS, time = TIME or 0, seed = SEED })
for i = 1, POP do pop[i] = { chrom = randomChrom() } end
local ok0, err0 = pcall(evaluateAll, pop)
if not ok0 then stopWorkers(); writeStatusFile({ state = "error", error = tostring(err0) }); error(err0) end

local best, bestImproved
local function copyInd(x) local c = { } for i = 1, L do c[i] = x.chrom[i] end return { chrom = c, fitness = x.fitness, valid = x.valid, unmet = x.unmet, stats = x.stats } end
local statusUpdate -- defined below; only does anything with --status
local function report(gen)
	table.sort(pop, function(a, b) return a.fitness > b.fitness end)
	if not best or pop[1].fitness > best.fitness then best = copyInd(pop[1]); bestImproved = pop[1] end
	local sum, valid = 0, 0
	for _, p in ipairs(pop) do sum = sum + p.fitness; if p.valid then valid = valid + 1 end end
	print(string.format("gen %4d  best %s  | valid %3d%%  (%d evals, %.0fs)", gen, describe(best), math.floor(100 * valid / POP), evals, now() - t0))
	if logFile then
		logFile:write(string.format("%d,%d,%.1f,%.6g,%.6g,%.3f,%.6g,%.6g\n", gen, evals, now() - t0, best.fitness, sum / POP, valid / POP, best.stats.DPS or 0, best.stats.Def or 0))
		logFile:flush()
	end
	if statusUpdate then statusUpdate(gen, sum / POP, valid / POP) end
end

---------------------------------------------------------------------------
-- Live status (--status): top-N snapshot with short labels, and the best build
-- saved to --out whenever it improves (rate limited), for the PoB GUI GA tab.
---------------------------------------------------------------------------
local OUT_PATH = userPath(opts.out or "ga_build.xml")
local function writeFileAtomic(p, t)
	local tmp = p .. ".tmp"
	local f = assert(io.open(tmp, "wb")); f:write(t); f:close()
	if not os.rename(tmp, p) then os.remove(p); assert(os.rename(tmp, p)) end
end
-- Build the current `best` in this process and return PoB's XML for it.
-- Starts from a clean item list so only the winning items are saved.
local function bestBuildXML()
	local d = decode(best.chrom)
	for id in pairs(itemsTab.items) do itemsTab.items[id] = nil end
	itemsTab.itemOrderList = { }
	itemCache, itemCacheSize, lastGrantSig = { }, 0, nil
	apply(d)
	build.buildFlag = true; runCallback("OnFrame"); selectMain()
	build.buildFlag = true; runCallback("OnFrame")
	return build:SaveDB("code"), d
end
if STATUS then
	local TOP_N = num("status-top", 30)
	local nextId, history = 0, { }
	local xmlSeq, lastSaveT, savePending = 0, -1e9, false
	local champId, champSince, champGen
	local fame = { } -- past champions, newest last
	-- A "fighter" is a distinct build (phenotype), identified by its exact fitness, so an elite that is
	-- copied unchanged into the next generation keeps its identity, and clones are grouped together.
	local idByKey = { }
	local function fitKey(p) return string.format("%.12g", p.fitness or 0) end
	local function uniqueName(raw)
		for line in raw:gmatch("[^\r\n]+") do
			if not line:match("^Rarity:") and line:match("%S") then return line end
		end
		return "?"
	end
	-- short, cached label: main weapon (unique name or base) + first keystone
	local function labelOf(ind)
		if ind.label then return end
		local ok, d = pcall(decode, ind.chrom)
		if not ok then ind.label, ind.ks, ind.uniq = "?", "", 0 return end
		local w = d.gear["Weapon 1"]
		ind.label = not w and "Fists" or (w.kind == "unique" and uniqueName(w.raw) or w.base)
		local ks = { }
		for id in pairs(d.tree) do if nodes[id].type == "Keystone" then ks[#ks + 1] = nodes[id].dn end end
		table.sort(ks)
		ind.ks = ks[1] or ""
		local u = 0
		for _, s in pairs(d.gear) do if s.kind == "unique" then u = u + 1 end end
		ind.uniq = u
	end
	local function identify(p, gen)
		local k = fitKey(p)
		local e = idByKey[k]
		if not e then nextId = nextId + 1; e = { id = nextId, born = gen }; idByKey[k] = e end
		e.seen = gen
		return e
	end
	statusUpdate = function(gen, mean, validFrac)
		local elapsed = now() - t0
		if bestImproved then
			local e = identify(bestImproved, gen)
			labelOf(bestImproved)
			best.id, best.label, best.ks, best.born = e.id, bestImproved.label, bestImproved.ks, e.born
			if best.id ~= champId then
				champId, champSince, champGen = best.id, elapsed, gen
				local s = best.stats or { }
				fame[#fame + 1] = { id = best.id, gen = gen, t = elapsed, fit = best.fitness, dps = s.DPS or 0, def = s.Def or 0,
					valid = best.valid and true or false, label = best.label, ks = best.ks }
				if #fame > 12 then table.remove(fame, 1) end
			end
			bestImproved = nil
			savePending = true
		end
		-- save the champion's build (rate limited: building it costs a full PoB calc in this process)
		if savePending and elapsed - lastSaveT >= 10 then
			local ok, xml = pcall(bestBuildXML)
			lastSaveT = elapsed
			if ok and xml then
				-- the GUI may be reading the file at this moment; then retry on a later generation
				if pcall(writeFileAtomic, OUT_PATH, xml) then xmlSeq = xmlSeq + 1; savePending = false end
			else
				io.stderr:write("[warn] status save failed: " .. tostring(xml) .. "\n")
				savePending = false
			end
		end
		history[#history + 1] = best.fitness
		if #history > 300 then table.remove(history, 1) end
		-- top N distinct builds (pop is sorted best first), with how many copies of each are alive
		local top, byId = { }, { }
		for _, p in ipairs(pop) do
			local e = identify(p, gen)
			local t = byId[e.id]
			if t then t.n = t.n + 1
			elseif #top < TOP_N then
				labelOf(p)
				local s = p.stats or { }
				t = { id = e.id, n = 1, fit = p.fitness or 0, dps = s.DPS or 0, def = s.Def or 0, life = s.Life or 0,
					valid = p.valid and true or false, label = p.label, ks = p.ks, uniq = p.uniq, born = e.born }
				byId[e.id] = t
				top[#top + 1] = t
			end
		end
		-- forget builds that have been extinct for a while (keeps the id map small)
		if gen % 20 == 0 then
			for k, e in pairs(idByKey) do if gen - e.seen > 20 and e.id ~= champId then idByKey[k] = nil end end
		end
		local bs = best.stats or { }
		writeStatusFile({ state = "running", jobdir = JOBDIR or "", ascendancy = opts.ascendancy, skill = skillGd.name,
			className = spec.curClassName, ascendClassName = spec.curAscendClassName,
			gen = gen, gens = GENS, evals = evals, elapsed = elapsed, time = TIME or 0, pop = POP, workers = NWORK, seed = SEED,
			meanFitness = mean, validFrac = validFrac, defMetric = DEF_METRIC,
			best = { id = best.id or 0, fit = best.fitness, dps = bs.DPS or 0, def = bs.Def or 0, life = bs.Life or 0, valid = best.valid and true or false,
				label = best.label or "?", ks = best.ks or "", unmet = table.concat(best.unmet or { }, ", "),
				res = { bs.Fire or 0, bs.Cold or 0, bs.Light or 0, bs.Chaos or 0 } },
			champGen = champGen or 0, champSince = champSince or 0, fame = fame,
			bestXml = xmlSeq > 0 and OUT_PATH or "", bestXmlSeq = xmlSeq, history = history, top = top })
	end
end
report(0)

for gen = 1, GENS do
	if stopRequested() then print("stop requested") break end
	local nxt = { }
	for i = 1, ELITE do nxt[i] = pop[i] end -- pop is sorted by report()
	local children = { }
	while #nxt + #children < POP do
		local a, b = tournament(pop), tournament(pop)
		local c1, c2
		if rand() < PC then c1, c2 = uniformCrossover(a.chrom, b.chrom)
		else
			c1, c2 = { }, { }
			for i = 1, L do c1[i], c2[i] = a.chrom[i], b.chrom[i] end
		end
		for _, c in ipairs({ c1, c2 }) do
			if #nxt + #children < POP then children[#children + 1] = { chrom = mutate(c) } end
		end
	end
	local okg, errg = pcall(evaluateAll, children)
	if not okg then stopWorkers(); writeStatusFile({ state = "error", error = tostring(errg) }); error(errg) end
	for _, c in ipairs(children) do nxt[#nxt + 1] = c end
	pop = nxt
	report(gen)
	if TIME and now() - t0 > TIME then print("time limit reached") break end
end
if logFile then logFile:close() end
stopWorkers()

---------------------------------------------------------------------------
-- Output
---------------------------------------------------------------------------
local OUT = OUT_PATH
local function writeFile(p, t) local f = assert(io.open(p, "wb")); f:write(t); f:close() end
local xml, d = bestBuildXML()
writeFile(OUT, xml)
writeFile(OUT .. ".code.txt", (common.base64.encode(Deflate(xml)):gsub("+", "-"):gsub("/", "_")) .. "\n")

local R = { }
local function add(f, ...) R[#R + 1] = string.format(f, ...) end
add("%s / %s, level %d  (canonical GA, seed %d, %d evaluations)", spec.curClassName, spec.curAscendClassName, LEVEL, SEED, evals)
add("%s", describe(best))
add("")
add("Skill: %s", skillGd.name)
for _, id in ipairs(d.supports) do add("  + %s", build.data.gems[id].name) end
add("")
add("Equipment:")
for _, s in ipairs(SLOTS) do
	local id = itemsTab.slots[s].selItemId
	local it = id and id ~= 0 and itemsTab.items[id]
	if it then
		add("  %-12s %s%s", s, it.rarity == "UNIQUE" and (it.title .. ", ") or (it.rarity == "NORMAL" and "(normal) " or ""), it.baseName)
		if it.rarity ~= "UNIQUE" then for _, ml in ipairs(it.explicitModLines) do add("               %s", ml.line) end end
	end
end
add("")
add("Ascendancy:")
for id in pairs(d.asc) do add("  %s", nodes[id].dn) end
add("")
add("Notables / keystones:")
local l = { }
for id in pairs(d.tree) do local t = nodes[id].type; if t == "Notable" or t == "Keystone" then l[#l + 1] = (t == "Keystone" and "[K] " or "") .. nodes[id].dn end end
table.sort(l)
for _, x in ipairs(l) do add("  %s", x) end
local mo = build.calcsTab.mainOutput or { }
add("")
add("PoB check: DPS %s (avg hit %s)  %s %s  Life %s  Res %d/%d/%d/%d", fmt(dps(mo, build.calcsTab.mainEnv and build.calcsTab.mainEnv.player.mainSkill)), fmt(field(mo, "AverageDamage")), DEF_METRIC, fmt(field(mo, DEF_METRIC)), fmt(field(mo, "Life")),
	field(mo, "FireResist"), field(mo, "ColdResist"), field(mo, "LightningResist"), field(mo, "ChaosResist"))
writeFile(OUT .. ".summary.txt", table.concat(R, "\n") .. "\n")
print("")
print(table.concat(R, "\n"))
print("")
print("Build: " .. OUT .. "   import code: " .. OUT .. ".code.txt")
if STATUS then
	-- final status: same snapshot, marked done, pointing at the final build
	local okS, prev = pcall(dofile, STATUS)
	prev = okS and type(prev) == "table" and prev or { }
	prev.state, prev.bestXml, prev.bestXmlSeq = "done", OUT, (prev.bestXmlSeq or 0) + 1
	prev.stopped = stopRequested()
	writeStatusFile(prev)
end
if STOP_FILE then os.remove(STOP_FILE) end
