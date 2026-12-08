--!strict
-- LBO 游戏入口（骨架，规则模块逐步接入）。
-- 约定：main.luau 返回 game 表；宿主沙箱下全局表只读。
local game = {}

function game.command(op: string, args: any): any
	return { err = "尚未实现: " .. op }
end

function game.snapshot(): any
	return {}
end

return game
