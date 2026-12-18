-- Sunder Shockwave damage for Path of Building (PoE2), applied at runtime. OPT-IN.
--
-- PoB computes one stat set per active skill (activeEffect.statSet.index, default 1 = "Wave").
-- Sunder's second stat set, "Shockwave" (SunderShockwavePlayer), is never added to the main
-- skill's output; the only way to see it is to switch the Stat Set dropdown, which replaces
-- the Wave numbers. Full DPS (includeInFullDPS) works per socket group / active skill, not per
-- stat set, so it can't sum the two either.
--
-- Game text (skill description, poe2db): "A number of enemies hit by the wave will release a
-- shockwave, damaging other enemies." / "Wave causes Shockwaves from up to 7 Enemies in each Area".
--   * Single target: the shockwave damages *other* enemies, so a lone boss takes no shockwave
--     damage. Nothing documents whether one target can be hit by several of the wave's 5 areas,
--     so this patch doesn't model that either.
--   * Packs: each enemy takes shockwave hits from neighbours that were hit by the wave. How many
--     depends on pack density (1.2 m shockwave radius, up to 7 sources per area), which isn't
--     documented. That's an assumption you choose:
--
--   GA_SUNDER_SHOCKWAVE=N   (N > 0, may be fractional; "1" = one shockwave hit per enemy per cast)
--       adds N x the Shockwave stat set's hit DPS / average hit to the Wave's
--       TotalDPS / CombinedDPS / AverageDamage, and exposes
--       output.SunderShockwaveDPS / SunderShockwaveAverageDamage / SunderShockwaveCount.
--   unset or 0 -> no change (correct single-target numbers).
--
-- The Shockwave pass is a second full initEnv+perform with the gem's stat set switched to 2, so
-- it uses the right base multiplier, effectiveness and flags (it isn't Melee). It roughly doubles
-- the evaluation cost of Sunder builds when enabled.

local SKILL_ID = "SunderPlayer"
local SHOCKWAVE_SET = 2

local function shockwaveCount()
	local n = tonumber(os.getenv("GA_SUNDER_SHOCKWAVE") or "")
	if n and n > 0 then return n end
	return 0
end

GA_PATCHES = GA_PATCHES or { }
GA_PATCHES.sunder = { shockwaveCount = shockwaveCount }

function GA_PATCHES.sunder.installCalcHook(calcs)
	if calcs.__sunderHooked then return end
	calcs.__sunderHooked = true
	local realPerform = calcs.perform
	local busy = false
	calcs.perform = function(env, ...)
		local results = { realPerform(env, ...) }
		local n = shockwaveCount()
		local skill = env and env.player and env.player.mainSkill
		-- CALCULATOR only (what the GA uses): a MAIN/CALCS initEnv rewrites UI state such as gem displayEffect
		if busy or n <= 0 or not skill or not env.build or env.mode ~= "CALCULATOR" then return unpack(results) end
		local effect = skill.activeEffect
		if not effect or effect.grantedEffect.id ~= SKILL_ID or not effect.srcInstance then return unpack(results) end
		local selKey = env.mode == "CALCS" and "statSetCalcs" or "statSet"
		local sel = effect[selKey]
		if not sel or sel.index ~= 1 or not effect.grantedEffect.statSets[SHOCKWAVE_SET] then return unpack(results) end

		local gem = effect.srcInstance
		local saved = gem[selKey]
		local tmp = copyTable(saved or { }, true)
		tmp[SKILL_ID] = SHOCKWAVE_SET
		gem[selKey] = tmp
		busy = true
		local ok, swOut = pcall(function()
			local swEnv = calcs.initEnv(env.build, env.mode, env.override)
			realPerform(swEnv, true)
			local s = swEnv.player.mainSkill
			if not s or s.activeEffect.grantedEffect.id ~= SKILL_ID or s.activeEffect[selKey].index ~= SHOCKWAVE_SET then
				error("sunder patch: shockwave pass did not select the Shockwave stat set")
			end
			return swEnv.player.output
		end)
		busy = false
		gem[selKey] = saved
		if not ok then error(swOut, 0) end

		local out = env.player.output
		local swDPS = (swOut.TotalDPS or 0) * n
		local swAvg = (swOut.AverageDamage or 0) * n
		out.SunderShockwaveCount = n
		out.SunderShockwaveDPS = swDPS
		out.SunderShockwaveAverageDamage = swAvg
		out.TotalDPS = (out.TotalDPS or 0) + swDPS
		out.AverageDamage = (out.AverageDamage or 0) + swAvg
		if skill.skillData.showAverage then
			out.CombinedDPS = (out.CombinedDPS or 0) + swAvg
		else
			out.CombinedDPS = (out.CombinedDPS or 0) + swDPS
		end
		return unpack(results)
	end
end
