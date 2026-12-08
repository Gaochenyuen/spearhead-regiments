-- 规则核心助手：逐字移植旧版
--   rules-protocol/src/queries.rs（unit_at/board_units/units_of/faction_for）
--   rules/src/game/events.rs（elog/push_battle_event）
--   rules/src/game/deployment.rs（label_pool/next_label/spawn/spawn_with_cargo）
--   content/src/unit.rs（Unit::new_for/name_with_label/max_ammo 系列/vision_at_night/from_token）
-- 状态保持 GameSnapshot JSON 同构：kind 存 JSON 形态，计算时 catalog.parse_kind。

local catalog = require("content.catalog")
local maps = require("content.maps")

local core = {}

-- ---------------------------------------------------------------------------
-- 基础查询
-- ---------------------------------------------------------------------------

function core.kind_of(u: any): any
	return catalog.parse_kind(u.kind)
end

-- 地面优先，其次空中（旧 unit_at）
function core.unit_at(s: any, h: string): any
	return s.units[h] or s.air_units[h]
end

-- 两层棋盘单位，BTreeMap Hex 序：先地面后空中（旧 board_units_mut 的遍历序）
function core.board_units(s: any): { any }
	local out = {}
	for _, h in maps.sorted_hex_keys(s.units) do
		table.insert(out, s.units[h])
	end
	for _, h in maps.sorted_hex_keys(s.air_units) do
		table.insert(out, s.air_units[h])
	end
	return out
end

-- 同 board_units，但带格键与图层标记（geometry/测试用）
function core.board_entries(s: any): { any }
	local out = {}
	for _, h in maps.sorted_hex_keys(s.units) do
		table.insert(out, { h = h, u = s.units[h], air = false })
	end
	for _, h in maps.sorted_hex_keys(s.air_units) do
		table.insert(out, { h = h, u = s.air_units[h], air = true })
	end
	return out
end

-- 本方单位（含空中），按标签排序（旧 units_of；标签序 = Unicode 标量序 = UTF-8 字节序）
function core.units_of(s: any, team: string): { any }
	local out = {}
	for _, u in core.board_units(s) do
		if u.team == team then
			table.insert(out, u)
		end
	end
	table.sort(out, function(a, b)
		return a.label < b.label
	end)
	return out
end

-- 当前装备体系（缺省：蓝方美制、红方苏俄制）
function core.faction_for(s: any, team: string): string
	local f = s.equipment[team]
	if f ~= nil then
		return f
	end
	if team == "Player" then
		return "Us"
	end
	return "Ru"
end

function core.is_night(s: any): boolean
	return s.map.time_of_day == "night"
end

-- 该单位在当前地图昼夜下的视野（旧 vision_of = kind.vision_at_night）。
-- 注意：旧版 vision()/night_immune() 一律用美制 stats/rules，与单位 faction 无关。
function core.vision_of(s: any, u: any): number
	local k = core.kind_of(u)
	local v = catalog.vision_for(k, "Us")
	if core.is_night(s) and not catalog.rules(k).night_vision then
		v = (v * 3 + 4) // 5
	end
	return v
end

-- ---------------------------------------------------------------------------
-- 事件（events.rs）
-- ---------------------------------------------------------------------------

function core.elog(s: any, text: string)
	table.insert(s.event_log, text)
end

-- kind 为 BattleEventKind JSON 形态：{Kill=...} / {Keypoint=...} / {Victory=...}
function core.push_battle_event(s: any, kind: any)
	s.battle_seq = (s.battle_seq + 1) % 4294967296 -- wrapping_add(1)
	table.insert(s.battle_events, { seq = s.battle_seq, turn = s.turn, kind = kind })
end

-- ---------------------------------------------------------------------------
-- 显示名（unit.rs）
-- ---------------------------------------------------------------------------

