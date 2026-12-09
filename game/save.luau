-- 存档/日志一体文件（新版唯一格式）。
--
-- 文件结构：
-- {
--   "format": "lbo-save",
--   "version": 1,
--   "meta":   { "seed", "turn", "phase", "winner", "event_count", "map" },
--   "state":  { ...完整对局状态，含 event_log / battle_events（即日志）... }
-- }
--
-- 旧版（spearhead-regiments）存档不再支持：缺少 format 头或版本不符一律拒绝。

local maps = require("content.maps")

local save = {}

save.FORMAT = "lbo-save"
save.VERSION = 1

function save.encode(s)
	return {
		format = save.FORMAT,
		version = save.VERSION,
		meta = {
			seed = s.seed,
			turn = s.turn,
			phase = s.phase,
			winner = s.winner,
			event_count = #(s.event_log or {}),
			battle_events = #(s.battle_events or {}),
			map = if s.custom ~= nil then s.custom.name else s.level,
		},
		state = s,
	}
end

-- 返回 state；非法/旧版存档返回 nil, err
function save.decode(json)
	if type(json) ~= "table" then
		return nil, "存档格式错误：不是 JSON 对象"
	end
	if json.format ~= save.FORMAT then
		return nil, "不支持的存档：缺少 lbo-save 头（旧版存档不再支持）"
	end
	if json.version ~= save.VERSION then
		return nil, string.format("不支持的存档版本：%s（当前支持 %d）",
			tostring(json.version), save.VERSION)
	end
	local s = json.state
	if type(s) ~= "table" then
		return nil, "存档缺少 state"
	end
	if s.ui_events == nil then s.ui_events = {} end
	if s.custom ~= nil then s.custom = maps.normalize(s.custom) end
	if s.deployed_platoons == nil then s.deployed_platoons = {} end
	return s
end

return save