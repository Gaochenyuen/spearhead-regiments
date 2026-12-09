# 差分测试

旧仓库 `../../spearhead-regiments` 为只读 oracle。

| 脚本 | 覆盖 |
|---|---|
| `harness.py --selftest-old` | oracle 驱动自检（create/query/update ABI 语义） |
| `harness.py --ops seq.json [--strict]` | 自定义操作序列对拍 |
| `test_state.py` | new_custom_deploy 快照（5 种子） |
| `test_r1.py` | R1：create/视野/幽灵/标签池/spawn（699 项） |
| `test_persist.py` | 新版 lbo-save 存读一致/续玩 RNG/旧档与坏版本拒绝 |
| `test_content.py`（待补） | catalog/maps dump 对拍（当前经 oracle --dump-catalog/--dump-maps + eval dump 手工跑） |
| `oracle/`（Rust crate） | 算子内核差分：`cargo run --release`（200 随机世界）；`--dump-catalog`/`--dump-maps` 导出旧版内容 |

规范化规则（harness.canonicalize/diff）：递归键排序；null≡缺失键；空 {}≡空 []≡缺失（serde skip 语义）。

内容对拍复现：
```bash
/home/qiruigao/spearhead-regiments/target/release/hexfield-oracle --dump-catalog > /tmp/old_catalog.json
printf '{"id":1,"op":"command","name":"content_debug","args":{}}\n' | \
  /home/qiruigao/spearhead-regiments/target/debug/lbo headless --game game --data . > /tmp/new_catalog_reply.json
# 同理 maps：--dump-maps / eval content.test_maps dump=true
```