-- kind.name_for(faction)：俄军优先 ru_name
function core.name_for(k: any, faction: string?): string
	local d = catalog.def(k.id)
	if faction == "Ru" and d.ru_name ~= nil then
		return d.ru_name
	end
	return d.name
end

function core.display_name(u: any): string
	return core.name_for(core.kind_of(u), u.faction or "Us")
end

-- 如 "A(坦克)"
function core.name_with_label(u: any): string
	return u.label .. "(" .. core.display_name(u) .. ")"
end

-- ---------------------------------------------------------------------------
-- 弹药上限（unit.rs max_ammo 系列；catalog + faction）
-- ---------------------------------------------------------------------------

function core.max_ammo(u: any): number
	return catalog.max_ammo(core.kind_of(u), u.faction or "Us")
end

function core.max_missile_ammo(u: any): number
	return catalog.max_missile_ammo(core.kind_of(u), u.faction or "Us")
end

function core.max_aa_ammo(u: any): number
	return catalog.max_aa_ammo(core.kind_of(u), u.faction or "Us")
end

-- ---------------------------------------------------------------------------
-- 兵种文本解析（unit.rs from_token / SquadLoadout::parse）
-- ---------------------------------------------------------------------------

local function trim(text: string): string
	return (text:match("^%s*(.-)%s*$"))
end

-- 按首个分隔符切分（分隔符可为多字节，plain find 逐字节安全）
local function split_first(text: string, seps: { string }): (string, string?)
	local best, blen = nil, nil
	for _, sep in seps do
		local i = string.find(text, sep, 1, true)
		if i ~= nil and (best == nil or i < best) then
			best, blen = i, #sep
		end
	end
	if best == nil then
		return text, nil
	end
	return text:sub(1, best - 1), text:sub(best + blen)
end

local function split_any(text: string, seps: { string }): { string }
	local out = {}
	local rest = text
	while true do
		local head, tail = split_first(rest, seps)
		table.insert(out, head)
		if tail == nil then
			break
		end
		rest = tail
	end
	return out
end

-- 装备槽位 from_token：中文名精确匹配或代号 ASCII 大小写不敏感
local function equip_from_token(slot: string, text: string): string?
	local eq = catalog.equipment()
	for _, id in eq[slot .. "_keys"] do
		local p = eq[slot][id]
		if p.name == text or p.token:lower() == text:lower() then
			return id
		end
	end
	return nil
end

-- SquadLoadout::parse：`m+n`（中文名或代号，顺序不限，缺省项取基础配置）
local function parse_loadout(text: string): any
	local out = { m = "Rocket", n = "Gpmg" }
	for _, part in split_any(text, { "+", "/", ",", "，" }) do
		part = trim(part)
		if part ~= "" then
			local m = equip_from_token("m", part)
			if m ~= nil then
				out.m = m
			else
				local n = equip_from_token("n", part)
				if n ~= nil then
					out.n = n
				else
					return nil
				end
			end
		end
	end
	return out
end

-- UnitKind::from_token：中文名 / ASCII 代号（大小写不敏感），可附 `@m+n` 配置
function core.from_token(text: string): any
	local raw = trim(text)
	if raw == "" then
		return nil
	end
	local head, lstr = split_first(raw, { "@", ":", "：" })
	head = trim(head)
	local lower = head:lower()
	local found = nil
	for _, id in catalog.all_ids() do
		local d = catalog.def(id)
		if d.name == head or d.token == lower then
			found = id
			break
		end
	end
	if found == nil then
		return nil
	end
	local kind = catalog.kind(found)
	if lstr ~= nil then
		if not catalog.is_squad(found) then
			return nil
		end
		local l = parse_loadout(trim(lstr))
		if l == nil then
			return nil
		end
		kind = catalog.with_loadout(kind, l)
	end
	return kind
end

-- from_variant_name 的 Option 语义（catalog 版对未知兵种 assert）
function core.from_variant_name(name: string): any
	local ok, k = pcall(catalog.from_variant_name, name)
	if ok then
		return k
	end
	return nil
