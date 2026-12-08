local maps = require("content.maps")
local M = {}
function M.run(args)
	if args and args.dump then return maps.dump() end
	local names = maps.list()
	assert(#names >= 8, "maps missing")
	local m = maps.load(names[1])
	local gm = maps.to_game_map(m)
	assert(gm.cols > 0 and gm.rows > 0, "map dims")
	return { ok = true, maps = #names }
end
return M
