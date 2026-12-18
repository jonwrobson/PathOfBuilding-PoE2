-- Aftershock support for Path of Building (PoE2), applied at runtime.
--
-- PoB currently ignores Aftershock entirely: passive/item lines such as
-- "20% Surpassing chance for Mace Slam Skills you use yourself to cause an Aftershock"
-- (Split the Earth, Earthbreaker, Clawed Hammer, ...) parse to nothing, and the skill/support
-- aftershock stats are either mapped to a mod nobody reads (slam_aftershock_chance_% ->
-- AftershockChance) or not mapped at all.
--
-- Mechanics, from the game's keyword glossary and patch notes:
--   * "Aftershocks are bursts of area damage that occur after the initial impact of the
--      skill causing them. Unless otherwise specified, the Aftershock will deal the same
--      damage as the initial impact, in the same area."  "Only Attack damage can cause Aftershocks."
--   * Surpassing chance: "chance-based stats cap at 100% ... some chances can surpass 100%";
--      the event occurs once per full 100%, with the remainder as a chance for one more
--      (215% -> 2 guaranteed + 15% for a third). Expected count = chance / 100.
--
-- Expected extra hits per slam (linearity of expectation, so independent rolls simply add):
--   Surpassing chance C, scaled by Reverberate / Aftershock III "N% increased chance to cause
--     Aftershocks for every quarter second of Attack time":  C * (1 + N * floor(time / 0.25) / 100) / 100
--   + Tremors "X% chance to cause one/two/three additional Aftershocks":  sum(X * k) / 100
--   + fixed "cause an additional Aftershock" (Hrimnor's Hymn):  1
--   + for the Empowered share of slams (Seismic Cry): +1 aftershock and the Empowered-only
--     "Surpassing chance for Empowered Slams"; Seismic Cry quality's more damage applies to
--     those slams' aftershocks.
--   All multiplied by the "Aftershocks deal X% more/less damage" multipliers
--   (active_skill_aftershock_damage_+%_final, Tectonic Slams' 35% less).
-- Tectonic Slams / Mountain Splitter aftershocks land ahead of and beside the initial area,
-- not in it, so by default they are assumed to miss the main target
-- (AFTERSHOCK_PATCH.cascadeHitFraction = 0). Tectonic Slams' less attack speed and less
-- aftershock damage are applied regardless.
--
-- Usage: dofile this BEFORE HeadlessWrapper.lua runs (it hooks LoadModule), then call
-- AFTERSHOCK_PATCH.installCalcHook(build.calcsTab.calcs) once PoB has started.

AFTERSHOCK_PATCH = { cascadeHitFraction = 0 }

-- Returns a mod list for an aftershock line, or nil if the line isn't one.
local function parseAftershockLine(line)
	local l = line:lower():gsub("%s+", " "):gsub("^%s", ""):gsub("%s$", "")
	if not l:find("aftershock") then return nil end
	if not SkillType then return nil end
	local slamTag = { type = "SkillType", skillType = SkillType.Slam }
	local notProxy = { type = "SkillType", skillTypeList = { SkillType.UsedByProxy, SkillType.Triggered }, neg = true }
	local maceTag = { type = "Condition", var = "UsingMace" }
	local shapeTag = { type = "SkillType", skillType = SkillType.Shapeshift }
	local empoweredTag = { type = "Condition", var = "Empowered" }
	local function mk(name, value, ...)
		return { name = name, type = "BASE", value = value, flags = 0, keywordFlags = 0, ... }
	end
	local function m(value, ...) return mk("AftershockChance", value, ...) end
	local num, rest
	-- "N% Surpassing chance for <kind> Slam Skills [you use yourself] to cause an Aftershock"
	num, rest = l:match("^%+?(%d+)%% surpassing chance for (.-) to cause an aftershock$")
	if num then
		num = tonumber(num)
		local self = rest:find("you use yourself") ~= nil
		local kind = rest:gsub(" you use yourself", "")
		local tags = { slamTag }
		if self then tags[#tags + 1] = notProxy end
		if kind == "slam skills" or kind == "slams" then
		elseif kind == "mace slam skills" or kind == "mace slams" then
			tags[#tags + 1] = maceTag
		elseif kind == "shapeshift slam skills" then
			tags[#tags + 1] = shapeTag
		elseif kind == "empowered slams" then
			tags[#tags + 1] = empoweredTag
		else
			return nil
		end
		return { m(num, unpack(tags)) }
	end
	-- "N% Surpassing chance to cause an Aftershock" (skill/support wording)
	num = l:match("^%+?(%d+)%% surpassing chance to cause an aftershock$")
	if num then return { m(tonumber(num), slamTag) } end
	-- "Slam Skills you use yourself cause an additional Aftershock" / "cause N additional Aftershocks"
	-- (Hrimnor's Hymn). A fixed count: not a chance, so "increased chance" doesn't scale it.
	if l == "slam skills you use yourself cause an additional aftershock" then
		return { mk("AftershockCount", 1, slamTag, notProxy) }
	end
	num = l:match("^slam skills you use yourself cause (%d+) additional aftershocks?$")
	if num then return { mk("AftershockCount", tonumber(num), slamTag, notProxy) } end
	-- Mountain Splitter: "Every Third Slam skill that doesn't create Fissures which you use yourself
	-- causes N additional Aftershocks ahead and to each side of the initial area"
	num = l:match("^every third slam skill that doesn't create fissures which you use yourself causes (%d+) additional aftershocks? ahead and to each side of the initial area$")
	if num then
		return { mk("AftershockCascade", tonumber(num) / 3, slamTag, notProxy,
			{ type = "SkillType", skillType = SkillType.CreatesFissure, neg = true }) }
	end
	-- "Aftershocks deal N% more/less damage"
	local amt, dir = l:match("^aftershocks deal (%d+)%% (%a+) damage$")
	if amt and (dir == "more" or dir == "less") then
		return { { name = "AftershockDamage", type = "MORE", value = (dir == "more" and 1 or -1) * tonumber(amt), flags = 0, keywordFlags = 0 } }
	end
	return nil
end
AFTERSHOCK_PATCH.parseLine = parseAftershockLine

-- Skill/support stats PoB doesn't map (or maps to nothing).
local function addStatMaps(map, mod)
	local function set(stat, entry) if not map[stat] then map[stat] = entry end end
	-- Forge Hammer, Molten Crash, Volcanic Fissure, Fury of the Mountain, Starborn Onslaught: -70
	set("active_skill_aftershock_damage_+%_final", { mod("AftershockDamage", "MORE", nil) })
	-- Tectonic Slams
	set("aftershock_damage_+%_final_from_support_dual_cascade_aftershocks", { mod("AftershockDamage", "MORE", nil) })
	set("support_dual_cascade_aftershocks_attack_speed_+%_final", { mod("Speed", "MORE", nil, ModFlag.Attack) })
	set("number_of_dual_cascade_aftershocks", { mod("AftershockCascade", "BASE", nil) })
	-- Tremors: chance for 1/2/3 additional aftershocks, stored as expected aftershocks x 100
	set("support_slam_chance_for_one_additional_aftershock_%", { mod("AftershockAdditional", "BASE", nil) })
	set("support_slam_chance_for_two_additional_aftershocks_%", { mod("AftershockAdditional", "BASE", nil), mult = 2 })
	set("support_slam_chance_for_three_additional_aftershocks_%", { mod("AftershockAdditional", "BASE", nil), mult = 3 })
	-- Reverberate / Aftershock III
	set("chance_to_aftershock_+%_per_250_ms_attack_time", { mod("AftershockChanceIncPerQuarterSecond", "BASE", nil) })
	-- Seismic Cry (read from the warcry's own mod list)
	set("seismic_cry_slam_skill_additional_aftershocks", { mod("SeismicCryAftershocks", "BASE", nil) })
	set("seismic_cry_slam_skill_aftershock_damage_+%_final", { mod("SeismicCryAftershockDamage", "BASE", nil) })
end

-- A passive/item line may be several stats joined with newlines/slashes in the cache.
local function patchCacheEntry(cache, line)
	local mods = parseAftershockLine(line)
	if mods then cache[line] = { mods, nil } return true end
	return false
end

-- Hook LoadModule so that when ModTools loads the parser (and Main loads Data/ModCache),
-- aftershock lines are parsed by us instead of falling through as unsupported.
local realLoadModule = LoadModule
local hooked = false
function LoadModule(name, ...)
	local results = { realLoadModule(name, ...) }
	if not hooked and modLib and modLib.parseMod and SkillType then
		hooked = true
		local realParse = modLib.parseMod
		modLib.parseMod = function(line, isComb)
			local mods = parseAftershockLine(line)
			if mods then
				local copy = { }
				for i, x in ipairs(mods) do copy[i] = copyTable(x) end
				return copy, nil
			end
			return realParse(line, isComb)
		end
	end
	if name == "Data/ModCache" and type(results[1]) == "table" then
		local n = 0
		for line in pairs(results[1]) do if patchCacheEntry(results[1], line) then n = n + 1 end end
		AFTERSHOCK_PATCH.cachePatched = n
	end
	if name == "Data/SkillStatMap" and type(results[1]) == "function" then
		local realMap = results[1]
		results[1] = function(mod, flag, skill, ...)
			local map = realMap(mod, flag, skill, ...)
			addStatMaps(map, mod)
			return map
		end
	end
	return unpack(results)
end

-- Fraction of this slam's uses that a Seismic Cry empowers, its aftershocks per empowered slam,
-- and its more damage for them. Seismic Cry only empowers after it Heavy Stuns (or hits a Heavy
-- Stunned enemy), so this requires the "Is the enemy Heavy Stunned?" config option.
-- Same uptime formula PoB uses for other empowering warcries: empowers / (uses per cycle).
local function seismicCry(env, actor, activeSkill, speed)
	if not env.mode_buffs or speed <= 0 then return 0, 0, 0 end
	if activeSkill.skillTypes[SkillType.Triggered] or activeSkill.skillTypes[SkillType.UsedByProxy] then return 0, 0, 0 end
	if not (actor.enemy and actor.enemy.modDB and actor.enemy.modDB:Flag(nil, "Condition:HeavyStunned")) then return 0, 0, 0 end
	for _, cry in ipairs(actor.activeSkillList or { }) do
		local ge = cry.activeEffect and cry.activeEffect.grantedEffect
		local list = cry.skillModList
		if ge and ge.name == "Seismic Cry" and list and cry ~= activeSkill then
			local shocks = list:Sum("BASE", cry.skillCfg, "SeismicCryAftershocks")
			if shocks > 0 then
				local modDB = actor.modDB
				local power = modDB:Override(nil, "WarcryPower") or math.max(modDB:Sum("BASE", nil, "WarcryPower") * (1 + modDB:Sum("INC", nil, "WarcryPower") / 100), modDB:Sum("BASE", nil, "MinimumWarcryPower"))
				local per = list:Sum("BASE", nil, "WarcryPowerPer")
				local cap = list:Sum("BASE", nil, "WarcryPowerCap")
				local empowers = per > 0 and math.floor(math.min(power, cap > 0 and cap or power) / per) or 0
				empowers = (empowers + list:Sum("BASE", nil, "ExtraEmpoweredAttacks")) * list:More(nil, "ExtraEmpoweredAttacks")
				if empowers <= 0 then return 0, 0, 0 end
				local cooldown = calcSkillCooldown and calcSkillCooldown(list, cry.skillCfg, cry.skillData) or (cry.skillData.cooldown or 0)
				local castTime = 0
				if not (list:Flag(cry.skillCfg, "InstantWarcry") or cry.skillData.SupportedByAutoexertion) then
					local base = list:Sum("BASE", cry.skillCfg, "WarcryCastTime")
					if base > 0 then
						local rate = 1 / base * calcLib.mod(list, cry.skillCfg, "WarcrySpeed") * AFTERSHOCK_PATCH.calcs.actionSpeedMod(actor)
						castTime = 1 / math.min(rate, data.misc.ServerTickRate)
					end
				end
				local cycle = cooldown + castTime
				local frac = cycle > 0 and math.min(empowers / (speed * cycle), 1) or 1
				if list:Flag(nil, "Condition:WarcryMaxHit") or modDB:Flag(nil, "Condition:WarcryMaxHit") then frac = 1 end
				return frac, shocks, list:Sum("BASE", cry.skillCfg, "SeismicCryAftershockDamage")
			end
		end
	end
	return 0, 0, 0
end

-- Expected extra hits per slam, as a DPS multiplier minus 1. `time` is the attack time in seconds.
function AFTERSHOCK_PATCH.expectedExtra(env, actor, activeSkill, time)
	local list, cfg = activeSkill.skillModList, activeSkill.skillCfg
	local empCfg = copyTable(cfg, true)
	empCfg.skillCond = setmetatable({ Empowered = true }, { __index = cfg.skillCond })
	local incPerQ = list:Sum("BASE", cfg, "AftershockChanceIncPerQuarterSecond")
	local chanceMult = 1 + incPerQ * math.floor((time or 0) / 0.25 + 1e-9) / 100
	local fixed = list:Sum("BASE", cfg, "AftershockAdditional") / 100 + list:Sum("BASE", cfg, "AftershockCount")
		+ list:Sum("BASE", cfg, "AftershockCascade") * (AFTERSHOCK_PATCH.cascadeHitFraction or 0)
	local chance = list:Sum("BASE", cfg, "AftershockChance")
	local normal = chance * chanceMult / 100 + fixed
	local frac, cryShocks, cryMore = seismicCry(env, actor, activeSkill, time and time > 0 and 1 / time or 0)
	local extra = normal
	if frac > 0 then
		local empChance = list:Sum("BASE", empCfg, "AftershockChance")
		local emp = (empChance * chanceMult / 100 + fixed + cryShocks) * (1 + cryMore / 100)
		extra = (1 - frac) * normal + frac * emp
	end
	local dmg = list:More(cfg, "AftershockDamage")
	return extra * dmg, {
		chance = chance, chanceMult = chanceMult, fixed = fixed, seismicFraction = frac, seismicShocks = cryShocks, more = dmg,
	}
end

-- DPS multiplier for Slam attacks. Attack time is only known partway through calcs.offence,
-- so the "DPS" MORE mod is added at the moment offence reads the DPS multiplier.
function AFTERSHOCK_PATCH.installCalcHook(calcs)
	if calcs.__aftershockHooked then return end
	calcs.__aftershockHooked = true
	AFTERSHOCK_PATCH.calcs = calcs
	local current
	local applied = setmetatable({ }, { __mode = "k" })
	local realMod = calcLib.mod
	calcLib.mod = function(modStore, cfg, ...)
		if current and modStore == current.list and not applied[modStore] and select("#", ...) == 1 and ... == "DPS" then
			applied[modStore] = true
			local env, actor, activeSkill = current.env, current.actor, current.activeSkill
			local extra, info = AFTERSHOCK_PATCH.expectedExtra(env, actor, activeSkill, actor.output.Time)
			activeSkill.aftershockInfo = info
			activeSkill.aftershockExtra = extra
			if extra ~= 0 then
				modStore:NewMod("DPS", "MORE", extra * 100, string.format("Aftershocks (%.2f expected)", extra))
			end
		end
		return realMod(modStore, cfg, ...)
	end
	local realOffence = calcs.offence
	calcs.offence = function(env, actor, activeSkill)
		if activeSkill and activeSkill.skillTypes and activeSkill.skillTypes[SkillType.Slam] and activeSkill.skillTypes[SkillType.Attack]
			and activeSkill.skillModList then
			local prev = current
			current = { env = env, actor = actor, activeSkill = activeSkill, list = activeSkill.skillModList }
			local ok, err = pcall(realOffence, env, actor, activeSkill)
			current = prev
			if not ok then error(err, 0) end
			return
		end
		return realOffence(env, actor, activeSkill)
	end
end
