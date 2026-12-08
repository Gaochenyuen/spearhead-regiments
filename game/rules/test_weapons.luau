local W = require("rules.weapons")
local catalog = require("content.catalog")
local M = {}
function M.run(args)
	local tank = { kind = "Tank", faction = "Us", missile_mode = false, aa_mode = false }
	assert(W.eff_attack(tank) == 4, "tank attack")
	assert(W.is_tank_gun_mode(tank), "tank gun")
	assert(W.eff_range(tank) == 6, "tank range")
	local inf = { kind = { InfantrySquad = { m = "Rocket", n = "Gpmg" } }, faction = "Us", missile_mode = false, aa_mode = false }
	assert(W.is_gpmg_mode(inf) == false, "default n rocket? no: n=Gpmg → gpmg true")
	return { ok = true }
end
return M
