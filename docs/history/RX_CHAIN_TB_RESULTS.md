# RX_CHAIN_TASKS TB 验证与问题记录

归档说明：以下记录 2026 年 9 月的验证、故障与实现证据。当前用法见 [仿真手册](../../Sim/README.md)。

日期：2026-09-08。范围为 `RX_CHAIN_TASKS.md` 第 6 节及
`RX_CHAIN_SPEC.md` 第 13、14 节。本轮保留当前 DSP RTL、环路参数、
规范、PS/BD/DMA 和板级顶层，仅补充测试、运行入口和诊断。

## 验证方法与复现

九个任务 TB 均为自检查测试。运行入口收集所有用例失败，任何 HDL
`Error` / `Fatal` / `[FAIL]`、缺少 `[PASS]` 或覆盖不足均返回非零。
日志内出现 payload `[PASS]` 不会覆盖此前的 IP 错误。

```powershell
# 真实 IP / RTL 单元矩阵
python Tool/python/check_rx_chain.py --tests frontend,ddc,filters,agc,farrow,timing,carrier,sync

# 完整端到端矩阵；DDS 仍为真实 IP，FIR 使用经过对照的快速仿真模型
python Tool/python/check_rx_chain.py --tests end2end --fast-fir

# 真实 FIR 端到端单例：非常慢，按已有 ideal 约 6 小时预留超时
python Tool/python/check_rx_chain.py --tests end2end --case end2end_ideal --timeout 60000

# 两个主要问题的短复现
python Tool/python/check_rx_chain.py --tests filters
python Tool/python/check_rx_chain.py --tests carrier --case carrier_15000_67_1000
```

默认入口使用真实 DDS/FIR 模型。`--fast-fir` 是明确选择的仿真加速选项，
不是完整厂商 IP 端到端验收的替代证明，也不进入综合 sources。
它读取当前 COE/MIF，检查对称系数 packing、抽取比、输出位宽和无 reset
配置；每次运行先用 `tb_rx_fir_model_equivalence.v` 与两个真实 IP
逐周期对照，再允许在长矩阵中使用。对照失败时直接停止。

本轮对照通过：186 个 decim 输出、139 个 RRC 输出，全精度数值和 valid
时刻全部一致。覆盖脉冲、满幅正负值、随机历史、连续抽取、非 10 整数倍
位置的输入空洞、RRC 稀疏 valid、暂停后续传和尾部排空。
模型没有修改 wrapper 的错误 valid 门控，因此也复现了同一个尾样本丢失。
这是一组有限向量上的一致性验证，不是 IP 全配置的形式等价证明。

证据目录（均位于 `artifacts/rx_chain_regression/`，不入库）：

- `20260908_100523`：真实 IP 单元矩阵。之后启动的真实 FIR ideal 因预计
  约 6 小时主动中止，**本轮该端到端运行不计通过**。
- `20260908_101226`：加入诊断后的真实 FIR 测试和全部 14 个 carrier 场景。
- `20260908_102015_929864`：快速 FIR 的真实 IP 对照、filter 复现和首轮
  端到端矩阵。四个 ±15/±35 kHz 用例受下述 TB 误报影响，不作为 RTL
  “payload 越界”的证据。
- `20260908_110536_121584`：修正计分器后的最终 14 场景端到端矩阵。
- `20260908_111034_313725`：`--fast-fir --compile-only` 的 elaboration 检查。
- 根目录历史 `end2end_ideal.log`：已有真实 FIR ideal，耗时 5:56:43；
  payload 数字与快速模型一致，但同样有 decim HDL Error，整体未通过。

## 已确认的问题

### P1：抽取 wrapper 错用内核 latency，屏蔽合法输出

位置：`RTL/modem/rx_decim_fir.v:18`、`:89-102`、`:116-119`。

`IP_LATENCY=12` 直接来自 XCI 的内核 `C_LATENCY`。
实际 AXIS 输出在每组第十个输入被接受后的 **13 个完整时钟** 出现，
按本工程包括接受周期在内的流水级数约定为 **14 级**。
RRC 已区分其内核 17 与 AXIS 19，decim 没有做同样处理。

2000 个连续输入的实测计数：

