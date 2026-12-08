local state = require("state")
local view = require("view")
local M = {}
function M.run(args)
	local s = state.new_seeded(42)
	local v = view.of(s, "Player", nil, 1, 1)
	assert(v.map.cols == 27 and v.map.rows == 13, "map dims")
	local n = 0
	for _ in pairs(v.units) do n += 1 end
	assert(n > 0, "units present")
	assert(#v.sides == 2, "sides")
	return { ok = true, units = n, fog_terrain = #v.fog.terrain }
end
return M
