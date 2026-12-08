-- 交互/流程层：窗口模式的输入→命令映射、AI 播放编排、视图/UI 产出。
-- 规则判定全部经 rules 模块（与 headless 同一套），本层只做交互状态与节奏。
local core = require("rules.core")
local catalog = require("content.catalog")
local vision = require("rules.vision")
local movement = require("rules.movement")
local combat = require("rules.combat")
local deployment = require("rules.deployment")
local turn = require("rules.turn")
local support = require("rules.support")
local view = require("view")
local hud = require("ui.hud")

local flow = {}

local function set(t)
	local out = {}
	for _, h in ipairs(t or {}) do out[h] = true end
	return out
end

local function hexarr(s)
	local out = {}
	for h in pairs(s) do table.insert(out, h) end
	table.sort(out, require("content.maps").hex_key_lt)
	return out
end

-- 交互状态 ------------------------------------------------------------------
function flow.new_inter()
	return {
		selected = nil, selected_air = false,
		mode = "normal", -- normal|attack|artillery|support|supply|ranger
		reachable = {}, attackable = {}, path_preview = {},
		hover = nil, support_kind = nil,
	}
end

function flow.new_ui()
	return hud.default_ui_state()
end

local function caps_of(u)
	local k = core.kind_of(u)
	return {
		air = catalog.is_air(k), vehicle = catalog.is_vehicle(k),
		foot = catalog.is_foot(k), side = core.side_of(u.team),
	}
end

function flow.refresh_selection(s, inter)
	inter.reachable = {}
	inter.attackable = {}
	inter.path_preview = {}
	if inter.selected == nil then return end
	local u = if inter.selected_air then s.air_units[inter.selected] else s.units[inter.selected]
	if u == nil or u.team ~= s.phase then
		inter.selected = nil
		return
	end
	if u.actions_left > 0 then
		local occ = { ground = {}, air = {} }
		for h, x in pairs(s.units) do occ.ground[h] = core.side_of(x.team) end
		for h, x in pairs(s.air_units) do occ.air[h] = core.side_of(x.team) end
		local r = ops.path.reachable({
			grid = require("rules.geometry").grid_of(s),
			from = inter.selected, budget = u.actions_left,
			caps = caps_of(u), occupancy = occ,
		})
		inter.reachable = set(r.hexes)
	end
	-- 可攻击目标：射程内可见敌军
	local k = core.kind_of(u)
	local er = combat.eff_range(s, u)
	for h, t in pairs(s.units) do
		if t.team ~= u.team and ops.hex.distance(0, 0, 0, 0) >= 0 then
			local q1, r1 = inter.selected:match("^(-?%d+),(-?%d+)$")
			local q2, r2 = h:match("^(-?%d+),(-?%d+)$")
			if ops.hex.distance(tonumber(q1), tonumber(r1), tonumber(q2), tonumber(r2)) <= er
				and vision.is_unit_visible(s, u.team, h) then
				inter.attackable[h] = true
			end
		end
	end
	for h, t in pairs(s.air_units) do
		if t.team ~= u.team then
			local q1, r1 = inter.selected:match("^(-?%d+),(-?%d+)$")
			local q2, r2 = h:match("^(-?%d+),(-?%d+)$")
			if ops.hex.distance(tonumber(q1), tonumber(r1), tonumber(q2), tonumber(r2)) <= er
				and vision.is_unit_visible(s, u.team, h) then
				inter.attackable[h] = true
			end
		end
	end
end

-- 命令执行（统一错误→toast） ------------------------------------------------
local function exec(s, ui, inter, f, ...)
	local ok, r, e = pcall(f, ...)
	if not ok then
		table.insert(ui.toasts, { text = tostring(r), kind = "error" })
		return nil
	end
	if r == nil and e ~= nil then
		table.insert(ui.toasts, { text = e, kind = "error" })
		return nil
	end
	return r
end

function flow.select(s, ui, inter, h, air)
	local u = if air then s.air_units[h] else s.units[h]
	if u == nil then
		inter.selected = nil
		return
	end
	inter.selected = h
	inter.selected_air = air or false
	inter.mode = "normal"
	flow.refresh_selection(s, inter)