end

-- ---------------------------------------------------------------------------
-- 标签池与 next_label（deployment.rs，逐字移植）
-- ---------------------------------------------------------------------------

-- 数学字母数字符号区段 U+1D400..U+1D7FF 中 is_alphabetic 的字符，
-- 已用 Rust char::is_alphabetic 逐字符对拍验证（936 个，含希腊字母变体，不含数字变体）。
local MATH_LETTERS = "𝐀𝐁𝐂𝐃𝐄𝐅𝐆𝐇𝐈𝐉𝐊𝐋𝐌𝐍𝐎𝐏𝐐𝐑𝐒𝐓𝐔𝐕𝐖𝐗𝐘𝐙𝐚𝐛𝐜𝐝𝐞𝐟𝐠𝐡𝐢𝐣𝐤𝐥𝐦𝐧𝐨𝐩𝐪𝐫𝐬𝐭𝐮𝐯𝐰𝐱𝐲𝐳𝐴𝐵𝐶𝐷𝐸𝐹𝐺𝐻𝐼𝐽𝐾𝐿𝑀𝑁𝑂𝑃𝑄𝑅𝑆𝑇𝑈𝑉𝑊𝑋𝑌𝑍𝑎𝑏𝑐𝑑𝑒𝑓𝑔𝑖𝑗𝑘𝑙𝑚𝑛𝑜𝑝𝑞𝑟𝑠𝑡𝑢𝑣𝑤𝑥𝑦𝑧𝑨𝑩𝑪𝑫𝑬𝑭𝑮𝑯𝑰𝑱𝑲𝑳𝑴𝑵𝑶𝑷𝑸𝑹𝑺𝑻𝑼𝑽𝑾𝑿𝒀𝒁𝒂𝒃𝒄𝒅𝒆𝒇𝒈𝒉𝒊𝒋𝒌𝒍𝒎𝒏𝒐𝒑𝒒𝒓𝒔𝒕𝒖𝒗𝒘𝒙𝒚𝒛𝒜𝒞𝒟𝒢𝒥𝒦𝒩𝒪𝒫𝒬𝒮𝒯𝒰𝒱𝒲𝒳𝒴𝒵𝒶𝒷𝒸𝒹𝒻𝒽𝒾𝒿𝓀𝓁𝓂𝓃𝓅𝓆𝓇𝓈𝓉𝓊𝓋𝓌𝓍𝓎𝓏𝓐𝓑𝓒𝓓𝓔𝓕𝓖𝓗𝓘𝓙𝓚𝓛𝓜𝓝𝓞𝓟𝓠𝓡𝓢𝓣𝓤𝓥𝓦𝓧𝓨𝓩𝓪𝓫𝓬𝓭𝓮𝓯𝓰𝓱𝓲𝓳𝓴𝓵𝓶𝓷𝓸𝓹𝓺𝓻𝓼𝓽𝓾𝓿𝔀𝔁𝔂𝔃𝔄𝔅𝔇𝔈𝔉𝔊𝔍𝔎𝔏𝔐𝔑𝔒𝔓𝔔𝔖𝔗𝔘𝔙𝔚𝔛𝔜𝔞𝔟𝔠𝔡𝔢𝔣𝔤𝔥𝔦𝔧𝔨𝔩𝔪𝔫𝔬𝔭𝔮𝔯𝔰𝔱𝔲𝔳𝔴𝔵𝔶𝔷𝔸𝔹𝔻𝔼𝔽𝔾𝕀𝕁𝕂𝕃𝕄𝕆𝕊𝕋𝕌𝕍𝕎𝕏𝕐𝕒𝕓𝕔𝕕𝕖𝕗𝕘𝕙𝕚𝕛𝕜𝕝𝕞𝕟𝕠𝕡𝕢𝕣𝕤𝕥𝕦𝕧𝕨𝕩𝕪𝕫𝕬𝕭𝕮𝕯𝕰𝕱𝕲𝕳𝕴𝕵𝕶𝕷𝕸𝕹𝕺𝕻𝕼𝕽𝕾𝕿𝖀𝖁𝖂𝖃𝖄𝖅𝖆𝖇𝖈𝖉𝖊𝖋𝖌𝖍𝖎𝖏𝖐𝖑𝖒𝖓𝖔𝖕𝖖𝖗𝖘𝖙𝖚𝖛𝖜𝖝𝖞𝖟𝖠𝖡𝖢𝖣𝖤𝖥𝖦𝖧𝖨𝖩𝖪𝖫𝖬𝖭𝖮𝖯𝖰𝖱𝖲𝖳𝖴𝖵𝖶𝖷𝖸𝖹𝖺𝖻𝖼𝖽𝖾𝖿𝗀𝗁𝗂𝗃𝗄𝗅𝗆𝗇𝗈𝗉𝗊𝗋𝗌𝗍𝗎𝗏𝗐𝗑𝗒𝗓𝗔𝗕𝗖𝗗𝗘𝗙𝗚𝗛𝗜𝗝𝗞𝗟𝗠𝗡𝗢𝗣𝗤𝗥𝗦𝗧𝗨𝗩𝗪𝗫𝗬𝗭𝗮𝗯𝗰𝗱𝗲𝗳𝗴𝗵𝗶𝗷𝗸𝗹𝗺𝗻𝗼𝗽𝗾𝗿𝘀𝘁𝘂𝘃𝘄𝘅𝘆𝘇𝘈𝘉𝘊𝘋𝘌𝘍𝘎𝘏𝘐𝘑𝘒𝘓𝘔𝘕𝘖𝘗𝘘𝘙𝘚𝘛𝘜𝘝𝘞𝘟𝘠𝘡𝘢𝘣𝘤𝘥𝘦𝘧𝘨𝘩𝘪𝘫𝘬𝘭𝘮𝘯𝘰𝘱𝘲𝘳𝘴𝘵𝘶𝘷𝘸𝘹𝘺𝘻𝘼𝘽𝘾𝘿𝙀𝙁𝙂𝙃𝙄𝙅𝙆𝙇𝙈𝙉𝙊𝙋𝙌𝙍𝙎𝙏𝙐𝙑𝙒𝙓𝙔𝙕𝙖𝙗𝙘𝙙𝙚𝙛𝙜𝙝𝙞𝙟𝙠𝙡𝙢𝙣𝙤𝙥𝙦𝙧𝙨𝙩𝙪𝙫𝙬𝙭𝙮𝙯𝙰𝙱𝙲𝙳𝙴𝙵𝙶𝙷𝙸𝙹𝙺𝙻𝙼𝙽𝙾𝙿𝚀𝚁𝚂𝚃𝚄𝚅𝚆𝚇𝚈𝚉𝚊𝚋𝚌𝚍𝚎𝚏𝚐𝚑𝚒𝚓𝚔𝚕𝚖𝚗𝚘𝚙𝚚𝚛𝚜𝚝𝚞𝚟𝚠𝚡𝚢𝚣𝚤𝚥𝚨𝚩𝚪𝚫𝚬𝚭𝚮𝚯𝚰𝚱𝚲𝚳𝚴𝚵𝚶𝚷𝚸𝚹𝚺𝚻𝚼𝚽𝚾𝚿𝛀𝛂𝛃𝛄𝛅𝛆𝛇𝛈𝛉𝛊𝛋𝛌𝛍𝛎𝛏𝛐𝛑𝛒𝛓𝛔𝛕𝛖𝛗𝛘𝛙𝛚𝛜𝛝𝛞𝛟𝛠𝛡𝛢𝛣𝛤𝛥𝛦𝛧𝛨𝛩𝛪𝛫𝛬𝛭𝛮𝛯𝛰𝛱𝛲𝛳𝛴𝛵𝛶𝛷𝛸𝛹𝛺𝛼𝛽𝛾𝛿𝜀𝜁𝜂𝜃𝜄𝜅𝜆𝜇𝜈𝜉𝜊𝜋𝜌𝜍𝜎𝜏𝜐𝜑𝜒𝜓𝜔𝜖𝜗𝜘𝜙𝜚𝜛𝜜𝜝𝜞𝜟𝜠𝜡𝜢𝜣𝜤𝜥𝜦𝜧𝜨𝜩𝜪𝜫𝜬𝜭𝜮𝜯𝜰𝜱𝜲𝜳𝜴𝜶𝜷𝜸𝜹𝜺𝜻𝜼𝜽𝜾𝜿𝝀𝝁𝝂𝝃𝝄𝝅𝝆𝝇𝝈𝝉𝝊𝝋𝝌𝝍𝝎𝝐𝝑𝝒𝝓𝝔𝝕𝝖𝝗𝝘𝝙𝝚𝝛𝝜𝝝𝝞𝝟𝝠𝝡𝝢𝝣𝝤𝝥𝝦𝝧𝝨𝝩𝝪𝝫𝝬𝝭𝝮𝝰𝝱𝝲𝝳𝝴𝝵𝝶𝝷𝝸𝝹𝝺𝝻𝝼𝝽𝝾𝝿𝞀𝞁𝞂𝞃𝞄𝞅𝞆𝞇𝞈𝞊𝞋𝞌𝞍𝞎𝞏𝞐𝞑𝞒𝞓𝞔𝞕𝞖𝞗𝞘𝞙𝞚𝞛𝞜𝞝𝞞𝞟𝞠𝞡𝞢𝞣𝞤𝞥𝞦𝞧𝞨𝞪𝞫𝞬𝞭𝞮𝞯𝞰𝞱𝞲𝞳𝞴𝞵𝞶𝞷𝞸𝞹𝞺𝞻𝞼𝞽𝞾𝞿𝟀𝟁𝟂𝟄𝟅𝟆𝟇𝟈𝟉𝟊𝟋"

