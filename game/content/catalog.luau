-- 单位目录：加载 units/*.json，语义与旧版 content/src/catalog.rs 逐条对应。
-- kind 表示：{ id = "Tank", loadout = {m="Rocket",n="Gpmg"} 或 nil }
-- JSON 形态：非步兵班为字符串；可配置步兵班为 { id = {m=...,n=...} }。

local catalog = {}

local defs = {} :: { [string]: any }
local sorted_ids = {} :: { string }
local family = {} :: { [string]: string }
local equipment = { m = {}, n = {}, m_default = "Rocket", n_default = "Gpmg" }
local loaded = false

local function deep_merge(dst, src)
	for k, v in pairs(src) do
		if type(v) == "table" and type(dst[k]) == "table" then
			deep_merge(dst[k], v)
		else
			dst[k] = v
		end
	end
	return dst
end

local function shallow_copy(t)
	local out = {}
	for k, v in pairs(t) do out[k] = v end
	return out
end

local function deep_copy(t)
	if type(t) ~= "table" then return t end
	local out = {}
	for k, v in pairs(t) do out[k] = deep_copy(v) end
	return out
end

-- Weapon serde 默认值（unit_rules.rs Weapon：Option→nil，bool→false，name=""）
local function weapon_defaults(w)
	w = w or {}
	local out = shallow_copy(w)
	if out.name == nil then out.name = "" end
	for _, k in { "bunker", "grenade", "recoilless", "machine_gun", "air_only",
		"vehicles_only", "needs_setup", "direct_vehicle_gun", "heavy_mg",
		"no_heavy_damage", "tank_gun", "efficient_autocannon", "extended_rocket" } do
		if out[k] == nil then out[k] = false end
	end
	return out
end

-- UnitRules serde 默认值（#[serde(default)] 全字段）
local function rules_defaults(r)
	r = r or {}
	local out = shallow_copy(r)
	local bools = { "configurable_loadout", "supplies", "headquarters", "night_vision",
		"light_vehicle", "tow", "intercept_base_stats", "suppress_foot_only", "airlift" }
	for _, k in bools do if out[k] == nil then out[k] = false end end
	for _, k in { "shields", "flares", "smoke_radius" } do
		if out[k] == nil then out[k] = 0 end
	end
	if out.area_suppression == nil then out.area_suppression = 0 end
	if out.cargo_class == nil then out.cargo_class = "equipment" end
	if out.accepts == nil then out.accepts = {} end
	out.primary = weapon_defaults(out.primary)
	if out.secondary ~= nil then out.secondary = weapon_defaults(out.secondary) end
	if out.tertiary ~= nil then out.tertiary = weapon_defaults(out.tertiary) end
	return out
end

local function validate_stats(s, recruitable)
	assert(s.max_hp >= 1 and s.attack_cost >= 1 and s.concealment >= 1, "invalid unit stats")
	assert(not recruitable or s.recruit_cost ~= 0, "invalid unit stats")
	for _, k in { "recruit_cost", "movement", "capacity", "range", "action_count", "vision",
		"max_ammo", "max_aa_ammo", "max_missile_ammo", "attack", "armor", "cargo_weight" } do
		assert(s[k] >= 0, "invalid unit stats: " .. k)
	end
end

local function load()
	if loaded then return end
	loaded = true
	local legacy = {} :: { [string]: boolean }
	local files = host.list_dir("units")
	for _, fname in files do
		if not fname:match("%.json$") then continue end
		local raw = host.json_decode(host.read_file("units/" .. fname))
		-- ru_rules 深合并到 rules；ru 浅合并到 stats（catalog.rs load）
		if raw.ru_rules ~= nil then
			-- 深合并（递归）；必须深拷贝基础 rules，避免共享嵌套表被污染
			raw.ru_rules = deep_merge(deep_copy(raw.rules or {}), raw.ru_rules)
		end
		if raw.ru ~= nil then
			assert(raw.stats ~= nil, "missing stats")
			-- stats 覆盖为浅合并（顶层键整体替换，旧版 HashMap::extend）
			local merged = shallow_copy(raw.stats)
			for k, v in pairs(raw.ru) do merged[k] = v end
			raw.ru = merged
		end
		local is_legacy = raw.rules == nil
		local d = {
			id = raw.id, behavior = raw.behavior, token = raw.token, name = raw.name,
			ru_name = raw.ru_name, class = raw.class, targets = raw.targets,
			models = raw.models or {}, rules = rules_defaults(raw.rules),
			ru_rules = if raw.ru_rules ~= nil then rules_defaults(raw.ru_rules) else nil,
			recruitable = raw.recruitable, order = raw.order,
			stats = raw.stats, ru = raw.ru,
		}
		assert(d.id ~= "" and d.id:match("^[%w_-]+$") and d.name:match("%S") and d.token ~= ""
			and d.token:match("^[a-z0-9_-]+$") and d.id ~= "Rifleman" and d.id ~= "EliteInfantry",
			"invalid unit id, name or token: " .. tostring(d.id))
		validate_stats(d.stats, d.recruitable)
		validate_stats(d.ru or d.stats, d.recruitable)
		if is_legacy then legacy[d.id] = true end
		assert(defs[d.id] == nil, "duplicate unit id: " .. d.id)
		defs[d.id] = d
		table.insert(sorted_ids, d.id)
	end
	table.sort(sorted_ids, function(a, b)
		local da, db = defs[a], defs[b]
		if da.order ~= db.order then return da.order < db.order end
		return a < b
	end)
	-- token 唯一性
	local tokens = {}
	for _, id in sorted_ids do
		assert(tokens[defs[id].token] == nil, "duplicate token: " .. defs[id].token)
		tokens[defs[id].token] = true
	end
	-- behavior 家族链 + legacy 规则继承（catalog.rs 第二段循环）
	for _, id in sorted_ids do
		local parent = id
		local seen = {}
		while defs[parent].behavior ~= nil do
			if defs[parent].behavior == parent then break end
			assert(not seen[parent], "cyclic behavior: " .. id)
			seen[parent] = true
			local nxt = defs[parent].behavior
			assert(defs[nxt] ~= nil, "unknown behavior: " .. nxt)
			parent = nxt
		end
		if parent ~= id then
			family[id] = parent
			if legacy[id] then
				local source = id
				while legacy[source] and source ~= parent do
					source = defs[source].behavior
				end
				defs[id].rules = defs[source].rules
				defs[id].ru_rules = defs[source].ru_rules
			end
		end
	end
	-- 装备（units/loadouts/definitions.json）
	local ok, raw = pcall(host.read_file, "units/loadouts/definitions.json")
	if ok then
		local eq = host.json_decode(raw)
		for _, slot in { "m", "n" } do
			local profiles = eq[slot] or {}
			local keys = {}
			for k in pairs(profiles) do table.insert(keys, k) end
			table.sort(keys, function(a, b)
				local pa, pb = profiles[a], profiles[b]
				if pa.order ~= pb.order then return pa.order < pb.order end
				return a < b
			end)
			local legacy_default = if slot == "m" then "Rocket" else "Gpmg"
			local default = if profiles[legacy_default] ~= nil then legacy_default
				else (keys[1] or legacy_default)
			equipment[slot] = profiles
			equipment[slot .. "_default"] = default
			equipment[slot .. "_keys"] = keys
		end
	end
end

-- ---------------------------------------------------------------------------
-- 公开 API
-- ---------------------------------------------------------------------------

function catalog.def(id: string): any
	load()
	return defs[id]
end

function catalog.all_ids(): { string }
	load()
	return sorted_ids
end

function catalog.recruits(): { string }
	load()
	local out = {}
	for _, id in sorted_ids do
		if defs[id].recruitable then table.insert(out, id) end
	end
	return out
end

-- kind 构造/解析 -------------------------------------------------------------

function catalog.kind(id: string, loadout: any?): any
	return { id = id, loadout = loadout }
end

function catalog.is_squad(id: string): boolean
	load()
	local d = defs[id]
	return d ~= nil and d.rules.configurable_loadout
end

-- JSON（字符串或 {id:{m,n}}）→ kind
function catalog.parse_kind(v: any): any
	if type(v) == "string" then
		return catalog.from_variant_name(v)
	end
	assert(type(v) == "table", "invalid kind json")
	local id = next(v)
	local k = catalog.from_variant_name(id)
	if catalog.is_squad(k.id) then
		k.loadout = { m = v[id].m or "Rocket", n = v[id].n or "Gpmg" }
	end
	return k
end

-- kind → JSON（与旧版 UnitKind serde 一致）
function catalog.kind_json(k: any): any
	local l = catalog.squad_loadout(k)
	if l ~= nil then
		return { [k.id] = { m = l.m, n = l.n } }
	end
	return k.id
end

-- 旧存档兼容名（from_variant_name）
function catalog.from_variant_name(name: string): any
	if name == "Rifleman" then
		return catalog.kind("InfantrySquad", { m = "BunkerRocket", n = "UnderbarrelGrenade" })
	elseif name == "EliteInfantry" then
		return catalog.kind("InfantrySquad", { m = "ExtendedRocket", n = "Gpmg" })
	end
	load()
	assert(defs[name] ~= nil, "unknown UnitKind variant: " .. name)
	local k = catalog.kind(name)
	if catalog.is_squad(name) then
		-- 无配置的旧步兵班/机步班 → 历史默认配置
		if name == "InfantrySquad" then
			k.loadout = { m = "Rocket", n = "UnderbarrelGrenade" }
		elseif name == "MechInfantry" then
			k.loadout = { m = "ExtendedRocket", n = "Gpmg" }
		else
			k.loadout = { m = "Rocket", n = "Gpmg" }
		end
	end
	return k
end

function catalog.base(k: any): string
	return k.id
end

-- behavior().base()：家族根 id（模型/特殊行为用）
function catalog.behavior_base(k: any): string
	load()
	return family[k.id] or k.id
end

function catalog.variant_name(k: any): string
	return k.id
end

function catalog.is_installed(k: any): boolean
	load()
	return defs[k.id] ~= nil
end

-- 步兵班武器配置；非步兵班 nil
function catalog.squad_loadout(k: any): any
	if catalog.is_squad(k.id) then
		return k.loadout or { m = "Rocket", n = "Gpmg" }
	end
	return nil
end

function catalog.with_loadout(k: any, l: any): any
	if catalog.is_squad(k.id) then
		return { id = k.id, loadout = l }
	end
	return k
end

-- 类别判定（definition = base def；rules 用自身 def，含 legacy 继承） ---------

function catalog.rules(k: any, faction: string?): any
	load()
	local d = defs[k.id]
	if faction == "Ru" and d.ru_rules ~= nil then return d.ru_rules end
	return d.rules
end

function catalog.stats(k: any, faction: string?): any
	load()
	local d = defs[k.id]
	if faction == "Ru" and d.ru ~= nil then return d.ru end
	return d.stats
end

function catalog.is_infantry(k: any): boolean
	load()
	return defs[k.id].class == "infantry"
end

function catalog.is_foot(k: any): boolean
	return catalog.is_infantry(k) or catalog.rules(k).headquarters
end

function catalog.is_air(k: any): boolean
	load()
	return defs[k.id].class == "air"
end

function catalog.is_vehicle(k: any): boolean
	return not catalog.is_foot(k) and not catalog.is_air(k)
end

function catalog.is_recruitable(k: any): boolean
	load()
	return defs[k.id].recruitable
end

-- 数值访问器 -----------------------------------------------------------------

function catalog.action_count(k: any): number
	return catalog.stats(k, "Us").action_count
end

function catalog.movement(k: any): number
	return catalog.stats(k, "Us").movement
end

function catalog.max_hp(k: any, faction: string?): number
	return catalog.stats(k, faction).max_hp
end

function catalog.max_ammo(k: any, faction: string?): number
	return catalog.stats(k, faction).max_ammo
end

function catalog.movement_for(k: any, faction: string?): number
	return catalog.stats(k, faction).movement
end

function catalog.vision_for(k: any, faction: string?): number
	return catalog.stats(k, faction).vision
end

function catalog.armor_for(k: any, faction: string?): number
	return catalog.stats(k, faction).armor
end

function catalog.attack_for(k: any, faction: string?): number
	return catalog.stats(k, faction).attack
end

function catalog.range_for(k: any, faction: string?): number
	return catalog.stats(k, faction).range
end

function catalog.hit_rate_for(k: any, faction: string?): number
	return catalog.stats(k, faction).hit_rate
end

-- 装备槽位档案（installed_id 回退语义）
function catalog.profile(slot: string, id: string): any
	load()
	local profiles = equipment[slot]
	if profiles[id] ~= nil then return profiles[id] end
	return profiles[equipment[slot .. "_default"]] or {}
end

function catalog.max_missile_ammo(k: any, faction: string?): number
	local base = catalog.stats(k, faction).max_missile_ammo
	local l = catalog.squad_loadout(k)
	if l ~= nil then
		base += catalog.profile("m", l.m).max_ammo - catalog.profile("m", "Rocket").max_ammo
	end
	return math.max(0, base)
end

function catalog.max_aa_ammo(k: any, faction: string?): number
	local base = catalog.stats(k, faction).max_aa_ammo
	local l = catalog.squad_loadout(k)
	if l ~= nil then
		base += catalog.profile("n", l.n).max_ammo - catalog.profile("n", "Gpmg").max_ammo
	end
	return math.max(0, base)
end

function catalog.equipment(): any
	load()
	return equipment
end

-- 目标类型判定（UnitKind::can_target；rules 用自身 def，美制 quirk）
function catalog.can_target(k: any, target_kind: any): boolean
	if catalog.is_air(target_kind) then
		return catalog.def(k.id).targets.air
	end
	return catalog.def(k.id).targets.ground
		and (not catalog.rules(k).primary.vehicles_only or catalog.is_vehicle(target_kind))
end

-- 武器 serde 默认值导出（loadout profile.effects 为原始 JSON）
catalog.weapon_defaults = weapon_defaults

-- 差分 dump：与旧版 Rust catalog 对拍用
function catalog.dump(): any
	load()
	local out = {}
	for _, id in sorted_ids do
		local d = defs[id]
		out[id] = {
			order = d.order, class = d.class, token = d.token, name = d.name,
			recruitable = d.recruitable, targets = d.targets,
			behavior_base = family[id] or id,
			stats_us = d.stats, stats_ru = d.ru or d.stats,
			rules_us = d.rules, rules_ru = d.ru_rules or d.rules,
		}
	end
	return out
end

return catalog