-- 视野/幽灵/迷雾开火标记：逐字移植旧版
--   rules/src/game/decisions.rs（vision/unit_sight/LOS 查询）
--   rules-protocol/src/state.rs（is_unit_visible 的 vis_cache 语义）
--   rules/src/game/events.rs（refresh_ghosts）
--   rules/src/game/turn.rs（prune_fog_fire_marks）
-- 重循环全部走 ops.vision（已差分验证的内核）；本模块只做规则组合。

local catalog = require("content.catalog")
local core = require("rules.core")
local geometry = require("rules.geometry")

local vision = {}

-- 一方视野聚合（纯查询，不写 vis_cache——旧 vision(&self) 无副作用；
-- vis_cache 由 AI 回合写入，见 ai 模块移植批次）
function vision.vision(s: any, team: string): any
	return ops.vision.vision({
		grid = geometry.grid_of(s),
		smoke = geometry.smoke_of(s),
		observers = geometry.observers_of(s, team),
		side = if team == "Player" then 0 else 1,
		targets = geometry.targets_of(s),
		contact = geometry.contact_of(s, team),
	})
end

-- 单个观察者独立观察各格的能力（observer 为 Unit JSON）
function vision.unit_sight(s: any, u: any): any
	return ops.vision.unit_sight({
		grid = geometry.grid_of(s),
		smoke = geometry.smoke_of(s),
		observer = geometry.observer_of(s, u),
	})
end

local function array_contains(arr: { string }, h: string): boolean
	for _, key in arr do
		if key == h then
			return true
		end
	end
	return false
end

-- h 格单位是否被 team 侦察到：同回合 vis_cache 命中（O(1)），跨回合走真实视野
function vision.is_unit_visible(s: any, team: string, h: string): boolean
	local cache = s.vis_cache[team]
	if cache ~= nil and cache[1] == s.turn then
		return array_contains(cache[2], h)
	end
	return array_contains(vision.vision(s, team).enemy_units, h)
end

-- 用当前视野刷新"最后已知敌方位置"：可见敌军刷新 (kind, turn)，
-- 超过 2 回合的记录过期；被击毁的格由 remove_unit 立即清除（战斗批次移植）。
function vision.refresh_ghosts(s: any, team: string)
	local visible = vision.vision(s, team).enemy_units
	local turn = s.turn
	local entry = s.ghosts[team]
	if entry == nil then
		entry = {}
		s.ghosts[team] = entry
	end
	for _, h in visible do
		local u = core.unit_at(s, h)
		if u ~= nil then
			entry[h] = { catalog.kind_json(core.kind_of(u)), turn }
		end
	end
	for h, rec in pairs(entry) do
		if turn - rec[2] >= 2 then
			entry[h] = nil
		end
	end
end

-- 清理迷雾开火警告：① 已被警告方看到 ② 单位已阵亡 ③ 超过 2 回合 → 失效
function vision.prune_fog_fire_marks(s: any)
	local turn = s.turn
	local killed = {}
	for _, h in s.killed_hexes do
		killed[h] = true
	end
	-- Team BTreeMap 序：Player < Ai；只处理已有标记的队
	for _, team in { "Player", "Ai" } do
		local marks = s.fog_fire_marks[team]
		if marks ~= nil then
			local vis = {}
			for _, h in vision.vision(s, team).enemy_units do
				vis[h] = true
			end
			for h, t in pairs(marks) do
				if vis[h] or killed[h] or turn - t >= 2 then
					marks[h] = nil
				end
			end
		end
	end
end

-- 单位在 h 处的有效海拔：地面 + 空中 +3 / 屋顶 +1（旧 unit_elevation_at）
function vision.unit_elevation_at(s: any, u: any, h: string): number
	return ops.vision.observer_elevation_at({
		grid = geometry.grid_of(s),
		air = catalog.is_air(core.kind_of(u)),
		rooftop = u.rooftop or false,
		hex = h,
	})
end

function vision.unit_elevation(s: any, u: any): number
	return vision.unit_elevation_at(s, u, u.pos)
end

-- 直射攻击视线（旧 direct_los_ok）
function vision.direct_los_ok(s: any, attacker: any, attacker_h: string, target: any, target_h: string): boolean
	return ops.vision.direct_los_ok({
		grid = geometry.grid_of(s),
		smoke = geometry.smoke_of(s),
		attacker = geometry.observer_of(s, attacker),
		attacker_h = attacker_h,
		target = geometry.observer_of(s, target),
		target_h = target_h,
	})
end

-- 两点间直射视线（端点有单位按其有效海拔，否则裸地形；旧 los_ok_between）
function vision.los_ok_between(s: any, from: string, to: string): boolean
	local a = core.unit_at(s, from)
	local t = core.unit_at(s, to)
	return ops.vision.los_ok_between({
		grid = geometry.grid_of(s),
		smoke = geometry.smoke_of(s),
		from = from,
		to = to,
		from_observer = if a ~= nil then geometry.observer_of(s, a) else nil,
		to_observer = if t ~= nil then geometry.observer_of(s, t) else nil,
	})
end

return vision
