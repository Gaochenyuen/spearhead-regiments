-- 威胁集群：逐字移植 ai/src/v2/threat.rs。
-- 聚类并查集仅地面单位；空中并入最近队伍。groups 用根索引首现序（确定性）。
local catalog = require("content.catalog")
local core = require("rules.core")
local supply = require("rules.supply")
local U = require("ai.v2.util")
local maps = require("content.maps")

local threat = {}

threat.CLUSTER_RADIUS = 4

function threat.collect_contacts(world: any): { any }
	local v = {}
	for _, e in world.visible_enemies do
		v[#v + 1] = { hex = e.pos, kind = U.kind(e), visible = true, weight = 1.0 }
	end
	for _, g in world.ghosts do
		if not world.visible_enemy_hexes[g[1]] then
			v[#v + 1] = { hex = g[1], kind = g[2], visible = false, weight = 1.0 / (1.0 + g[3]) }
		end
	end
	return v
end

local function new_team(center: string): any
	return {
		center = center, size = 0.0, contacts = {},
		armor_heavy = 0.0, armor_light = 0.0, air = 0.0,
		infantry = 0.0, indirect = 0.0, priority = 0.0,
	}
end

local function team_add(t: any, k: any, weight: number)
	t.size += weight
	local armor = catalog.armor_for(k, "Us")
	if catalog.is_air(k) then
		t.air += weight
	elseif armor >= 3 then
		t.armor_heavy += weight
	elseif catalog.is_vehicle(k) and armor >= 2 then
		t.armor_light += weight
	elseif catalog.is_foot(k) then
		t.infantry += weight
	end
	if U.is_area_attacker(k) then
		t.indirect += weight
	end
end

local function uf_find(parent: { number }, x: number): number
	local r = x
	while parent[r] ~= r do
		r = parent[r]
	end
	local c = x
	while parent[c] ~= c do
		local nxt = parent[c]
		parent[c] = r
		c = nxt
	end
	return r
end

function threat.cluster(contacts: { any }): { any }
	local ground, air = {}, {}
	for i, c in contacts do
		if catalog.is_air(c.kind) then
			air[#air + 1] = i
		else
			ground[#ground + 1] = i
		end
	end
	if #ground == 0 then
		return {}
	end
	local m = #ground
	local parent = {}
	for i = 1, m do
		parent[i] = i
	end
	for i = 1, m do
		for j = i + 1, m do
			if U.dist(contacts[ground[i]].hex, contacts[ground[j]].hex) <= threat.CLUSTER_RADIUS then
				local a, b = uf_find(parent, i), uf_find(parent, j)
				if a ~= b then
					parent[a] = b
				end
			end
		end
	end
	-- groups：根索引首现序
	local groups = {}
	local order = {}
	for i = 1, m do
		local r = uf_find(parent, i)
		if groups[r] == nil then
			groups[r] = {}
			order[#order + 1] = r
		end
		table.insert(groups[r], i)
	end
	local teams = {}
	for _, r in order do
		local idxs = groups[r]
		local members = {}
		for _, i in idxs do
			members[#members + 1] = contacts[ground[i]]
		end
		local sc, sr = 0.0, 0.0
		for _, mem in members do
			local c, row = U.offset(mem.hex)
			sc += c
			sr += row
		end
		local centroid = U.from_offset(math.floor(sc / #members + 0.5), math.floor(sr / #members + 0.5))
		local center = centroid
		local best_d = math.huge
		for _, mem in members do
			local d = U.dist(centroid, mem.hex)
			if d < best_d then
				best_d = d
				center = mem.hex
			end
		end
		local t = new_team(center)
		for _, mem in members do
			team_add(t, mem.kind, mem.weight)
			t.contacts[#t.contacts + 1] = mem
		end
		teams[#teams + 1] = t
	end
	-- 空中并入最近地面队伍
	for _, ai in air do
		local c = contacts[ai]
		local nearest, best_d = nil, math.huge
		for _, t in teams do
			local d = U.dist(t.center, c.hex)
			if d < best_d then
				best_d = d
				nearest = t
			end
		end
		if nearest ~= nil then
			team_add(nearest, c.kind, c.weight)
			nearest.contacts[#nearest.contacts + 1] = c
		end
	end
	return teams
end

local function compute_priority(s: any, team: string, t: any): number
	local visible_n = 0
	for _, c in t.contacts do
		if c.visible then
			visible_n += 1
		end
	end
	local p = t.size + 0.5 * visible_n + 1.5 * t.armor_heavy + 1.0 * t.armor_light
		+ 1.2 * t.air + 0.6 * t.infantry + 1.0 * t.indirect
	local hq = supply.hq_pos(s, team)
	if hq ~= nil then
		local d = U.dist(t.center, hq)
		local cfg = (s.ai_configs or {})[team]
		local radius = if cfg ~= nil then cfg.defend_radius else 8
		if d <= radius then
			p += 8.0
		end
		p -= 0.06 * d
	end
	for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
		local kp = s.keypoints[h]
		if kp.owner == team and U.dist(t.center, h) <= 2 then
			p += 6.0
		end
	end
	return math.max(p, 0.1)
end

function threat.teams_for(s: any, world: any, team: string): { any }
	local teams = threat.cluster(threat.collect_contacts(world))
	for _, t in teams do
		t.priority = compute_priority(s, team, t)
	end
	U.stable_sort(teams, function(a, b)
		return a.priority > b.priority
	end)
	return teams
end

local ANTI_ARMOR = {
	Atgm = true, Javelin = true, Tank = true, HeavyTank = true,
	CavalryIfv = true, HumveeTow = true, HumveeJavelin = true, WeaponsSquad = true,
}
local ANTI_INFANTRY = {
	InfantrySquad = true, MechInfantry = true, SpecialForces = true, Sniper = true,
	WeaponsSquad = true, MortarSquad = true, HmgGunner = true, HumveeHmg = true,
}

function threat.type_match(k: any, t: any): number
	local m = 0.0
	local b = U.behavior_k(k)
	if U.is_aa(k) then
		m += t.air
	end
	if ANTI_ARMOR[b] then
		m += t.armor_heavy + 0.6 * t.armor_light
	end
	if ANTI_INFANTRY[b] then
		m += 0.5 * t.infantry
	end
	if U.is_area_attacker(k) then
		m += 0.6 * (t.infantry + t.indirect)
	end
	if b == "Scout" or b == "Drone" or b == "AttackHeli" then
		m += 0.3
	end
	return m
end

function threat.assign_units(s: any, team: string, teams: { any }): { [string]: string }
	local map = {}
	if #teams == 0 then
		return map
	end
	for _, u in core.units_of(s, team) do
		if U.behavior(u) == "Headquarters" then
			continue
		end
		local best_score, best_center = nil, nil
		for _, t in teams do
			local d = U.dist(u.pos, t.center)
			local score = t.priority + threat.type_match(U.kind(u), t) * 3.0 - 0.4 * d
			if best_score == nil or score > best_score then
				best_score = score
				best_center = t.center
			end
		end
		if best_center ~= nil then
			map[u.label] = best_center
		end
	end
	return map
end

return threat
