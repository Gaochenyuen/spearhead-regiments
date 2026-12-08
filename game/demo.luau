-- 窗口桥接演示视图（正式 UI/视图生成随 flow/UI 批次替换）。
local M = {}

function M.view()
	local cells = {}
	for i = 1, 16 * 10 do cells[i] = { flags = 0, elevation = 0 } end
	-- 森林带 / 水域 / 道路 / 海拔（偏移坐标 → 行优先索引）
	local function idx(col, row) return row * 16 + col + 1 end
	for _, c in { 5, 6, 7 } do cells[idx(c, 4)].flags = 2 end
	for _, c in { 9, 10 } do cells[idx(c, 6)].flags = 8 end
	for c = 2, 12 do cells[idx(c, 2)].flags = 16 end
	cells[idx(12, 7)].elevation = 2
	cells[idx(13, 7)].elevation = 3
	return {
		revision = 1, scene_revision = 1,
		map = { cols = 16, rows = 10, obstacles = {}, forests = { "4,4", "5,4", "6,4" },
			buildings = {}, water = { "8,6", "9,6" }, roads = {}, building_types = {}, elevations = { ["11,7"] = 2, ["12,7"] = 3 } },
		sides = {
			{ color = { 90, 162, 220 }, dark = { 58, 132, 206 }, name = "蓝方" },
			{ color = { 212, 103, 85 }, dark = { 206, 78, 62 }, name = "红方" },
		},
		units = {
			["2,2"] = { model = "Tank", side = 0, faction = 0, pos = "2,2", label = "1", hp = 2, max_hp = 2, actions_left = 2 },
			["12,3"] = { model = "InfantrySquad", side = 1, faction = 1, pos = "12,3", label = "1", hp = 2, max_hp = 2, foot = true, squad_weapon = "gpmg" },
			["7,8"] = { model = "AttackHeli", side = 0, faction = 0, pos = "7,8", label = "2", hp = 2, max_hp = 2, air = true, hover = 8.4 },
		},
		air_units = {},
		interaction = { viewer_side = 0, reachable = { "3,2", "4,2" }, selected = "2,2" },
		effects = {},
	}
end

function M.ui()
	return { root = {
		id = "hud", kind = "node",
		style = { width = "100%", height = "100%", position_type = "absolute" },
		children = {
			{ id = "topbar", kind = "node",
				style = { position_type = "absolute", left = 12, top = 12, padding = 10, background = { 12, 18, 24, 235 }, radius = 4, flex_direction = "column", gap = 6 },
				children = {
					{ kind = "text", text = { content = "LBO 窗口桥接演示", font_size = 16, color = { 217, 226, 234, 255 } } },
					{ kind = "text", text = { content = "点击地图/兵牌产生输入事件；Esc 或按钮退出", font_size = 12, color = { 139, 152, 165, 255 } } },
					{ id = "exit_btn", kind = "button", template = "toolbar_button",
						text = { content = "退出" }, action = { id = "exit", kind = "exit", payload = {} } },
				} },
		},
	} }
end

return M
