# 数据处理工具

仿真回归的运行方式集中在 [仿真手册](../Sim/README.md)。上板抓取、输入预检和镜像选择见 [上板手册](../scripts/README.md)。保存可复用的实验数据时保留原始 CSV、解包结果和对应镜像版本。脚本默认写入 `Tool/data/` 时可按需修改输出路径。

## ILA 数据解码

| 任务 | 脚本 |
| --- | --- |
| 检查 ADC 活动、锁定比例、有效符号和同步脉冲 | `python Tool/python/decode_rx_demod_ila.py` |
| 解包论文探针中的 TX/RX 各级 I/Q、状态位和 SPI | `python Tool/python/decode_qpsk_waveforms.py` |

```powershell
python Tool/python/decode_rx_demod_ila.py Tool/data/external_rx_ber_ila.csv --decoded-csv Tool/data/rx_status.csv --summary-json Tool/data/rx_status.json
python Tool/python/decode_qpsk_waveforms.py Tool/data/external_rx_ber_ila.csv --out Tool/data/rx_waveforms.csv
```

公共 RX ILA 的 `probe0/1` 为 ADC/DAC 原始码，`probe2/3/4/5` 为符号、valid、lock 和 sync。状态解码默认按 100 MHz 求 ADC 频谱，可用 `--sample-rate-hz` 指定实际采样率。`--check-external-rx` 默认要求 `lock_ratio >= 0.50`、`valid_ratio >= 0.005`、`adc_raw_span >= 16`。其 JSON 也给出 `adc_input_state` 和 `rx_demod_state`，便于区分空输入和已锁定。

论文 CSV 绘图按各级自己的 `*_valid` 取点。`timing_i/q` 是载波恢复输入，`carrier_i/q` 是输出，需关注两组 valid 的流水延迟。`frequency_est_hz` 按标称 2 Msym/s 由载波环频率字换算。

## 串口采集与离线解调

- `uart_capture_qpsk.py` 接收 [裸机 DMA 示例](../sw/baremetal_dma_rx/README.md#uart-导出协议) 的 UART 二进制帧，并可保存原始样本。
- `Tool/matlab/qpsk_uart_capture_demod.m` 对板端采集的 ADC 样本做离线解调。
- `Tool/matlab/qpsk_single_dac_demod_demo.m` 用于单 DAC 仿真样本的离线验证。
