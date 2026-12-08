-- 算子绑定冒烟测试（由宿主 command 分发调用）
local M = {}
function M.run()
	-- grid：3x3，中心森林
	local g = ops.grid.new(3, 3)
	-- cells 行优先；给 (1,1) 偏移格加森林标志
	local idx = 1 * 3 + 1 + 1
	g.cells[idx].flags = ops.grid.flags.FOREST
	assert(ops.grid.move_cost({ grid = g, hex = "1,1" }) == 2, "forest cost")
	-- hex 距离
	assert(ops.hex.distance(0, 0, 2, -1) == 2, "hex distance")
	-- rng：种子 42 的确定性
	local s1 = ops.rng.new(42)
	local s2 = ops.rng.new(42)
	local a = ops.rng.range_i32(s1, 0, 100)
	local b = ops.rng.range_i32(s2, 0, 100)
	assert(a == b, "rng determinism")
	assert(s1.word_pos == s2.word_pos and s1.word_pos > 0, "rng state advances")
	-- reachable：预算 2，从 "0,0"
	local occ = { ground = {}, air = {} }
	local r = ops.path.reachable({ grid = g, from = "0,0", budget = 2, occupancy = occ })
	assert(#r.hexes > 0, "reachable nonempty")
	-- batch los
	local bl = ops.batch.los({ grid = g, pairs = { { from = "0,0", to = "2,0" } }, smoke = {} })
	assert(#bl == 1, "batch los len")
	return { ok = true, rng_sample = a, reachable = #r.hexes }
end
return M
