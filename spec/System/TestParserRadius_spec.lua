describe("TestParserRadius", function()
	before_each(function()
		newBuild()
	end)

	local function socketJewel(nodeId, raw)
		local item = new("Item"):Item(raw)
		build.itemsTab:AddItem(item, true)
		build.spec.jewels[nodeId] = item.id
		if build.itemsTab.sockets[nodeId] then
			build.itemsTab.sockets[nodeId]:SetSelItemId(item.id)
		end
		build.buildFlag = true
		return item
	end

	local function nodeHasIncMod(node, name)
		for _, mod in ipairs(node.modList) do
			if mod.name == name and mod.type == "INC" and mod.flags == 0 and mod.keywordFlags == 0 and not mod[1] then
				return mod.value
			end
		end
	end

	-- Find a jewel socket with a small, non-attribute passive in its Small radius that grants plain "#% increased <modName>"
	local function findSocketAndSmallNode(modName)
		local sockets = { }
		for nodeId, node in pairs(build.spec.nodes) do
			if node.isJewelSocket and node.name == "Jewel Socket" and node.nodesInRadius then
				table.insert(sockets, node)
			end
		end
		table.sort(sockets, function(a, b) return a.id < b.id end)
		for _, socket in ipairs(sockets) do
			local inRadius = { }
			for nodeId in pairs(socket.nodesInRadius[1]) do
				table.insert(inRadius, build.spec.nodes[nodeId])
			end
			table.sort(inRadius, function(a, b) return a.id < b.id end)
			for _, node in ipairs(inRadius) do
				if node.type == "Normal" and not node.isAttribute and not node.ascendancyName and node.path and nodeHasIncMod(node, modName) then
					return socket, node, nodeHasIncMod(node, modName)
				end
			end
		end
	end

	local function sumNodeMods(node, name)
		local total = 0
		for _, mod in ipairs(node.finalModList) do
			if mod.name == name and mod.type == "INC" then
				total = total + mod.value
			end
		end
		return total
	end

	it("parses the Time-Lost elemental transform lines as jewel functions", function()
		for _, line in ipairs({
			"Cold and Fire Damage in Radius are transformed to apply to Lightning Damage",
			"Increases and Reductions to Cold and Lightning Damage in Radius are transformed to apply to Fire Damage",
			"Increases and Reductions to  Fire and Lightning Damage in Radius are transformed to apply to Cold Damage",
		}) do
			local modList, extra = modLib.parseMod(line)
			assert.is_nil(extra)
			assert.are.equals("JewelFunc", modList[1].name)
			assert.are.equals("Other", modList[1].value.type)
			assert.is_true(modList[1].value.nodeDependent)
		end
	end)

	it("Time-Lost Emerald transforms Cold Damage on passives in radius to Lightning Damage", function()
		local socket, smallNode, value = findSocketAndSmallNode("ColdDamage")
		assert.is_not_nil(smallNode)
		build.spec:AllocNode(socket)
		build.spec:AllocNode(smallNode)
		build.spec:BuildAllDependsAndPaths()
		build.buildFlag = true
		runCallback("OnFrame")
		local coldBefore = build.calcsTab.mainEnv.modDB:Sum("INC", nil, "ColdDamage")
		local lightningBefore = build.calcsTab.mainEnv.modDB:Sum("INC", nil, "LightningDamage")
		assert.is_true(coldBefore >= value)

		socketJewel(socket.id, [[
Rarity: MAGIC
Test Emerald
Time-Lost Emerald
--------
Radius: Small
--------
Item Level: 80
--------
Increases and Reductions to
 Cold and Fire Damage in Radius are transformed to apply to Lightning Damage
]])
		runCallback("OnFrame")

		assert.are.equals(0, sumNodeMods(smallNode, "ColdDamage"))
		assert.are.equals(value, sumNodeMods(smallNode, "LightningDamage"))
		-- every allocated Cold Damage passive in radius (including path nodes) is transformed
		local coldAfter = build.calcsTab.mainEnv.modDB:Sum("INC", nil, "ColdDamage")
		local lightningAfter = build.calcsTab.mainEnv.modDB:Sum("INC", nil, "LightningDamage")
		assert.is_true(coldAfter <= coldBefore - value)
		assert.is_true(lightningAfter >= lightningBefore + value)
		assert.are.equals(coldBefore + lightningBefore, coldAfter + lightningAfter)
	end)

	it("Time-Lost reduced Effect of Small Passive Skills in Radius scales small passives down", function()
		local modList, extra = modLib.parseMod("25% reduced Effect of Small Passive Skills in Radius")
		assert.is_nil(extra)
		assert.are.equals("JewelFunc", modList[1].name)

		local socket, smallNode, value = findSocketAndSmallNode("ColdDamage")
		assert.is_not_nil(smallNode)
		build.spec:AllocNode(socket)
		build.spec:AllocNode(smallNode)
		build.spec:BuildAllDependsAndPaths()
		socketJewel(socket.id, [[
Rarity: MAGIC
Test Emerald
Time-Lost Emerald
--------
Radius: Small
--------
Item Level: 80
--------
25% reduced Effect of Small Passive Skills in Radius
]])
		runCallback("OnFrame")

		-- scaled passive values are floored, as with other passive effect scaling
		assert.are.equals(math.floor(value * 0.75), sumNodeMods(smallNode, "ColdDamage"))
	end)

	it("parses +N to Limit for <element> Skills", function()
		for line, skillType in pairs({
			["+1 to Limit for Fire Skills"] = SkillType.Fire,
			["+1 to Limit for Cold Skills"] = SkillType.Cold,
			["+2 to Limit for Lightning Skills"] = SkillType.Lightning,
		}) do
			local modList, extra = modLib.parseMod(line)
			assert.is_nil(extra)
			assert.are.equals("AdditionalCooldownUses", modList[1].name)
			assert.are.equals("SkillType", modList[1][1].type)
			assert.are.equals(skillType, modList[1][1].skillType)
		end
		local modList = modLib.parseMod("+2 to Limit for Lightning Skills")
		assert.are.equals(2, modList[1].value)
	end)

	it("+1 to Limit for Fire Skills applies only to Fire skills", function()
		build.configTab.input.customMods = "+1 to Limit for Fire Skills"
		build.configTab:BuildModList()
		build.skillsTab:PasteSocketGroup("Fireball 20/0  1\n")
		build.skillsTab:PasteSocketGroup("Spark 20/0  1\n")
		runCallback("OnFrame")

		local fireball, spark
		for _, activeSkill in ipairs(build.calcsTab.mainEnv.player.activeSkillList) do
			if activeSkill.activeEffect.grantedEffect.name == "Fireball" then
				fireball = activeSkill
			elseif activeSkill.activeEffect.grantedEffect.name == "Spark" then
				spark = activeSkill
			end
		end
		assert.are.equals(1, fireball.skillModList:Sum("BASE", fireball.skillCfg, "AdditionalCooldownUses"))
		assert.are.equals(0, spark.skillModList:Sum("BASE", spark.skillCfg, "AdditionalCooldownUses"))
	end)

	it("grants Runic Ward per Armour and Evasion on Equipped Body Armour", function()
		build.configTab.input.customMods = "+1 to maximum Runic Ward per 5 Armour and Evasion on Equipped Body Armour"
		build.configTab:BuildModList()
		build.itemsTab:CreateDisplayItemFromRaw([[
Test Body
Chain Mail
Quality: 0
Armour: 100
Evasion: 50
]])
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
		local output = build.calcsTab.mainOutput
		local armourAndEvasion = (output["ArmourOnBody Armour"] or 0) + (output["EvasionOnBody Armour"] or 0)
		assert.is_true(armourAndEvasion > 0)
		assert.are.equals(math.floor(armourAndEvasion / 5), output.Ward)
	end)

	it("grants Runic Ward per Energy Shield on Equipped Body Armour", function()
		build.configTab.input.customMods = "+2 to maximum Runic Ward per 5 Energy Shield on Equipped Body Armour"
		build.configTab:BuildModList()
		build.itemsTab:CreateDisplayItemFromRaw([[
Test Robe
Tattered Robe
Quality: 0
Energy Shield: 50
]])
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
		local output = build.calcsTab.mainOutput
		assert.is_true((output["EnergyShieldOnBody Armour"] or 0) > 0)
		assert.are.equals(math.floor(output["EnergyShieldOnBody Armour"] / 5) * 2, output.Ward)
	end)
end)
