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
	if op == "map_debug" then
		return maps.dump()
	end
	if op == "content_debug" then
		return require("content.catalog").dump()
	end
	return { err = "尚未实现: " .. op }
end

function game.snapshot(): any
	if current == nil then return {} end
	return state.to_snapshot(current)
end

return game