| 观测点 | 数量 |
| --- | ---: |
| 真实 IP 输出 | 200 |
| wrapper 公共输出 | 199 |
| 被 `valid_pipe[11]` 屏蔽的合法 IP 输出 | 1 |
| RRC 输出 / 独立卷积匹配 | 600 / 600 |

首个和末个 IP 输出的 cycle delta 都为 13；末个输出时
`wrapper_valid=0, delayed_valid=0`。这不是应额外补零的滤波尾响应，
而是已经接受的第 200 组输入对应的合法输出被丢弃。
连续流使 `valid_pipe` 长期为 1，掩盖问题；输入停止或出现空洞才暴露。

修正方向：实测并回填规范第 12.2 节的 AXIS latency，修正 wrapper 的
valid 对齐；保留停止输入和稀疏/突发输入回归。不要删断言或补额外有效
样本来掩盖丢失。另需独立核验 enable/restart 时未复位 IP 历史的失效处理。

### P1：载波过早置锁，切入跟踪后发生滑移且锁定标志不可靠

位置：`RTL/modem/rx_carrier_recovery.v:28-34`、`:238-255`、`:312-329`。

单元 TB 在 `carrier_lock` 后切入 tracking，输入理想分量为 ±12000，
允许前 10000 个 symbol 收敛，然后只选择一个固定象限逐个比较。

| 输入 CFO | 首次 lock 的输出序号 | 首次 lock 时 NCO | 计分开始时 NCO | 结果 |
| --- | ---: | ---: | ---: | --- |
| −3 kHz | 64 | +138.31 Hz | −92.46 Hz | 21000 个 symbol 无误码，但全部未达到相位余量 |
| +15 kHz | 141 | +6925.71 Hz | +6981.98 Hz | 第 10058 个输出出现符号错误 |
| −15 kHz | 178 | −8512.88 Hz | −8591.86 Hz | 第 10069 个输出出现符号错误 |
| +35 kHz | 299 | +28409.89 Hz | +28481.51 Hz | 第 10047 个输出出现符号错误 |
| −35 kHz | 312 | −28878.26 Hz | −28963.01 Hz | 第 10004 个输出出现符号错误 |
| +50 kHz | 328 | +42663.72 Hz | +42725.46 Hz | 第 10055 个输出出现符号错误 |
| −50 kHz | 350 | −43189.74 Hz | −43262.71 Hz | 第 10084 个输出出现符号错误 |

关键机制：

- 频率锁定统计取 `selected_frequency_step` 的绝对值；进入 tracking 后
  该值改为 `costas_error >>> 8`。它不是独立测量的残余 CFO。
- 当前测试星座的 Costas error 最大幅值约为 `sqrt(2)*12000=16971`。
  `PHASE_LOCK_MAX=24576` 高于此上限；tracking 的频率步长也远小于
  `FREQ_LOCK_MAX=131072`。因此循环内持续旋转/滑移不能可靠地清锁。
- acquisition 的相位比例项是 `error << 10`，tracking 变为
  `error << 9`。按 2 Msym/s 换算，两者最多分别提供约 8.09/4.05 kHz
  的逐 symbol 相位推进。捕获时比例项可以承担尚未进入 frequency word
  的频差；切换时减半，较大残余超过 tracking 的承受范围。
- tracking 的积分步长只有 `error >> 8`，不足以在当前测试窗口内消除
  handoff 后的数 kHz 残差。动态 NCO 数值与上述机制相符。

其中动态数值、误码和置锁时刻是仿真事实；对比例项承担频差以及 handoff
机制的解释由代码和这些数值推导。NCO frequency word 单独不等于环路的
全部频率补偿，不能仅凭其不等于输入 CFO 宣告误码。

−3 kHz 的额外相位余量判据是两分量绝对值均至少 6000，约对应距离理想
对角线不超过 24°；它比“固定象限后无符号错误”更严格。
此场景应记录为**相位余量失败**，不能写成 21000 个符号误码。

修正方向：锁定统计应在 acquisition/tracking 间保持物理含义，增加真正
有效的残余频率/相位条件，并验证环路切换不造成补偿突变。
先解决锁定和 handoff，再评估 PI 增益；不能单纯放宽 TB 门限。

