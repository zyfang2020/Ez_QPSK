# Ez_QPSK

面向 AX7020 / Zynq-7020 的实时 QPSK 实验工程。当前采样时钟为 100 MHz，符号率为 2 Msym/s，默认载波为 7 MHz。板卡、镜像版本和近期实测见 [工作进展](工作进展.md)。

## 常用入口

| 要做的事 | 入口 |
| --- | --- |
| 仿真与回归 | [仿真手册](Sim/README.md) |
| 构建镜像、JTAG 调试、论文 ILA 与 BER、Linux 换卡 | [上板操作手册](scripts/README.md) |
| 导出 XSA、构建 PS 应用 | [PS 软件说明](sw/README.md) |
| 解码 ILA、接收串口数据、离线解调 | [数据处理工具](Tool/README.md) |
| 查 RX 接口、定点格式和验收条件 | [RX 链路规范](docs/RX_CHAIN_SPEC.md) |
| 查旧方案、故障复盘和验证证据 | [工作历史](工作历史.md) |

## 工程结构

- 发射链 `qpsk_test_gen / 外部符号输入 → qpsk_tx_single_dac → ad9762_driver → DAC`。Linux 测试仪的 `unified_ctrl` 镜像通过 AXI4-Lite 接收信号源配置。
- 接收原始链 `AD9215 → ad9215_capture → stream_async_fifo → stream_pkt_gen → axis_to_dma_pkt → AXI DMA S2MM`。
- 接收解调链从 ADC capture 并联到 `qpsk_rx_demod`。ILA、整帧 BER SPI 和 Web 监测随镜像配置选用，原始 ADC DMA 可用于离线复核。
- PS `FCLK_CLK0` 驱动 PL 的 `clk_axi` 和 `clk_io`。主顶层为 `RTL/top/pl_comm_top.v`，`pl_comm_top_fixed_cfg.v` 用于 BD 集成和固定配置验证。

## 工作区目录

| 目录或文件 | 内容 |
| --- | --- |
| `RTL/`、`Constraints/`、`Sim/` | RTL、板级及时间约束、testbench |
| `IP/` | DDS/FIR 系数和生成后的 XCI。综合及仿真使用这些文件 |
| `scripts/`、`sw/`、`Tool/` | 构建与上板脚本、PS 源码、回归与分析工具 |
| `docs/`、`ReferenceDoc/` | 技术规范、历史证据和板卡/器件参考资料 |
| `Ez_QPSK.xpr`、`Ez_QPSK.srcs/` | 本机 Vivado 工程和 BD/IP 快照 |
| `Ez_QPSK.gen/`、`Ez_QPSK.ip_user_files/`、`Ez_QPSK.runs/` | 当前工程的 IP 输出、综合及实现结果。复用现有工程时保留 |
| `artifacts/`、`Vitis_WS/` | 当前实验镜像、阶段结果及 Vitis 工作区。Linux SD 启动包和写卡所用 BSP 位于此处 |
| `缓冲区/` | 一次性输出和本机可恢复清理归档。Vivado/XSim 缓存清理前先关闭对应工具 |

日常用 Vivado 2020.2 打开根目录的 `Ez_QPSK.xpr`。需要从源码恢复时，按 [工程恢复](scripts/README.md#工程恢复) 操作。

面向自动化协作者的工作边界和开发约定见 [AGENTS.md](AGENTS.md)。
