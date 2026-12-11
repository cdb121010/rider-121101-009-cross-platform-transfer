# 流动骑手跨平台保障转接的生效与旧单结清

用于新型就业形态服务权益终端的数字硬件工程：可综合 Verilog 实现的跨平台转接
控制顶层 `xfer_guard_top`，以及可改写双方时钟、接受/撤销与事件到达顺序的
自检验证工程。

`protocol.md` 说明接口信息和合成来件。`samples` 中的输入为本地合成事件，可替换为其他号码、时序及有效范围。环境需 Icarus Verilog 11.0、Yosys 0.23 和 POSIX shell。

运行 `sh run.sh replay normal` 或 `sh run.sh replay boundary` 可重放官方来件并查看 `build/input.vcd`。`sh run.sh synth-fixture` 仅综合非产品输入 ROM，以检查工具入口。

产品 RTL 完成后可用 `sh run.sh synth <顶层模块名> <Verilog 源文件列表>` 检查层级、意外锁存器和综合网表。此入口不会替代产品功能验证。

---

## 产品交付

- 顶层：`rtl/xfer_guard_top.v`（`xfer_guard_top`），配套
  `rtl/xfer_table.v`（16 位含 8 位世代的转接记录表、每世代 ≤4 项旧事项）、
  `rtl/hold_table.v`（重叠/待定持有数组与事件去重表）、
  `rtl/biz_timebase.v`（可改写 tick 的双方业务时间基）。
- 功能覆盖：六类转接结果（未申请 / 等待接受 / 等待双方确认 /
  已生效但旧事项未结清 / 完全结清 / 被拒）；双方齐备才提交不可变生效边界
  （取转入接受携带的业务决定时间，接收侧时钟慢不改变它）；重叠时间窗事件
  挂起并等待显式归属裁定；事件号去重防止重复申请；旧事项与结案回执永远留在
  原承接端；部分结清后历史回执有效、剩余项不迁移；按转接编号查询双方最后
  确认时间界线与未结数量；断电恢复后迟到确认/撤销经上下文恢复口关联原世代，
  不覆盖后续再次转接记录；保障编号一次性扇出给接案与补贴设备。
- 设计与映射细节：`docs/DESIGN.md`、`docs/PROTOCOL_MAPPING.md`；
  执行证据：`docs/VERIFICATION.md` 与生成的 `build/VERIFY_REPORT.md`。

## 一键验证

```sh
sh verify.sh            # 编译 + 7 个自检场景 + 官方样例回放 + Yosys 综合 + 报告
# 或： make verify
```

七个 `+SCEN` 场景（`sim/tb_xfer_guard.v`，共 156 条自检断言，含每场景的
占用计数结构不变量）外加 `sim/tb_hold_unit.v` 存储原语单元测试（19 条）：

| SCEN | 内容 |
|---:|---|
| 1 | 回放 `samples/normal.hex`：多世代隔离、旧清单归属、SETTLED/REQ/未申请 |
| 2 | 回放 `samples/boundary.hex`：接受→重叠事件→第二次转接→迟到撤销/确认→部分结案→查询 |
| 3 | 正常边界、新旧归属、pending 扫描、部分/全部结清、重复回执、迟到班次、去重 |
| 4 | 接收侧慢时钟（div=11）边界不变；确认先于接受的顺序改写 |
| 5 | 重叠区间端点、显式裁定、重复提交抑制、事件先于清单 |
| 6 | 复位 + NVM 上下文重载；迟到 G1 撤销/确认不覆盖 G2 |
| 7 | 同一条 275 拍高频输入：275/275 接收（1.000 事件/拍，ready 无拉低），最大在途 273（17 世代 + 256 重叠持有） |

单场景手动运行：

```sh
iverilog -g2005 -o build/tb_xfer.vvp \
  rtl/biz_timebase.v rtl/hold_table.v rtl/xfer_table.v rtl/xfer_guard_top.v \
  fixture/trace_rom.v sim/tb_xfer_guard.v
vvp build/tb_xfer.vvp +SCEN=7
```

## 实际综合产品顶层

```sh
sh run.sh synth xfer_guard_top \
  rtl/biz_timebase.v rtl/hold_table.v rtl/xfer_table.v rtl/xfer_guard_top.v
# 产物：build/netlist.json、build/synth.log；含 $dlatch/$adlatch 断言与 check -assert
```

本次最终代码的验证结果：7/7 场景 PASS（156 条断言，含占用计数不变量）、
存储原语单元测试 19/19 通过、官方样例回放记录数 5/8、产品顶层综合 rc=0
且无意外锁存器（详见 `build/VERIFY_REPORT.md`、`build/metrics.json`
与 `docs/VERIFICATION.md`）。
