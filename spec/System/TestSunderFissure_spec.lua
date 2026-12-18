describe("TestSunderFissure", function()
	before_each(function()
		newBuild()
	end)

	local function equipMace()
		build.itemsTab:CreateDisplayItemFromRaw([[
			New Item
			Smithing Hammer
		]])
		build.itemsTab:AddDisplayItem()
	end

	local function useSunder(statSetIndex)
		build.skillsTab:PasteSocketGroup("Sunder 20/0  1")
		build.mainSocketGroup = 1
		if statSetIndex then
			build.skillsTab.socketGroupList[1].gemList[1].statSet = { SunderPlayer = statSetIndex }
		end
	end

	local function setConfig(var, value)
		build.configTab.input[var] = value
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
	end

	local function sunderOutput(statSetIndex)
		build.skillsTab.socketGroupList[1].gemList[1].statSet = { SunderPlayer = statSetIndex }
		build.buildFlag = true
		runCallback("OnFrame")
		return copyTable(build.calcsTab.mainOutput, true)
	end

	it("adds no Shockwave damage to the Wave by default", function()
		equipMace()
		useSunder()
		runCallback("OnFrame")
		local output = build.calcsTab.mainOutput
		assert.are.equals("Wave", build.calcsTab.mainEnv.player.mainSkill.activeEffect.statSet.statSet.label)
		assert.is_nil(output.StatSetHitsDPS)
		assert.is_true(output.AverageDamage > 0)
	end)

	it("adds Shockwave hits per enemy to the Wave's damage", function()
		equipMace()
		useSunder()
		runCallback("OnFrame")
		local shockwave = sunderOutput(2)
		local wave = sunderOutput(1)
		assert.is_true(shockwave.AverageDamage > 0)

		setConfig("sunderShockwaveHits", 2.5)
		local output = build.calcsTab.mainOutput
		assert.are.near(shockwave.AverageDamage * 2.5, output.StatSetHitsAverageDamage, 0.001)
		assert.are.near(shockwave.TotalDPS * 2.5, output.StatSetHitsDPS, 0.001)
		assert.are.near(wave.AverageDamage + shockwave.AverageDamage * 2.5, output.AverageDamage, 0.001)
		assert.are.near(wave.TotalDPS + shockwave.TotalDPS * 2.5, output.TotalDPS, 0.001)
		-- Sunder shows average damage, so the combined number is the per-cast total
		assert.are.near(output.AverageDamage, output.CombinedDPS, 0.001)
		-- The Wave pass is still the main skill, and keeps its own stat set
		assert.are.equals("Wave", build.calcsTab.mainEnv.player.mainSkill.activeEffect.statSet.statSet.label)
	end)

	it("does not add Shockwave damage while the Shockwave stat set is selected", function()
		equipMace()
		useSunder(2)
		setConfig("sunderShockwaveHits", 3)
		assert.is_nil(build.calcsTab.mainOutput.StatSetHitsDPS)
	end)

	it("Shockwave stat set is not Melee and uses its own base damage", function()
		equipMace()
		useSunder(2)
		runCallback("OnFrame")
		local skillFlags = build.calcsTab.mainEnv.player.mainSkill.activeEffect.statSet.skillFlags
		assert.is_true(skillFlags.attack)
		assert.is_true(skillFlags.area)
		assert.is_falsy(skillFlags.melee)
	end)
end)