local pool_cache = nil

local function push_range(pool: { string }, lo: number, hi: number)
	for c = lo, hi do
		table.insert(pool, utf8.char(c))
	end
end

-- 双方一律数字优先，其次字母及变体，最后 CJK/谚文（旧 label_pool）
local function label_pool(): { string }
	if pool_cache ~= nil then
		return pool_cache
	end
	local pool = {}
	push_range(pool, 0x31, 0x39) -- '1'..='9'
	table.insert(pool, "0")
	push_range(pool, 0xFF11, 0xFF19) -- 全角 '１'..='９'
	table.insert(pool, "０")
	push_range(pool, 0x2460, 0x2473) -- 带圈 '①'..='⑳'
	table.insert(pool, "⓪")
	push_range(pool, 0x2776, 0x277F) -- 实心圈 '❶'..='❿'
	push_range(pool, 0x2474, 0x2487) -- 括号数字 '⑴'..='⒇'
	push_range(pool, 0x41, 0x5A) -- A-Z
	push_range(pool, 0x61, 0x7A) -- a-z
	push_range(pool, 0xFF21, 0xFF3A) -- 全角 Ａ-Ｚ
	push_range(pool, 0xFF41, 0xFF5A) -- 全角 ａ-ｚ
	push_range(pool, 0x24B6, 0x24E9) -- 带圈 Ⓐ..ⓩ
	push_range(pool, 0x249C, 0x24B5) -- 括号小写 a-z
	push_range(pool, 0x1F110, 0x1F129) -- 括号大写 A-Z
	push_range(pool, 0x1F130, 0x1F149) -- 方框大写 A-Z
	for _, c in utf8.codes(MATH_LETTERS) do
		table.insert(pool, utf8.char(c))
	end
	push_range(pool, 0x4E00, 0x9FFF) -- CJK 统一汉字
	push_range(pool, 0xAC00, 0xD7A3) -- 谚文音节
	pool_cache = pool
	return pool