end

function flow.click(s, ui, inter, h)
	if h == nil then
		inter.selected = nil
		return
	end
	if s.deploying then
		local kind = ui.deploy_kind or "InfantrySquad"
		exec(s, ui, inter, deployment.deploy_unit, s, s.phase, catalog.parse_kind(kind), h)
		return
	end
	if s.sustain_deploying then
		local kind = ui.deploy_kind or "InfantrySquad"
		exec(s, ui, inter, deployment.reinforce_unit, s, s.phase, catalog.parse_kind(kind), h)
		return
	end
	local mine = s.units[h] or s.air_units[h]
	if mine ~= nil and mine.team == s.phase then
		flow.select(s, ui, inter, h, s.air_units[h] ~= nil and s.units[h] == nil)
		return
	end
	if inter.selected == nil then return end
	local u = if inter.selected_air then s.air_units[inter.selected] else s.units[inter.selected]
	if u == nil then return end
	if inter.mode == "attack" or (inter.attackable[h] and inter.mode == "normal") then
		local target_air = s.units[h] == nil or (s.air_units[h] ~= nil and s.air_units[h].team ~= u.team and s.units[h].team == u.team)
		exec(s, ui, inter, combat.attack, s, inter.selected, h)
		flow.refresh_selection(s, inter)
		return
	end
	if inter.reachable[h] and (mine == nil) then
		local occ = { ground = {}, air = {} }
		for hh, x in pairs(s.units) do occ.ground[hh] = core.side_of(x.team) end
		for hh, x in pairs(s.air_units) do occ.air[hh] = core.side_of(x.team) end
		local path = ops.path.plan_move({
			grid = require("rules.geometry").grid_of(s),
			from = inter.selected, target = h, budget = u.actions_left,
			caps = caps_of(u), occupancy = occ,
		})
		exec(s, ui, inter, movement.move_unit, s, inter.selected, path, inter.selected_air)
		inter.selected = nil
		flow.refresh_selection(s, inter)
		return
	end
end

function flow.key(s, ui, inter, code)
	if code == "Escape" then
		if inter.mode ~= "normal" then
			inter.mode = "normal"
		else
			inter.selected = nil
		end
		flow.refresh_selection(s, inter)
		return
	end
	if code == "Return" or code == "Enter" then
		if s.deploying then
			exec(s, ui, inter, deployment.finish_deploy, s)
		elseif s.phase == "Player" then
			exec(s, ui, inter, turn.begin_turn, s, "Ai")
			flow.start_ai(s, ui, inter)
		end
		return
	end
	if inter.selected == nil then return end
	local h = inter.selected
	if code == "KeyM" then
		exec(s, ui, inter, combat.toggle_missile_mode_for, s, h, inter.selected_air)
	elseif code == "KeyN" then
		exec(s, ui, inter, combat.toggle_aa_mode, s, h)
	elseif code == "KeyC" then
		exec(s, ui, inter, movement.toggle_rooftop, s, h)
	elseif code == "KeyB" then
		exec(s, ui, inter, movement.board, s, h, inter.hover)
	elseif code == "KeyT" then
		inter.mode = if inter.mode == "artillery" then "normal" else "artillery"
	elseif code == "KeyS" then
		inter.mode = if inter.mode == "supply" then "normal" else "supply"
	elseif code == "KeyG" then
		ui.support_open = not ui.support_open
	elseif code == "KeyF2" then
		ui.log_open = not ui.log_open
	elseif code == "Tab" then
		local units = core.units_of(s, s.phase)
		if #units > 0 then
			local idx = 1
			for i, u in ipairs(units) do
				if u.pos == inter.selected then
					idx = i % #units + 1
					break
				end
			end
			flow.select(s, ui, inter, units[idx].pos, catalog.is_air(core.kind_of(units[idx])))
		end
	end
	flow.refresh_selection(s, inter)
end

