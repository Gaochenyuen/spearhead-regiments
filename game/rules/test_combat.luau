-- 单发攻击差分钩子：在注入快照上执行 combat op 序列，返回结果+快照。
local combat = require("rules.combat")
local state = require("state")
local M = {}
function M.run(args)
	local s = args.state
	s.ui_events = {}
	local results = {}
	for _, op in ipairs(args.ops or {}) do
		if op.name == "resolve" then
			local a, t = combat.resolve_attacker_target(s, op.args[1], op.args[2], op.args[3] or false, nil)
			if a == nil then return { err = t } end
			return { attacker = a.pos, target = t.pos, target_team = t.team }
		end
		local f = combat[op.name]
		if f == nil then return { err = "unknown combat op " .. op.name } end
		local ok, r, e
		if op.single then
			ok, r, e = pcall(f, s, op.args)
		else
			ok, r, e = pcall(f, s, op.args[1], op.args[2], op.args[3])
		end
		if not ok then return { err = tostring(r) } end
		if r == nil then
			table.insert(results, { Err = e })
		else
			-- 旧版 Result<(),_> 的 Ok(()) 序列化为 null
			table.insert(results, { Ok = if r == true then nil else r })
		end
	end
	return { results = results, state = state.to_snapshot(s), events = s.ui_events }
end
return M
