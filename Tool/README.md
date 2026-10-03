# Tool

用于存放仿真后处理和算法验证脚本（Matlab/Python 等）。

建议约定：
- `Tool/matlab`：Matlab/Octave 脚本
- `Tool/python`：Python 脚本
- `Tool/data`：离线测试数据（可选）

当前已提供：
- `Tool/python/check_rx_dsp_ips.py`：真实 DDS/RRC IP 的 tag、valid、延迟与卷积回归，无额外 Python 包依赖；见 `Sim/README.md`。
- `Tool/matlab/qpsk_single_dac_demod_demo.m`
- `Tool/matlab/qpsk_uart_capture_demod.m`
- `Tool/python/uart_capture_qpsk.py`
- `Tool/python/decode_rx_demod_ila.py`
- `Tool/python/check_rx_recovery.py`：新 RX AGC/Gardner 的实际 RTL 定向回归；
  运行方法及通过判据见 `Sim/README.md`。

## ILA external RX debug 解码

external RX bitstream 的 BD ILA 直接采集公共 RX 接口：`probe2=rx_sym[1:0]`、`probe3=rx_valid`、`probe4=rx_lock`、`probe5=rx_sync`；`probe0/1` 分别保留 ADC/DAC 原始数据。在 Vivado Hardware Manager 中抓取并导出 ILA CSV 后，可运行：

```powershell
python Tool/python/decode_rx_demod_ila.py path\to\ila_export.csv --decoded-csv Tool\data\rx_demod_ila_decoded.csv --summary-json Tool\data\rx_demod_ila_summary.json
```

该工具会解出 ADC、DAC、symbol/valid/lock/sync，打印锁定比例、有效符号统计、同步脉冲计数和 ADC 频谱诊断。

默认按当前工程的 `100 MHz` ILA 采样时钟进行频谱诊断；若采样时钟变化，可加：

```powershell
python Tool/python/decode_rx_demod_ila.py path\to\ila_export.csv --sample-rate-hz 100000000
```

外部输入第一轮验收可加 `--check-external-rx`，默认检查 `lock_ratio >= 0.50`、`valid_ratio >= 0.005`、`adc_raw_span >= 16`，失败时返回非零，便于把 ILA 抓取结果接入批处理脚本。

摘要中会额外给出两个机器可读状态字段：`adc_input_state` 和 `rx_demod_state`。空输入或链路未接通时通常是 `too_small` / `waiting_for_adc_input`；本地 PRBS 回环或已验证的两板外部输入通过时是 `active` / `locked`。一键脚本的聚合 JSON 也会统计这些状态。

实际上板时更推荐先用一键脚本做两阶段检查。第一阶段只确认外部源是否真的进入 ADC：

```powershell
powershell -ExecutionPolicy Bypass -File scripts/check_external_rx_board.ps1 -SignalOnly -MinAdcAcRms 20 -MinAdcBandPowerRatio 0.5
```

`-SignalOnly` 不要求 demod lock，默认只加 `adc_raw_span >= 16`，可再叠加 ADC RMS、频谱峰值和带内能量门槛。第二阶段再去掉 `-SignalOnly`，运行完整 `--check-external-rx` lock/valid 检查；需要确认捕获窗口包含帧头时可加 `-MinSyncCount 1`。

如果正在边接线边调外部源，可用等待脚本轮询第一阶段，信号出现后自动跑完整检查：

```powershell
powershell -ExecutionPolicy Bypass -File scripts/wait_external_rx_signal.ps1 -RunFullCheck -MinAdcAcRms 20 -MinAdcBandPowerRatio 0.5
```

`-MaxAttempts 0` 表示一直等；加 `-MaxAttempts 10 -IntervalSeconds 2` 可以限制等待次数。默认第一次会烧录对应模式，后续轮询和完整检查使用 `-NoProgram`，避免反复重烧。

固定帧的 payload 正确性由 `Tool/python/check_rx_chain.py` 端到端回归按同步字和 PRBS7 seed 逐符号检查；板级 ILA 脚本只检查公共状态/结果接口，不再依赖解调器私有调试字段。