end

-- 整局内单调递增、永不复用（旧 next_label）
function core.next_label(s: any, team: string): string
	local used = {}
	for _, u in core.units_of(s, team) do
		used[u.label] = true
		for _, p in u.passengers do
			used[p.label] = true
		end
	end
	local pool = label_pool()
	local idx = s.next_label_seq[team] or 0 -- 0 基
	while idx < #pool and used[pool[idx + 1]] do
		idx += 1
	end
	local label
	if idx < #pool then
		label = pool[idx + 1]
	else
		-- 兜底：整个 Unicode 标量空间第一个未占用字符（跳过代理区）
		for c = 0x21, 0x10FFFF do
			if c < 0xD800 or c > 0xDFFF then
				local ch = utf8.char(c)
				if not used[ch] then
					label = ch
					break
				end
			end
		end
		assert(label ~= nil, "Unicode 标量空间已耗尽，无法分配唯一单位标签")
	end
	s.next_label_seq[team] = idx + 1
	return label
end

-- ---------------------------------------------------------------------------
-- 生成单位（unit.rs Unit::new_for + deployment.rs spawn/spawn_with_cargo）
-- ---------------------------------------------------------------------------

function core.new_unit(kind: any, team: string, pos: string, faction: string): any
	local rules = catalog.rules(kind, faction)
	return {
		kind = catalog.kind_json(kind),
		team = team,
		faction = faction,
		pos = pos,
		hp = catalog.max_hp(kind, faction),
		actions_left = catalog.action_count(kind),
		ammo = catalog.max_ammo(kind, faction),
		-- paid_recruit_cost: None（serde skip）
		label = "?",
		passengers = {},
		deployed = false,
		ad_uses = rules.shields,
		suppressed = false,
		suppression_stacks = 0,
		display_suppression = 0, -- 运行时字段，快照导出剥离
		flares = rules.flares,
		missile_ammo = catalog.max_missile_ammo(kind, faction),
		missile_mode = false,
		aa_ammo = catalog.max_aa_ammo(kind, faction),
		aa_mode = false,
		rooftop = false,
	}
