-- 排编制目录：units/formations/default_platoons.json（PlatoonCatalog::default 语义）。
local catalog = require("content.catalog")

local platoons = {}
local cached = nil

local function kind_json(v)
	return catalog.kind_json(catalog.parse_kind(v))
end

local function load()
	if cached ~= nil then return cached end
	local entries = host.json_decode(host.read_file("units/formations/default_platoons.json"))
	local function roster(side)
		local out = {}
		for _, raw in entries[side] or {} do
			-- 解析失败/未知兵种 → 跳过（旧版 filter_map 语义）
			local ok, p = pcall(function()
				local groups = {}
				for _, g in raw.groups do
					local kind = catalog.parse_kind(g.kind)
					if not catalog.is_recruitable(kind) then return nil end
					local cargo = {}
					for _, c in g.cargo or {} do
						local ck = catalog.parse_kind(c)
						if not catalog.is_recruitable(ck) then return nil end
						table.insert(cargo, kind_json(c))
					end
					table.insert(groups, { count = g.count, kind = kind_json(g.kind), cargo = cargo })
				end
				return {
					name = raw.name,
					variant = if raw.variant ~= nil then kind_json(raw.variant) else nil,
					groups = groups,
				}
			end)
			if ok and p ~= nil then table.insert(out, p) end
		end
		return out
	end
	cached = { us = roster("us"), ru = roster("ru") }
	return cached
end

function platoons.default()
	return load()
end

return platoons