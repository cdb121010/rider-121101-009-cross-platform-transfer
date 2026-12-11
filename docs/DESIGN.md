# 跨平台骑手保障转接控制 — 设计说明

模块顶层：`xfer_guard_top`（`rtl/xfer_guard_top.v`），可综合 Verilog-2005。
验证入口：`sh verify.sh`（编译、7 个自检场景、既有样例回放、Yosys 综合、报告）。

## 1. 需求到机制的映射

| 需求 | 实现位置 | 验证场景 |
|---|---|---|
| 转接编号 16 位、含 8 位世代 | `xfer_table.xid_r[15:0]`，高 8 位即 `gen`；全 ID 作 CAM 键 | pwr 用 `0x0109`(G1) 与 `0x020A`(G2) |
| 六类转接结果 | 状态编码 `REQ/WAITBOTH/ACTIVE/SETTLED/REJECTED`，查询未命中即“未申请” | 全部 7 场景覆盖六态 |
| 转出清单：最后有效班次 + ≤4 待结事项 | type1 头拍携带 `last_shift_t/shift_count/n_items`；type8 描述拍逐项写事件号与结案位 | trace_normal/boundary、happy、overlap、pwr |
| 转入返回接受与生效业务时间 | type2 action=1，`ing_time` 即转入承诺的生效决定值 `t_eff`，原样锁存 | happy/skew/order |
| 转出最终确认 | type3，携带转出确认界线 `t_out` | 所有主流程 |
| 双方齐备才提交生效边界 | `commit_by_accept/commit_by_confirm`；`t_commit=t_eff`（接受决定值） | happy、skew、order |
| 接收侧时钟慢不得改变生效时间 | 双方业务时间基 `biz_timebase` 由可配置分频 tick 驱动；提交值取自消息携带的 `t_eff`，从不以本地计数器重算 | skew（`in_div=11`，120 周期后 `time_in=11`，边界仍为 1000） |
| 跨域时间范围重叠，新事件等待明确归属 | 重叠条件 `t_out > t_eff` 且 `t_eff ≤ t_ev ≤ t_out` → 入 `ov_hold`；`dec_*` 显式裁定后才出终局路由 | overlap、hf（256 事件全重叠） |
| 不重复申请 | `dedup_tbl` 按事件号在首次到达即登记（含“待定”处置）；重复提交回显既有处置，不再入队/建单 | overlap、happy、trace_boundary、hf |
| 旧职业伤害继续由原承接端处理；转接不重挂旧事件 | 旧事项清单挂在原世代记录上；type4 结案回执按全局事件号查回 `{世代,槽位}`；REJECTED 世代的新事件直接归 OLD | trace_normal（事件2 落在 xid5 而非 xid8）、boundary、pwr（702 归 G1 旧端） |
| 部分结清：历史回执有效，剩余留原端 | 每项 `closed` 位 + 每世代 `open_cnt`；重复结案幂等计数 `dbg_close_dup`；最后一项关闭且 ACTIVE → SETTLED | happy（101 重复回执 + 102..104）、boundary（关 event4，4 剩 3） |
| 操作员按转接编号查双方时间界线与未结数 | `qry_*` 请求/响应通道：`t_out/t_in(t_eff)/t_commit`、`old_total/old_open`、吊销位、逐项回读 | 每场景均查询断言 |
| 断电恢复后迟到确认/撤销关联原世代、不覆盖后续转接 | 表以完整 16 位 ID 索引；`rel_*` 上下文恢复口可重载世代记录；迟到消息只写原记录 | pwr（复位→重载 G1→建 G2→迟到 G1 撤销+确认→G2 字段不变） |
| 可改写双方时钟、接受、撤销、事件顺序 | TB 中 `out_div/in_div`、`beat()` 任务、`do_dec()`；场景含确认先于接受、事件先于清单、接受后撤销 | skew、overlap、boundary |
| 同一次高频输入测最大在途与一拍一事件 | scen=7 单条 275 拍连续流；`dbg_inflight` 高水位 + `ing_ready` 逐拍采样 | hf：275/275 接收、0 拍 ready 低、峰值在途 273 |
| 实际综合产品顶层 | `sh run.sh synth xfer_guard_top rtl/*.v`（含 `$dlatch/$adlatch` 断言与 `check -assert`） | `build/netlist.json`、`build/synth.log` |

## 2. 模块结构

```
rtl/
  biz_timebase.v      # 一侧平台的业务时间计数器，tick 为可改写的单位脉冲
  hold_table.v        # hold_table：随机访问待定/重叠事件数组；dedup_tbl：事件去重表
  xfer_table.v        # 32 个转接世代记录 + 每世代 4 项旧事项 + 3 个组合 CAM 读口
  xfer_guard_top.v    # 顶层：解码、裁定 FSM 风格时序引擎、grant/route/query/dec/rel/调试计数
sim/
  tb_xfer_guard.v      # 7 个 plusarg 自选自检场景 + 两份官方样例 ROM 回放适配
tools/run_verify.py   # 编译/仿真/回放/综合/报告编排
verify.sh             # 上述流程的 POSIX shell 入口
```

设计为单核心时钟 `clk` 的同步系统；两个平台域用**两条独立可配置的业务时间基**建模
（`tick_out/tick_in` 脉冲间隔可在 TB 中改写，等价于两侧时钟频率/相位不同）。
所有跨域关键值（生效界线）都是消息携带的业务时间，硬件只做锁存与比较，
因此接收侧时间基慢不会改变裁定边界。若集成到真正多时钟 SoC，侧接口可在
`ing_*`/`qry_*` 外再包标准两级同步/异步握手，核心裁定逻辑不变。

## 3. 状态机