end

function core.spawn(s: any, kind: any, team: string, pos: string, label: string)
	if not catalog.is_installed(kind) then
		return
	end
	local u = core.new_unit(kind, team, pos, core.faction_for(s, team))
	u.label = label
	if catalog.is_air(kind) then
		s.air_units[pos] = u
	else
		s.units[pos] = u
	end
end

-- 旧存档兼容：步兵战车载重调整（unit_rules.rs CargoMigration）
function core.change_type(old: any, new_kind: any): any
	local l = catalog.squad_loadout(old)
	if l ~= nil then
		return catalog.with_loadout(new_kind, l)
	end
	return new_kind
end

-- 只判兵种类别（不含重量）：cargo 可运载且载具 accepts 其 cargo_class（一律美制 rules）
function core.can_load_cargo(kind: any, cargo: any): boolean
	if catalog.stats(cargo, "Us").cargo_weight <= 0 then
		return false
	end
	local cls = catalog.rules(cargo).cargo_class
	for _, a in catalog.rules(kind).accepts do
		if a == cls then
			return true
		end
	end
	return false
end

local function clamp(v: number, lo: number, hi: number): number
	return math.max(lo, math.min(v, hi))
end

-- cargo: {(兵种, 血量)} 列表；hp = nil 表示载具满血（旧 spawn_with_cargo_hp）
function core.spawn_with_cargo_hp(s: any, kind: any, team: string, pos: string, label: string, cargo: { any }, hp: number?)
	local faction = core.faction_for(s, team)
	local u = core.new_unit(kind, team, pos, faction)
	u.label = label
	if hp ~= nil then
		u.hp = clamp(hp, 1, math.max(catalog.max_hp(kind, faction), 1))
	end
	-- 旧地图/存档兼容：历史满载 HP3 步兵统一换成 1 个机械化步兵班
	local r = catalog.rules(kind).legacy_cargo
	local migration = nil
	if r ~= nil and #cargo > 0 then
		local all_inf = true
		local weight = 0
		for _, pair in cargo do
			if not catalog.is_infantry(pair[1]) then
				all_inf = false
			end
			weight += catalog.stats(pair[1], "Us").cargo_weight
		end
		if all_inf and weight == r.weight then
			local repl = core.from_token(r.replacement)
			if repl ~= nil then
				migration = { repl, r.hp }
			end
		end
	end
	if migration ~= nil then
		local replacement, limit = migration[1], migration[2]
		if #cargo == 1 then
			local squad, chp = cargo[1][1], cargo[1][2]
			cargo = { { core.change_type(squad, replacement), math.min(chp, limit) } }
		else
			cargo = { { replacement, limit } }
		end
		core.elog(s, string.format(
			"⚠ %s 载重调整：旧搭载已改为 1 个%s",
			core.name_for(kind, faction),
			core.name_for(replacement, faction)
		))
	end
	if catalog.is_air(kind) then
		s.air_units[pos] = u
	else
		s.units[pos] = u
	end
	local used = 0
	local capacity = catalog.stats(kind, faction).capacity
	for _, pair in cargo do
		local c, chp = pair[1], pair[2]
		local w = catalog.stats(c, "Us").cargo_weight
		if not core.can_load_cargo(kind, c) or used + w > capacity then
			core.elog(s, string.format(
				"⚠ 战役地图：%s 无法搭载 %s，已忽略",
				core.name_for(kind, faction),
				core.name_for(c, faction)
			))
			continue
		end
		used += w
		local plabel = core.next_label(s, team)
		local p = core.new_unit(c, team, pos, faction)
		p.label = plabel
		p.hp = clamp(chp, 1, math.max(catalog.max_hp(c, faction), 1))
		p.actions_left = 0 -- 初始搭载等同登车状态：当回合不行动
		local carrier
		if catalog.is_air(kind) then
			carrier = s.air_units[pos]
		else
			carrier = s.units[pos]
		end
		if carrier ~= nil then
			table.insert(carrier.passengers, p)
		end
	end
