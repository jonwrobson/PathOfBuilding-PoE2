describe("TestAftershock", function()
	before_each(function()
		newBuild()
	end)

	local function setup(gems, itemRaw)
		build.itemsTab:CreateDisplayItemFromRaw(itemRaw or [[
			New Item
			Temple Maul
		]])
		build.itemsTab:AddDisplayItem()
		build.skillsTab:PasteSocketGroup(gems)
		build.mainSocketGroup = 1
		build.buildFlag = true
		runCallback("OnFrame")
	end

	local function setConfig(var, value)
		build.configTab.input[var] = value
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
	end

	local function addItem(raw)
		build.itemsTab:CreateDisplayItemFromRaw(raw)
		build.itemsTab:AddDisplayItem()
		build.buildFlag = true
		runCallback("OnFrame")
	end

	it("parses passive and item aftershock lines", function()
		local mods = modLib.parseMod("20% Surpassing chance for Mace Slam Skills you use yourself to cause an Aftershock")
		assert.are.equals("AftershockChance", mods[1].name)
		assert.are.equals(20, mods[1].value)
		mods = modLib.parseMod("Slam Skills you use yourself cause an additional Aftershock")
		assert.are.equals("AftershockCount", mods[1].name)
	end)

	it("adds expected aftershocks from a Split the Earth-style mace passive", function()
		setup("Earthshatter 20/0  1")
		local baseDPS = build.calcsTab.mainOutput.TotalDPS
		assert.is_nil(build.calcsTab.mainOutput.AftershockCount)
		addItem([[
			Rarity: Rare
			Test Ring
			Ruby Ring
			20% Surpassing chance for Mace Slam Skills you use yourself to cause an Aftershock
		]])
		assert.are.near(0.2, build.calcsTab.mainOutput.AftershockCount, 1e-9)
		assert.are.near(baseDPS * 1.2, build.calcsTab.mainOutput.TotalDPS, baseDPS * 1e-6)
	end)

	it("adds expected aftershocks from Aftershock II", function()
		setup("Earthshatter 20/0  1")
		local baseDPS = build.calcsTab.mainOutput.TotalDPS
		newBuild()
		setup("Earthshatter 20/0  1\nAftershock II 1/0  1")
		assert.are.near(0.35, build.calcsTab.mainOutput.AftershockCount, 1e-9)
		assert.are.near(1.35, build.calcsTab.mainOutput.AftershockMultiplier, 1e-9)
		assert.are.near(baseDPS * 1.35, build.calcsTab.mainOutput.TotalDPS, baseDPS * 1e-6)
	end)

	it("counts Surpassing chance above 100% as multiple aftershocks", function()
		setup("Earthshatter 20/0  1\nAftershock II 1/0  1")
		addItem([[
			Rarity: Rare
			Test Ring
			Ruby Ring
			90% Surpassing chance for Slam Skills you use yourself to cause an Aftershock
		]])
		addItem([[
			Rarity: Rare
			Test Ring 2
			Ruby Ring
			90% Surpassing chance for Slam Skills you use yourself to cause an Aftershock
		]])
		-- 35% + 90% + 90% = 215%: two guaranteed and a 15% chance for a third
		assert.are.near(2.15, build.calcsTab.mainOutput.AftershockCount, 1e-9)
		assert.are.near(3.15, build.calcsTab.mainOutput.AftershockMultiplier, 1e-9)
	end)

	it("scales aftershock chance with attack time from Reverberate", function()
		setup("Earthshatter 20/0  1\nAftershock II 1/0  1\nReverberate 1/0  1")
		local output = build.calcsTab.mainOutput
		local quarters = math.floor(output.Time / 0.25 + 0.0001)
		assert.is_true(quarters > 0)
		assert.are.near(0.35 * (1 + 0.15 * quarters), output.AftershockCount, 1e-9)
	end)

	it("applies less aftershock damage to the aftershocks only", function()
		setup("Volcanic Fissure 20/0  1\nAftershock II 1/0  1")
		local output = build.calcsTab.mainOutput
		assert.are.near(0.35, output.AftershockCount, 1e-9)
		-- Volcanic Fissure's aftershocks deal 70% less damage
		assert.are.near(1 + 0.35 * 0.3, output.AftershockMultiplier, 1e-9)
	end)

	it("does not let an Aftershock stat set aftershock again", function()
		setup("Earthquake 20/0  1\nAftershock II 1/0  1")
		assert.are.near(0.35, build.calcsTab.mainOutput.AftershockCount, 1e-9)
		build.skillsTab.socketGroupList[1].gemList[1].statSet = { EarthquakePlayer = 2 }
		build.skillsTab.socketGroupList[1].gemList[1].statSetCalcs = { EarthquakePlayer = 2 }
		build.buildFlag = true
		runCallback("OnFrame")
		assert.are.equals("Aftershock", build.calcsTab.mainEnv.player.mainSkill.activeEffect.statSet.statSet.label)
		assert.is_nil(build.calcsTab.mainOutput.AftershockCount)
		assert.are.equals(1, build.calcsTab.mainOutput.DpsMultiplier)
	end)

	it("assumes Tectonic Slams side aftershocks miss unless configured", function()
		setup("Leap Slam 20/0  1\nTectonic Slams 1/0  1")
		assert.is_nil(build.calcsTab.mainOutput.AftershockCount)
		setConfig("aftershockCascadeHitPercent", 50)
		assert.are.near(0.5, build.calcsTab.mainOutput.AftershockCount, 1e-9)
		-- Tectonic Slams' aftershocks deal 35% less damage
		assert.are.near(1 + 0.5 * 0.65, build.calcsTab.mainOutput.AftershockMultiplier, 1e-9)
	end)

	it("adds Seismic Cry's aftershock to Empowered Slams", function()
		setup("Earthshatter 20/0  1\nSeismic Cry 20/0  1")
		assert.is_nil(build.calcsTab.mainOutput.AftershockCount)
		setConfig("multiplierWarcryPower", 20)
		setConfig("conditionEnemyHeavyStunned", true)
		local output = build.calcsTab.mainOutput
		assert.is_true(output.SeismicUpTimeRatio > 0)
		assert.are.near(output.SeismicUpTimeRatio / 100, output.AftershockCount, 1e-9)
	end)
end)