```
                 manifest/type1 (新 xid) 或 type6 申请
   NONE ───────────────────────────────────────────────► REQ(等待接受)
                                                          │  type2 accept(B=1)
                                                          ▼
                                              WAITBOTH(等待双方确认)
                          type3 confirm 先到 ◄────────────┤
                          （仅一方时同为 WAITBOTH）        │ 另一方齐备且未撤销
                                                          ▼
                                          commit: t_commit = accept.t_eff
                          open_old==0 ? SETTLED(完全结清) : ACTIVE(生效但旧事项未结)
                                                          │ 最后一项旧事项结案
                                                          ▼
                                                     SETTLED
   任意未提交阶段收到 type2 revoke(B=2，整单撤销) ──────► REJECTED(被拒，终态归档)
   REJECTED 后迟到的 confirm/revoke 仍写入该世代的双方界线归档，但状态不复活；
   已生效后收到整单撤销只置 revafter 审计位（本工程的“先接受后撤销一项权益”
   由 type2 action=3 带权益号的 benefit-revoke 建模，只累加 benrev，不改转接态）。
```

六类结果与查询输出一一对应：查询未命中 = 未申请；`REQ=1`；`WAITBOTH=2`；
`ACTIVE=3`；`SETTLED=4`；`REJECTED=5`。

## 4. 生效边界与新事件归属（核心裁定）

对每个 type5 现场事件（`xid=ing_a, ev=ing_b, t_ev=ing_time`）：

1. 事件号先查 `dedup_tbl`：命中则直接回显首次裁定（`route_dup=1`），不再分配任何资源。
2. 查世代记录：
   - 无记录或状态 `REQ/WAITBOTH` → 入 `pend_hold`，回 `route_owner=PEND`（已受理、待边界）。
   - `REJECTED` → 直接 `OLD`（新平台方案不存在，事件留在原承接端）。
   - `ACTIVE/SETTLED`，记 `T=t_commit`、`C=t_out`（转出确认切割界线）：
     - `C > T`（两区间重叠）且 `T ≤ t_ev ≤ C` → 入 `ov_hold`，回 `OV`，等待 `dec_*` 明确裁定；
     - `t_ev < T` → `OLD`，保障号 `{OUT_PLAT, xid, 8'h00}`；
     - 其余（含 `t_ev > C` 或无重叠时 `t_ev ≥ T`）→ `NEW`，保障号 `{IN_PLAT, xid, 8'h01}`。
3. 后台扫描器每周期检查一个 `pend_hold` 槽：世代已提交则按同一规则终局路由或
   转入 `ov_hold`；`dec_*` 每周期可裁定一个 `ov_hold` 事件并产生终局路由。
4. 终局路由同时更新去重表为 `done=1 + 最终 owner`；之后重复提交返回同一结果。

边界等值按“重叠包含端点”保守处理：`t_ev==T` 或 `t_ev==C` 在重叠时一律等待裁定。

## 5. 保障编号下发

世代提交当周期产生一个 `grant_valid` 单拍脉冲（每世代恰好一次）：
`grant_prot_no = {IN_PLAT_ID[7:0], xid[15:0], 8'h01}`，
`grant_dst=2'b11` 表示同时扇出给接案设备（bit0）与补贴设备（bit1），
并携带 `grant_xid` 与不可变的 `grant_eff_time`。旧端路由使用
`{OUT_PLAT_ID, xid, 8'h00}`，使两端编号可追溯、不串号。

## 6. 资源边界与吞吐

- 世代表 `XFER_MAX=32`（索引 5 bit）；每世代旧事项 4 项。
- 待定数组 `PEND_DEPTH=64`；重叠数组 `OV_DEPTH=512`；去重表 `DEDUP_DEPTH=512`。
- 入口每拍消费一个 beat；`ing_ready` 仅在“新世代表满 / 事件所需持有数组满 /
  去重表满 / 事项拍找不到世代”时拉低，其余情况恒高。
- 高频场景（275 拍连续流：1 个重叠世代建立 + 16 个新转接申请 + 256 个
  重叠事件）实测：`accepted=275`、`cycles=275`、`ready_low_cycles=0`、
  `drop=0`、峰值在途 `max_inflight=273 = 17 个世代记录 + 256 个重叠持有`，
  接收率 1.000 事件/拍。随后 256 个显式裁定全部完成，`ov_count` 归零。

## 7. 断电恢复模型

产品提供 `rel_valid/rel_idx/rel_field[2:0]/rel_data[31:0]` 上下文恢复口，
供终端固件从非易失存储逐字段重载世代表（字段布局见 `xfer_table.v` 的
`case(rl_field)`：0 头/状态/ID、1 标志与计数/平台、2 接受时间、3 转出界线、
4 提交时间、5/6 四项事件号、7 结案位图与班次计数）。测试 `sc_pwr` 先运行
G1（`0x0109`，清单+接受，未确认），再拉低 `rst_n` 做完整复位，经恢复口
重建 G1，然后建立 G2（`0x020A`）并生效，最后注入迟到的 G1 撤销与确认：
断言二者只改写 G1（→REJECTED、`t_out=1200` 归档、旧事项 701 仍开），
G2 的状态/边界/grant 完全不变，且 G2 生效后的事件 601 使用 G2 新编号、
G1 的事件 702 仍归旧端。

## 8. 综合说明

`sh run.sh synth xfer_guard_top rtl/biz_timebase.v rtl/hold_table.v rtl/xfer_table.v rtl/xfer_guard_top.v`
使用 Yosys 0.23 通用单元流程，`proc` 后执行
`select -assert-none t:$dlatch t:$adlatch`（无意外锁存器）、
`synth -top`、`check -assert` 并写出 `build/netlist.json`。RTL 全部为
可综合时序/组合逻辑，无 `initial` 行为（除 TB/ROM）、无 SystemVerilog。
