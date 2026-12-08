-- HUD 组合自测钩子：eval {module="ui.test_hud", dump=true} 导出整树 + 视图。
-- run(args) 用 state.new_seeded(42) + 示例 ui_state 生成树并断言关键节点 id。
local state = require("state")
local view = require("view")
local hud = require("ui.hud")

local M = {}

local function collect_ids(node: any, out: { [string]: boolean })
	if node.id then out[node.id] = true end
	for _, c in ipairs(node.children or {}) do collect_ids(c, out) end
end

local function require_ids(ids: { [string]: boolean }, names: { string })
	for _, name in ipairs(names) do
		assert(ids[name], "缺少节点 id: " .. name)
	end
end

function M.run(args: any)
	local s = state.new_seeded(args.seed or 42)

	-- 未选中（对照 old_seed42.png 默认布局）。
	local us = hud.default_ui_state()
	us.fps = "30 FPS"
	local tree = hud.build(s, us)
	local ids = {}
	collect_ids(tree.root, ids)
	require_ids(ids, {
		"hud_root", "topbar", "hud_title", "chip_turn", "chip_phase", "chip_map",
		"chip_support", "text_ai", "top_menu", "top_save", "top_load", "top_log",
		"top_help", "top_end_turn", "unit_panel", "minimap_panel", "minimap",
		"minimap_caption", "unit_list", "log_panel", "log_body", "action_bar",
		"bottom_support", "toast_root", "bottom_hint",
	})
	-- 默认非部署 → 无招募按钮、有支援按钮。
	assert(ids["bottom_support"], "support button")
	assert(not ids["bottom_recruit"], "no recruit button in normal play")

	-- 选中单位变体：单位面板 + 操作按钮 + 搭载/日志/toasts。
	local own = require("rules.core").units_of(s, "Player")
	local us2 = hud.default_ui_state()
	us2.selected = { team = "Player", label = own[1].label, air = false }
	us2.log_open = true
	us2.logs = {
		{ turn = 1, text = "蓝方 坦克 A 攻击 红方 步兵班 3，命中", kind = "combat" },
		{ turn = 1, text = "占领关键据点", kind = "good" },
	}
	us2.toasts = { { text = "支援已就绪", kind = "warn" } }
	local tree2 = hud.build(s, us2)
	local ids2 = {}
	collect_ids(tree2.root, ids2)
	require_ids(ids2, { "unit_panel", "act_focus", "log_body", "unit_row_" .. own[1].label })

	if args.dump then
		return {
			view = view.of(s, "Player", nil, 1, 1),
			ui = tree,
			ui_selected = tree2,
		}
	end
	return {
		ok = true,
		nodes = (function() local n = 0 for _ in pairs(ids) do n += 1 end return n end)(),
		selected = own[1].label,
	}
end

return M