注意：顶层 acquisition manager 到 `TRACK` 才切 tracking，单元 TB 在
carrier lock 后立即切换。因此单元测试的失败不能直接写成顶层同 CFO
必然失败，端到端结果须单独判断。

## 单元矩阵结果

| 测试 | 结果 |
| --- | --- |
| frontend | 37003 个有效输出；DC、端点、符号、valid、enable、7 MHz 增益通过 |
| DDC | 0/±3 kHz、每场景 40000 输入、相位/tag、方向、空洞和排空通过 |
| filters | 失败，原因见上述尾样本门控；已交付输出的卷积数值均正确 |
| AGC | 噪声拒绝、幅度 80/200/524287、增益、释放、极性和计数通过 |
| Farrow | 10184 个有效检查，三次插值、端点、饱和、随机 I/Q、valid 通过 |
| Gardner | 五个 ppm/offset/phase 组合全部通过；每例至少 21995 个锁后 symbol 零错误，无持续 slip/掉锁 |
| carrier | 14 例中 7 例通过；0 CFO 五初相、+3 kHz、0→+1 kHz 慢漂移通过；其余见上表 |
| sync resolver | 43712 次检查通过，四象限 × 32 起点、门限、payload、两次 miss、重捕获和 enable |

新增 0→+1 kHz 慢漂移例确实运行到漂移段并通过。
原 +15 kHz→+16 kHz 用例在漂移开始前已经失败，不能把它计为漂移验收。

## 端到端矩阵结果

首轮发现并修正了 TB 的两个捕获期参考管理问题：不能要求每个 payload
前都有 `m_sync`，因为规范允许第一次预计同步 miss 后保持 lock 并继续
输出下一块；失锁重捕获时也不能保留旧 payload 索引。
修正后，首次 miss 后的下一块仍从 PRBS seed 重新比较，同时检查块间存在
同步间隔；严格计分阶段仍要求持续 lock、逐个 symbol 零错误，不重新选择
象限或通过重新对齐隐藏 slip。首轮 ±15/±35 kHz 的 `output outside payload`
因此属于被修正的 TB 误报，不列为第三个 RTL 缺陷。

矩阵包含 ideal、四象限叠加 +3 kHz/初相/定时偏移/DC、−3/±15/±35 kHz
叠加 ±100 ppm/幅度和 DC 漂移/量化噪声、独立零 CFO 的 ±100 ppm、
late start 和 signal loss/reacquisition，共 14 例。
每个有效段输入 48000 个 TX symbol；前 20000 个允许捕获，随后持续检查
lock，并从完整同步块按固定 PRBS7 seed 逐符号计分。ppm 场景要求至少
20000 个锁后 payload。断信号与恢复之间不复位 DUT。

下表为最终计分器的结果。无确认块表示没有收到 `m_sync`、但依据首次
miss 保持 lock 规则继续输出的 payload 块；此计数涵盖整个运行，并不
限定于严格计分窗口。

| 场景 | CFO / ppm | 锁后 payload 比较数 | 符号错误 | sync 脉冲 | 无确认块 |
| --- | --- | ---: | ---: | ---: | ---: |
| ideal | 0 / 0 | 24727 | 0 | 162 | 0 |
| quadrant_0 | +3 kHz / 0 | 24727 | 0 | 162 | 0 |
| quadrant_1 | +3 kHz / 0 | 24727 | 0 | 162 | 0 |
| quadrant_2 | +3 kHz / 0 | 24727 | 0 | 162 | 0 |
| quadrant_3 | +3 kHz / 0 | 24727 | 0 | 162 | 0 |
| cfo_-3000 | −3 kHz / −100 | 24722 | 0 | 162 | 0 |
| cfo_15000 | +15 kHz / +100 | 24732 | 0 | 133 | 18 |
| cfo_-15000 | −15 kHz / −100 | 24722 | 0 | 156 | 4 |
| cfo_35000 | +35 kHz / +100 | 24732 | 0 | 142 | 16 |
| cfo_-35000 | −35 kHz / −100 | 24722 | 0 | 152 | 5 |
| clock_-100 | 0 / −100 | 24722 | 0 | 162 | 0 |
| clock_100 | 0 / +100 | 24732 | 0 | 162 | 0 |
| late_start | 0 / 0 | 24727 | 0 | 162 | 0 |
| loss_reacquisition | 0 / 0，两个有效段 | 49453 | 0 | 324 | 0 |

