-- 概率信念：逐字移植 ai/src/v2/belief.rs。
-- 浮点纪律：p/ground_p 按插入序累加（可见敌人→幽灵 dc/dr 循环），
-- 归一化求和与除法按 Hex BTreeMap 序；hotspots 稳定降序；sample 按 Hex 序消耗 gen_f64。
local catalog = require("content.catalog")
local U = require("ai.v2.util")
local maps = require("content.maps")

local belief = {}

function belief.build(s: any, world: any): any
	local p = {}
	local ground_p = {}
	-- 可见敌人：确定性计入（visible_enemies 序）
	for _, e in world.visible_enemies do
		p[e.pos] = (p[e.pos] or 0.0) + 1.0
		if not catalog.is_air(U.kind(e)) then
			ground_p[e.pos] = (ground_p[e.pos] or 0.0) + 1.0
		end
	end
	-- 幽灵：按兵种机动范围扩散（ghosts Hex 序）
	for _, g in world.ghosts do
		local gh, kind, age = g[1], g[2], g[3]
		if world.visible_enemy_hexes[gh] then
			continue
		end
		local ground = not catalog.is_air(kind)
		local reach = math.max(catalog.movement(kind), 0)
		if reach <= 0 then
			p[gh] = (p[gh] or 0.0) + 1.0
			if ground then
				ground_p[gh] = (ground_p[gh] or 0.0) + 1.0
			end
			continue
		end
		local decay = 1.0 / (1.0 + age)
		local c0, r0 = U.offset(gh)
		for dc = -reach, reach do
			for dr = -reach, reach do
				local h = U.from_offset(c0 + dc, r0 + dr)
				if U.contains(s, h) and not U.set(s.map.obstacles)[h] then
					local d = U.dist(gh, h)
					if d <= reach then
						local w = decay / (1.0 + d)
						p[h] = (p[h] or 0.0) + w
						if ground then
							ground_p[h] = (ground_p[h] or 0.0) + w
						end
					end
				end
			end
		end
	end
	-- 归一化（求和/除法按 Hex 序）
	for _, m in { p, ground_p } do
		local sum = 0.0
		for _, h in maps.sorted_hex_keys(m) do
			sum += m[h]
		end
		if sum > 0.0 then
			for _, h in maps.sorted_hex_keys(m) do
				m[h] = m[h] / sum
			end
		end
	end
	return { p = p, ground_p = ground_p }
end

function belief.prob(b: any, h: string): number
	return b.p[h] or 0.0
end

function belief.ground_prob(b: any, h: string): number
	return b.ground_p[h] or 0.0
end

function belief.is_empty(b: any): boolean
	return next(b.p) == nil
end

function belief.hotspots(b: any, n: number): { string }
	local v = {}
	for _, h in maps.sorted_hex_keys(b.p) do
		table.insert(v, { p = b.p[h], h = h })
	end
	U.stable_sort(v, function(a, c)
		return a.p > c.p
	end)
	local out = {}
	for i = 1, math.min(n, #v) do
		out[i] = v[i].h
	end
	return out
end

-- 按概率采样（determinization）：gen_f64 × total，按 Hex 序消耗。
function belief.sample(b: any, rng: any): string?
	local total = 0.0
	for _, h in maps.sorted_hex_keys(b.p) do
		total += b.p[h]
	end
	if total <= 0.0 then
		return nil
	end
	local r = ops.rng.gen_f64(rng) * total
	for _, h in maps.sorted_hex_keys(b.p) do
		r -= b.p[h]
		if r <= 0.0 then
			return h
		end
	end
	return (maps.sorted_hex_keys(b.p))[1]
end

return belief
