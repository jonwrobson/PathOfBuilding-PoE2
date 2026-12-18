-- Genetic-algorithm build optimizer for Path of Building (PoE2), running PoB headless.
--
-- Evolves: passive tree allocation, ascendancy allocation, attribute choices on
-- attribute passives, the main skill (from a candidate list) and its support gems.
-- Every candidate is scored with PoB's own calculation engine.
--
-- Run through run.ps1 / run.sh (they set the working directory PoB needs).
-- Use --help for options.

io.stdout:setvbuf("no")

local scriptDir = (arg and arg[0] and arg[0]:match("^(.*)[/\\]")) or "."
local userCwd = os.getenv("GA_CWD")

---------------------------------------------------------------------------
-- Command line
---------------------------------------------------------------------------
local HELP = [[
PoE2 build optimizer (genetic algorithm on top of Path of Building)

Required:
  --ascendancy NAME     e.g. "Infernalist", "Deadeye", "Abyssal Lich"
                        (or --class NAME alone for no ascendancy)
  --skill NAMES         main skill gem, or a comma list of candidates the GA may
                        choose from, or "auto" to pre-screen every skill gem

Base build (strongly recommended: supplies gear, jewels, config, aura/buff groups):
  --build FILE          PoB build .xml file
  --import CODE         PoB import code (string), or @FILE to read the code from a file

Objective / constraints:
  --objective SPEC      product of metrics with exponents (default "DPS:1")
                        e.g. "DPS:1,TotalEHP:0.5"  -> DPS * sqrt(EHP)
                        DPS = CombinedDPS (falls back to Minion.CombinedDPS),
                        FullDPS, or any PoB output field, e.g. Life, Minion.Life
  --require LIST        soft constraints, e.g. "Life>=3000,FireResist>=75,ManaCost<=50"
  --no-attr-check       don't penalise unmet Str/Dex/Int requirements

Character:
  --level N             character level (default 90)
  --points N            passive points (default level-1+24 quest points)
  --asc-points N        ascendancy points (default 8)
  --supports N          support gem slots on the main skill (default 5)
  --gem-level N         main skill gem level (default: gem's natural max)
  --gem-quality N       main skill gem quality (default 0)
  --support-pool N      keep the N most useful supports per skill (default 45)
  --auto-skills N       with --skill auto, keep the top N skills (default 8)
  --lineage             allow lineage support gems
  --allow-sockets       allow allocating jewel sockets (only useful with jewels in base build)

GA:
  --pop N               population size (default 48)
  --gens N              generations (default 120)
  --time SECONDS        stop after this many seconds (default none)
  --elite N             elites kept each generation (default 3)
  --tournament N        tournament size (default 3)
  --crossover P         crossover probability (default 0.7)
  --stall N             generations without improvement before shaking up (default 20)
  --polish N            local-search iterations on the final best (default 300)
  --seed N              random seed (default time)

Output:
  --out FILE            output build xml (default best_build.xml); also writes
                        FILE.code.txt with a PoB import code and FILE.summary.txt
  --list                list classes and ascendancies and exit
  --verbose             show PoB's own log output
]]

local function parseArgs(argv)
	local opts = { }
	local i = 1
	while i <= #argv do
		local a = argv[i]
		local key = a:match("^%-%-(.+)$")
		if not key then error("Unexpected argument: " .. a) end
		local flags = { list = true, lineage = true, ["allow-sockets"] = true, help = true, verbose = true, ["no-attr-check"] = true }
		if flags[key] then
			opts[key] = true
			i = i + 1
		else
			local v = argv[i + 1]
			if v == nil then error("Missing value for --" .. key) end
			opts[key] = v
			i = i + 2
		end
	end
	return opts
end

local opts = parseArgs(arg or { })
if opts.help or (not opts.list and not opts.ascendancy and not opts.class) then
	print(HELP)
	os.exit(opts.help and 0 or 1)
end

local function num(key, default)
	if opts[key] == nil then return default end
	local v = tonumber(opts[key])
	if not v then error("--" .. key .. " expects a number") end
	return v
end

local function userPath(p)
	if not p then return nil end
	if p:match("^%a:[/\\]") or p:match("^[/\\]") or not userCwd then return p end
	return userCwd .. "/" .. p
end

---------------------------------------------------------------------------
-- Start PoB
---------------------------------------------------------------------------
if opts.verbose then
	-- LuaJIT has no setenv; bootstrap checks a global as well
	GA_POB_VERBOSE = true
end
dofile(scriptDir .. "/bootstrap.lua")

local calcs = build.calcsTab.calcs
local seed = num("seed", os.time())
math.randomseed(seed)
for _ = 1, 10 do math.random() end
local rand = math.random

local function readFile(path)
	local f, err = io.open(path, "rb")
	if not f then error("Can't read " .. path .. ": " .. tostring(err)) end
	local s = f:read("*a"); f:close()
	return s
end
local function writeFile(path, text)
	local f, err = io.open(path, "wb")
	if not f then error("Can't write " .. path .. ": " .. tostring(err)) end
	f:write(text); f:close()
end

local function decodeImportCode(code)
	code = code:gsub("%s", "")
	local xml = Inflate(common.base64.decode(code:gsub("-", "+"):gsub("_", "/")))
	if not xml or xml == "" then error("Could not decode import code") end
	return xml
end

local function encodeImportCode(xml)
	return (common.base64.encode(Deflate(xml)):gsub("+", "-"):gsub("/", "_"))
end

-- Load a base build if one was given
local baseXML
if opts.build then
	baseXML = readFile(userPath(opts.build))
elseif opts.import then
	local code = opts.import
	if code:sub(1, 1) == "@" then code = readFile(userPath(code:sub(2))) end
	baseXML = decodeImportCode(code)
end
if baseXML then
	loadBuildFromXML(baseXML, "GA base")
else
	newBuild()
end
if not build.spec then error("PoB did not create a passive spec - the base build may be invalid") end

---------------------------------------------------------------------------
-- --list
---------------------------------------------------------------------------
local tree = build.spec.tree
if opts.list then
	local classIds = { }
	for id in pairs(tree.classes) do classIds[#classIds + 1] = id end
	table.sort(classIds)
	for _, id in ipairs(classIds) do
		local c = tree.classes[id]
		local asc = { }
		for ascId, a in pairs(c.classes) do
			if ascId ~= 0 then asc[#asc + 1] = a.name end
		end
		table.sort(asc)
		print(string.format("%-10s %s", c.name, table.concat(asc, ", ")))
	end
	os.exit(0)
end

---------------------------------------------------------------------------
-- Class / ascendancy selection
---------------------------------------------------------------------------
local classId, ascClassId
if opts.ascendancy then
	local a = tree.ascendNameMap[opts.ascendancy]
	if not a then
		for name, v in pairs(tree.ascendNameMap) do
			if name:lower() == opts.ascendancy:lower() then a = v end
		end
	end
	if not a or a.ascendClassId == 0 then error("Unknown ascendancy '" .. opts.ascendancy .. "' (use --list)") end
	classId, ascClassId = a.classId, a.ascendClassId
	if opts.class and tree.classes[classId].name:lower() ~= opts.class:lower() then
		error(opts.ascendancy .. " belongs to " .. tree.classes[classId].name .. ", not " .. opts.class)
	end
else
	for id, c in pairs(tree.classes) do
		if c.name:lower() == opts.class:lower() then classId = id end
	end
	if not classId then error("Unknown class '" .. opts.class .. "' (use --list)") end
	ascClassId = 0
end

local LEVEL = num("level", 90)
local QUEST_POINTS = build.acts and build.acts[build.maxActs] and build.acts[build.maxActs].questPoints or 24
local BUDGET = num("points", LEVEL - 1 + QUEST_POINTS)
local ASC_BUDGET = ascClassId ~= 0 and num("asc-points", 8) or 0
local N_SUPPORTS = num("supports", 5)

build.characterLevel = LEVEL
build.characterLevelAutoMode = false
if build.configTab and build.configTab.BuildModList then build.configTab:BuildModList() end

-- Remember the base build's tree so it can seed the population
local spec = build.spec
local baseSeed
if spec.curClassId == classId and spec.curAscendClassId == ascClassId then
	baseSeed = { tree = { }, asc = { }, attr = { } }
	for id, node in pairs(spec.allocNodes) do
		if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then
			if node.ascendancyName then baseSeed.asc[id] = true else baseSeed.tree[id] = true end
		end
	end
	for id, ov in pairs(spec.hashOverrides or { }) do
		if ov.isAttribute then
			local idx = spec:GetAttributeIndexForNodeId(id, ov.dn)
			if idx and idx > 0 then baseSeed.attr[id] = idx end
		end
	end
	if next(baseSeed.tree) == nil then baseSeed = nil end
end

spec:SelectClass(classId)
spec:SelectAscendClass(ascClassId)
spec:SelectSecondaryAscendClass(0)

local nodes = spec.nodes
local START = spec.curClass.startNodeId
local ASC_START = ascClassId ~= 0 and spec.curAscendClass.startNodeId or nil
local ASC_NAME = ASC_START and nodes[ASC_START].ascendancyName

---------------------------------------------------------------------------
-- Graph preparation
---------------------------------------------------------------------------
local function baseExcluded(n)
	return n.isProxy or n.type == "OnlyImage" or n.type == "ClassStart" or n.type == "AscendClassStart"
		or n.variantRequirement or n.isFreeAllocate or n.isMultipleChoiceOption or n.isMultipleChoice
		or n.type == "Mastery" or not n.linked or #n.linked == 0
end

local mainEligible, ascEligible = { }, { }
for id, n in pairs(nodes) do
	if not baseExcluded(n) then
		if not n.ascendancyName then
			if n.type ~= "Socket" or opts["allow-sockets"] then mainEligible[id] = true end
		elseif ASC_NAME and n.ascendancyName == ASC_NAME then
			ascEligible[id] = true
		end
	end
end

local function buildAdj(eligible, root)
	local adj = { }
	local function list(id)
		local l = { }
		for _, other in ipairs(nodes[id].linked) do
			if eligible[other.id] or other.id == root then l[#l + 1] = other.id end
		end
		return l
	end
	for id in pairs(eligible) do adj[id] = list(id) end
	adj[root] = list(root)
	return adj
end
local mainAdj = buildAdj(mainEligible, START)
local ascAdj = ASC_START and buildAdj(ascEligible, ASC_START) or { }

-- Restrict ascendancy nodes to the ones actually reachable from this ascendancy's start
if ASC_START then
	local seen, q = { [ASC_START] = true }, { ASC_START }
	local h = 1
	while q[h] do
		for _, nb in ipairs(ascAdj[q[h]]) do
			if not seen[nb] then seen[nb] = true; q[#q + 1] = nb end
		end
		h = h + 1
	end
	for id in pairs(ascEligible) do if not seen[id] then ascEligible[id] = nil; ascAdj[id] = nil end end
end

local function constraintOK(id, g)
	local uc = nodes[id].unlockConstraint
	if not uc then return true end
	for _, req in ipairs(uc.nodes) do
		if not (g.tree[req] or g.asc[req]) then return false end
	end
	return true
end

local function isValuable(id)
	local t = nodes[id].type
	return t == "Notable" or t == "Keystone"
end

-- Relative usefulness of each node for the objective (1 = neutral). Filled in by
-- the "power" pre-pass below; used to bias growth, pruning and mutation.
local nodePower = { }
local function power(id) return nodePower[id] or 1 end

---------------------------------------------------------------------------
-- Genome helpers
---------------------------------------------------------------------------
local function countSet(s) local c = 0 for _ in pairs(s) do c = c + 1 end return c end
local function copySet(s) local c = { } for k, v in pairs(s) do c[k] = v end return c end
local function keys(s) local l = { } for k in pairs(s) do l[#l + 1] = k end return l end

local function cloneGenome(g)
	local s = { }
	for i, v in ipairs(g.supports) do s[i] = v end
	return { tree = copySet(g.tree), asc = copySet(g.asc), attr = copySet(g.attr), skill = g.skill, supports = s }
end

-- BFS from the allocated set (plus root) through eligible, unallocated nodes.
local function bfsFromSet(set, adj, root, g, maxDist)
	local dist, parent = { [root] = 0 }, { }
	local q = { root }
	for id in pairs(set) do dist[id] = 0; q[#q + 1] = id end
	local h = 1
	while q[h] do
		local cur = q[h]; h = h + 1
		local d = dist[cur]
		if not maxDist or d < maxDist then
			local nbs = adj[cur]
			if nbs then
				for _, nb in ipairs(nbs) do
					if dist[nb] == nil and nb ~= root and constraintOK(nb, g) then
						dist[nb] = d + 1
						parent[nb] = cur
						q[#q + 1] = nb
					end
				end
			end
		end
	end
	return dist, parent
end

-- Keep only nodes connected to root through the set (and whose unlock constraints are met)
local function connectOnly(set, adj, root, g)
	local seen, q = { }, { root }
	local h = 1
	while q[h] do
		local cur = q[h]; h = h + 1
		for _, nb in ipairs(adj[cur] or { }) do
			if set[nb] and not seen[nb] and constraintOK(nb, g) then
				seen[nb] = true
				q[#q + 1] = nb
			end
		end
	end
	for id in pairs(set) do if not seen[id] then set[id] = nil end end
end

-- Remove leaves until the set fits the budget
local function pruneTo(set, budget, adj, root, protect, keepWeight)
	local n = countSet(set)
	while n > budget do
		local leaves, weights, total = { }, { }, 0
		for id in pairs(set) do
			if not (protect and protect[id]) then
				local deg = 0
				for _, nb in ipairs(adj[id]) do
					if set[nb] or nb == root then deg = deg + 1 end
				end
				if deg <= 1 then
					local w = (isValuable(id) and 0.3 or 1) / power(id)
					if keepWeight then w = w * (keepWeight[id] or 1) end
					leaves[#leaves + 1] = id
					weights[#weights + 1] = w
					total = total + w
				end
			end
		end
		local victim
		if #leaves == 0 then
			-- only cycles (or everything protected): drop a random node and reconnect
			local all = keys(set)
			victim = all[rand(#all)]
		else
			local r = rand() * total
			for i, w in ipairs(weights) do
				r = r - w
				if r <= 0 then victim = leaves[i]; break end
			end
			victim = victim or leaves[#leaves]
		end
		set[victim] = nil
		n = n - 1
	end
end

-- Add the path (from the set) to a target node chosen by BFS
local function addPathTo(set, parent, target)
	local cur = target
	while cur and not set[cur] and parent[cur] do
		set[cur] = true
		cur = parent[cur]
	end
end

-- Grow the set up to its budget, preferring paths that end on notables/keystones
local function fillSet(set, budget, adj, root, g, eligible)
	local n = countSet(set)
	local guard = 0
	while n < budget and guard < 200 do
		guard = guard + 1
		local remaining = budget - n
		local dist, parent = bfsFromSet(set, adj, root, g, math.min(remaining, 14))
		local cands, weights, total = { }, { }, 0
		for id, d in pairs(dist) do
			if d > 0 and eligible[id] then
				local w
				if isValuable(id) then
					w = power(id) / d
				elseif d == 1 then
					w = 0.08 * power(id)
				end
				if w then
					cands[#cands + 1] = id; weights[#weights + 1] = w; total = total + w
				end
			end
		end
		if #cands == 0 then break end
		local r, pick = rand() * total, nil
		for i, w in ipairs(weights) do
			r = r - w
			if r <= 0 then pick = cands[i]; break end
		end
		pick = pick or cands[#cands]
		addPathTo(set, parent, pick)
		n = countSet(set)
	end
	if n > budget then pruneTo(set, budget, adj, root) end
end

local attrNodeOptions = { }
for id in pairs(mainEligible) do
	if nodes[id].isAttribute then attrNodeOptions[id] = #nodes[id].options end
end

local supportPools -- [skillIndex] = list of gem ids (set below)
local skillList -- list of gemData for main-skill candidates
local gemFamilies = { }

local function familyClash(gemId, supports, skipIndex)
	local fam = gemFamilies[gemId] or { }
	for i, other in ipairs(supports) do
		if i ~= skipIndex then
			if other == gemId then return true end
			for f in pairs(gemFamilies[other] or { }) do
				if fam[f] then return true end
			end
		end
	end
	return false
end

local function fixSupports(g)
	local pool = supportPools[g.skill]
	local poolSet = { }
	for _, id in ipairs(pool) do poolSet[id] = true end
	local kept = { }
	for _, id in ipairs(g.supports) do
		if poolSet[id] and not familyClash(id, kept) and #kept < N_SUPPORTS then kept[#kept + 1] = id end
	end
	local tries = 0
	while #kept < math.min(N_SUPPORTS, #pool) and tries < 200 do
		tries = tries + 1
		local id = pool[rand(#pool)]
		if not familyClash(id, kept) then kept[#kept + 1] = id end
	end
	g.supports = kept
end

-- Make a genome valid: connected, constraints met, within budget, filled up
local function repair(g)
	if ASC_START then
		connectOnly(g.asc, ascAdj, ASC_START, g)
		pruneTo(g.asc, ASC_BUDGET, ascAdj, ASC_START)
		fillSet(g.asc, ASC_BUDGET, ascAdj, ASC_START, g, ascEligible)
	else
		g.asc = { }
	end
	for _ = 1, 3 do
		connectOnly(g.tree, mainAdj, START, g)
		pruneTo(g.tree, BUDGET, mainAdj, START)
		connectOnly(g.tree, mainAdj, START, g)
		fillSet(g.tree, BUDGET, mainAdj, START, g, mainEligible)
		connectOnly(g.tree, mainAdj, START, g)
		if countSet(g.tree) >= BUDGET then break end
	end
	for id in pairs(g.attr) do if not g.tree[id] then g.attr[id] = nil end end
	for id in pairs(g.tree) do
		if attrNodeOptions[id] and not g.attr[id] then g.attr[id] = rand(attrNodeOptions[id]) end
	end
	fixSupports(g)
	return g
end

---------------------------------------------------------------------------
-- Main skill group
---------------------------------------------------------------------------
local skillsTab = build.skillsTab
local gemsByName = { }
for id, gd in pairs(build.data.gems) do
	local ge = gd.grantedEffect
	if ge and not ge.fromItem and not ge.fromTree then
		gemsByName[gd.name:lower()] = gemsByName[gd.name:lower()] or gd
	end
	gemFamilies[id] = { }
	if type(gd.gemFamily) == "string" then gemFamilies[id][gd.gemFamily] = true end
	if ge and type(ge.gemFamily) == "table" then
		for _, f in ipairs(ge.gemFamily) do gemFamilies[id][f] = true end
	end
end

local function findGem(name)
	local gd = gemsByName[name:lower()]
	if gd then return gd end
	local err, found = skillsTab:FindSkillGem(name)
	if not found then error(err or ("Unknown gem " .. name)) end
	return found
end

local function makeGemInstance(gd, level, quality)
	return {
		nameSpec = gd.name, gemId = gd.id, skillId = gd.grantedEffectId,
		level = level or gd.naturalMaxLevel or 1, quality = quality or 0,
		enabled = true, enableGlobal1 = true, enableGlobal2 = true, count = 1,
	}
end

-- Find or create the socket group the GA controls
local mainGroup, mainGroupIndex
local skillArg = opts.skill or "auto"
local firstSkillName = skillArg ~= "auto" and skillArg:match("^%s*([^,]+)") or nil
if firstSkillName then
	local gd = findGem(firstSkillName:gsub("%s+$", ""))
	for i, group in ipairs(skillsTab.socketGroupList) do
		for _, gem in ipairs(group.gemList) do
			if gem.gemData == gd or gem.gemId == gd.id then mainGroup, mainGroupIndex = group, i end
		end
		if mainGroup then break end
	end
end
if not mainGroup then
	mainGroup = { label = "GA main skill", enabled = true, gemList = { }, includeInFullDPS = true, set1 = true, set2 = true, set3 = true }
	table.insert(skillsTab.socketGroupList, mainGroup)
	mainGroupIndex = #skillsTab.socketGroupList
end
mainGroup.includeInFullDPS = true
-- supports already linked to the main skill in the base build (used to seed the GA)
local baseSupports = { }
for _, gem in ipairs(mainGroup.gemList) do
	if gem.gemData and gem.gemData.grantedEffect and gem.gemData.grantedEffect.support then
		baseSupports[#baseSupports + 1] = gem.gemData.id
	end
end
local function selectMainGroup()
	for i, g in ipairs(skillsTab.socketGroupList) do
		if g == mainGroup then mainGroupIndex = i end
	end
	build.mainSocketGroup = mainGroupIndex
	build.calcsTab.input.skill_number = mainGroupIndex
	mainGroup.mainActiveSkill = 1
	mainGroup.mainActiveSkillCalcs = 1
end

local GEM_LEVEL = opts["gem-level"] and num("gem-level")
local GEM_QUALITY = num("gem-quality", 0)

local function setGems(skillGd, supportIds)
	local list = { makeGemInstance(skillGd, GEM_LEVEL, GEM_QUALITY) }
	for _, id in ipairs(supportIds) do
		list[#list + 1] = makeGemInstance(build.data.gems[id], nil, 0)
	end
	mainGroup.gemList = list
	skillsTab:ProcessSocketGroup(mainGroup)
	selectMainGroup()
end

---------------------------------------------------------------------------
-- Evaluation
---------------------------------------------------------------------------
local objective = { }
for part in (opts.objective or "DPS:1"):gmatch("[^,]+") do
	local name, w = part:match("^%s*([%w%._]+)%s*:?%s*([%-%d%.]*)%s*$")
	if not name then error("Bad --objective part: " .. part) end
	objective[#objective + 1] = { name = name, w = tonumber(w) or 1 }
end
local requirements = { }
if opts.require then
	for part in opts.require:gmatch("[^,]+") do
		local name, op, v = part:match("^%s*([%w%._]+)%s*([<>]=?)%s*([%-%d%.]+)%s*$")
		if not name then error("Bad --require part: " .. part) end
		requirements[#requirements + 1] = { name = name, op = op, v = tonumber(v) }
	end
end
local needFullDPS = false
for _, o in ipairs(objective) do if o.name == "FullDPS" then needFullDPS = true end end
for _, r in ipairs(requirements) do if r.name == "FullDPS" then needFullDPS = true end end

local function field(out, name)
	local v = out
	for part in name:gmatch("[^%.]+") do
		if type(v) ~= "table" then return 0 end
		v = v[part]
	end
	return tonumber(v) or 0
end

local function metric(out, name)
	if name == "DPS" then
		local v = field(out, "CombinedDPS")
		if v <= 0 then v = field(out, "Minion.CombinedDPS") end
		return v
	end
	return field(out, name)
end

-- Skills granted by passives (e.g. Infernalist's Demon Form) are only turned into
-- socket groups by PoB's full MAIN pass. The fast CALCULATOR pass we use for
-- scoring would silently ignore them, so run one MAIN pass whenever the set of
-- passive-granted skills changes.
local lastGrantedSig
function syncGrantedSkills(force)
	local sig = { }
	for id, n in pairs(spec.allocNodes) do
		if n.grantedSkills and #n.grantedSkills > 0 then sig[#sig + 1] = id end
	end
	table.sort(sig)
	sig = table.concat(sig, ",")
	if force or sig ~= lastGrantedSig then
		lastGrantedSig = sig
		build.buildFlag = true
		runCallback("OnFrame")
		selectMainGroup()
	end
end

local function applyGenome(g)
	spec:ResetNodes()
	spec.hashOverrides = { }
	for id in pairs(g.tree) do
		local n = nodes[id]; n.alloc = true; n.allocMode = 0; spec.allocNodes[id] = n
	end
	for id in pairs(g.asc) do
		local n = nodes[id]; n.alloc = true; n.allocMode = 0; spec.allocNodes[id] = n
	end
	for id, idx in pairs(g.attr) do
		if g.tree[id] then spec:SwitchAttributeNode(id, idx) end
	end
	spec:BuildAllDependsAndPaths()
	setGems(skillList[g.skill], g.supports)
	syncGrantedSkills()
end

local evalCount, cache, errorsShown = 0, { }, 0
local function genomeKey(g)
	local t = keys(g.tree); table.sort(t)
	local parts = { table.concat(t, ",") }
	local a = keys(g.asc); table.sort(a); parts[#parts + 1] = table.concat(a, ",")
	local at = { }
	for _, id in ipairs(t) do if g.attr[id] then at[#at + 1] = g.attr[id] end end
	parts[#parts + 1] = table.concat(at)
	local s = { }
	for i, v in ipairs(g.supports) do s[i] = v end
	table.sort(s)
	parts[#parts + 1] = g.skill .. ":" .. table.concat(s, ",")
	return table.concat(parts, "|")
end

local function scoreOutput(out)
	local fit = 1
	for _, o in ipairs(objective) do
		local v = metric(out, o.name)
		if v <= 0 then
			if o.w > 0 then return 0 end
		else
			fit = fit * v ^ o.w
		end
	end
	local penalties = { }
	if not opts["no-attr-check"] then
		for _, attr in ipairs({ "Str", "Dex", "Int" }) do
			local req, have = field(out, "Req" .. attr), field(out, attr)
			if req > have then
				fit = fit * ((have + 1) / (req + 1)) ^ 4
				penalties[#penalties + 1] = string.format("%s %d/%d", attr, have, req)
			end
		end
	end
	for _, r in ipairs(requirements) do
		local v = metric(out, r.name)
		-- smooth penalty based on the shortfall, so builds that are closer to the
		-- target always score higher (works for negative values like resistances)
		local deficit = r.op:sub(1, 1) == ">" and (r.v - v) or (v - r.v)
		if deficit > 0 then
			local scale = math.max(math.abs(r.v), 10)
			fit = fit / (1 + deficit / scale) ^ 3
			penalties[#penalties + 1] = string.format("%s %.0f%s%g", r.name, v, r.op:sub(1, 1) == ">" and "<" or ">", r.v)
		end
	end
	return fit, penalties
end

local function calcOutput()
	wipeGlobalCache()
	local env = calcs.initEnv(build, "CALCULATOR")
	calcs.perform(env)
	local out = env.player.output
	if needFullDPS then
		local full = calcs.calcFullDPS(build, "CALCULATOR", { }, { })
		out.FullDPS = full.combinedDPS
	end
	return out, env
end

local function evaluate(g)
	local key = genomeKey(g)
	local hit = cache[key]
	if hit then
		g.fitness, g.summary, g.penalties = hit.fitness, hit.summary, hit.penalties
		return g.fitness
	end
	evalCount = evalCount + 1
	local ok, err = pcall(function()
		applyGenome(g)
		-- Lamarckian sync: drop anything PoB refused to keep allocated
		for id in pairs(g.tree) do if not spec.allocNodes[id] then g.tree[id] = nil; g.attr[id] = nil end end
		for id in pairs(g.asc) do if not spec.allocNodes[id] then g.asc[id] = nil end end
		local out = calcOutput()
		g.fitness, g.penalties = scoreOutput(out)
		g.summary = { }
		for _, o in ipairs(objective) do g.summary[#g.summary + 1] = { o.name, metric(out, o.name) } end
		for _, r in ipairs(requirements) do g.summary[#g.summary + 1] = { r.name, metric(out, r.name) } end
	end)
	if not ok then
		g.fitness, g.summary, g.penalties = 0, { }, { "calc error" }
		if errorsShown < 5 then
			errorsShown = errorsShown + 1
			io.stderr:write("[warn] evaluation failed: " .. tostring(err) .. "\n")
		end
	end
	cache[key] = { fitness = g.fitness, summary = g.summary, penalties = g.penalties }
	return g.fitness
end

---------------------------------------------------------------------------
-- Skill candidates and support pools
---------------------------------------------------------------------------
local function emptyGenome(skillIdx)
	return { tree = { }, asc = { }, attr = { }, skill = skillIdx or 1, supports = { } }
end

local function quickScore(skillGd, supportIds)
	local ok, fit = pcall(function()
		spec:ResetNodes(); spec.hashOverrides = { }; spec:BuildAllDependsAndPaths()
		setGems(skillGd, supportIds)
		syncGrantedSkills()
		local out = calcOutput()
		return metric(out, objective[1].name), out
	end)
	return ok and fit or 0
end

skillList = { }
if skillArg == "auto" then
	print("Pre-screening all skill gems (this takes a moment)...")
	local scored = { }
	for _, gd in pairs(build.data.gems) do
		local ge = gd.grantedEffect
		if ge and not ge.support and not ge.fromItem and not ge.fromTree and not ge.legacy and not ge.hideFromSideBar
			and not gd.uniqueTriggered then
			local s = quickScore(gd, { })
			if s > 0 then scored[#scored + 1] = { gd = gd, s = s } end
		end
	end
	table.sort(scored, function(a, b) return a.s > b.s end)
	local keep = num("auto-skills", 8)
	for i = 1, math.min(keep, #scored) do
		skillList[i] = scored[i].gd
		print(string.format("  candidate %-30s base %s %.1f", scored[i].gd.name, objective[1].name, scored[i].s))
	end
	if #skillList == 0 then error("No skill produced a positive " .. objective[1].name .. " (attack skills need a weapon from --build)") end
else
	for name in skillArg:gmatch("[^,]+") do
		skillList[#skillList + 1] = findGem((name:gsub("^%s+", ""):gsub("%s+$", "")))
	end
end

local function findActiveSkill(env, gd)
	for _, s in ipairs(env.player.activeSkillList) do
		if s.socketGroup == mainGroup and s.activeEffect and s.activeEffect.gemData == gd then return s end
	end
	for _, s in ipairs(env.player.activeSkillList) do
		if s.socketGroup == mainGroup then return s end
	end
end

supportPools = { }
local POOL_SIZE = num("support-pool", 45)
for si, gd in ipairs(skillList) do
	setGems(gd, { })
	build.buildFlag = true
	runCallback("OnFrame")
	selectMainGroup()
	local _, env = calcOutput()
	local active = findActiveSkill(env, gd)
	if not active then error("PoB could not create an active skill for " .. gd.name) end
	local base = quickScore(gd, { })
	local scored, seenName = { }, { }
	for id, sd in pairs(build.data.gems) do
		local ge = sd.grantedEffect
		if ge and ge.support and not ge.fromItem and not ge.fromTree and not ge.legacy
			and (opts.lineage or not ge.isLineage) and not seenName[sd.name] then
			local okSup, can = pcall(calcLib.canGrantedEffectSupportActiveSkill, ge, active)
			if okSup and can then
				seenName[sd.name] = true
				scored[#scored + 1] = { id = id, s = quickScore(gd, { id }) }
			end
		end
	end
	table.sort(scored, function(a, b) return a.s > b.s end)
	local pool = { }
	for i, e in ipairs(scored) do
		-- keep everything that helps, plus a few neutral ones (they may synergise with the tree)
		if i <= POOL_SIZE or e.s > base * 1.0001 then pool[#pool + 1] = e.id end
	end
	supportPools[si] = pool
	print(string.format("Skill %-28s compatible supports: %d, kept in pool: %d", gd.name, #scored, #pool))
	if #pool == 0 then supportPools[si] = { } end
end

---------------------------------------------------------------------------
-- Node power pre-pass: score every notable/keystone (and a sample of small
-- passives) by adding it alone to a mid-sized reference tree. PoB's calculator
-- accepts { addNodes = ... } overrides, so this doesn't touch the spec.
---------------------------------------------------------------------------
do
	local t = os.clock()
	local ref = repair(emptyGenome(1))
	-- give the reference its best supports so the scores reflect a real setup
	local bestSup, bestS = { }, 0
	for _, id in ipairs(supportPools[1]) do
		if #bestSup >= N_SUPPORTS then break end
		if not familyClash(id, bestSup) then bestSup[#bestSup + 1] = id end
	end
	ref.supports = bestSup
	-- use a half-budget tree so there is headroom for nodes to matter
	pruneTo(ref.tree, math.floor(BUDGET / 2), mainAdj, START)
	applyGenome(ref)
	local function objectiveOf(out)
		local f = 1
		for _, o in ipairs(objective) do f = f * math.max(metric(out, o.name), 1e-6) ^ o.w end
		return f
	end
	wipeGlobalCache()
	local baseEnv = calcs.initEnv(build, "CALCULATOR"); calcs.perform(baseEnv)
	local base = objectiveOf(baseEnv.player.output)
	local scored = 0
	if base > 0 then
		for id in pairs(mainEligible) do
			if not ref.tree[id] and (isValuable(id) or nodes[id].type == "Normal") then
				local ok, out = pcall(function()
					wipeGlobalCache()
					local env = calcs.initEnv(build, "CALCULATOR", { addNodes = { [nodes[id]] = true } })
					calcs.perform(env)
					return env.player.output
				end)
				if ok then
					local ratio = objectiveOf(out) / base
					-- map ratio to a weight: neutral 1, +10% -> ~3, +30% -> ~9 (clamped)
					nodePower[id] = math.max(0.25, math.min(12, 1 + (ratio - 1) * 25))
					scored = scored + 1
				end
			end
		end
		for id in pairs(ascEligible) do
			if not ref.asc[id] then
				local ok, out = pcall(function()
					wipeGlobalCache()
					local env = calcs.initEnv(build, "CALCULATOR", { addNodes = { [nodes[id]] = true } })
					calcs.perform(env)
					return env.player.output
				end)
				if ok then
					nodePower[id] = math.max(0.25, math.min(12, 1 + (objectiveOf(out) / base - 1) * 15))
				end
			end
		end
	end
	local top = { }
	for id, p in pairs(nodePower) do if isValuable(id) then top[#top + 1] = id end end
	table.sort(top, function(a, b) return nodePower[a] > nodePower[b] end)
	local names = { }
	for i = 1, math.min(8, #top) do names[i] = string.format("%s(%.1f)", nodes[top[i]].dn, nodePower[top[i]]) end
	print(string.format("Scored %d passives in %.0fs. Most promising: %s", scored, os.clock() - t, table.concat(names, ", ")))
end

---------------------------------------------------------------------------
-- Operators
---------------------------------------------------------------------------
local function randomGenome()
	local g = emptyGenome(rand(#skillList))
	return repair(g)
end

local function mutate(g)
	local roll = rand()
	if roll < 0.30 then
		-- swap a few leaves
		local k = rand(1, 4)
		pruneTo(g.tree, countSet(g.tree) - k, mainAdj, START)
	elseif roll < 0.50 then
		-- jump: path to a new notable/keystone, then trim elsewhere
		local dist, parent = bfsFromSet(g.tree, mainAdj, START, g, 12)
		local cands, total = { }, 0
		for id, d in pairs(dist) do
			if d > 0 and mainEligible[id] and isValuable(id) then
				cands[#cands + 1] = id; total = total + power(id) / d
			end
		end
		if #cands > 0 then
			local target
			local r = rand() * total
			for _, id in ipairs(cands) do
				r = r - power(id) / dist[id]
				if r <= 0 then target = id; break end
			end
			target = target or cands[#cands]
			local before = copySet(g.tree)
			addPathTo(g.tree, parent, target)
			local protect = { }
			for id in pairs(g.tree) do if not before[id] then protect[id] = true end end
			pruneTo(g.tree, BUDGET, mainAdj, START, protect)
		end
	elseif roll < 0.58 then
		-- cut a whole branch and regrow
		local all = keys(g.tree)
		if #all > 0 then g.tree[all[rand(#all)]] = nil end
	elseif roll < 0.70 then
		-- attribute choices
		local all = keys(g.attr)
		for _ = 1, math.min(#all, rand(1, 3)) do
			local id = all[rand(#all)]
			g.attr[id] = rand(attrNodeOptions[id])
		end
	elseif roll < 0.80 and ASC_START then
		local k = rand(1, 2)
		pruneTo(g.asc, countSet(g.asc) - k, ascAdj, ASC_START)
	elseif roll < 0.95 or #skillList == 1 then
		local pool = supportPools[g.skill]
		if #pool > 0 and #g.supports > 0 then
			local slot = rand(#g.supports)
			for _ = 1, 30 do
				local id = pool[rand(#pool)]
				if not familyClash(id, g.supports, slot) then g.supports[slot] = id; break end
			end
		end
	else
		g.skill = rand(#skillList)
	end
	return repair(g)
end

local function crossover(a, b)
	local c = { tree = { }, asc = { }, attr = { }, supports = { } }
	local keep = { }
	for id in pairs(a.tree) do c.tree[id] = true end
	for id in pairs(b.tree) do c.tree[id] = true end
	for id in pairs(c.tree) do
		-- nodes both parents agree on are less likely to be pruned
		keep[id] = (a.tree[id] and b.tree[id]) and 0.15 or 1
	end
	pruneTo(c.tree, BUDGET, mainAdj, START, nil, keep)
	for id in pairs(a.asc) do c.asc[id] = true end
	for id in pairs(b.asc) do c.asc[id] = true end
	if ASC_START then
		local keepA = { }
		for id in pairs(c.asc) do keepA[id] = (a.asc[id] and b.asc[id]) and 0.15 or 1 end
		pruneTo(c.asc, ASC_BUDGET, ascAdj, ASC_START, nil, keepA)
	end
	for id in pairs(c.tree) do
		local pa, pb = a.attr[id], b.attr[id]
		if pa and pb then c.attr[id] = rand() < 0.5 and pa or pb else c.attr[id] = pa or pb end
	end
	local donor = rand() < 0.5 and a or b
	c.skill = donor.skill
	local mixed = { }
	for _, id in ipairs(donor.supports) do mixed[#mixed + 1] = id end
	local other = donor == a and b or a
	if other.skill == c.skill then
		for _, id in ipairs(other.supports) do
			if rand() < 0.5 then mixed[rand(math.max(#mixed, 1))] = id end
		end
	end
	c.supports = mixed
	return repair(c)
end

---------------------------------------------------------------------------
-- Reporting
---------------------------------------------------------------------------
local function fmtNum(v)
	if v >= 1e6 then return string.format("%.2fM", v / 1e6) end
	if v >= 1e4 then return string.format("%.1fk", v / 1e3) end
	return string.format("%.1f", v)
end
local function describe(g)
	local parts = { }
	for _, s in ipairs(g.summary or { }) do parts[#parts + 1] = s[1] .. "=" .. fmtNum(s[2]) end
	local s = table.concat(parts, " ")
	if g.penalties and #g.penalties > 0 then s = s .. "  [unmet: " .. table.concat(g.penalties, ", ") .. "]" end
	return s
end

local OUT = userPath(opts.out or "best_build.xml")

local function writeBest(g, final)
	applyGenome(g)
	build.buildFlag = true
	runCallback("OnFrame")
	selectMainGroup()
	build.buildFlag = true
	runCallback("OnFrame")
	local xml = build:SaveDB("code")
	if not xml then error("PoB failed to serialise the build") end
	writeFile(OUT, xml)
	local code = encodeImportCode(xml)
	writeFile(OUT .. ".code.txt", code .. "\n")
	if final then
		local lines = { }
		local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end
		add("Class: %s / %s   level %d, %d passive points, %d ascendancy points", spec.curClassName, spec.curAscendClassName, LEVEL, BUDGET, ASC_BUDGET)
		add("Score: %s", describe(g))
		add("")
		add("Main skill: %s", skillList[g.skill].name)
		for _, id in ipairs(g.supports) do add("  + %s", build.data.gems[id].name) end
		add("")
		add("Ascendancy:")
		for id in pairs(g.asc) do add("  %s", nodes[id].dn) end
		add("")
		add("Keystones / notables:")
		local list = { }
		for id in pairs(g.tree) do if isValuable(id) then list[#list + 1] = (nodes[id].type == "Keystone" and "[K] " or "    ") .. nodes[id].dn end end
		table.sort(list)
		for _, l in ipairs(list) do add("  %s", l) end
		local attrs = { Strength = 0, Dexterity = 0, Intelligence = 0 }
		for id, idx in pairs(g.attr) do
			local o = nodes[id].options and nodes[id].options[idx]
			if o and attrs[o.dn] then attrs[o.dn] = attrs[o.dn] + 1 end
		end
		add("")
		add("Attribute passives: %d Str, %d Dex, %d Int", attrs.Strength, attrs.Dexterity, attrs.Intelligence)
		local mo = build.calcsTab.mainOutput or { }
		add("")
		add("PoB main output: CombinedDPS %s  Life %s  ES %s  EHP %s", fmtNum(field(mo, "CombinedDPS")), fmtNum(field(mo, "Life")), fmtNum(field(mo, "EnergyShield")), fmtNum(field(mo, "TotalEHP")))
		add("")
		add("Import code written to %s.code.txt", OUT)
		writeFile(OUT .. ".summary.txt", table.concat(lines, "\n") .. "\n")
		print(table.concat(lines, "\n"))
	end
end

---------------------------------------------------------------------------
-- Evolution
---------------------------------------------------------------------------
local POP = num("pop", 48)
local GENS = num("gens", 120)
local ELITE = num("elite", 3)
local TOUR = num("tournament", 3)
local PCROSS = num("crossover", 0.7)
local STALL = num("stall", 20)
local TIME_LIMIT = opts.time and num("time") or nil
local POLISH = num("polish", 300)
local t0 = os.clock()

print(string.format("Optimising %s / %s: %d points, %d ascendancy points, %d supports, objective %s, seed %d",
	spec.curClassName, spec.curAscendClassName, BUDGET, ASC_BUDGET, N_SUPPORTS, opts.objective or "DPS:1", seed))

local pop = { }
if baseSeed then
	for si = 1, #skillList do
		local sup = { }
		if si == 1 then for i, id in ipairs(baseSupports) do sup[i] = id end end
		local g = { tree = copySet(baseSeed.tree), asc = copySet(baseSeed.asc), attr = copySet(baseSeed.attr), skill = si, supports = sup }
		pop[#pop + 1] = repair(g)
	end
	print("Seeded population with the base build's passive tree")
end
while #pop < POP do pop[#pop + 1] = randomGenome() end
for _, g in ipairs(pop) do evaluate(g) end

local function sortPop(p) table.sort(p, function(a, b) return a.fitness > b.fitness end) end
local function tournament(p)
	local best
	for _ = 1, TOUR do
		local c = p[rand(#p)]
		if not best or c.fitness > best.fitness then best = c end
	end
	return best
end

sortPop(pop)
local best = cloneGenome(pop[1]); best.fitness, best.summary, best.penalties = pop[1].fitness, pop[1].summary, pop[1].penalties
local lastImprove = 0
print(string.format("gen %3d  best %s  (%d evals, %.0fs)", 0, describe(best), evalCount, os.clock() - t0))

for gen = 1, GENS do
	local nextPop = { }
	for i = 1, math.min(ELITE, #pop) do nextPop[i] = pop[i] end
	while #nextPop < POP do
		local child
		if rand() < PCROSS then
			child = crossover(tournament(pop), tournament(pop))
			if rand() < 0.5 then child = mutate(child) end
		else
			child = mutate(cloneGenome(tournament(pop)))
		end
		evaluate(child)
		nextPop[#nextPop + 1] = child
	end
	pop = nextPop
	sortPop(pop)
	if pop[1].fitness > best.fitness * (1 + 1e-9) then
		best = cloneGenome(pop[1]); best.fitness, best.summary, best.penalties = pop[1].fitness, pop[1].summary, pop[1].penalties
		lastImprove = gen
		if gen % 10 == 0 then pcall(writeBest, best, false) end
	end
	if gen - lastImprove >= STALL then
		-- shake up: keep the top quarter, refill with heavy mutants of the best and fresh randoms
		local keepN = math.max(ELITE, math.floor(POP / 4))
		for i = keepN + 1, POP do
			local g
			if rand() < 0.6 then
				g = cloneGenome(best)
				for _ = 1, rand(3, 8) do g = mutate(g) end
			else
				g = randomGenome()
			end
			evaluate(g)
			pop[i] = g
		end
		sortPop(pop)
		lastImprove = gen
		print("  (stalled - injected diversity)")
	end
	local sum = 0
	for _, g in ipairs(pop) do sum = sum + g.fitness end
	print(string.format("gen %3d  best %s  (%d evals, %.0fs)", gen, describe(best), evalCount, os.clock() - t0))
	if TIME_LIMIT and os.clock() - t0 > TIME_LIMIT then print("Time limit reached") break end
end

---------------------------------------------------------------------------
-- Polish: greedy local search on the best genome
---------------------------------------------------------------------------
if POLISH > 0 then
	print("Polishing best build...")
	-- 1) supports: try every pool gem in every slot
	local improved = true
	while improved do
		improved = false
		local pool = supportPools[best.skill]
		for slot = 1, #best.supports do
			for _, id in ipairs(pool) do
				if id ~= best.supports[slot] and not familyClash(id, best.supports, slot) then
					local g = cloneGenome(best)
					g.supports[slot] = id
					if evaluate(g) > best.fitness * (1 + 1e-9) then best = g; improved = true end
				end
			end
		end
	end
	-- 2) attribute nodes: try each alternative
	for id in pairs(best.attr) do
		for idx = 1, attrNodeOptions[id] or 0 do
			if best.attr[id] and idx ~= best.attr[id] then
				local g = cloneGenome(best)
				g.attr[id] = idx
				if evaluate(g) > best.fitness * (1 + 1e-9) then best = g end
			end
		end
	end
	-- 3) random small tree/ascendancy moves, accept improvements
	for _ = 1, POLISH do
		local g = cloneGenome(best)
		if ASC_START and rand() < 0.15 then
			pruneTo(g.asc, countSet(g.asc) - 1, ascAdj, ASC_START)
		elseif rand() < 0.5 then
			pruneTo(g.tree, countSet(g.tree) - rand(1, 2), mainAdj, START)
		else
			g = mutate(g)
		end
		repair(g)
		if evaluate(g) > best.fitness * (1 + 1e-9) then best = g end
	end
	print(string.format("after polish: %s  (%d evals, %.0fs)", describe(best), evalCount, os.clock() - t0))
end

print("")
writeBest(best, true)
print("")
print("Build written to " .. OUT)