-- AI 回合与播放编排 ----------------------------------------------------------
function flow.ai_module()
	local choice = host.ai_choice or "v2"
	if choice == "legacy" then
		local ok, m = pcall(require, "ai.legacy")
		if ok then return m end
	end
	return require("ai.v2.init")
end

function flow.start_ai(s, ui, inter)
	if s.phase ~= "Ai" or s.winner ~= nil then return end
	local ai = flow.ai_module()
	local logs = ai.take_turn(s, "Ai")
	ui.ai_logs = logs
	-- 播放队列：ui_events 错峰进入视图特效
	ui.playback = { queue = s.ui_events, timer = 0, pending = {} }
	s.ui_events = {}
end

function flow.tick(s, ui, inter, dt)
	local changed = false
	if ui.playback ~= nil then
		local pb = ui.playback
		pb.timer += dt
		while pb.timer >= 0.22 and #pb.queue > 0 do
			pb.timer -= 0.22
			table.insert(pb.pending, table.remove(pb.queue, 1))
			changed = true
		end
		if #pb.queue == 0 and #pb.pending == 0 then
			ui.playback = nil
			-- AI 回合结束 → 交还玩家
			if s.phase == "Ai" and s.winner == nil then
				turn.begin_turn(s, "Player")
				changed = true
			end
		end
	end
	return changed
end

-- 视图产出 ------------------------------------------------------------------
local function map_killed(list)
	local out = {}
	for _, ku in ipairs(list or {}) do
		local k = catalog.parse_kind(ku.kind)
		table.insert(out, {
			hex = ku.hex, model = catalog.behavior_base(k), side = core.side_of(ku.team),
			air = catalog.is_air(k), foot = catalog.is_foot(k), label = ku.label,
		})
	end
	return out
end

local function map_effects(events)
	local out = {}
	for _, ev in ipairs(events or {}) do
		if ev.Fire ~= nil then
			local f = ev.Fire
			table.insert(out, {
				kind = "Fire", from = f.from, to = f.target,
				side = core.side_of(f.team), label = f.label,
				area = f.area, smoke_shell = f.smoke_shell,
				missile = f.missile_mode, aa = f.aa_mode,
				blast = f.blast, killed = f.killed,
				killed_units = map_killed(f.killed_units),
			})
		elseif ev.Move ~= nil then
			local m = ev.Move
			table.insert(out, { kind = "Move", label = m.label, side = core.side_of(m.team), path = m.path, air = m.air })
		elseif ev.Strike ~= nil then
			local t = ev.Strike
			local style = ({ Artillery = "barrage", ArtillerySmoke = "smoke", GunRun = "strafe", GuidedBomb = "bomb" })[t.kind] or "barrage"
			table.insert(out, {
				kind = "Strike", hex = t.center or t.target, style = style,
				side = core.side_of(t.team), blast = t.blast, targets = t.targets,
				killed_units = map_killed(t.killed_units), aa_shots = t.aa_shots, aircraft_lost = t.aircraft_lost,
			})
		end
	end
	return out
end

function flow.get_view(s, ui, inter, revision)
	local iv = {
		viewer_side = core.side_of(s.phase),
		selected = inter.selected,
		reachable = hexarr(inter.reachable),
		attackable = hexarr(inter.attackable),
		path_preview = inter.path_preview,
		hover = inter.hover,
		deploy_cells = if s.deploying then deployment.deploy_cells(s, s.phase) else {},
	}
	local v = view.of(s, "Player", iv, revision, revision)
	local pending = {}
	if ui.playback ~= nil then
		pending = ui.playback.pending
		ui.playback.pending = {}
	end
	v.effects = map_effects(pending)
	return v
end

function flow.get_ui(s, ui, inter)
	ui.selected = if inter.selected ~= nil then {
		team = (if inter.selected_air then s.air_units[inter.selected] else s.units[inter.selected]).team,
		label = (if inter.selected_air then s.air_units[inter.selected] else s.units[inter.selected]).label,
		air = inter.selected_air,
	} else nil
	ui.mode = inter.mode
	ui.deploying = s.deploying
	ui.recruiting = s.sustain_deploying
	return hud.build(s, ui)
end

return flow