14 例合计比较 **370899 个锁后 payload symbol，0 个符号错误**。
每例达到各自的计分长度要求，严格计分窗口无掉锁；late start 自动捕获，
signal loss 后清锁并在不复位的条件下重新同步，两段分别满足覆盖要求。

但是，**14 例全部在最后停止 ADC valid、排空流水时触发同一个 decim
latency HDL Error**。因此入口最终为 **0/14 整体通过，退出码 1**。
上表仅表示 payload/锁定/恢复子检查通过，不能写成完整 RX 验收通过。

当时判断：基础数据处理与本组端到端扰动的锁后功能有正面证据；抽取
wrapper 的尾样本丢失和载波 lock/handoff 是该轮明确的整体阻断项，不能因
顶层在有限向量中最终收敛而忽略。该轮没有修改 RTL 让失败消失，也没有把
快速 FIR 矩阵标为完整厂商 FIR 模型验收；后续修复和闭环结果见下文。

## 修复后短回归（2026-09-08，非完整验收）

针对上述两个阻断项修改后，已完成以下定向检查：

- 真实 decim/RRC IP 的卷积、AXIS latency、排空及 `en=0` 后历史隔离通过；
  证据目录 `20260908_124149_539896`。
- carrier 的 `-50 kHz`、`+50 kHz`、`+15 kHz + 1 kHz drift` 均连续锁定，
  每例检查 21000 个锁后 symbol；证据目录分别为
  `20260908_131812_973799`、`20260908_131917_515515`、
  `20260908_131917_331527`。
- `+/-50 kHz` 在外部 `track_mode` 延迟 288 symbols 后切换的两例通过；
  证据目录 `20260908_132016_981571`、`20260908_132017_083205`。
- filters、carrier、end-to-end 三个 testbench 重新 compile/elaborate 通过；
  证据目录 `20260908_132301_350503`。

以上结果只关闭定向短复现，不替代完整 carrier 矩阵、快速 FIR 端到端矩阵、
真实 FIR 端到端单例、综合实现和板级验收。

## Carrier 闭环修复与完整回归（2026-09-09）

完整 20 场景 carrier 回归曾只在 `+35 kHz / 67°` 的立即和延迟 handoff
两例失败。失败点的 NCO 为约 `27.2478 kHz`，即时 Costas 比例支路等效约
`7.7558 kHz`，两者合计约 `35.0036 kHz`。因此不是频率方向或 handoff
延迟错误，而是 acquisition 比例支路承担稳态频差后，把星座保持在判决轴
附近；原逻辑又要等 `carrier_lock` 和外部 `track_mode` 才转移这部分补偿，
形成 phase lock、sync 和 handoff 的循环依赖。

修复保持原锁定门限和外部 immediate/288-symbol handoff 语义。在 acquisition
中，当残余频率、幅度和 NCO 边界连续 16 个 symbol 合格，但归一化相位条件
仍失败时，把当期 acquisition 比例 phase advance 预转入 `frequency_word`，
继续用宽带环路收敛；只有完整 frequency/phase/magnitude 条件再连续满足后
才置 `carrier_lock`。没有通过放宽相位门限隐藏轴附近星座。

carrier 矩阵另增加 `+/-35 kHz / 0°`，与原 `67°` 形成模 90 度不等价的
非零 CFO 初相交叉；当前总数为 22。最终证据：

- `20260909_160345_355740`：carrier 22/22；每例固定象限后连续检查 21000 个
  symbol，包含 `+/-50 kHz`、慢漂移及全部 288-symbol delayed handoff。
- `20260909_161526_990864`：其余真实 IP/RTL 单元回归 11/11。
- `20260909_162951_837717`：快速 FIR 端到端 14/14；先完成真实 FIR 的
  186 个 decim、139 个 RRC 输出逐位逐周期对照，随后所有场景严格计分期
  持续锁定且 payload 零错误。`+35 kHz` 比较 24732 个 payload symbol，
  `-35 kHz` 比较 24722 个。

