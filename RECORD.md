# Ez_QPSK 阶段记录

本文件保存阶段性调试、仿真、实现和硬件 bring-up 的时间线记录。它不是操作手册；日常使用请看 `README.md`、`scripts/README.md`、`Sim/README.md` 和 `Tool/README.md`。

## 2026-06-09

- 修复 `scripts/run_qpsk_tx_single_dac_sim.tcl` 相关 TX 单 DAC 仿真流程。
- `tb_qpsk_tx_single_dac_min` 改为按正确 negedge-to-posedge 对齐检查 `ad9762_driver` 输出。
- CSV dump 改为使用字符串字面量打开 `qpsk_single_dac_samples_gray.csv`，避免无效 file descriptor warning。
- Tcl 脚本扫描 `simulate.log`，出现 `[TB_QPSK_TX_DAC][FAIL]` 或缺失 `[TB_QPSK_TX_DAC][PASS]` 时返回非零。
- Vivado 批处理在托管沙箱里曾因 `.hdi.isWriteableTest*.tmp` 权限失败；提升权限后同类命令可正常控制 Vivado。

## 2026-06-10

- Stage-2 RX demod 初版打通：
  - 新增 PL 侧 `qpsk_rx_fixed_demod` online demod 支路。
  - 本地 TX loopback 仿真可恢复 Gray cycle `00 -> 01 -> 11 -> 10`。
  - 带相位偏移、`3 kHz` 残余频偏、符号相位偏移和 ADC DC 的扰动仿真通过。
- 上板本地 loopback：
  - `scripts/run_external_rx_bitstream.tcl -tclargs loopback` 生成 `artifacts/loopback/Ez_QPSK_loopback.bit/.ltx`。
  - 只烧 PL 时 Vivado 能到 DONE，但 PS/FCLK 未初始化导致 `dbg_hub` / ILA 不可见。
  - 初始化 PS/FCLK 后 Vivado 检测到 ILA，`Tool/python/decode_rx_demod_ila.py --check-gray-cycle` 通过，`lock_ratio=1`。
- 初始 `loopback_prbs` 硬件预检显示 ADC 与符号活动正常，但早期 blind-lock 尚未稳定，后续继续调参。

## 2026-06-11

- `loopback_prbs` 本地模拟回环稳定：
  - ADC rail 供电和 blind-lock 调整后，多次 ILA 抓取均通过 `--check-external-rx`。
  - `lock_ratio=1`，`lock_score=255`，符号熵接近随机 PRBS 预期。
  - 本地模拟链路 ADC 幅度接近满量程，后续若削顶需先降低模拟增益或发射幅度。
- external RX 仿真与实现推进：
  - 顶层 `external_rx` 正/负频偏仿真通过，确认 TX 关闭时 DAC 回零，外部 ADC PRBS 输入可被 demod 锁定。
  - 增加 Costas-like PI NCO 细调后，`+15 kHz/-15 kHz` 残余频偏随机 PRBS 和顶层 external RX 仿真通过。
  - 扩大 coarse acquisition sweep 到 `±8192` NCO correction，宽频偏 `+35 kHz/-35 kHz` 仿真通过。
  - 锁后载波漂移 `+15 kHz -> +35 kHz`、`-15 kHz -> -35 kHz` 仿真通过。
- implementation / artifacts：
  - `run_impl_check.tcl` 改为 reset 并重建 `synth_1` 后再跑 `impl_1`，避免用 stale synthesis netlist 检查 timing。
  - `external_rx`、`loopback_prbs` 等 profile 多次刷新 bit/.ltx/XSA，并通过 Vitis XSA smoke build。
- external RX 空输入诊断：
  - 在没有独立外部 QPSK 源输入时，external RX 抓取只看到 near-midscale noise，ADC span 约个位数，`lock_ratio=0`。
  - 新增 `check_external_rx_board.ps1 -SignalOnly` 和 `wait_external_rx_signal.ps1`，先判断 ADC 输入活动，再进入完整 demod 检查。

## 2026-06-12

- 两板角色确认：
  - 板 A：原 AX7020 风格接口板，作为 TX，FPGA DNA `3A1691221322147B`。
  - 板 B：新 HS 接口板，作为 RX，FPGA DNA `3A16927471382023`。
  - Digilent cable serial `210512180081` 随下载器移动，不能作为板卡身份依据。
