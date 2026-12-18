describe("TestGlory", function()
	local function recalc(customMods)
		if customMods ~= nil then
			build.configTab.input.customMods = customMods
		end
		build.configTab:BuildModList()
		build.modFlag = true
		build.buildFlag = true
		runCallback("OnFrame")
		build.calcsTab:BuildOutput()
		runCallback("OnFrame")
	end

	local function equipItem(slotName, raw)
		build.itemsTab:CreateDisplayItemFromRaw(raw)
		local item = build.itemsTab.displayItem
		build.itemsTab:AddDisplayItem()
		build.itemsTab.slots[slotName]:SetSelItemId(item.id)
		build.itemsTab:PopulateSlots()
		recalc()
		return item
	end

	local function hammerOfTheGods()
		equipItem("Weapon 1", "Rarity: Normal\nMarauding Mace")
		build.skillsTab:PasteSocketGroup("Hammer of the Gods 20/0  1\n")
		-- Equipping the mace adds its granted Mace Strike group first
		build.mainSocketGroup = #build.skillsTab.socketGroupList
		recalc()
	end

	before_each(function()
		newBuild()
		runCallback("OnFrame")
	end)

	it("computes Glory generation and uses per second from Config event rates", function()
		hammerOfTheGods()
		local output = build.calcsTab.mainOutput
		-- Hammer of the Gods requires 20 Glory and generates 100% of Monster Power per Heavy Stun
		assert.are.equals(20, output.GloryRequired)
		-- No rate configured: no Glory, and DPS is unchanged
		assert.are.equals(0, output.GloryPerSecond)
		assert.is_nil(output.GloryUsesPerSecond)
		local baseDPS = output.TotalDPS

		build.configTab.input.gloryHeavyStunsPerSecond = 0.5
		build.configTab.input.monsterPower = 10
		recalc()
		output = build.calcsTab.mainOutput
		assert.are.near(5, output.GloryPerSecond, 1e-9)
		assert.are.near(20, output.GloryConsumedPerUse, 1e-9)
		assert.are.near(4, output.GloryTimeToFull, 1e-9)
		assert.are.near(0.25, output.GloryUsesPerSecond, 1e-9)
		assert.are.equals(baseDPS, output.TotalDPS)
	end)

	it("applies Kitavan Imprint's Body Armour Glory generation only with a Normal Body Armour", function()
		hammerOfTheGods()
		build.configTab.input.gloryHeavyStunsPerSecond = 1
		build.configTab.input.monsterPower = 10
		recalc("Body Armour grants 60% increased Glory generation\n15% increased Glory generation")
		-- No Body Armour equipped
		assert.are.near(1.15, build.calcsTab.mainOutput.GloryGenerationMod, 1e-9)

		equipItem("Body Armour", "Rarity: Normal\nRusted Cuirass")
		assert.are.near(1.75, build.calcsTab.mainOutput.GloryGenerationMod, 1e-9)
		assert.are.near(17.5, build.calcsTab.mainOutput.GloryPerSecond, 1e-9)

		equipItem("Body Armour", "Rarity: Magic\nRusted Cuirass")
		assert.are.near(1.15, build.calcsTab.mainOutput.GloryGenerationMod, 1e-9)
	end)

	it("adds flat Glory sources and reduces Glory consumed per use", function()
		hammerOfTheGods()
		build.configTab.input.gloryKillsPerSecond = 2
		recalc("Generate 1 Glory when you kill an enemy\nSkills which require Glory generate 3 Glory every 2 seconds\n"
			.. "Skills have a 15% chance to not consume Glory\n50% chance for Skills to retain 40% of Glory on use")
		local output = build.calcsTab.mainOutput
		-- 1.5 per second + 1 per kill x 2 kills per second
		assert.are.near(3.5, output.GloryPerSecond, 1e-9)
		-- 20 x 0.85 x (1 - 0.4 x 0.5)
		assert.are.near(13.6, output.GloryConsumedPerUse, 1e-9)
		assert.are.near(3.5 / 13.6, output.GloryUsesPerSecond, 1e-9)
	end)

	it("scales Thrill of the Fight with Glory consumed, up to its cap", function()
		build.skillsTab:PasteSocketGroup("Hammer of the Gods 20/0  1\n")
		recalc("Consuming Glory grants you 3% increased Attack damage per Glory consumed for 6 seconds, up to 60%")
		local modDB = build.calcsTab.mainEnv.player.modDB
		local cfg = { flags = ModFlag.Attack }
		assert.are.equals(0, modDB:Sum("INC", cfg, "Damage"))
		build.configTab.input.multiplierGloryConsumedPast6Sec = 10
		recalc()
		assert.are.equals(30, build.calcsTab.mainEnv.player.modDB:Sum("INC", cfg, "Damage"))
		build.configTab.input.multiplierGloryConsumedPast6Sec = 40
		recalc()
		assert.are.equals(60, build.calcsTab.mainEnv.player.modDB:Sum("INC", cfg, "Damage"))
	end)

	it("applies Glory skill use conditions", function()
		recalc("+15 maximum Rage if you've used a Skill that Requires Glory in the past 20 seconds\n"
			.. "Damage Penetrates 20% Elemental Resistances for each time you've used a Skill that Requires Glory in the past 6 seconds")
		local modDB = build.calcsTab.mainEnv.player.modDB
		local rage = modDB:Sum("BASE", nil, "MaximumRage")
		assert.are.equals(0, modDB:Sum("BASE", nil, "ElementalPenetration"))
		build.configTab.input.multiplierGlorySkillUsedPast6Sec = 2
		recalc()
		modDB = build.calcsTab.mainEnv.player.modDB
		assert.are.equals(40, modDB:Sum("BASE", nil, "ElementalPenetration"))
		-- Using one in the past 6 seconds implies the past 20 seconds
		assert.are.equals(rage + 15, modDB:Sum("BASE", nil, "MaximumRage"))
	end)

	it("scales Escalation with the number of different Warcries used Recently", function()
		recalc("20% increased Damage for each different Warcry you've used Recently")
		local modDB = build.calcsTab.mainEnv.player.modDB
		assert.are.equals(0, modDB:Sum("INC", nil, "Damage"))
		build.configTab.input.multiplierDifferentWarcryUsedRecently = 2
		recalc()
		modDB = build.calcsTab.mainEnv.player.modDB
		assert.are.equals(40, modDB:Sum("INC", nil, "Damage"))
		assert.is_true(modDB:Flag(nil, "Condition:UsedWarcryRecently"))
	end)

	it("applies Spike Pit only to enemies on Jagged Ground", function()
		recalc("Enemies in Jagged Ground you create take 10% increased Damage")
		local enemyDB = build.calcsTab.mainEnv.enemyDB
		assert.are.equals(0, enemyDB:Sum("INC", nil, "DamageTaken"))
		build.configTab.input.conditionEnemyOnJaggedGround = true
		recalc()
		assert.are.equals(10, build.calcsTab.mainEnv.enemyDB:Sum("INC", nil, "DamageTaken"))
	end)
end)
