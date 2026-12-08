local catalog = require("content.catalog")
local M = {}
function M.run(args)
	if args and args.dump then
		return catalog.dump()
	end
	local ids = catalog.all_ids()
	assert(#ids > 20, "catalog too small")
	local tank = catalog.kind("Tank")
	assert(catalog.max_hp(tank) == 2, "tank hp")
	assert(catalog.is_vehicle(tank), "tank vehicle")
	local inf = catalog.from_variant_name("InfantrySquad")
	assert(inf.loadout.m == "Rocket" and inf.loadout.n == "UnderbarrelGrenade", "legacy squad")
	assert(catalog.is_foot(inf) and catalog.is_infantry(inf), "inf foot")
	local heli = catalog.kind("AttackHeli")
	assert(catalog.is_air(heli), "heli air")
	assert(catalog.behavior_base(catalog.kind("HumveeHmg")) ~= nil, "behavior")
	return { ok = true, kinds = #ids, tank_hp = catalog.max_hp(tank) }
end
return M
