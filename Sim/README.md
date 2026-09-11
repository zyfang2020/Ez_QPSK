# Sim

本目录存放 Ez_QPSK 的 Vivado/XSim testbench，用于验证 TX、RX 原始搬运、顶层数字回环和 stage-2 RX 在线解调。

## Testbench 入口

- `tb_tx_chain_min.v`：验证 `tx_test_pattern -> ad9762_driver` 最小 TX 链路。
- `tb_rx_chain_min.v`：验证 `ad9215_capture -> stream_async_fifo -> stream_pkt_gen -> axis_to_dma_pkt` RX 搬运链路。
- `tb_qpsk_tx_single_dac_min.v`：推荐单 DAC QPSK 发射链验证，可导出 `qpsk_single_dac_samples_gray.csv`。
- `tb_qpsk_rx_demod_loopback.v`：本地 TX loopback 到 PL 侧 QPSK 在线解调，检查 Gray 循环恢复与 lock。
- `tb_qpsk_rx_demod_impairments.v`：直接生成带相位偏移、`3 kHz` 残余频偏、符号相位偏移和 ADC DC 的 QPSK 输入，验证 RX 恢复余量。
- `tb_qpsk_rx_demod_external_drift.v`：直接生成独立 `2.010 Msym/s` 外部 QPSK 输入，按 TX 参考校验 RX 是否跟随符号钟漂移。
- `tb_qpsk_rx_demod_random_external.v`：直接生成 PRBS QPSK 外部输入，覆盖独立符号率、`+15 kHz/-15 kHz`、宽频偏、锁后载波漂移、慢幅度/DC 漂移和 ADC 采样噪声；`QPSK_RX_RANDOM_LATE_START` 宏用于信号延迟出现的重捕获回归。
- `tb_pl_comm_top_external_rx.v`：顶层 external RX 模式验证，检查 `FIXED_TX_EN=0/FIXED_RX_EN=1` 下 TX 回零、J11 debug 输出、外部 ADC 输入解调和 NCO 校正方向。
- `tb_pl_comm_top_fixed_cfg_loopback.v`：顶层无板数字回环验证，检查 RX AXIS 数据、`tkeep`、`tlast` 和回压保持行为。

## 运行方式

新 RX 链路的 AGC/Gardner 定向回归（区别于下方旧 demod 仿真）：

```powershell
python Tool/python/check_rx_recovery.py
```

依赖 NumPy、SciPy 和 Vivado 2020.2；可用 `--vivado-bin` 指定工具目录，
`--quick` 只跑 AGC 和标称定时场景。入口编译实际 `rx_agc`、
`rx_farrow_interp`、`rx_timing_gardner`，使用 `tb_rx_agc.v` 和
`tb_rx_timing_gardner.v`，不需要打开 XPR。
检查噪声拒绝、弱信号捕获、增益及信号消失后的释放；定时激励由固定种子
QPSK 经实际 COE 的收发 RRC 卷积生成，覆盖初始定时偏移、幅度和 ±100 ppm。
每例约 32000 symbols，允许前 10000 symbols 收敛，随后至少 20000 symbols
必须以固定参考偏移逐个匹配、无掉锁，并检查输出计数与时间戳回绕。
TB 读取 `timing_reference.txt`，自行检查固定参考偏移下的逐符号匹配、
输出数量和持续锁定，成功后打印 `[PASS]`；Python 计分器仍保留独立复核。
生成向量、日志和 XSim 快照保存在 `artifacts/rx_recovery_regression`。
此入口不是完整 ADC 到 payload 的端到端验收。

## RX_CHAIN_TASKS 完整 TB 入口

`Tool/python/check_rx_chain.py` 对应 `docs/RX_CHAIN_TASKS.md` 第 6 节。
使用 100 MHz 单时钟、实际 RTL，默认使用生成的 DDS/FIR 仿真模型，不修改 XPR。
依赖 Python、NumPy、SciPy、Vivado 2020.2。需要 IP 的用例运行前先执行
`Tool/python/gen_rx_assets.py` 和 `scripts/create_rx_dsp_ips.tcl`。

