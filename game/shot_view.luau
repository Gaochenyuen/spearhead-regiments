-- 截图钩子：构造局面并生成 WorldView（宿主 shot 模式用）。
local state = require("state")
local view = require("view")
local M = {}
function M.run(args)
	local s
	if args.op == "new_seeded" or args.op == nil then
		s = state.new_seeded(args.seed or 42)
	elseif args.op == "new_deploy" then
		s = state.new_deploy(args.seed or 42)
	else
		error("shot_view 暂支持 new_seeded/new_deploy")
	end
	return view.of(s, args.viewer or "Player", nil, 1, 1)
end
return M