- 新 HS 接口 RX bring-up：
  - 纯 Vivado 烧入 `new_interface_rx` 后 PL DONE，但 PS/FCLK 未运行时 ILA 不可见。
  - 用户通过 Vitis 选择接收端 bit 并初始化 PS/FCLK 后，使用 `check_external_rx_board.ps1 -Mode new_interface_rx -NoProgram` 抓取通过。
  - SignalOnly 和完整 demod check 均通过；Board B ADC 输入活跃，频谱集中在 7 MHz 附近，demod lock 稳定。
- 板 A TX / Vitis batch：
  - 发现早先 Vitis launch 曾指向旧 `zynq_dma` bit，导致 PS DMA 程序与当前 PL/BD 状态不匹配。
  - 改为匹配 `artifacts/original_tx_prbs/Ez_QPSK_original_tx_prbs.bit` 后，Vitis 生成的 debug Tcl batch flow 可复刻 GUI 行为，运行后 Vivado 能看到 ILA。
- 两板链路建议：
  - 板 A 跑 `original_tx_prbs`，板 B 跑 `new_interface_rx`。
  - 若 Vitis 已初始化 RX 端 PS/FCLK，后续抓 ILA 优先加 `-NoProgram`。
  - 如果 `-SignalOnly` 仍只有近中点小噪声，优先按物理输入/模拟链路问题处理。

## 2026-06-13

- `qpsk_rx_fixed_demod.v` re-acquisition cleanup：
  - 将原先依赖 16-bit `sym_count` 回绕的隐式重捕获，改为 `blind_delay_done` latch + `reacq_timeout_cnt` watchdog。
  - 完整 coarse sweep 应用最佳候选后，如果在 `REACQ_TIMEOUT_SYMS=1024` symbol 内未达到 blind lock，会重启整个 coarse sweep。
  - 清理 unreachable ternary arm、未使用 blind-quality wires、重复 reset body，并增加 `ADC_DW != 10` 仿真期 `$error` guard。
- 新增 late-start regression：
  - `scripts/run_qpsk_rx_demod_late_start_sim.tcl`
  - `QPSK_RX_RANDOM_LATE_START` 模式下前 600k samples 只有 DC+noise，首轮 blind sweep 必须在噪声上失败，再由 watchdog 重扫后锁定。
  - 本地运行通过，约 9.4 ms 取得 blind lock，最终 `[TB_QPSK_RX_RANDOM][PASS]`。
- 文档结构整理：
  - 根 `README.md` 精简为用户向项目入口。
  - `scripts/README.md` 承接脚本清单和 artifacts 产物说明。
  - `AGENTS.md` 精简为 AI 指令与避坑手册。
  - 新增本 `RECORD.md` 保存调试时间线。

## 2026-09-07

- RX DSP 接口与 AGC 标定：
  - `rx_dds_wrapper` 将无 TREADY 的 DDS phase `TVALID` 固定为高，使内部流水在空拍和禁用期间也按时钟持续推进；真实 sample 的 valid/tag 仍单独延迟 6 级。
  - `rx_rrc_filter` 将 wrapper 的实测 AXIS 输入到输出延迟由 17 修正为 19 个时钟；XCI 中的 `C_LATENCY=17` 仅描述内核延迟。
  - AGC 的 pre-gain RRC complex-power 开/关门限统一为 `4096/1024`（名义 complex RMS `64/32`），顶层和模块默认参数保持一致。
- Gardner 定时恢复增强：
  - PI 环保留 12-bit 小数积分项，并修正有符号 interval/phase correction 加入 Q16.16 时间戳时的显式符号扩展。
  - 提高捕获/跟踪比例增益，加入 256-symbol TED/中点功率统计、1024-symbol warmup 和连续 64-symbol 锁定判据；目标覆盖 `+/-100 ppm` 的符号率偏差。
- 验证与测试输入：
  - 新增实际 RTL 的 AGC/Gardner 定向回归，以及真实生成 DDS/RRC IP 的 tag、valid、延迟和定点卷积回归。
  - `qpsk_test_gen` frame 模式改为 32-symbol 固定同步字加 256-symbol PRBS7 payload，便于帧同步和可复现实验。
  - `Sim/README.md`、`Tool/README.md` 和 RX chain 规格/任务文档同步了入口、时序实测值和 `+/-100 ppm` 验收要求。

## 2026-12-06

