describe("TestDefenceArmour", function()
	before_each(function()
		newBuild()
	end)

	local function setMods(mods, input)
		build.configTab.input.customMods = mods
		for k, v in pairs(input or { }) do
			build.configTab.input[k] = v
		end
		build.configTab:BuildModList()
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	local baseConfig = { enemyPhysicalDamage = 1000, enemyCritChance = 20, enemyDamageType = "Melee" }
	local armourMods = "+5000 to Armour\n"

	-- Armour damage reduction for the configured physical hit, with the given Armour Defense
	local function expectedReduction(output, armourDefense)
		return build.calcsTab.calcs.armourReduction(output.Armour * (1 + armourDefense), output.PhysicalTakenDamage)
	end

	describe("Defend with X% of Armour against Critical Hits", function()
		it("parses into a mod that does not change the Armour Defense against all Hits", function()
			local output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", baseConfig)
			assert.are.equals(0, output.ArmourDefense)
			assert.is_nil(output.RawArmourDefense)
		end)

		it("is ignored in Minimum mode unless the enemy always crits", function()
			local base = setMods(armourMods, baseConfig)
			local output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", baseConfig)
			assert.are.equals(base.PhysicalDamageReduction, output.PhysicalDamageReduction)
			assert.are.equals(0, output.EnemyHitArmourDefense)
			-- 100% enemy crit chance always applies it
			output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", { enemyCritChance = 100 })
			assert.are.equals(1, output.EnemyHitArmourDefense)
			assert.are.near(expectedReduction(output, 1), output.PhysicalDamageReduction, 1e-9)
		end)

		it("is weighted by the enemy crit chance in Average mode", function()
			local output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", { armourCalculationMode = "AVERAGE" })
			assert.are.near(output.EnemyCritChance / 100, output.EnemyHitArmourDefense, 1e-9)
			assert.are.near(expectedReduction(output, output.EnemyCritChance / 100), output.PhysicalDamageReduction, 1e-9)
			assert.are.near(100 + output.EnemyCritChance, output.EnemyHitRawArmourDefense, 1e-9)
		end)

		it("always applies in Maximum mode, but not if enemies never crit", function()
			local output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", { armourCalculationMode = "MAX" })
			assert.are.equals(1, output.EnemyHitArmourDefense)
			output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", { armourCalculationMode = "MAX", enemyCritChance = 0 })
			assert.are.equals(0, output.EnemyHitArmourDefense)
		end)

		it("does not lower an unconditional Armour Defense", function()
			local output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits\nDefend with 250% of Armour", { armourCalculationMode = "AVERAGE" })
			assert.are.equals(1.5, output.ArmourDefense)
			assert.are.equals(1.5, output.EnemyHitArmourDefense)
		end)

		it("raises EHP in Average mode", function()
			local base = setMods(armourMods, { armourCalculationMode = "AVERAGE", enemyPhysicalDamage = 1000 })
			local output = setMods(armourMods .. "Defend with 200% of Armour against Critical Hits", { armourCalculationMode = "AVERAGE", enemyPhysicalDamage = 1000 })
			assert.is_true(output.PhysicalMaximumHitTaken > base.PhysicalMaximumHitTaken)
			assert.is_true(output.TotalEHP > base.TotalEHP)
		end)
	end)

	describe("Defend with X% of Armour against Projectile Attacks", function()
		local mods = armourMods .. "Defend with 120% of Armour against Projectile Attacks"

		it("does nothing by default", function()
			local base = setMods(armourMods, { armourCalculationMode = "AVERAGE" })
			local output = setMods(mods, { armourCalculationMode = "AVERAGE" })
			assert.are.equals(0, output.EnemyHitArmourDefense)
			assert.are.equals(base.PhysicalDamageReduction, output.PhysicalDamageReduction)
			assert.are.equals(base.TotalEHP, output.TotalEHP)
		end)

		it("applies to the configured share of Hits in Average mode", function()
			local output = setMods(mods, { armourCalculationMode = "AVERAGE", enemyProjectileAttackHitPercent = 50 })
			assert.are.near(0.1, output.EnemyHitArmourDefense, 1e-9)
			assert.are.near(expectedReduction(output, 0.1), output.PhysicalDamageReduction, 1e-9)
		end)

		it("follows the Enemy Damage Type", function()
			local output = setMods(mods, { enemyDamageType = "Projectile" })
			assert.are.near(0.2, output.EnemyHitArmourDefense, 1e-9)
			output = setMods(mods, { enemyDamageType = "Melee", enemyProjectileAttackHitPercent = 100 })
			assert.are.equals(0, output.EnemyHitArmourDefense)
		end)
	end)

	describe("Defend with X% of Armour against Hits from Enemies further than 6m away", function()
		local mods = armourMods .. "Defend with 150% of Armour against Hits from Enemies that are further than 6m away"

		it("does nothing by default", function()
			local output = setMods(mods, { armourCalculationMode = "MAX" })
			assert.are.equals(0, output.EnemyHitArmourDefense)
		end)

		it("applies to the configured share of Hits", function()
			local output = setMods(mods, { armourCalculationMode = "AVERAGE", enemyDistantHitPercent = 40 })
			assert.are.near(0.2, output.EnemyHitArmourDefense, 1e-9)
			output = setMods(mods, { enemyDistantHitPercent = 100 })
			assert.are.near(0.5, output.EnemyHitArmourDefense, 1e-9)
			output = setMods(mods, { enemyDistantHitPercent = 100, enemyDamageType = "Melee" })
			assert.are.equals(0, output.EnemyHitArmourDefense)
		end)

		it("combines with other partial Armour Defense using the highest per Hit", function()
			-- 50% distant hits at 150%, 20% crits at 200%, independent: 0.2 * 1 + 0.8 * 0.5 * 0.5
			local output = setMods(mods .. "\nDefend with 200% of Armour against Critical Hits", { armourCalculationMode = "AVERAGE", enemyDistantHitPercent = 50, enemyCritChance = 20 })
			assert.are.near(output.EnemyCritChance / 100 + (1 - output.EnemyCritChance / 100) * 0.25, output.EnemyHitArmourDefense, 1e-9)
		end)
	end)

	it("Rongokurai's Grace: more Armour from Equipped Boots while you have a Totem", function()
		build.itemsTab:CreateDisplayItemFromRaw([[
			New Item
			Plated Greaves
			Quality: 0
		]])
		build.itemsTab:AddDisplayItem()
		local base = setMods("")
		local bootsArmour = build.calcsTab.mainEnv.player.itemList["Boots"]:GetArmourDataValue("Armour", build.calcsTab.mainEnv.player.level)
		assert.is_true(bootsArmour > 0)
		local output = setMods("50% more Armour from Equipped Boots while you have a Totem\n+1000 to Armour")
		local noTotem = output.Armour
		output = setMods("50% more Armour from Equipped Boots while you have a Totem\n+1000 to Armour", { conditionHaveTotem = true })
		-- only the Boots' Armour is multiplied, not the global +1000
		assert.are.equals(round(noTotem + bootsArmour * 0.5), output.Armour)
		assert.is_true(noTotem > base.Armour)
	end)

	it("Tawhoa's Cultivation: maximum elemental resistances while you have a Totem", function()
		-- resistances far over the cap, so each resistance equals its maximum
		local mods = "+200% to all Elemental Resistances\n+200% to Chaos Resistance\n+1% to Maximum Elemental Resistances while you have a Totem"
		local base = setMods(mods)
		local output = setMods(mods, { conditionHaveTotem = true })
		assert.are.equals(base.FireResist + 1, output.FireResist)
		assert.are.equals(base.ColdResist + 1, output.ColdResist)
		assert.are.equals(base.LightningResist + 1, output.LightningResist)
		assert.are.equals(base.ChaosResist, output.ChaosResist)
	end)

	it("Ngamahu / Tasalio / Valako: reduced duration of ailments inflicted on you while you have a Totem", function()
		local mods = "50% reduced duration of Ignites inflicted on you while you have a Totem\n50% reduced duration of Chill inflicted on you while you have a Totem\n50% reduced duration of Shock inflicted on you while you have a Totem"
		local base = setMods("")
		local output = setMods(mods)
		assert.are.equals(base.SelfIgniteDuration, output.SelfIgniteDuration)
		output = setMods(mods, { conditionHaveTotem = true })
		assert.are.equals(base.SelfIgniteDuration / 2, output.SelfIgniteDuration)
		assert.are.equals(base.SelfChillDuration / 2, output.SelfChillDuration)
		assert.are.equals(base.SelfShockDuration / 2, output.SelfShockDuration)
		assert.are.equals(base.SelfFreezeDuration, output.SelfFreezeDuration)
	end)

	it("Adaptive Skin: maximum resistances of each element you have been Hit with Recently", function()
		local mods = "+200% to all Elemental Resistances\n+1% to Maximum Resistances of each Elemental Damage Type you have been Hit with Recently"
		local base = setMods(mods)
		local output = setMods(mods, { conditionHitByFireDamageRecently = true })
		assert.are.equals(base.FireResist + 1, output.FireResist)
		assert.are.equals(base.ColdResist, output.ColdResist)
	end)

	it("Towering Shield: increased Block chance if you've Blocked a Hit with a Blocking Skill Recently", function()
		local mods = "+20% to Block chance\n25% increased Chance to Block if you've Blocked a Hit with a Blocking Skill Recently"
		local base = setMods(mods)
		local output = setMods(mods, { conditionActiveBlockedRecently = true })
		assert.is_true(output.BlockChance > base.BlockChance)
	end)

	it("Defensive Styles: life loss prevented per Rage, up to a maximum", function()
		local mods = "Prevent 0.5% of Life Loss from Hits per Rage, up to a maximum of 50%, then lose that much Life over 4 seconds"
		setMods(mods)
		local modDB = build.calcsTab.mainEnv.player.modDB
		modDB.multipliers["Rage"] = 40
		assert.are.equals(20, modDB:Sum("BASE", nil, "LifeLossPrevented"))
		modDB.multipliers["Rage"] = 200
		assert.are.equals(50, modDB:Sum("BASE", nil, "LifeLossPrevented"))
	end)
end)
