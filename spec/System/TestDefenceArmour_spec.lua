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
end)
