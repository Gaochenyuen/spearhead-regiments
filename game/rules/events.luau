-- 击毁记录与单位离场：逐字对应旧 rules/src/game/events.rs。
local core = require("rules.core")
local catalog = require("content.catalog")

local E = {}

-- note_kill：主体 + 搭载步兵各一条 Kill 战报（remove 之前调用）
function E.note_kill(s, victim, attacker, cause)
	local base = {
		turn = s.turn,
		victim_team = victim.team,
		victim_label = victim.label,
		victim_kind = victim.kind,
		victim_pos = victim.pos,
		passenger = false,
		attacker_team = if attacker ~= nil then attacker[1] else nil,
		attacker_label = if attacker ~= nil then attacker[2] else nil,
		attacker_kind = if attacker ~= nil then attacker[3] else nil,
		attacker_pos = if attacker ~= nil then attacker[4] else nil,
		cause = cause,
	}
	core.push_battle_event(s, { Kill = base })
	for _, p in ipairs(victim.passengers or {}) do
		local ev = {}
		for k, v in pairs(base) do ev[k] = v end
		ev.victim_team = p.team
		ev.victim_label = p.label
		ev.victim_kind = p.kind
		ev.victim_pos = victim.pos
		ev.passenger = true
		ev.cause = "AboardCarrier"
		core.push_battle_event(s, { Kill = ev })
	end
end

-- remove_unit_inner：air=nil 先地面后空中；killed=false 为撤退/撤离
function E.remove_unit_inner(s, h, air, killed)
	local u
	if air == true then
		u = s.air_units[h]; s.air_units[h] = nil
	elseif air == false then
		u = s.units[h]; s.units[h] = nil
	else
		u = s.units[h]; s.units[h] = nil
		if u == nil then
			u = s.air_units[h]; s.air_units[h] = nil
		end
	end
	if u == nil then return 0 end
	local passengers = #(u.passengers or {})
	if killed then
		s.last_kill_turn = s.turn
	end
	table.insert(s.killed_hexes, h)
	for _, g in pairs(s.ghosts) do g[h] = nil end
	if killed and not s.deploying then
		s.killed_value[u.team] = (s.killed_value[u.team] or 0) + core.recruit_cost(u)
	end
	for _, marks in pairs(s.fog_fire_marks) do marks[h] = nil end
	if killed and not s.deploying and not s.sustain and not s.test_mode then
		local before = s.winner
		if not E.team_alive(s, "Player") then
			s.winner = "Ai"
		elseif not E.team_alive(s, "Ai") then
			s.winner = "Player"
		end
		if before == nil and s.winner ~= nil then
			local reason = string.format("%s全灭", core.team_cn(if s.winner == "Player" then "Ai" else "Player"))
			core.push_battle_event(s, { Victory = { winner = s.winner, reason = reason } })
		end
	end
	return passengers
end

function E.remove_unit_in_layer(s, h, air)
	return E.remove_unit_inner(s, h, air, true)
end

function E.team_alive(s, team)
	for _, u in pairs(s.units) do
		if u.team == team then return true end
	end
	for _, u in pairs(s.air_units) do
		if u.team == team then return true end
	end
	return false
end

return E