- 统一 PS→PL 控制与多模式信号源上线（`unified_ctrl`）：
  - 新增 `RTL/top/pl_ctrl_axi_lite.v`（AXI4-Lite @ `0x43C0_0000`，零 DMA / 零 PL→PS 数据路径）与 `RTL/source/tx_sine_dds.v`（24-bit 相位累加 + 四分之一波对称 LUT），在 `pl_comm_top` 支持 QPSK 业务 / 任意频率与幅值纯正弦 / 任意码值直流 / 空闲模拟 0 V（`ad9762_driver` `IDLE_DATA = 12'd2048`）四模式切换。
  - 新增 `sw/siggen_ctrl/main.c` 统一 PS 控程序（保留 KEY1/KEY2 + LED1/LED2 8 槽位切换与 115200 串口控制台），并通过 `Sim/tb_pl_ctrl_siggen.v` 仿真及 `Ez_QPSK_unified_ctrl.bit` 时序收敛（Setup `+0.059 ns`，Hold `+0.043 ns`）。
  - 清理过时脚本、旧 testbench、冗余产物与备份日志。
- 板 1（V1 模拟板，`107k/9.1k` 分压）板级表征：
  - 直流满幅 `dc=4095` 实测发射端 `+10.8 V`（对应满幅 `~21.6 Vpp`）。
  - 7 MHz 正弦幅值扫频（`amp = 256..2047`，`2.75..22 Vpp`）全程高度线性，电压增益 `0.0422~0.0430 V/V`，SNDR `25.1~34.3 dB`，满幅 `ADC = 0.949 Vpp` 零削顶。
  - 0.5 ~ 14 MHz 频率响应：`-3 dB` 通带约 `2.5 ~ 13.5 MHz`（峰值在 7 MHz `0.0430 V/V`，相对 `0.0784` 空载分压约 `-5.2 dB`，由 `107k/9.1k` 8.39 kΩ 寄生低通、`U2A LM6172` 11 倍带宽 9.1 MHz 及 `U5` 小电容寄生分压共同导致）。
  - 本地 QPSK 环回：100% 锁定、0 误码、EVM `2.41%`、SNR `32.37 dB`。
- 板 2（V2 模拟板，`10k/2k` 1/6 分压 + `U9` 低通 + `U5` 3 MHz 高通）故障定位与修复后全面测试：
  - 修复前在 `amp >= 1024` 出现严重折叠失真，直流定标定位 `VASO = +10.68 V` 正常而 `DPASO` 异常（`dc=2048` 出 `-3.0 V`、`dc=4095` 卡在 `-5.98 V`），锁定故障在 `U3 (THS6012)` 功放级并修复。
  - 修复后 7 MHz 幅值扫频：`amp = 256 / 512 / 1024 / 1536`（`2.68 ~ 16.04 Vpp`）线性极佳，增益稳定在 `0.1064 ~ 0.1072 V/V`（偏差 `±0.4%`），`ADC_Vpp = 0.291 / 0.581 / 1.181 / 1.763 Vpp` 零削顶；`amp = 2047`（`21.39 Vpp`）因 1/6 分压增益较高，ADC 顶到 `25..1023`（`1.951 Vpp`，593 点触顶）。
  - 修复后 0.5 ~ 20 MHz 频响（`amp=512`）：`0.5 MHz = -27.5 dB`、`1 MHz = -15.6 dB`、`2 MHz = -4.9 dB`、`3 MHz = -1.4 dB`、`7 MHz = 0.0 dB (0.1065 V/V)`、`14 MHz = -3.3 dB`、`20 MHz = -19.9 dB`；`-3 dB` 通带约 `2.4 ~ 13.5 MHz`，20 MHz 带外抑制陡峭，且 7 MHz 增益较板 1 提升 `2.48×`（印证 `10k/2k` 消除了 V1 高阻分压寄生衰减）。
  - 修复后本地 QPSK 环回：
    - `tx_gain_q8 = 1024`：`ADC = 189..863`（`1.318 Vpp`，零削顶），`lock = 100%`，`BER = 0/114`，EVM `2.60%`，SNR `31.69 dB`（推荐无削顶裕量工作点）。
    - `tx_gain_q8 = 1536`：`ADC = 45..1023`（`1.912 Vpp`，14/4096 点轻微触顶），`lock = 100%`，`BER = 0/100`，EVM `2.35%`，SNR `32.57 dB`。
