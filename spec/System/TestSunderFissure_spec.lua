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

	it("parses chance to create an additional Fissure", function()
		equipMace()
		useSunder()
		build.configTab.input.customMods = "Skills which create Fissures have a 60% chance to create an additional Fissure\n15% Surpassing Chance to create an additional Fissure"
		build.configTab:BuildModList()
		runCallback("OnFrame")
		local output = build.calcsTab.mainOutput
		assert.are.near(0.75, output.AdditionalFissures, 0.0001)
		-- Whether an additional fissure hits the same target is not documented, so by default it adds no damage
		assert.is_nil(output.AdditionalFissureHits)
	end)

	it("caps chance to create an additional Fissure at 100% but not Surpassing Chance", function()
		equipMace()
		useSunder()
		build.configTab.input.customMods = "Skills which create Fissures have a 80% chance to create an additional Fissure\nSkills which create Fissures have a 50% chance to create an additional Fissure\n130% Surpassing Chance to create an additional Fissure"
		build.configTab:BuildModList()
		runCallback("OnFrame")
		assert.are.near(1 + 1.3, build.calcsTab.mainOutput.AdditionalFissures, 0.0001)
	end)

	it("adds the configured portion of additional Fissures as extra hits", function()
		equipMace()
		useSunder()
		runCallback("OnFrame")
		local baseDPS = build.calcsTab.mainOutput.TotalDPS
		local baseAverage = build.calcsTab.mainOutput.AverageDamage
		build.configTab.input.customMods = "Skills which create Fissures have a 60% chance to create an additional Fissure"
		build.configTab:BuildModList()
		runCallback("OnFrame")
		assert.are.near(baseDPS, build.calcsTab.mainOutput.TotalDPS, 0.0001)

		setConfig("additionalFissureHitPercent", 50)
		local output = build.calcsTab.mainOutput
		assert.are.near(0.3, output.AdditionalFissureHits, 0.0001)
		assert.are.near(baseDPS * 1.3, output.TotalDPS, 0.001)
		-- Average damage is per hit, the extra fissures are extra hits per use
		assert.are.near(baseAverage, output.AverageDamage, 0.001)
	end)

	it("only applies additional Fissures to skills which create Fissures", function()
		equipMace()
		build.skillsTab:PasteSocketGroup("Boneshatter 20/0  1")
		build.mainSocketGroup = 1
		build.configTab.input.customMods = "Skills which create Fissures have a 60% chance to create an additional Fissure"
		build.configTab.input.additionalFissureHitPercent = 100
		build.configTab:BuildModList()
		runCallback("OnFrame")
		assert.is_nil(build.calcsTab.mainOutput.AdditionalFissures)
	end)

	it("Upheaval adds an additional Fissure", function()
		equipMace()
		build.skillsTab:PasteSocketGroup("Sunder 20/0  1\nUpheaval 1/0  1")
		build.mainSocketGroup = 1
		runCallback("OnFrame")
		assert.are.near(1, build.calcsTab.mainOutput.AdditionalFissures, 0.0001)
	end)

	it("maps the additional fissure skill stats", function()
		-- skill_additional_fissure_chance_% is Earthrend and Entangle quality
		assert.are.equals("AdditionalFissureChance", data.skillStatMap["skill_additional_fissure_chance_%"][1].name)
		assert.are.equals("SurpassingAdditionalFissureChance", data.skillStatMap["surpassing_chance_%_to_create_an_additional_fissure"][1].name)
		assert.are.equals("AdditionalFissureCount", data.skillStatMap["base_number_of_additional_fissures"][1].name)
	end)
end)