end

-- 生成带初始搭载货物的单位（战役地图预置用）；货物满血按美制 max_hp（旧 c.max_hp()）
function core.spawn_with_cargo(s: any, kind: any, team: string, pos: string, label: string, cargo: { any })
	local full = {}
	for i, c in cargo do
		full[i] = { c, catalog.max_hp(c, "Us") }
	end
	core.spawn_with_cargo_hp(s, kind, team, pos, label, full, nil)
end


-- 招募点数（含步兵班武器加价；按装备体系）
function core.recruit_cost(u: any): number
	local k = core.kind_of(u)
	local base = catalog.stats(k, u.faction or "Us").recruit_cost
	local l = catalog.squad_loadout(k)
	if l ~= nil then
		base += catalog.profile("m", l.m).surcharge + catalog.profile("n", l.n).surcharge
	end
	return base
end

function core.team_cn(team: string): string
	if team == "Player" then return "玩家" end
	return "AI"
end

function core.opponent(team: string): string
	if team == "Player" then return "Ai" end
	return "Player"
end

-- 单位深拷贝（含搭载）
function core.copy_unit(u: any): any
	local c = {}
	for k, v in pairs(u) do
		if k == "passengers" then
			local ps = {}
			for i, p in ipairs(v) do ps[i] = core.copy_unit(p) end
			c[k] = ps
		elseif type(v) == "table" then
			local t = {}
			for k2, v2 in pairs(v) do t[k2] = v2 end
			c[k] = t
		else
			c[k] = v
		end
	end
	return c
end

function core.side_of(team: string): number
	if team == "Player" then return 0 end
	return 1
end

return core
