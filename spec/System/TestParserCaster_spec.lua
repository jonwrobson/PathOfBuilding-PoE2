describe("TestParserCaster", function()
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

	local function useSkill(gemText)
		build.skillsTab:PasteSocketGroup(gemText)
		build.mainSocketGroup = #build.skillsTab.socketGroupList
		recalc()
	end

	local function parse(line)
		local modList, extra = modLib.parseMod(line)
		assert.is_nil(extra)
		assert.is_not_nil(modList)
		return modList
	end

	before_each(function()
		newBuild()
		runCallback("OnFrame")
	end)

	-- Projectile count, Surpassing and pierce family
	it("parses Surpassing additional projectile and pierce chance lines", function()
		local bow = parse("Bow Attacks have +50% Surpassing chance to fire an additional Projectile")
		assert.are.equals("SurpassingProjectileChance", bow[1].name)
		assert.are.equals(ModFlag.Bow, bow[1].flags)
		assert.are.equals(50, bow[1].value)
		local minion = parse("Minions have +100% Surpassing chance to fire an additional Projectile")
		assert.are.equals("MinionModifier", minion[1].name)
		assert.are.equals("SurpassingProjectileChance", minion[1].value.mod.name)
		local pierce = parse("+100% Surpassing chance to Pierce a target")
		assert.are.equals("PierceChance", pierce[1].name)
		assert.are.equals(100, pierce[1].value)
		-- Projectile Range is no longer parsed as projectile count
		assert.are.equals("ProjectileRange", parse("50% reduced Projectile Range")[1].name)
	end)

	it("applies Surpassing chance to fire an additional projectile to bow attacks", function()
		equipItem("Weapon 1", "Rarity: Normal\nCrude Bow")
		useSkill("Lightning Arrow 1/0  1\n")
		local base = build.calcsTab.mainOutput.ProjectileCount
		recalc("Bow Attacks have +50% Surpassing chance to fire an additional Projectile")
		assert.are.equals(base + 0.5, build.calcsTab.mainOutput.ProjectileCount)
	end)

	it("applies Rain and Bow Rain projectile count lines to rain skills", function()
		equipItem("Weapon 1", "Rarity: Normal\nCrude Bow")
		useSkill("Rain of Arrows 1/0  1\n")
		local base = build.calcsTab.mainOutput.ProjectileCount
		recalc("Rain Skills fire an additional Projectile")
		assert.are.equals(base + 1, build.calcsTab.mainOutput.ProjectileCount)
		recalc("Bow Rain Skills fire 50% increased number of Projectiles")
		assert.are.equals(base * 1.5, build.calcsTab.mainOutput.ProjectileCount)
	end)

	it("does not apply Rain projectile lines to non-rain skills", function()
		equipItem("Weapon 1", "Rarity: Normal\nCrude Bow")
		useSkill("Lightning Arrow 1/0  1\n")
		local base = build.calcsTab.mainOutput.ProjectileCount
		recalc("Rain Skills fire an additional Projectile\nBow Rain Skills fire 50% increased number of Projectiles")
		assert.are.equals(base, build.calcsTab.mainOutput.ProjectileCount)
	end)

	it("parses Fragment, Dagger, moving and Ignited projectile lines", function()
		local frag = parse("Fragment Skills fire 1 additional Projectiles")
		assert.are.equals("ProjectileCount", frag[1].name)
		assert.are.equals(SkillType.Fragment, frag[1][1].skillType)
		local fragRecent = parse("Fragment Skills fire 3 additional Projectiles if no Fragments have been triggered Recently")
		assert.are.equals("NoFragmentsTriggeredRecently", fragRecent[1][2].var)
		local dagger = parse("Dagger Skills have 20% chance to double number of Projectiles fired")
		assert.are.equals("MORE", dagger[1].type)
		assert.are.equals(20, dagger[1].value)
		assert.are.equals(ModFlag.Dagger, dagger[1].flags)
		local moving = parse("Projectile Attacks have a 12% chance to fire two additional Projectiles while moving")
		assert.are.equals("TwoAdditionalProjectilesChance", moving[1].name)
		assert.are.equals("Moving", moving[1][1].var)
		local ignited = parse("Projectiles Pierce all Ignited enemies")
		assert.are.equals("PierceAllTargets", ignited[1].name)
		assert.are.equals("Ignited", ignited[1][1].var)
		local parry = parse("Successfully Parrying a Melee Hit grants 40% increased damage to your next Projectile Attack")
		assert.are.equals("ParriedRecently", parry[1][1].var)
	end)

	it("pierces all Ignited enemies only when the enemy is Ignited", function()
		equipItem("Weapon 1", "Rarity: Normal\nCrude Bow")
		useSkill("Lightning Arrow 1/0  1\n")
		recalc("Projectiles Pierce all Ignited enemies")
		assert.are_not.equals("All targets", build.calcsTab.mainOutput.PierceCountString)
		build.configTab.input.conditionEnemyIgnited = true
		recalc()
		assert.are.equals("All targets", build.calcsTab.mainOutput.PierceCountString)
	end)

	-- Spell critical hit family
	it("makes spell critical hits partly lucky", function()
		useSkill("Spark 20/0  1\n")
		recalc("+100% to Critical Hit Chance")
		local base = build.calcsTab.mainOutput.AverageHit
		recalc("+100% to Critical Hit Chance\n60% chance for Spell Damage with Critical Hits to be Lucky")
		assert.True(build.calcsTab.mainOutput.AverageHit > base)
		recalc("+100% to Critical Hit Chance\n100% chance for Spell Damage with Critical Hits to be Lucky")
		local full = build.calcsTab.mainOutput.AverageHit
		recalc("+100% to Critical Hit Chance\nYour Damage with Critical Hits is Lucky")
		assert.True(math.abs(full - build.calcsTab.mainOutput.AverageHit) < 0.01)
	end)

	it("caps the base critical hit chance of spells", function()
		useSkill("Spark 20/0  1\n")
		recalc("Base Critical Hit Chance for Spells is 30%")
		local uncapped = build.calcsTab.mainOutput.CritChance
		recalc("Base Critical Hit Chance for Spells is 30%\nMaximum base Critical Hit Chance for Spells is 15%")
		assert.True(math.abs(build.calcsTab.mainOutput.CritChance - uncapped / 2) < 0.02)
	end)

	it("lets spell critical hits apply Critical Weakness", function()
		useSkill("Spark 20/0  1\n")
		recalc("Critical Hits with Spells apply 4 Stacks of Critical Weakness")
		assert.True(build.calcsTab.mainEnv.player.modDB:Flag(nil, "ApplyCriticalWeakness"))
	end)

	it("does not apply spell Critical Weakness for attacks", function()
		equipItem("Weapon 1", "Rarity: Normal\nCrude Bow")
		useSkill("Lightning Arrow 1/0  1\n")
		recalc("Critical Hits with Spells apply 4 Stacks of Critical Weakness")
		assert.is_false(build.calcsTab.mainEnv.player.modDB:Flag(nil, "ApplyCriticalWeakness") or false)
	end)

	it("scales spell critical damage bonus per spell critical hit dealt recently", function()
		useSkill("Spark 20/0  1\n")
		recalc("5% reduced Critical Spell Damage Bonus per Critical Hit you've dealt with Spells Recently")
		local base = build.calcsTab.mainOutput.CritMultiplier
		build.configTab.input.multiplierSpellCritRecently = 4
		recalc()
		assert.True(build.calcsTab.mainOutput.CritMultiplier < base)
	end)

	it("parses Invocation Spells critical damage bonus", function()
		local mods = parse("Invocation Spells have 50% increased Critical Damage Bonus")
		assert.are.equals("CritMultiplier", mods[1].name)
		assert.are.equals("InvocationSkill", mods[1][1].var)
		assert.are.equals(KeywordFlag.Spell, mods[1].keywordFlags)
	end)

	-- Minion family
	it("counts Undead Minions for per Undead Minion lines", function()
		local mods = parse("Gain 5% of Damage as Chaos Damage per Undead Minion")
		assert.are.equals("DamageAsChaos", mods[1].name)
		assert.are.equals("UndeadMinion", mods[1][1].var)
		build.configTab.input.multiplierUndeadMinion = 3
		recalc("Gain 5% of Damage as Chaos Damage per Undead Minion")
		assert.are.equals(15, build.calcsTab.mainEnv.player.modDB:Sum("BASE", nil, "DamageAsChaos"))
	end)

	it("parses every five Rage minion attack speed", function()
		local mods = parse("Every five Rage also grants you 2% increased Minion Attack Speed")
		assert.are.equals("MinionModifier", mods[1].name)
		assert.are.equals(5, mods[1].value.mod[1].div)
		assert.are.equals("RageEffect", mods[1].value.mod[1].var)
	end)

	-- Archon family
	it("applies Archon Buff lines only with the Archon Buff config", function()
		local mods = parse("Archon Buffs also grant 30% increased Critical Damage Bonus")
		assert.are.equals("AffectedByArchonBuff", mods[1][1].var)
		parse("20% faster start of Energy Shield Recharge while affected by an Archon Buff")
		useSkill("Spark 20/0  1\n")
		recalc("Archon Buffs also grant 30% increased Critical Damage Bonus")
		local base = build.calcsTab.mainOutput.CritMultiplier
		build.configTab.input.conditionAffectedByArchonBuff = true
		recalc()
		assert.True(build.calcsTab.mainOutput.CritMultiplier > base)
	end)

	-- Misc caster family
	it("parses chaos ignite contribution and doubled energy generation", function()
		assert.are.equals("ChaosCanIgnite", parse("Chaos Damage from Hits also Contributes to Flammability and Ignite Magnitudes")[1].name)
		local energy = parse("Energy Generation is doubled")
		assert.are.equals("EnergyGenerated", energy[1].name)
		assert.are.equals("MORE", energy[1].type)
		assert.are.equals(100, energy[1].value)
	end)
end)