```powershell
# 首轮：全部九个 TB，Gardner/carrier/end2end 各取一个标称场景。
python Tool/python/check_rx_chain.py --quick

# 只做语法和 elaboration 检查，不运行长仿真。
python Tool/python/check_rx_chain.py --compile-only

# 单元测试完整矩阵。
python Tool/python/check_rx_chain.py --tests frontend,ddc,filters,agc,farrow,timing,carrier,sync

# 端到端完整矩阵：先逐周期核验快速 FIR 模型，DDS 仍用真实 IP。
python Tool/python/check_rx_chain.py --tests end2end --fast-fir

# 真实 FIR 完整端到端单例；已有 ideal 耗时约 6 小时。
python Tool/python/check_rx_chain.py --tests end2end --case end2end_ideal --timeout 60000

# 单独复现指定场景。
python Tool/python/check_rx_chain.py --tests carrier --case carrier_-3000_67_0
python Tool/python/check_rx_chain.py --tests end2end --case end2end_loss_reacquisition --fast-fir
```

`--vivado-bin` 可覆盖工具路径；`--timeout` 设置每次工具调用的墙钟超时，
默认 1800 秒，超时结束本次启动的进程树并判失败。不要并行使用旧版
`check_rx_recovery.py` 的同一个工作目录。新入口每次使用独立的
`artifacts/rx_chain_regression/YYYYMMDD_HHMMSS_microseconds` 目录，保存向量、配置、
实时日志和 `summary.json`。全部用例通过才返回 0；`[FAIL]`、HDL Error、
缺少 `[PASS]`、计分覆盖不足都返回非零。`--quick` 不代表完整验收。
Vivado 2020.2 elaboration 固定关闭多线程，并为 XSim 关闭 signal handlers；
只有明确的进程级 `Abnormal program termination`/OOM 且没有 HDL 失败时才
原快照重试一次，首轮日志保留为 `*_attempt1.log`。RTL/TB 失败不会重试。

| TB | 自检查内容 |
| --- | --- |
| `tb_rx_adc_frontend.v` | ADC 端点/符号、正负 DC 消除、512 零输入、valid 空洞、enable 清空、7 MHz 功率增益误差不超过 1% |
| `tb_rx_ddc.v` | 0/±3 kHz 残余旋转，每例 40000 个样本；独立数学参考、负 sin、phase/tag 对齐、6 级延迟、稀疏 valid、尾样本 |
| `tb_rx_filters.v` | COE 整数卷积、脉冲和满幅随机 I/Q、round/saturate、抽取输出计数和 drain、RRC 稀疏 valid 与 19 级延迟 |
| `tb_rx_agc.v` | 噪声拒绝、幅度 80/200/524287 的捕获与增益、释放、I/Q 极性、valid/count |
| `tb_rx_farrow_interp.v` | 四点三次 Lagrange 浮点独立参考，mu=0/0.5/65535，满幅随机、过冲饱和、I/Q/valid；容限 1 LSB |
| `tb_rx_timing_gardner.v` | 5 种 ppm/offset/phase 组合，±100 ppm；前 10000 个输出允许收敛，后至少 20000 个必须同一固定参考偏移、零符号错误、无掉锁，含时间戳回绕 |
| `tb_rx_carrier_recovery.v` | 0/±3/±15/±35/±50 kHz、固定象限初相及 ±35 kHz 的 0°/67° 非等价捕获相位、+15 kHz 锁后增加 1 kHz 慢漂移；固定象限后 21000 个符号零错误，持续锁定、相位余量、clear、尾样本 |
| `tb_rx_sync_resolver.v` | 四象限 × 32 搜索起点，30/32 捕获与 29/32 拒绝，28/32 跟踪，两次 miss 清锁，重捕获，精确 256-symbol payload，valid 空洞及 clear/enable |
| `tb_qpsk_rx_demod_end2end.v` | 仅使用新 RX 公共端口；同步字后 PRBS7 从 7'h5D 逐符号比较，payload 长度、lock/sync gating、持续锁定、late start、断信号/恢复 |
| `tb_rx_fir_model_equivalence.v` | 加速模式的前置验证；真实 FIR 与 `rx_fir_sim_model.v` 的全精度输出和 valid 逐周期比较，覆盖脉冲、随机满幅、输入空洞、续传和排空 |

`--fast-fir` 只用于仿真，不进入综合。每次先核查 XCI/COE/MIF 并运行真实
IP 对照，失败即停止；它保留 wrapper 的实际错误行为。该模式用于长矩阵
的 DSP/控制回归，不应标注为全部使用厂商 FIR 模型的端到端验收。
`run_config.json` 及 `summary.json` 的 `fir_model` 字段记录模型选择。

