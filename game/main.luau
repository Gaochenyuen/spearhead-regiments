--!strict
-- LBO 游戏入口：命令分发（与旧版 rule_methods 操作同名）。
-- 约定：main.luau 返回 game 表；宿主沙箱下全局表只读。
local state = require("state")
local maps = require("content.maps")

local game = {}
local current: any = nil

local function create_custom(args: any): any
	local custom = args.custom
	if type(custom) == "string" then
		custom = maps.load(custom)
	end
	current = state.new_custom_deploy(args.seed, custom, args.difficulty)
	return state.to_snapshot(current)
end

-- create 操作：结果即新状态快照（旧 GameState 透明序列化）
local function create_builtin(op: string, args: any): any
	if op == "new_seeded" then
		current = state.new_seeded(args.seed)
	elseif op == "new_seeded_level" then
		current = state.new_seeded_level(args.seed, args.level)
	elseif op == "new_deploy" then
		current = state.new_deploy(args.seed)
	elseif op == "new_deploy_level" then
		current = state.new_deploy_level(args.seed, args.level)
	elseif op == "new_sustain_multiplayer" then
		current = state.new_sustain_multiplayer(args.seed, args.level)
	end
	return state.to_snapshot(current)
end

local CREATE_OPS: { [string]: boolean } = {
	new_seeded = true,
	new_seeded_level = true,
	new_deploy = true,
	new_deploy_level = true,
	new_sustain_multiplayer = true,
}

function game.command(op: string, args: any): any
	if op == "ops_smoke" then
		return require("ops_smoke").run()
	end
	if op == "eval" then
		return require(args.module).run(args)
	end
	if op == "new_custom_deploy" or op == "new_custom_deploy_with_difficulty" then
		return create_custom(args)
	end
	if CREATE_OPS[op] then
		return create_builtin(op, args)
	end
	if op == "map_debug" then
		return maps.dump()
	end
	if op == "content_debug" then
		return require("content.catalog").dump()
	end
	-- 测试钩子：直接注入快照（差分测试构造中间局面用；旧版无此操作）
	if op == "debug_set_state" then
		current = args.state
		return state.to_snapshot(current)
	end
	if current == nil then
		return { err = "没有当前对局" }
	end
	local v = require("rules.vision")
	-- 查询（纯函数，不改状态）
	if op == "vision" then
		return v.vision(current, args.team)
	end
	if op == "unit_sight" then
		return v.unit_sight(current, args.observer)
	end
	if op == "los_ok_between" then
		return v.los_ok_between(current, args.from, args.to)
	end
	if op == "unit_elevation" then
		return v.unit_elevation(current, args.u)
	end
	if op == "unit_elevation_at" then
		return v.unit_elevation_at(current, args.u, args.h)
	end
	if op == "direct_los_ok" then
		return v.direct_los_ok(current, args.attacker, args.attacker_h, args.target, args.target_h)
	end
	if op == "is_unit_visible" then
		return v.is_unit_visible(current, args.team, args.h)
	end
	-- 更新
	if op == "refresh_ghosts" then
		v.refresh_ghosts(current, args.team)
		return nil
	end
	if op == "prune_fog_fire_marks" then
		v.prune_fog_fire_marks(current)
		return nil
	end
	return { err = "尚未实现: " .. op }
end

-- 窗口模式钩子（演示；正式 flow 批次替换）
function game.get_view(): any
	return require("demo").view()
end

function game.get_ui(): any
	return require("demo").ui()
end

function game.on_input(events: any, dt: number): any
	for _, ev in events do
		if ev.type == "ui_action" and ev.id == "exit" then
			return { exit = true }
		end
		if ev.type == "key" and ev.code == "Escape" then
			return { exit = true }
		end
		if ev.type == "click" then
			host.log("click " .. tostring(ev.hex))
		end
	end
	return {}
end

function game.snapshot(): any
	if current == nil then return {} end
	return state.to_snapshot(current)
end

return game
