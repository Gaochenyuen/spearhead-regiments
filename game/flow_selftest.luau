local flow = require("flow")
local state = require("state")
local M = {}
function M.run(args)
	local s = state.new_seeded(42)
	local ui = flow.new_ui()
	local inter = flow.new_inter()
	flow.select(s, ui, inter, "0,0", false)
	assert(inter.selected == "0,0", "select")
	local v = flow.get_view(s, ui, inter, 1)
	assert(v.units ~= nil, "view")
	local u = flow.get_ui(s, ui, inter)
	assert(u.root ~= nil, "ui")
	flow.key(s, ui, inter, "Escape")
	assert(inter.selected == nil, "escape")
	return { ok = true }
end
return M
