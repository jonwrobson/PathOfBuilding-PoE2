describe("TestWarriorMods", function()
	before_each(function()
		newBuild()
	end)

	local function equipMace(extraLines)
		build.itemsTab:CreateDisplayItemFromRaw([[
			Test Mace
			Marauding Mace
			Quality: 0
			]] .. (extraLines or "") .. [[
		]])
		build.itemsTab:AddDisplayItem()
		build.itemsTab.slots["Weapon 1"]:SetSelItemId(build.itemsTab.items[1].id)
		build.skillsTab:PasteSocketGroup("skillId:MeleeMaceMacePlayer Mace Strike 20/0  1")
		runCallback("OnFrame")
	end

	local function setCustomMods(mods)
		build.configTab.input.customMods = mods
		build.configTab:BuildModList()
		runCallback("OnFrame")
	end

	local function mainSkill()
		return build.calcsTab.mainEnv.player.mainSkill
	end

	it("parses weapon penetration without leftover text and applies it to the weapon's hits", function()
		local modList, extra = modLib.parseMod("Hits with this Weapon Penetrate 25% Fire Resistance")
		assert.is_nil(extra)
		assert.are.equals("FirePenetration", modList[1].name)
		assert.are.equals(25, modList[1].value)

		equipMace("Hits with this Weapon Penetrate 25% Fire Resistance")
		assert.are.equals(25, mainSkill().skillModList:Sum("BASE", mainSkill().weapon1Cfg, "FirePenetration"))
	end)

	it("treats 'with Maces or Sceptres' as mace attacks", function()
		local _, extra = modLib.parseMod("8% increased Attack Speed with Maces or Sceptres")
		assert.is_nil(extra)

		equipMace()
		assert.are.equals(0, mainSkill().skillModList:Sum("INC", mainSkill().weapon1Cfg, "Speed"))
		setCustomMods("8% increased Attack Speed with Maces or Sceptres")
		assert.are.equals(8, mainSkill().skillModList:Sum("INC", mainSkill().weapon1Cfg, "Speed"))
		-- a non-mace attack does not benefit
		assert.are.equals(0, build.calcsTab.mainEnv.player.modDB:Sum("INC", { flags = ModFlag.Attack + ModFlag.Hit + ModFlag.Sword }, "Speed"))
	end)

	it("applies Desert's Scorn only when the enemy is on the matching Ground", function()
		equipMace()
		setCustomMods("Enemies standing on Chilled Ground take 25% increased Fire Damage\nEnemies standing on Ignited Ground take 25% increased Cold Damage")
		local enemyDB = build.calcsTab.mainEnv.enemyDB
		assert.are.equals(0, enemyDB:Sum("INC", nil, "FireDamageTaken"))
		assert.are.equals(0, enemyDB:Sum("INC", nil, "ColdDamageTaken"))

		build.configTab.input.conditionEnemyOnChilledGround = true
		build.configTab.input.conditionEnemyOnIgnitedGround = true
		build.configTab:BuildModList()
		runCallback("OnFrame")
		enemyDB = build.calcsTab.mainEnv.enemyDB
		assert.are.equals(25, enemyDB:Sum("INC", nil, "FireDamageTaken"))
		assert.are.equals(25, enemyDB:Sum("INC", nil, "ColdDamageTaken"))
	end)

	it("grants Cremating Cries and Hail extra damage only to Empowered Attacks", function()
		equipMace()
		setCustomMods("Empowered Attacks Gain 15% of Physical Damage as Extra Fire damage\nEmpowered Attacks Gain 16% of Damage as Extra Cold Damage")
		local cfg = mainSkill().skillCfg
		assert.are.equals(0, mainSkill().skillModList:Sum("BASE", cfg, "PhysicalDamageGainAsFire"))
		assert.are.equals(0, mainSkill().skillModList:Sum("BASE", cfg, "DamageGainAsCold"))

		build.configTab.input.conditionEmpowered = true
		build.configTab:BuildModList()
		runCallback("OnFrame")
		cfg = mainSkill().skillCfg
		assert.are.equals(15, mainSkill().skillModList:Sum("BASE", cfg, "PhysicalDamageGainAsFire"))
		assert.are.equals(16, mainSkill().skillModList:Sum("BASE", cfg, "DamageGainAsCold"))
	end)

	it("ramps Melting Flames with the seconds-ignited Config value, up to its cap", function()
		equipMace()
		setCustomMods("Enemies Ignited by you permanently take 1% increased Fire Damage for each second they have ever been Ignited by you, up to a maximum of 10%")
		assert.are.equals(0, build.calcsTab.mainEnv.enemyDB:Sum("INC", nil, "FireDamageTaken"))

		build.configTab.input.multiplierIgnitedByYouSeconds = 4
		build.configTab:BuildModList()
		runCallback("OnFrame")
		assert.are.equals(4, build.calcsTab.mainEnv.enemyDB:Sum("INC", nil, "FireDamageTaken"))

		build.configTab.input.multiplierIgnitedByYouSeconds = 30
		build.configTab:BuildModList()
		runCallback("OnFrame")
		assert.are.equals(10, build.calcsTab.mainEnv.enemyDB:Sum("INC", nil, "FireDamageTaken"))
	end)

	it("restricts Colossal Shield and Mighty Tower damage to Shield Skills", function()
		for _, line in ipairs({ "50% increased Damage with Shield Skills", "3% increased Damage with Shield Skills per 2% Chance to Block Attack Damage" }) do
			local modList, extra = modLib.parseMod(line)
			assert.is_nil(extra)
			assert.are.equals("SkillType", modList[1][1].type)
			assert.are.equals(SkillType.ShieldSkill, modList[1][1].skillType)
		end

		equipMace()
		setCustomMods("50% increased Damage with Shield Skills")
		assert.are.equals(0, mainSkill().skillModList:Sum("INC", mainSkill().skillCfg, "Damage"))
	end)

	it("converts fire to cold only for mace skills (Twisted Empyrean)", function()
		equipMace()
		setCustomMods("Convert 100% of Fire Damage with Mace Skills to Cold Damage")
		assert.are.equals(100, mainSkill().skillModList:Sum("BASE", mainSkill().weapon1Cfg, "FireDamageConvertToCold"))
		assert.are.equals(0, build.calcsTab.mainEnv.player.modDB:Sum("BASE", { flags = ModFlag.Attack }, "FireDamageConvertToCold"))
	end)

	it("scales Rage life loss prevention with Rage, up to its cap", function()
		local modList, extra = modLib.parseMod("Prevent 0.5% of Life Loss from Hits per Rage, up to a maximum of 50%, then lose that much Life over 4 seconds")
		assert.is_nil(extra)
		local modDB = new("ModDB"):ModDB()
		modDB:AddList(modList)
		modDB.multipliers["Rage"] = 30
		assert.are.equals(15, modDB:Sum("BASE", nil, "LifeLossPrevented"))
		modDB.multipliers["Rage"] = 200
		assert.are.equals(50, modDB:Sum("BASE", nil, "LifeLossPrevented"))
	end)

	it("parses melee near-miss wordings onto existing mods", function()
		local cases = {
			{ "30% less effects of Rage", "RageEffect", "MORE", -30 },
			{ "10% increased Mana Cost Efficiency of Skills used by Totems", "ManaCostEfficiency", "INC", 10 },
			{ "20% increased Freeze Buildup with Empowered Attacks", "EnemyFreezeBuildup", "INC", 20 },
			{ "25% increased Chance to Block if you've Blocked a Hit with a Blocking Skill Recently", "BlockChance", "INC", 25 },
			{ "Cold Damage from Hits also Contributes to Flammability and Ignite Magnitudes", "ColdCanIgnite", "FLAG", true },
			{ "No Movement Speed Penalty from Blocking Skills", "MovementSpeedPenalty", "MORE", -100 },
			{ "Parrying applies 10 Stacks of Critical Weakness", "ApplyCriticalWeakness", "FLAG", true },
		}
		for _, case in ipairs(cases) do
			local modList, extra = modLib.parseMod(case[1])
			assert.is_nil(extra, case[1])
			assert.are.equals(case[2], modList[1].name, case[1])
			assert.are.equals(case[3], modList[1].type, case[1])
			assert.are.equals(case[4], modList[1].value, case[1])
		end
		local modList = modLib.parseMod("Enemies Pinned by you cannot deal Critical Hits")
		assert.are.equals("NeverCrit", modList[1].value.mod.name)
		modList = modLib.parseMod("Intimidate Enemies on Block for 8 seconds")
		assert.are.equals("Condition:Intimidated", modList[1].value.mod.name)
	end)
end)
