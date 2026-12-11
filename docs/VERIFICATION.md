# 验证报告（执行记录）

复现：`sh verify.sh`（或 `make verify`）。产物：

- `build/sim/scen1.log … scen7.log`：各场景完整自检输出；
- `build/sim/compile.log`：编译警告（仅数组 `@*` 敏感与 timescale 继承提示）；
- `build/sim/replay_normal.log`、`replay_boundary.log`：官方 fixture 回放；
- `build/synth.log`（`run.sh synth` 写入）、`build/netlist.json`：综合网表；
- `build/metrics.json`、`build/VERIFY_REPORT.md`：编排器生成的机器/人读报告。

工具：Icarus Verilog 11.0、Yosys 0.23、POSIX shell、Python 3.11（仅标准库）。

## 1. 自检场景结果（本次运行）

每个场景结束时还执行 4 条结构不变量检查（DUT 上报的 pend/ov/dedup/table
占用计数必须等于内部有效槽位数），故下表“断言数”含这 4 条。另有独立存储
原语单元测试 `sim/tb_hold_unit.v`（19 条断言，覆盖 hold_table 同时
alloc+remove 的计数净值、槽位复用、查找/窥视/排空，以及 dedup 增查改/复位），
日志 `build/sim/unit_hold.log`。

| SCEN | 场景 | 断言数 | 结果 | 覆盖的关键要求 |
|---:|---|---:|---|---|
| 1 | `trace_normal`（官方 normal.hex） | 21 | PASS | 六态中的未申请/等待接受/完全结清；xid5 旧清单与 xid8 握手隔离；事件2 结案只落 xid5；grant 编号 `0x08000801` |
| 2 | `trace_boundary`（官方 boundary.hex） | 25 | PASS | 接受→重叠事件挂起→第二次转接 xid10→迟到撤销 xid9→迟到确认归档→关 event4（4 剩 3）→查询双方界线 14/48；事件7 终归旧端；重复提交去重 |
| 3 | `happy` | 27 | PASS | 边界 `T=1000/C=900` 无重叠；t=500/950 归旧、t=1000/1500 归新；pending 事件经扫描器终局；4 项旧事项部分+全部结清（重复回执幂等）；late shift 计数；重复事件不二次 grant |
| 4 | `skew` | 16 | PASS | `in_div=11/out_div=2` 下约 220 拍后 `time_out=64, time_in=11`（接收侧时钟确实慢），提交边界仍为接受决定值 1000，再等 100 拍不变；确认先于接受时提交值取接受时间 800、转出界线 500 保留 |
| 5 | `overlap` | 28 | PASS | 重叠区间 `[1000,1300]` 端点包含：402/403/404 挂 OV、401 旧、405 新；挂起期重复 403 不增队列；三次显式裁定分别归旧/新/旧；未知裁定 `dec_miss`；终态后重复返回同一 owner；事件先于清单到达也能在提交后归旧 |
| 6 | `pwr` | 27 | PASS | 完整复位 + `rel_*` 重载 G1 `0x0109` 上下文；新建 G2 `0x020A` 生效；迟到 G1 撤销→REJECTED、迟到 G1 确认→`t_out=1200` 仅归档 G1；G2 状态/边界/grant 不变；G2 事件 601 用 `0x08020A01`，G1 事件 702 用 `0x09010900` |
| 7 | `hf` | 12 | PASS + 指标 | 见下 |

合计 **156 条场景断言 + 19 条存储单元断言全部通过**，所有 `vvp` 进程退出码
均为 0（TB 使用 `$finish_and_return`）；官方
`run.sh replay normal|boundary` 分别得到 `input_records=5/8`。

## 2. 高频转接输入测量（SCEN=7，同一次输入同时测两项）

输入是**一条连续流**（TB 中每个 negedge 换拍，DUT 在下一个 posedge 消费，
即一拍一事件）：

- 3 拍建立重叠世代 `0x0F09`：manifest(n=0,t=100) → accept(B=1,t=1000) →
  confirm(t=1200)，形成重叠 `[1000,1200]` 并提交；
- 16 拍连续第二次/并行转接申请 `0x0100..0x010F`（type6）；
- 256 拍连续现场事件 `ev=1001..1256`，`t_ev=1100` 全部落在重叠区。

`METRIC` 行（原样）：

```
METRIC scen=hf total_beats=275 accepted=275 cycles=275 ready_low_cycles=0 \
       max_inflight=273 max_xfer_used=17 max_pend=0 max_ov=256 \
       final_ov=256 drop=0 route_count=256
```

结论：

- **一拍一事件接收能力**：275 拍输入被全部接收（`accepted=275`，
  `dbg_accept_beats=275`），突发期间 `ing_ready` 每拍为高
  （`ready_low_cycles=0`），无丢弃（`drop=0`），实测接收率 **1.000 事件/拍**。