Vivado 2020.2 在本机曾偶发 XSim 进程级 `Abnormal program termination` 和
OOM。入口现以 `xelab --mt off` 限制 elaboration 内存，并对 XSim 使用
`--nosignalhandlers`；只有明确进程级异常且日志中没有 HDL 失败时，才在
同一快照重试一次并保留 `*_attempt1.log`。该重试不会覆盖 RTL/TB 失败。

以上仍不替代真实 FIR 的约 6 小时端到端单例、综合实现和板级验收。

## I 系列顶层集成回归（2026-09-11）

I1--I3 已把当前 RX 链接入板级顶层和 Vivado 工程，同时保持原始 ADC raw
DMA 支路不变。根工程结构审计确认：`sources_1` 包含 13 个 RX RTL 和 3 个
RX IP，旧 `qpsk_rx_fixed_demod.v`、旧 DDC/DDS IP 与 J11 debug 约束均不再
进入工程；BD module reference 已暴露 `rx_sym/rx_valid/rx_lock/rx_sync`，ILA
为 6 路 probe，且旧 `rx_demod_bit/rx_demod_lock/rx_demod_sym_ser/tx_mod_sym_ser`
端口均已删除。

本轮验证结果：

- clean rebuild 工程 `artifacts/i_series_rebuild/r4/Ez_QPSK.xpr` 成功；RX source、
  IP、BD 和 ILA 结构审计通过；顶层无板回环 XSim 通过，DMA 接口连续检查
  `beat=512`。
- 根工程 `scripts/check_rx_integration.tcl` 的相同结构审计和顶层回环 XSim
  均通过，证明迁移后的实际 `Ez_QPSK.xpr` 与 clean rebuild 结果一致。
- 根工程综合完成，0 error、0 critical warning、0 black box。实现和路由完成，
  route DRC 为 0 error，`write_bitstream` 成功；旧 BD 端口、过期 XPR file block
  和未刷新的 wrapper 不再阻断 bitgen。
- 快速 FIR 的 `end2end_ideal` 回归通过：比较 24727 个锁后 payload symbol，
  0 error，162 个 sync，0 个未确认块；证据为
  `artifacts/rx_chain_regression/20260911_204923_101502/summary.json`。
- 公共 ILA probe CSV 解码冒烟测试通过，证据为
  `artifacts/i_series_rebuild/public_rx_probe_smoke.csv`。

完整硬件产物尚未发布。实现后的 setup slack 为 **-45.114 ns**，hold slack
为 **+0.048 ns**；`run_external_rx_bitstream.tcl` 因此在复制 bitstream 到发布
目录前按预期返回失败；发布目录中已有的旧同名 bitstream 保持原时间戳，不能
当作本轮产物。最差路径位于 `rx_carrier_recovery` 的每拍状态反馈和
大位宽组合运算，不能用基于 2 Msym/s 输出速率的 multicycle 约束掩盖，因为
该状态及 DDS tag 在 100 MHz 下每拍更新。后续需要对 carrier recovery 做
流水化或等价结构重构，并在 WNS >= 0 后重新生成可用于上板的产物；这属于
I 系列集成完成后的实现时序阻断项。

## 100 MHz 时序优化（2026-09-12）

I 系列遗留的实现时序阻断已经解除。优化保持 RX 模块端口、定点算法与
acquisition/handoff 语义不变，主要把原先单拍完成的大位宽 DSP 运算拆成
valid/tag 对齐的固定流水，并逐轮依据 routed timing report 移动瓶颈：

| 版本 | setup WNS | hold WHS | 当轮最差路径位置 |
| --- | ---: | ---: | --- |
| I 系列初始实现 | -45.114 ns | +0.048 ns | carrier recovery 状态反馈/大位宽组合链 |
| carrier 14 级数学流水 | -40.058 ns | +0.036 ns | Gardner/Farrow 插值链 |
| Farrow Horner 流水 | -11.664 ns | +0.041 ns | Gardner TED/interval 更新 |
| Gardner 6 级反馈流水 | -11.238 ns | +0.051 ns | RRC 到 AGC 功率/增益路径 |
| AGC 数据与 5 级反馈流水 | -8.900 ns | +0.042 ns | Farrow 末级 `/1536` |
| Farrow 精确 shift + reciprocal `/3` | **+0.178 ns** | **+0.050 ns** | 无 setup/hold violation |

