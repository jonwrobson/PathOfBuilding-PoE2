-- Builds two Smith of Kitava + Sunder base characters with identical armour and
-- jewellery; only the weapons differ (one two-hand mace vs two one-hand maces).
-- Run from PathOfBuilding-PoE2/src:  luajit ../../ga/make_sunder_bases.lua OUTDIR
local outDir = arg[1] or "."
local scriptDir = (arg[0]:match("^(.*)[/\\]")) or "."
dofile(scriptDir .. "/bootstrap.lua")

local function item(raw)
	build.itemsTab:CreateDisplayItemFromRaw(raw)
	local it = build.itemsTab.displayItem
	if not it or not it.base then error("PoB could not parse item:\n" .. raw) end
	build.itemsTab:AddDisplayItem()
	return it
end

local function rare(name, base, mods)
	return "Rarity: RARE\n" .. name .. "\n" .. base .. "\nItem Level: 82\nQuality: 20\nImplicits: 0\n" .. table.concat(mods, "\n") .. "\n"
end

-- Same affix tiers on every mace: T1 % phys, T1 flat phys, T1 attack speed, T1 crit chance/damage
local function mace(name, base, flatMin, flatMax)
	return rare(name, base, {
		"175% increased Physical Damage",
		string.format("Adds %d to %d Physical Damage", flatMin, flatMax),
		"27% increased Attack Speed",
		"+4.7% to Critical Hit Chance",
		"+24% to Critical Damage Bonus",
	})
end

local armour = {
	rare("Doom Crown", "Paragon Greathelm", { "+100 to maximum Life", "+40% to Fire Resistance", "+40% to Cold Resistance", "+30 to Strength" }),
	rare("Doom Shell", "Utzaal Cuirass", { "+150 to maximum Life", "100% increased Armour", "+40% to Lightning Resistance", "+30 to Strength" }),
	rare("Doom Grip", "Vaal Mitts", { "+80 to maximum Life", "Adds 10 to 18 Physical Damage to Attacks", "+40% to Chaos Resistance", "+30 to Strength" }),
	rare("Doom Stride", "Vaal Greaves", { "+80 to maximum Life", "30% increased Movement Speed", "+40% to Fire Resistance", "+30 to Strength" }),
	rare("Doom Cord", "Plate Belt", { "+100 to maximum Life", "+40% to Cold Resistance", "+30 to Strength" }),
	rare("Doom Charm", "Amber Amulet", { "+80 to maximum Life", "+30 to Strength", "+2 to Level of all Melee Skills" }),
	rare("Doom Loop", "Iron Ring", { "+60 to maximum Life", "Adds 8 to 14 Physical Damage to Attacks", "+40% to Lightning Resistance" }),
	rare("Doom Band", "Iron Ring", { "+60 to maximum Life", "Adds 8 to 14 Physical Damage to Attacks", "+20% to all Elemental Resistances" }),
}

local function makeBase(weapons, file)
	newBuild()
	local spec = build.spec
	local a = spec.tree.ascendNameMap["Smith of Kitava"]
	spec:SelectClass(a.classId)
	spec:SelectAscendClass(a.ascendClassId)
	build.characterLevel = 90
	build.characterLevelAutoMode = false
	for _, raw in ipairs(armour) do item(raw) end
	for _, w in ipairs(weapons) do item(w) end
	-- the second ring / second one-hand weapon must go in the off slots
	local slots = build.itemsTab.slots
	local list = build.itemsTab.itemOrderList
	local byName = { }
	for _, id in ipairs(list) do byName[build.itemsTab.items[id].title or build.itemsTab.items[id].name] = id end
	if byName["Doom Band"] then slots["Ring 2"]:SetSelItemId(byName["Doom Band"]) end
	if byName["Left Hammer"] then
		slots["Weapon 1"]:SetSelItemId(byName["Right Hammer"])
		slots["Weapon 2"]:SetSelItemId(byName["Left Hammer"])
	end
	build.skillsTab:PasteSocketGroup("Sunder 20/0  1")
	build.mainSocketGroup = #build.skillsTab.socketGroupList
	build.buildFlag = true
	runCallback("OnFrame")
	local w1 = build.itemsTab.items[slots["Weapon 1"].selItemId]
	local w2 = build.itemsTab.items[slots["Weapon 2"].selItemId]
	print(string.format("%-14s weapon1=%s weapon2=%s  Sunder DPS (empty tree)=%.1f",
		file, w1 and w1.baseName or "-", w2 and w2.baseName or "-", build.calcsTab.mainOutput.CombinedDPS or 0))
	local f = assert(io.open(outDir .. "/" .. file, "wb"))
	f:write(build:SaveDB("code")); f:close()
end

makeBase({ mace("Doom Maul", "Ironwood Greathammer", 42, 72) }, "base_2h.xml")
makeBase({ mace("Right Hammer", "Fortified Hammer", 32, 55), mace("Left Hammer", "Fortified Hammer", 32, 55) }, "base_dual.xml")