- **最大在途状态**：TB 逐拍采样 `dbg_inflight = 世代记录数 + pend 持有 +
  ov 持有`，高水位 **273**（= 17 个在表世代 `0x0F09 + 16` 个申请 +
  256 个重叠待裁定事件），与终态计数一致；`max_xfer_used=17`、`max_ov=256`。
- 突发后通过 `dec_*` 以每拍一个裁定排空 256 个重叠事件（奇偶交替归新/旧），
  256 条终局路由的 owner 逐条比对全部正确，`dbg_ov_count` 归零。

容量参数（可按产品规模改写）：`XFER_MAX=32`、`PEND_DEPTH=64`、
`OV_DEPTH=512`、`DEDUP_DEPTH=512`。本次峰值未触顶；`ing_ready` 在结构满时
会按类型反压，`dbg_drop` 用于任何不可能溢出的计数。

## 3. 跨域生效边界核对要点

1. 提交时刻只在“转入接受标志”与“转出最终确认标志”同时具备时发生，
   与两条消息到达顺序无关（scen4 两个子序都验证）。
2. `t_commit` 恒等于接受消息携带的生效业务时间 `t_eff`：
   - 正常序：accept t=1000、confirm t=900/1200/700 等，查询 `t_commit=1000`；
   - 乱序（confirm 先 t=500，accept 后 t=800）：`t_commit=800`；
   - 慢接收时钟（`time_in` 墙钟计数仅 11）不改变该值，再经过 100 拍仍为 1000。
3. 重叠判定只用业务时间比较；端点包含且需显式裁定；非重叠按
   `t_ev < t_commit → 旧端，否则新端`（`C< T` 的空档也保守归旧）。
4. 边界提交后对已路由结果不可变；迟到的旧世代确认只更新该世代归档界线，
   不重算 `t_commit`、不影响已发 grant 与去重结果。

## 4. 旧事项清单与新事件归属核对

- 清单逐项携带事件号与结案位，最多 4 项；结案回执按事件号全局定位
  `{世代,槽位}`，与转接握手用的 xid 解耦（normal 样例中 type1 的 A=5 与
  握手 A=8 不同，回执 A=2 仍正确进入 xid5 清单）。
- 部分结清：happy 关 101（含重复回执）后继续关 102/103/104，
  状态在最后一项关闭时 `ACTIVE→SETTLED`；boundary 关 event4 后
  `open=3` 且世代仍 REJECTED（旧事项继续留原端处理）。
- 新事件归属由提交边界/重叠裁定决定，路由输出携带对应平台保障编号；
  同一事件号重复提交（含挂起期与终局后）只产生一次申请，去重表回显处置。

## 5. 综合

`sh run.sh synth xfer_guard_top rtl/biz_timebase.v rtl/hold_table.v
rtl/xfer_table.v rtl/xfer_guard_top.v` 在 Yosys 0.23 下：

- `hierarchy -check -top xfer_guard_top` 通过；
- `proc` 后 `select -assert-none t:$dlatch t:$adlatch` 通过（无意外锁存器；
  开发中曾因嵌套循环整数变量被推断出一个 `$dlatch`，已改为扁平扫描消除）；
- `synth -top`、`check -assert` 通过，写出 `build/netlist.json`；
- 顶层网表含组合/时序单元与 4 个参数化子模块实例（`xfer_table`、
  两个 `hold_table` 实例、`dedup_tbl`、两个 `biz_timebase`）。

最终一次由 `sh verify.sh` 驱动的综合结果以 `build/VERIFY_REPORT.md` 与
`build/metrics.json` 为准（本文件记录的断言与指标在最终代码上复跑一致）。

## 6. 改写工程的入口

- 时钟速率：TB 中修改 `out_div`/`in_div`（每个值表示多少个核心周期产生一个
  业务时间脉冲；1 = 每拍）。
- 接受/撤销：`beat(2, xid, 1, t, 0)` 接受；`beat(2,xid,2,t,0)` 整单撤销；
  `ing_b[1:0]=3` + 高字节权益号为单项权益撤销。
- 事件顺序：在 `sim/tb_xfer_guard.v` 场景任务中重排 `beat/do_dec` 调用，
  或新增 `+SCEN=8` 场景；`tools/run_verify.py` 的 `SCENARIOS` 表同步登记。
- 号码/范围/容量：DUT 参数 `OUT_PLAT_ID/IN_PLAT_ID/XFER_MAX/PEND_DEPTH/
  OV_DEPTH/DEDUP_DEPTH`；样例 hex 可在项目外替换后用 `trace_rom` 重放。
