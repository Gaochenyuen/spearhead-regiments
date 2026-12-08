-- R1 定向自检钩子（eval op="eval" args={"module":"rules.test_r1", ...}）。
-- 覆盖 wire 操作暂时无法触达的 core 路径：next_label 标签池、spawn_with_cargo、
-- from_token、name_with_label。差分对拍见 tests/test_r1.py。

local state = require("state")
local core = require("rules.core")
local catalog = require("content.catalog")

local M = {}

local function strip_unit(u)
	local c = {}
	for k, v in pairs(u) do
		if k ~= "display_suppression" then
			c[k] = v
		end
	end
	if c.passengers then
		local ps = {}
		for i, p in ipairs(c.passengers) do
			ps[i] = strip_unit(p)
		end
		c.passengers = ps
	end
	return c
end

function M.run(args: any): any
	local action = args.action
	if action == "next_labels" then
		local s = state.new_seeded(args.seed)
		local out = {}
		for i = 1, args.n do
			out[i] = core.next_label(s, args.team)
		end
		return out
	end
	if action == "pool_exhaust" then
		local s = state.blank(1)
		local n = 33405 -- 标签池总字符数（Rust 对拍验证）
		local first, last, f1 = nil, nil, nil
		for i = 1, n + 1 do
			local l = core.next_label(s, "Player")
			if i == 1 then
				first = l
			end
			if i == n then
				last = l
			end
			if i == n + 1 then
				f1 = l
			end
		end
		return { first = first, last = last, fallback1 = f1, seq = s.next_label_seq.Player }
	end
	if action == "used_skip" then
		local s = state.blank(1)
		s.units["0,0"] = { team = "Player", label = "1", passengers = {} }
		s.units["1,0"] = { team = "Player", label = "2", passengers = {} }
		s.units["2,0"] = {
			team = "Player", label = "5",
			passengers = { { team = "Player", label = "6", passengers = {} } },
		}
		local a = core.next_label(s, "Player") -- seq=0：跳过 1/2 → 3
		s.next_label_seq.Player = 4
		local b = core.next_label(s, "Player") -- 从 '5' 起：5/6 被占 → 7
		return { a = a, b = b }
	end
	if action == "spawn_cargo" then
		local s = state.new_seeded(args.seed)
		local kind = catalog.parse_kind(args.kind)
		local cargo = {}
		for i, pair in args.cargo or {} do
			cargo[i] = { catalog.parse_kind(pair[1]), pair[2] }
		end
		local label = core.next_label(s, args.team)
		core.spawn_with_cargo_hp(s, kind, args.team, args.pos, label, cargo, args.hp)
		local u = s.units[args.pos] or s.air_units[args.pos]
		local labels = {}
		if u ~= nil then
			for i, p in ipairs(u.passengers) do
				labels[i] = p.label
			end
		end
		return {
			label = label,
			cargo_labels = labels,
			unit = if u ~= nil then strip_unit(u) else nil,
			log = s.event_log,
		}
	end
	if action == "from_token" then
		local k = core.from_token(args.text)
		return if k ~= nil then catalog.kind_json(k) else nil
	end
	if action == "name_with_label" then
		local u = core.new_unit(catalog.parse_kind(args.kind), args.team, "0,0", args.faction)
		u.label = args.label
		return core.name_with_label(u)
	end
	error("unknown action: " .. tostring(action))
end

return M
