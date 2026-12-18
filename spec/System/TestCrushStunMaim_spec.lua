describe("TestCrushStunMaim", function()
	before_each(function()
		newBuild()
	end)

	teardown(function()
		-- newBuild() takes care of resetting everything in setup()
	end)

	local function equipMace(extraLines)
		build.itemsTab:CreateDisplayItemFromRaw([[
			Rarity: Rare
			Test Mace
			Wooden Club
			Quality: 0
			]] .. (extraLines or ""))
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
	end

	describe("Maim", function()
		it("shows the chance to Maim from global and local lines", function()
			equipMace("25% chance to Maim on Hit")
			assert.are.equals(25, build.calcsTab.mainOutput.MaimChance)

			build.configTab.input.customMods = "Attacks have 10% chance to Maim on Hit"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.are.equals(35, build.calcsTab.mainOutput.MaimChance)
		end)

		it("only counts conditional Maim chance when the condition is met", function()
			equipMace()
			build.configTab.input.customMods = "5% chance for Attacks to Maim on Hit against Bleeding Enemies"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.are.equals(0, build.calcsTab.mainOutput.MaimChance)

			build.configTab.input.conditionEnemyBleeding = true
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.are.equals(5, build.calcsTab.mainOutput.MaimChance)
		end)

		it("weights Maim on Critical Hit by critical hit chance", function()
			equipMace("Maim on Critical Hit")
			local output = build.calcsTab.mainOutput
			assert.are.equals(100, output.MainHand.MaimChanceOnCrit)
			assert.are.equals(0, output.MainHand.MaimChanceOnHit)
			assert.is_true(math.abs(output.MaimChance - output.CritChance) < 0.01)
		end)

		it("does not Maim the enemy without the config and scales Maim with its effect", function()
			equipMace("25% chance to Maim on Hit")
			local enemyDB = build.calcsTab.mainEnv.enemyDB
			assert.is_not_true(enemyDB:Flag(nil, "Condition:Maimed") == true)

			build.configTab.input.conditionEnemyMaimed = true
			build.configTab.input.customMods = "50% increased Effect of Maim"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			enemyDB = build.calcsTab.mainEnv.enemyDB
			-- 30% base Maim slow, 50% increased effect = 45%
			assert.are.equals(-45, enemyDB:Sum("INC", nil, "MovementSpeed"))
		end)
	end)

	describe("Armour Break", function()
		it("parses flat Armour Break and shows the enemy config", function()
			equipMace("Breaks 50 Armour on Hit")
			local output = build.calcsTab.mainOutput
			assert.are.equals(50, output.ArmourBreakPerHitAvg)
			assert.is_true(build.calcsTab.mainEnv.player.mainSkill.skillModList:Flag(nil, "Condition:CanArmourBreak"))
		end)

		it("breaks armour equal to a percentage of physical damage", function()
			equipMace("Adds 100 to 100 Physical Damage")
			build.configTab.input.customMods = "Break Armour equal to 10% of Physical Damage dealt"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local output = build.calcsTab.mainOutput
			local expected = output.MainHand.PhysicalHitAverage * 0.1 * (1 - output.CritChance / 100) + output.MainHand.PhysicalCritAverage * 0.1 * output.CritChance / 100
			assert.is_true(expected > 0)
			assert.is_true(math.abs(output.ArmourBreakPerHitAvg - expected) < 0.01)
		end)

		it("applies Sundering only to critical hits", function()
			equipMace("Breaks 100 Armour on Hit")
			build.configTab.input.customMods = "Critical Hits Break 25% increased Armour"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local output = build.calcsTab.mainOutput
			local crit = output.CritChance / 100
			assert.is_true(crit > 0)
			assert.is_true(math.abs(output.ArmourBreakPerHitAvg - (100 * (1 - crit) + 125 * crit)) < 0.01)
		end)

		it("parses Armour Break duration and taken without adding Armour", function()
			equipMace("Breaks 100 Armour on Hit")
			build.configTab.input.customMods = [[
			100% increased Armour Break Duration
			50% reduced Armour Break taken
			]]
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local output = build.calcsTab.mainOutput
			assert.are.equals(0, build.calcsTab.mainEnv.player.modDB:Sum("INC", nil, "Armour"))
			assert.are.equals(data.gameConstants["BaseBrokenArmourDurationMs"] / 1000 * 2, output.ArmourBreakDuration)
			-- Armour Break taken is a stat on the target, so the player line does not reduce the player's own break
			assert.are.equals(100, output.ArmourBreakPerHitAvg)
		end)

		it("calculates hits and time to fully break armour from enemy armour", function()
			equipMace("Breaks 100 Armour on Hit")
			build.configTab.input.enemyIsBoss = "None"
			build.configTab.input.enemyArmour = 1000
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local output = build.calcsTab.mainOutput
			-- 3x Armour Break against Normal monsters
			assert.are.equals(4, output.ArmourBreakHitsToFullyBreak)
			assert.is_true(output.ArmourBreakTimeToFullyBreak > 0)

			build.configTab.input.conditionEnemyRareOrUnique = true
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.are.equals(10, build.calcsTab.mainOutput.ArmourBreakHitsToFullyBreak)
		end)

		it("parses Sculpted Suffering's armour break", function()
			equipMace("Breaks Armour equal to 40% of damage from Hits with this weapon")
			local output = build.calcsTab.mainOutput
			assert.is_true(output.ArmourBreakPerHitAvg > 0)
			assert.is_true(math.abs(output.ArmourBreakPerHitAvg - output.MainHand.AverageHit * 0.4) < 0.5)
		end)
	end)

	describe("Heavy Stun", function()
		it("lowers hits to Heavy Stun with Crushing Blows on Primed enemies", function()
			equipMace("Adds 50 to 50 Physical Damage")
			build.configTab.input.enemyIsBoss = "None"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local buildup = build.calcsTab.mainOutput.HeavyStunBuildupAvg
			assert.is_true(buildup > 0)
			local normalHits = build.calcsTab.mainOutput.HeavyStunHitsRequired
			assert.are.equals(math.ceil(100 / buildup), normalHits)

			build.configTab.input.customMods = "Your Hits are Crushing Blows"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local crushingHits = build.calcsTab.mainOutput.HeavyStunHitsRequired
			assert.are.equals(math.min(normalHits, math.ceil(40 / buildup) + 1), crushingHits)
		end)

		it("does not change damage until the enemy is configured as Heavy Stunned", function()
			equipMace("Adds 50 to 50 Physical Damage")
			build.configTab.input.customMods = "25% more Damage against Heavy Stunned Enemies"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local baseDPS = build.calcsTab.mainOutput.TotalDPS

			build.configTab.input.conditionEnemyHeavyStunned = true
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.is_true(math.abs(build.calcsTab.mainOutput.TotalDPS / baseDPS - 1.25) < 0.001)
		end)

		it("scales Empowered Attack stun buildup with the Empowered config", function()
			equipMace("Adds 50 to 50 Physical Damage")
			build.configTab.input.customMods = "Empowered Attacks have 50% increased Stun Buildup"
			build.configTab:BuildModList()
			runCallback("OnFrame")
			local baseBuildup = build.calcsTab.mainOutput.HeavyStunBuildupAvg

			build.configTab.input.conditionEmpowered = true
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.is_true(math.abs(build.calcsTab.mainOutput.HeavyStunBuildupAvg / baseBuildup - 1.5) < 0.001)
		end)

		it("speeds up Heavy Stun buildup decay on you", function()
			runCallback("OnFrame")
			local baseRate = data.characterConstants["poise_decay_%_per_second"]
			assert.are.equals(baseRate, build.calcsTab.mainOutput.HeavyStunDecayRate)

			build.configTab.input.customMods = [[
			Your Heavy Stun buildup empties 50% faster
			Your Heavy Stun buildup empties 50% faster if you've successfully Parried Recently
			]]
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.are.equals(baseRate * 1.5, build.calcsTab.mainOutput.HeavyStunDecayRate)

			build.configTab.input.conditionParriedRecently = true
			build.configTab:BuildModList()
			runCallback("OnFrame")
			assert.are.equals(baseRate * 2, build.calcsTab.mainOutput.HeavyStunDecayRate)
		end)
	end)
end)
