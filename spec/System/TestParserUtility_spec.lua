describe("TestParserUtility", function()
	before_each(function()
		newBuild()
	end)

	local function parse(line)
		local modList, extra = modLib.parseMod(line)
		assert.is_nil(extra, line)
		assert.is_truthy(modList, line)
		return modList
	end

	local function setMods(mods, input)
		build.configTab.input.customMods = mods
		for k, v in pairs(input or { }) do
			build.configTab.input[k] = v
		end
		build.configTab:BuildModList()
		runCallback("OnFrame")
		return build.calcsTab.calcsOutput
	end

	local function equipBodyArmour(raw)
		build.itemsTab:CreateDisplayItemFromRaw(raw)
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
	end

	describe("Energy Shield Recharge delay", function()
		it("parses the plural seconds wording", function()
			local modList = parse("-0.3 seconds to base Energy Shield Recharge delay")
			assert.are.equals("EnergyShieldRechargeFaster", modList[1].name)
			assert.are.equals("BASE", modList[1].type)
			assert.are.near(-0.3, modList[1].value, 1e-9)
		end)

		it("shortens the recharge delay", function()
			local base = setMods("+100 to maximum Energy Shield")
			local output = setMods("+100 to maximum Energy Shield\n-0.3 seconds to base Energy Shield Recharge delay")
			assert.are.near(base.EnergyShieldRechargeDelay - 0.3, output.EnergyShieldRechargeDelay, 1e-9)
		end)
	end)

	describe("Runic Ward per Body Armour defences", function()
		local bodyArmour = [[
			Rarity: Normal
			Chain Mail
			Quality: 0
			Armour: 25
			Evasion Rating: 16
		]]

		it("parses into PerStat tags on the Body Armour outputs", function()
			local modList = parse("+1 to maximum Runic Ward per 5 Armour and Evasion on Equipped Body Armour")
			assert.are.equals("Ward", modList[1].name)
			assert.are.same({ "ArmourOnBody Armour", "EvasionOnBody Armour" }, modList[1][1].statList)
			modList = parse("+2 to maximum Runic Ward per 5 Energy Shield on Equipped Body Armour")
			assert.are.equals("EnergyShieldOnBody Armour", modList[1][1].stat)
		end)

		it("scales with the Armour and Evasion on the equipped Body Armour only", function()
			equipBodyArmour(bodyArmour)
			local base = setMods("+1000 to Armour")
			local output = setMods("+1000 to Armour\n+1 to maximum Runic Ward per 5 Armour and Evasion on Equipped Body Armour")
			local perFive = math.floor((base["ArmourOnBody Armour"] + base["EvasionOnBody Armour"]) / 5)
			assert.is_true(perFive > 0)
			assert.are.equals(base.Ward + perFive, output.Ward)
		end)
	end)

	describe("Flask, regeneration and movement penalty lines", function()
		it("parses instant Life flask recovery", function()
			local modList = parse("Life Recovery from Flasks is instant")
			assert.are.equals("LifeFlaskInstantRecovery", modList[1].name)
			assert.are.equals(100, modList[1].value)
		end)

		it("removes gradual Life flask recovery when Life Recovery from Flasks is instant", function()
			build.itemsTab:CreateDisplayItemFromRaw([[
				Test Flask
				Ultimate Life Flask
				Life Flask Effects are not removed when Unreserved Life is Filled
			]])
			build.itemsTab:AddDisplayItem()
			build.itemsTab.slots["Flask 1"].active = true
			local base = setMods("")
			assert.is_true(base.LifeRecovery > 0)
			local output = setMods("Life Recovery from Flasks is instant")
			assert.are.equals(0, output.LifeRecovery)
		end)

		it("stops Energy Shield regeneration recovering Energy Shield", function()
			local modList = parse("You cannot Recover Energy Shield from Regeneration")
			assert.are.equals("UnaffectedByEnergyShieldRegen", modList[1].name)
			local base = setMods("+100 to maximum Energy Shield\nRegenerate 10 Energy Shield per second")
			assert.is_true(base.EnergyShieldRegenRecovery > 0)
			local output = setMods("+100 to maximum Energy Shield\nRegenerate 10 Energy Shield per second\nYou cannot Recover Energy Shield from Regeneration")
			assert.are.equals(0, output.EnergyShieldRegenRecovery)
		end)

		it("removes the movement speed penalty of Blocking Skills", function()
			local modList = parse("No Movement Speed Penalty from Blocking Skills")
			assert.are.equals("MovementSpeedPenalty", modList[1].name)
			assert.are.equals("MORE", modList[1].type)
			assert.are.equals(-100, modList[1].value)
			assert.are.equals(SkillType.ActiveBlock, modList[1][1].skillType)
		end)
	end)

	describe("Damage over Time and Energy Shield bypass", function()
		local esMods = "+1000 to maximum Energy Shield\nRegenerate 50 Energy Shield per second\n"
		local dotConfig = { enemyDamageType = "DamageOverTime", enemyFireDamage = 100 }

		it("parses both wordings", function()
			assert.are.equals("DamageOverTimeBypassesEnergyShield", parse("Damage over Time bypasses your Energy Shield")[1].name)
			assert.are.equals("DamageOverTimeCannotBypassEnergyShield", parse("Damage over Time cannot bypass your Energy Shield")[1].name)
		end)

		it("sends damage over time to Life when it bypasses Energy Shield", function()
			local base = setMods(esMods, dotConfig)
			assert.are.equals(0, base.FireDotEnergyShieldBypass)
			local output = setMods(esMods .. "Damage over Time bypasses your Energy Shield", dotConfig)
			assert.are.equals(100, output.FireDotEnergyShieldBypass)
			assert.are.equals(100, output.FireEnergyShieldBypass)
			-- the hit bypass is unchanged outside the Damage over Time enemy damage type
			output = setMods(esMods .. "Damage over Time bypasses your Energy Shield", { enemyDamageType = "Average" })
			assert.are.equals(100, output.FireDotEnergyShieldBypass)
			assert.are.equals(0, output.FireEnergyShieldBypass)
		end)

		it("overrides Chaos Energy Shield bypass for damage over time when it cannot bypass", function()
			local output = setMods(esMods .. "Damage over Time cannot bypass your Energy Shield", dotConfig)
			assert.are.equals(0, output.ChaosDotEnergyShieldBypass)
		end)
	end)

	describe("Deflection", function()
		it("parses Prevent +X% of Damage from Deflected Critical Hits", function()
			local modList = parse("Prevent +15% of Damage from Deflected Critical Hits")
			assert.are.equals("DeflectEffectVsCrits", modList[1].name)
			assert.are.equals(15, modList[1].value)
		end)

		it("weights deflected Critical Hit prevention by enemy crit chance", function()
			local base = setMods("+1000 to Deflection Rating", { enemyCritChance = 40 })
			local output = setMods("+1000 to Deflection Rating\nPrevent +15% of Damage from Deflected Critical Hits", { enemyCritChance = 40 })
			assert.are.near(base.DeflectEffect + 15 * output.EnemyCritChance / 100, output.DeflectEffect, 1e-9)
			output = setMods("+1000 to Deflection Rating\nPrevent +15% of Damage from Deflected Critical Hits", { enemyCritChance = 0 })
			assert.are.near(base.DeflectEffect, output.DeflectEffect, 1e-9)
		end)

		it("grants Deflection Rating per 50 missing Energy Shield from the current Energy Shield percentage", function()
			local mods = "+1000 to maximum Energy Shield\n+100 to Deflection Rating per 50 missing Energy Shield"
			local base = setMods("+1000 to maximum Energy Shield")
			-- no Configuration: full Energy Shield, so nothing is missing
			local output = setMods(mods)
			assert.are.equals(base.DeflectionRating, output.DeflectionRating)
			output = setMods(mods, { multiplierCurrentEnergyShield = 50 })
			local missing = output.MissingEnergyShield
			assert.are.equals(math.floor(output.EnergyShield * 0.5), missing)
			assert.are.near(base.DeflectionRating + 100 * math.floor(missing / 50), output.DeflectionRating, 1e-6)
		end)
	end)

	describe("Energy Shield bypass while below half", function()
		local line = "20% of Damage taken from Hits bypasses Energy Shield if Energy Shield is below half"

		it("parses into bypass for every damage type", function()
			local modList = parse(line)
			assert.are.equals(5, #modList)
			assert.are.equals("PhysicalEnergyShieldBypass", modList[1].name)
		end)

		it("applies only when the configured current Energy Shield is below half", function()
			local mods = "+100 to maximum Energy Shield\n" .. line
			assert.are.equals(0, setMods(mods).PhysicalEnergyShieldBypass)
			assert.are.equals(0, setMods(mods, { multiplierCurrentEnergyShield = 50 }).PhysicalEnergyShieldBypass)
			assert.are.equals(20, setMods(mods, { multiplierCurrentEnergyShield = 49 }).PhysicalEnergyShieldBypass)
			assert.are.equals(20, setMods(mods, { multiplierCurrentEnergyShield = 49 }).LightningEnergyShieldBypass)
		end)
	end)

	describe("Archon Buff and collected Infusion conditions", function()
		it("parses while affected by an Archon Buff", function()
			local modList = parse("20% faster start of Energy Shield Recharge while affected by an Archon Buff")
			assert.are.equals("EnergyShieldRechargeFaster", modList[1].name)
			assert.are.equals("AffectedByArchonBuff", modList[1][1].var)
			modList = parse("Immune to Bleeding while affected by an Archon Buff")
			assert.are.equals("BleedImmune", modList[1].name)
			assert.are.equals("AffectedByArchonBuff", modList[1][1].var)
		end)

		it("applies the Archon Buff condition from the Configuration tab", function()
			local mods = "+100 to maximum Energy Shield\n50% faster start of Energy Shield Recharge while affected by an Archon Buff"
			local base = setMods(mods)
			local output = setMods(mods, { conditionAffectedByArchonBuff = true })
			assert.are.near(base.EnergyShieldRechargeDelay / 1.5, output.EnergyShieldRechargeDelay, 1e-9)
		end)

		it("parses collected Infusion conditions per element", function()
			for _, element in ipairs({ "Fire", "Cold", "Lightning" }) do
				local modList = parse("59% increased " .. element .. " Damage if you've collected a " .. element .. " Infusion in the past 8 seconds")
				assert.are.equals(element .. "Damage", modList[1].name)
				assert.are.equals("Collected" .. element .. "InfusionPast8Sec", modList[1][1].var)
			end
		end)

		it("applies the collected Fire Infusion condition from the Configuration tab", function()
			local mods = "59% increased Fire Damage if you've collected a Fire Infusion in the past 8 seconds"
			setMods(mods)
			local modDB = build.calcsTab.mainEnv.player.modDB
			assert.are.equals(0, modDB:Sum("INC", { flags = 0, keywordFlags = 0 }, "FireDamage"))
			setMods(mods, { conditionCollectedFireInfusionPast8Sec = true })
			modDB = build.calcsTab.mainEnv.player.modDB
			assert.are.equals(59, modDB:Sum("INC", { flags = 0, keywordFlags = 0 }, "FireDamage"))
		end)
	end)
end)
