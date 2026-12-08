--!strict
-- LBO 游戏入口（骨架，规则模块逐步接入）。
-- 约定：main.luau 返回 game 表；宿主沙箱下全局表只读。
local game = {}

function game.command(op: string, args: any): any
	if op == "ops_smoke" then
		return require("ops_smoke").run()
	end
	if op == "eval" then
		-- 测试钩子：加载 args.module 并调用 run(args)
		return require(args.module).run(args)
	end
	return { err = "尚未实现: " .. op }
end

function game.snapshot(): any
	return {}
end

return game