滤波参考依据真实生成 MIF 核验抽取 FIR 的对称系数 packing：87 个 COE taps
前后各补 6 个零后再按第 9、19……个输入索引抽取，不通过拟合 DUT 输出选择
相位。RRC 的软件 matched impulse response 在 symbol sampling 点最大 ISI
必须低于主峰的 1%；实际 RTL 输出另与整数卷积逐样本精确比较。

carrier 的相位余量判据为输入理想分量 ±12000 时，输出两分量绝对值均至少
6000（残余相位约在 ±24° 内）。每次只选择一个固定象限，后续不重新校准；
相位余量失败延迟到结尾报告，逐符号错误立即失败，避免隐藏 cycle slip。
67/157/247/337° 只覆盖同一个模 90° 捕获相位及四种固定象限，因此另用
`±35 kHz / 0°` 与原 `±35 kHz / 67°` 形成非零 CFO 的非等价初相交叉。
另有 0→+1 kHz 的慢漂移用例，避免 +15 kHz 场景在漂移前失败导致漂移段
完全未被验证。首次置锁及计分开始时打印 NCO/锁定统计，仅用于诊断。

端到端由 Python 独立生成 beta=0.5、span=8、50 SPS 的 TX-RRC 实数 ADC 波形。
完整矩阵含：ideal、四初始象限（叠加任意初相/定时偏移、+3 kHz 和 DC）、
-3/±15/±35 kHz（叠加 ±100 ppm、幅度/DC 慢漂移和量化噪声）、独立零 CFO
的 -100/+100 ppm、late start、
signal loss/reacquisition。每段有效输入 48000 symbols，前 20000 symbols
留给捕获，随后强制持续锁定并从下一个完整同步块计分；标称至少比对 10000、
ppm 场景至少比对 20000 个 payload。断信号和恢复不复位 DUT。
计分器允许规范规定的第一次 sync miss 后无 `m_sync` 的下一块 payload，
但仍要求 256-symbol 边界、同步间隔和 PRBS seed 重载；捕获期失锁后清除
旧参考，严格计分期失锁立即失败。

### 修复验证记录（2026-09-09）

抽取 valid/history guard 与 carrier lock/handoff 阻断项均已修复。carrier
扩展矩阵 22/22、其余真实 IP/RTL 单元 11/11、快速 FIR 端到端矩阵 14/14
通过；端到端每例严格计分窗口持续锁定且 payload 零错误。详细场景、证据
目录、真实 IP/快速模型边界和未运行的长基准见
[`docs/RX_CHAIN_TB_RESULTS.md`](../docs/RX_CHAIN_TB_RESULTS.md)。

推荐通过 `scripts/` 下的批处理脚本运行仿真；脚本清单见 `scripts/README.md`。

常用 smoke 入口：

```powershell
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_qpsk_tx_single_dac_sim.tcl
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_qpsk_rx_demod_loopback_sim.tcl
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_qpsk_rx_demod_random_external_sim.tcl
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_pl_comm_top_external_rx_sim.tcl
```

这些脚本会打开工程根目录下的 `Ez_QPSK.xpr`，设置对应 testbench 为仿真顶层，并运行到 testbench 结束。干净 checkout 后应先按根目录 `README.md` 的工程恢复说明生成 `Ez_QPSK.xpr`。

## 通过判据

真实 RX DDS/RRC 接口回归（先通过 `scripts/create_rx_dsp_ips.tcl` 生成 IP）：

```powershell
python Tool/python/check_rx_dsp_ips.py
```

`tb_rx_dsp_ips.v` 使用生成的 DDS/FIR 模型和 MIF，检查 500 个 DDS
phase/tag 的连续、稀疏、不规则间隔及尾样本排空；200 个 RRC 输出与
量化系数的整数卷积逐样本精确比较，并验证 19 级 AXIS 延迟。
DDS 的固定 6 级延迟以 IP phase TVALID 恒为 1 为前提。
日志和向量保存在 `artifacts/rx_dsp_ips_regression`，不依赖行为替代模型。

- testbench 打印 `[PASS]` 并正常 `$finish` 表示该入口通过。
- testbench 打印 `[FAIL]` 时会给出失败原因；对应批处理脚本应返回非零退出码。
- XSim timescale warnings 目前属于已知噪声，不单独作为失败依据。

## 后处理

单 DAC 仿真导出的 CSV 可用以下 Matlab 脚本做最小离线解调演示：

```matlab
Tool/matlab/qpsk_single_dac_demod_demo.m
```