当前固定延迟为：AGC `s_valid -> m_valid` 2 clocks；Farrow 11 clocks；Gardner
symbol 输出时点不变、TED/PI 反馈延后 6 级；carrier 在 6-clock DDS 后再走
14 级数学流水，即 `s_valid -> m_valid` 20 clocks。Farrow 末级变换保持逐值
精确等价：`floor((abs(x)+768)/1536) = floor(((abs(x)+768)>>9)/3)`，没有用
近似倒数改变舍入结果。

最终回归与实现证据：

- carrier 全矩阵 22/22 通过，每例固定象限后连续检查 21000 个 symbol；证据为
  `artifacts/rx_chain_regression/20260911_232345_774137/summary.json`。
- 最新 Farrow/Gardner 回归 6/6 通过；证据为
  `artifacts/rx_chain_regression/20260912_113705_011164/summary.json`。
- 最新快速 FIR `end2end_ideal` 比较 24727 个锁后 payload symbol，0 error、
  162 个 sync、0 个未确认块；证据为
  `artifacts/rx_chain_regression/20260912_113822_985713/summary.json`。
- `scripts/check_rx_integration.tcl` 的 RX source/IP、BD、ILA 与 legacy cleanup
  审计通过；顶层无板回环 XSim 通过，DMA 连续检查 `beat=512`。
- Vivado 2020.2 synthesis 为 0 error、0 critical warning，使用 91 个 DSP48E1；
  route 为 0 failed nets，精确 sign-off setup/hold slack 分别为
  **+0.178 ns / +0.050 ns**，满足 100 MHz 验收条件。
- `loopback_prbs` bitgen 成功并通过发布前时序复查；本轮产物为
  `artifacts/loopback_prbs/Ez_QPSK_loopback_prbs.bit` 和同目录 `.ltx`。

当前 setup 裕量只有 0.178 ns。后续任何 RTL、约束或 ILA probe 变化都必须
重新跑 implementation，不能沿用本次通过结论。

## AX7020 J11 示波器数字对比输出（2026-09-12）

为便于在硬件 IO 上直接比较 TX 与 RX 判决结果，AX7020 profile 新增两路
串行输出：`scope_tx_bit` 映射到 J11 PIN3 / FPGA F17，`scope_rx_bit` 映射到
J11 PIN4 / FPGA F16。每个 QPSK 符号按 `sym[1] -> sym[0]`（MSB first）输出；
固定 100 MHz / 2 Msym/s 下每位保持 25 clocks（250 ns），连续码率为
4 Mbit/s NRZ。RX 的捕获、同步和流水延迟仍然存在，没有 `rx_valid` 时保持
上一位；波形比较时应先等待 lock/payload，并对齐固定水平时差。

本轮验证结果：

- 根工程 RX source/IP、BD、ILA、scope port 和 legacy cleanup 审计通过；
  顶层无板回环 XSim 通过，DMA 连续检查 `beat=512`；独立 scope reference model
  同时覆盖 TX/RX 的 MSB-first 位序、25-clock 位宽和第二位切换。
- `loopback_prbs` 重新完成 synthesis、place、route 和 bitgen；路由为
  0 failed nets，最终 setup/hold slack 为 **+0.181 ns / +0.042 ns**。
- 路由后脚本直接读取顶层 port 属性，确认 `scope_tx_bit -> F17`、
  `scope_rx_bit -> F16`；IO 报告为
  `Ez_QPSK.runs/impl_1/io_loopback_prbs_bitstream.rpt`。
- 可上板产物已更新为
  `artifacts/loopback_prbs/Ez_QPSK_loopback_prbs.bit` 及同目录 `.ltx`；本轮只完成
  生成和验证，未自动下载到板卡。

上述外引只对已核对的 AX7020 profile 启用。`second_zynq/new_interface_rx`
继续禁用该 XDC 并删除 scope BD 外部端口，直到新板普通 IO 与 Bank VCCO 被确认。
上板前还需核对 J11 PIN3/PIN4 和 Bank VCCO=3.3 V，使用高阻探头和板上 GND，
不得向 FPGA 输出脚外灌电压。
