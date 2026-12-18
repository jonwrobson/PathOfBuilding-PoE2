-- Assorted Warrior / mace / armour mods that PoB (PoE2) parses to nothing or only partly,
-- applied at runtime. Lines that end up with "extra" text are dropped entirely by PoB, so
-- each rule below returns a clean mod list built from mod names CalcOffence/CalcDefence
-- already read. Aftershock lines belong to aftershock.lua and Sunder to sunder.lua; this
-- file skips them.
--
-- Wording checked on poe2db.tw. Each rule says what it maps to and what it assumes.
--
--  1. "Empowered Attacks Gain N% of Physical Damage as Extra Fire damage"  (Cremating Cries)
--     "Empowered Attacks Gain N% of Damage as Extra Cold Damage"           (Hail)
--     -> PhysicalDamageGainAsFire / DamageGainAsCold BASE N, Attack, Condition:Empowered.
--     Uses the same Empowered condition as PoB's "Empowered Attacks deal N% increased Damage".
--  2. "Defend with N% of Armour against Critical Hits"  (Blade Catcher)
--     A crit is a per-hit roll, so this is "<enemy crit chance>% chance to defend with N%".
--     It follows PoB's own "chance to defend with N% of armour" rule and its Armour
--     calculation mode setting: Maximum = always, Average = scaled by the enemy crit chance,
--     Minimum (the default) = only if the enemy always crits. The enemy crit chance uses the
--     same inputs as CalcDefence (config enemyCritChance, EnemyCritChance INC, NeverCrit,
--     AlwaysCrit, unlucky crits).
--  3. "N% more Armour from Equipped Boots while you have a Totem"  (Rongokurai's Grace)
--     -> Armour MORE N, SlotName Boots, Condition:HaveTotem.
--  4. "+N% to Maximum Elemental Resistances while you have a Totem"  (Tawhoa's Cultivation)
--     -> ElementalResistMax BASE N, Condition:HaveTotem.
--  5. "N% reduced duration of Ignites/Chill/Shock inflicted on you [while you have a Totem]"
--     (Ngamahu's Scorching, Tasalio's Torrent, Valako's Tempest)
--     -> rewritten to PoB's "N% reduced Ignite/Chill/Shock Duration on you ..." wording and reparsed.
--  6. "N% increased Damage with Shield Skills"  (Colossal Shield)
--     "N% increased Damage with Shield Skills per M% Chance to Block Attack Damage"  (Mighty Tower)
--     -> Damage INC N, SkillType ShieldSkill [, PerStat BlockChance div M].
--  7. "Hits with this Weapon Penetrate N% Fire/Cold/Lightning Resistance"  (desecrated weapon prefixes)
--     PoB already builds the right <Elem>Penetration mod for this line but leaves "Hits" as
--     extra text, so the mod is dropped. Keep PoB's mod list and clear the extra text.
--  8. "... with Maces or Sceptres"  (mace jewel affixes)
--     PoE2 Sceptres don't attack and PoB has no Sceptre ModFlag, so this is parsed as "with Maces".
--  9. "Enemies Ignited by you permanently take 1% increased Fire Damage for each second they have
--     ever been Ignited by you, up to a maximum of N%"  (Melting Flames)
--     -> enemy FireDamageTaken INC N while the enemy is Ignited. ASSUMPTION: a sustained fight
--     (10 s or more of ignite on the target), the case the GA's sustained DPS describes.
-- 10. "Enemies standing on Chilled Ground take N% increased Fire Damage"  (Desert's Scorn)
--     "Enemies standing on Ignited Ground take N% increased Cold Damage"
--     -> enemy <Elem>DamageTaken INC N with the enemy OnChilledGround / OnIgnitedGround condition
--     (the first has a config checkbox; the second has none, so it only applies if something else sets it).
-- 11. Armour Break enablers: "Breaks N Armour on Hit" (Nebuloch, Wylund's Stake),
--     "Break Armour equal to N% of Physical Damage dealt" (mace desecrated suffix),
--     "Breaks Armour equal to N% of damage from Hits with this weapon" (Sculpted Suffering)
--     -> Condition:CanArmourBreak (+ ArmourBreakPerHit for the flat one), exactly as PoB does for
--     "Break Armour equal to N% of hit damage dealt" and the apply_X_armour_break_on_hit stat.
--     This only makes the "Is enemy Armour Broken?" config usable; the break itself stays a config.

GA_PATCHES = GA_PATCHES or { }
local P = { }
GA_PATCHES.warrior_misc = P

local innerParse -- the parseMod we wrap (PoB's, possibly already wrapped by another patch)

local function m(name, mtype, value, flags, keywordFlags, ...)
	return { name = name, type = mtype, value = value, flags = flags or 0, keywordFlags = keywordFlags or 0, ... }
end
local function enemyMod(mod)
	return m("EnemyModifier", "LIST", { mod = mod })
end
local function reparse(line)
	local list, extra = innerParse(line)
	if list and not extra and #list > 0 then return list end
	return nil
end
local function canArmourBreak()
	return m("Condition:CanArmourBreak", "FLAG", true, 0, 0, { type = "GlobalEffect", effectType = "Buff", effectName = "ArmourBreak" })
end
local cap = function(s) return (s:gsub("^%l", string.upper)) end

-- Each rule: pattern (on the lower-cased, trimmed line) and a builder. Builders return a mod list or nil.
local rules = {
	{ "^empowered attacks gain (%d+)%% of physical damage as extra (%a+) damage$", function(n, elem)
		if elem ~= "fire" and elem ~= "cold" and elem ~= "lightning" and elem ~= "chaos" then return nil end
		return { m("PhysicalDamageGainAs" .. cap(elem), "BASE", tonumber(n), ModFlag.Attack, 0, { type = "Condition", var = "Empowered" }) }
	end },
	{ "^empowered attacks gain (%d+)%% of damage as extra (%a+) damage$", function(n, elem)
		if elem ~= "fire" and elem ~= "cold" and elem ~= "lightning" and elem ~= "chaos" then return nil end
		return { m("DamageGainAs" .. cap(elem), "BASE", tonumber(n), ModFlag.Attack, 0, { type = "Condition", var = "Empowered" }) }
	end },
	{ "^defend with (%d+)%% of armour against critical hits$", function(n)
		return { m("GA_ArmourDefenseVsCrits", "MAX", tonumber(n) - 100) }
	end },
	{ "^(%d+)%% more armour from equipped boots while you have a totem$", function(n)
		return { m("Armour", "MORE", tonumber(n), 0, 0, { type = "SlotName", slotName = "Boots" }, { type = "Condition", var = "HaveTotem" }) }
	end },
	{ "^%+(%d+)%% to maximum elemental resistances while you have a totem$", function(n)
		return { m("ElementalResistMax", "BASE", tonumber(n), 0, 0, { type = "Condition", var = "HaveTotem" }) }
	end },
	{ "^(%d+)%% (%a+) duration of (%a+) inflicted on you(.*)$", function(n, dir, ail, rest)
		local names = { ignites = "ignite", ignite = "ignite", chill = "chill", shock = "shock" }
		if (dir ~= "reduced" and dir ~= "increased") or not names[ail] then return nil end
		return reparse(n .. "% " .. dir .. " " .. names[ail] .. " duration on you" .. rest)
	end },
	{ "^(%d+)%% increased damage with shield skills$", function(n)
		return { m("Damage", "INC", tonumber(n), 0, 0, { type = "SkillType", skillType = SkillType.ShieldSkill }) }
	end },
	{ "^(%d+)%% increased damage with shield skills per (%d+)%% chance to block attack damage$", function(n, div)
		return { m("Damage", "INC", tonumber(n), 0, 0, { type = "SkillType", skillType = SkillType.ShieldSkill }, { type = "PerStat", stat = "BlockChance", div = tonumber(div) }) }
	end },
	{ "^hits with this weapon penetrate (%d+)%% (%a+) resistance$", function(n, elem, line)
		local list = innerParse(line)
		if list and #list == 1 and list[1].name == cap(elem) .. "Penetration" and list[1].value == tonumber(n) then return list end
		return nil
	end },
	{ "^(.*) with maces or sceptres(.*)$", function(pre, post, line)
		return reparse(line:gsub("[Mm]aces or [Ss]ceptres", "Maces"))
	end },
	{ "^enemies ignited by you permanently take 1%% increased fire damage for each second they have ever been ignited by you, up to a maximum of (%d+)%%$", function(n)
		return { enemyMod(m("FireDamageTaken", "INC", tonumber(n), 0, 0, { type = "Condition", var = "Ignited" })) }
	end },
	{ "^enemies standing on (%a+) ground take (%d+)%% increased (%a+) damage$", function(ground, n, elem)
		local cond = ({ chilled = "OnChilledGround", ignited = "OnIgnitedGround", shocked = "OnShockedGround" })[ground]
		if not cond or (elem ~= "fire" and elem ~= "cold" and elem ~= "lightning") then return nil end
		return { enemyMod(m(cap(elem) .. "DamageTaken", "INC", tonumber(n), 0, 0, { type = "Condition", var = cond })) }
	end },
	{ "^breaks (%d+) armour on hit$", function(n)
		return { canArmourBreak(), m("ArmourBreakPerHit", "BASE", tonumber(n)) }
	end },
	{ "^break armour equal to (%d+)%% of physical damage dealt$", function() return { canArmourBreak() } end },
	{ "^breaks armour equal to (%d+)%% of damage from hits with this weapon$", function() return { canArmourBreak() } end },
}

local function parseLine(line)
	if type(line) ~= "string" or not innerParse then return nil end
	local l = line:lower():gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
	if l:find("aftershock") then return nil end -- aftershock.lua
	for _, r in ipairs(rules) do
		local caps = { l:match(r[1]) }
		if caps[1] then
			caps[#caps + 1] = line
			local mods = r[2](unpack(caps))
			if mods then return mods end
		end
	end
	return nil
end
P.parseLine = parseLine

-- Hook LoadModule: once ModTools has defined modLib.parseMod, wrap it. The wrapper runs before
-- PoB's parse cache (and so before Data/ModCache entries), so cached lines are covered too.
local realLoadModule = LoadModule
local hooked = false
function LoadModule(name, ...)
	local results = { realLoadModule(name, ...) }
	if not hooked and modLib and modLib.parseMod and SkillType and ModFlag then
		hooked = true
		innerParse = modLib.parseMod
		modLib.parseMod = function(line, isComb)
			local mods = parseLine(line)
			if mods then
				local copy = { }
				for i, x in ipairs(mods) do copy[i] = copyTable(x) end
				return copy, nil
			end
			return innerParse(line, isComb)
		end
	end
	return unpack(results)
end

-- Blade Catcher: the "chance" is the enemy's crit chance, which CalcDefence only knows later on,
-- so the ArmourDefense mods are added just before calcs.defence runs for the player.
local function enemyCritChance(env, modDB, enemyDB)
	if enemyDB:Flag(nil, "NeverCrit") then return 0 end
	if enemyDB:Flag(nil, "AlwaysCrit") then return 100 end
	local base = modDB:Override(nil, "enemyCritChance") or env.configInput["enemyCritChance"] or env.configPlaceholder["enemyCritChance"] or 0
	local c = math.max(math.min(base * (1 + modDB:Sum("INC", nil, "EnemyCritChance") / 100 + enemyDB:Sum("INC", nil, "CritChance") / 100), 100), 0)
	if modDB:Flag(nil, "EnemyUnluckyCrit") then c = c / 100 * c end
	return c
end

function P.installCalcHook(calcs)
	if calcs.__warriorMiscHooked then return end
	calcs.__warriorMiscHooked = true
	local realDefence = calcs.defence
	calcs.defence = function(env, actor, ...)
		local modDB = actor and actor.modDB
		if modDB and env and actor == env.player and not modDB.__gaVsCritApplied then
			local extra = modDB:Max(nil, "GA_ArmourDefenseVsCrits")
			if extra and extra > 0 and env.enemyDB then
				modDB.__gaVsCritApplied = true
				local chance = enemyCritChance(env, modDB, env.enemyDB) / 100
				local src = "Defend vs Critical Hits"
				modDB:NewMod("ArmourDefense", "MAX", extra, src, { type = "Condition", var = "ArmourMax" })
				modDB:NewMod("ArmourDefense", "MAX", chance * extra, src, { type = "Condition", var = "ArmourAvg" })
				modDB:NewMod("ArmourDefense", "MAX", math.floor(chance) * extra, src, { type = "Condition", var = "ArmourMax", neg = true }, { type = "Condition", var = "ArmourAvg", neg = true })
			end
		end
		return realDefence(env, actor, ...)
	end
end
