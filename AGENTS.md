# AGENTS.md

接手时先读 [工作进展](工作进展.md)。[项目入口](README.md) 提供文档导航，[工作历史](工作历史.md) 保存旧版方案和验证记录。

## 工作边界

- 当前分支为 `master`。除非用户明确要求，保持分支和历史，避免切换、合并、rebase、reset 或修改 `main`。
- 实验镜像使用 AX7020 板 A 的引脚配置。烧录前按 [上板手册](scripts/README.md#1-枚举-jtag-板子) 核对 FPGA DNA。板 B 的新 HS 接口 profile 留作历史复现。
- 默认保持 PS/BD/DMA 主结构及原始 ADC DMA 路径。Linux Web 使用 `unified_ctrl` 的 AXI-Lite 控制与监测接口。
- RX 已验证工作点为 `ADC_DW=10`、`PHASE_W=32`、100 MHz / 2 Msym/s。保持现有帧、valid 和时钟约定，接口变更同步核对 [RX 规范](docs/RX_CHAIN_SPEC.md)。
- J11 scope 仅在 `ax7020` 配置外引。启用其他板的普通 IO 前核对引脚、BD 外端口、约束及 Bank VCCO。

## 开发和产物

- 流接口采用 `data/valid/ready` 或 AXIS。低有效复位在各时钟域同步释放。跨域流使用异步 FIFO 或等价 CDC 结构，单 bit 控制用同步器，多 bit 控制用握手或锁存。
- 运行会写入同一 Vivado 工程的批处理前关闭 GUI，避免并发保存。
- 源码、约束、脚本和文档入库。实验可复用产物放 `artifacts/`，一次性检查、临时图、日志和清理备份放 `缓冲区/`。工程快照和保留项见 [目录说明](README.md#工作区目录)。
- 提交前检查 `git status --short --branch`，确认仍在 `master`，且暂存区没有生成目录、bitstream、XSA 或 ILA CSV。

## 常见排查

- 外部 RX 先做 `-SignalOnly`。ADC 输入活动不足时先核对外部源、接线、ADC 电源和偏置。满幅回环出现削顶时先降低模拟增益或发射幅度。
- 同钟回环的 NCO 校正可以接近 0。残余频偏门限用于对应的外部信号场景。
- 抓取已启动或已初始化的板使用 `-NoProgram` 保留 PS/FCLK。XSCT 看不到 APU 时先恢复目标枚举。其他 JTAG/ILA 故障见 [PS/FCLK 排查](scripts/README.md#4-初始化-psfclk)。
- Vivado 2020.2 若在托管沙箱报 `.hdi.isWriteableTest*.tmp` 或 `rundef.js Access denied`，按当前环境的权限机制重试所需命令。

## 文档维护

- 用户导航集中在 `README.md`。实际命令、参数和通过判据由对应的 `scripts/`、`Sim/`、`Tool/`、`sw/` 说明维护。
- 现用基线、最新证据和待验证项写进 [工作进展](工作进展.md)。已结束的排查、旧版方案和阶段证据归入 [工作历史](工作历史.md) 或 `docs/history/`。
