# scripts 使用说明

本目录放 Vivado/Vitis/板级 bring-up 自动化脚本。除非只做离线分析，建议在工程根目录运行这些命令。

当前实验仅使用 AX7020 板 A 的接口。独立发射用 `original_tx_prbs -observe`，独立接收用 `external_rx_ber`。同板回环用 `loopback_prbs_ber`。板 B 和旧两板脚本留作历史复现。

默认工具路径：

- Vivado：`D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat`
- XSCT：`D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat`

## 先看这几个入口

- `list_hw_targets.tcl`：只读列出 Vivado Hardware Manager 可见的 JTAG target/device/DNA/ILA，用来确认板子身份。
- `program_bitstream.tcl`：通用 bitstream 烧录入口，支持 `-target` / `-device`。
- `init_ps7_fclk.tcl`：通过 XSCT 初始化 Zynq PS7/FCLK，使由 PS `FCLK_CLK0` 驱动的 PL/debug_hub/ILA 有时钟。
- `download_ps_app.tcl`：通过 XSCT 运行 `ps7_init/ps7_post_config`，下载并启动裸机 ELF。
- `check_external_rx_board.ps1`：烧录、抓 ILA、解码 RX demod 的一键检查入口。
- `wait_external_rx_signal.ps1`：反复跑 `SignalOnly`，等 ADC 有外部输入后再进入完整 demod 检查。
- `run_two_board_external_link.ps1`：两板真实链路编排入口，要求显式给出 TX/RX 的 HW target 和 PS target。

## 常用流程

### 1. 枚举 JTAG 板子

```powershell
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/list_hw_targets.tcl
& "D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat" scripts/init_ps7_fclk.tcl -list
```

两块 Zynq 板同时连接时，不要依赖默认第一个 target。先确认 serial/DNA/target，再把 `-target` 传给烧录和抓取脚本。

### 2. 本地仿真回归

```powershell
python Tool/python/check_rx_chain.py --quick
python Tool/python/check_rx_chain.py --tests end2end --fast-fir
```

`check_rx_chain.py` 是当前 RX_CHAIN_TASKS 的主入口，场景、判据和真实 FIR/快速 FIR 边界见 `Sim/README.md`。旧 `run_qpsk_rx_demod_*` 与 `run_pl_comm_top_external_rx_*` 文件名保留为兼容包装，统一调用新端到端回归，不再把旧 `qpsk_rx_fixed_demod` 加入 XPR。TX 基线仍可用 `run_qpsk_tx_single_dac_sim.tcl`。

### 3. 生成上板镜像

```powershell
# 当前板本地回环或 external_rx profile
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs loopback_prbs
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs external_rx

# 历史两板链路复现
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_original_interface_tx_bitstream.tcl -tclargs prbs
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/run_new_interface_rx_bitstream.tcl
```

`run_second_board_tx_bitstream.tcl` 已弃用并会报错，避免把新 HS 接口误当 TX。

主要产物目录：

- `artifacts/loopback/` / `artifacts/loopback_prbs/`：本地 32-symbol sync + 256-symbol PRBS7 固定帧 loopback 镜像。
- `artifacts/external_rx/`：单板 external RX 镜像。
- `artifacts/original_tx_prbs/`：板 A 原 AX7020 风格接口 PRBS TX-only 镜像。
- `artifacts/original_tx_gray/`：板 A 原 AX7020 风格接口 Gray TX-only 镜像。
- `artifacts/new_interface_rx/`：板 B 新 HS 接口 RX 镜像。
- `artifacts/xsa/`：导出的 XSA / 带 bitstream XSA。

AX7020 profile 的 bitstream 会同时外引两路便于示波器比较的串行码流：

- J11 PIN3 / F17：`scope_tx_bit`，TX QPSK 符号按 `sym[1] -> sym[0]` 输出。
- J11 PIN4 / F16：`scope_rx_bit`，RX 有效 payload 符号按相同位序输出。

固定 100 MHz / 2 Msym/s 下，每位保持 25 clocks（250 ns），连续数据为 4 Mbit/s NRZ，不是单个时钟周期的窄脉冲。双通道测量时先在 RX 锁定后的 payload 区间找相同位形，再补偿 TX 到 RX 的固定横向延迟。`external_rx` 下 TX 路恒为 0，`original_tx_*` 下 RX 路恒为 0；要在同一块板上直接对比应使用 `loopback` / `loopback_prbs`。`new_interface_rx` 不外引这两路信号，因为新板普通 IO 与 Bank VCCO 尚未确认。

上电或烧录前先核对 J11 PIN3/PIN4 和 3.3 V Bank VCCO；只用高阻示波器探头观察 FPGA 输出，不要从外部信号源驱动这些管脚。

当前板卡指纹：

- 板 A：当前使用的 AX7020 风格接口板，FPGA DNA `3A1691221322147B`。
- 板 B：已停用的新 HS 接口板，历史 FPGA DNA `3A16927471382023`。
- Digilent cable serial `210512180081` 是下载器/线的身份，不能单独区分板卡。

#### 论文波形与整帧误码测试

```powershell
$vivado = 'D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat'
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs original_tx_prbs -observe
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs external_rx_ber
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs loopback_prbs_ber
```

| 用途 | 产物目录 | 功能 |
| --- | --- | --- |
| 独立发射 | `artifacts/original_tx_prbs_waveforms/` | DAC 发射固定 PRBS 帧，ILA 记录发送符号、映射与 TX RRC 成型 I/Q。 |
| 独立接收 | `artifacts/external_rx_ber/` | 从外部 ADC 接收，ILA 记录 RX 与 SPI，J11 输出整帧 SPI。 |
| 单板回环 | `artifacts/loopback_prbs_ber/` | DAC 和 ADC 同时工作，模拟链路由板外接线连接。 |

每个目录分别存放对应的 `.bit` 和 `.ltx`。原 ILA 的六路探针保持原顺序，ADC/DAC 并口码值沿用原探针。RX 版记录 DDC、RRC、AGC、Gardner、载波恢复前后的 I/Q、载波环频率字、锁定状态和 SPI。ILA 每次记录 4096 个 100 MHz 采样点，即 40.96 µs。

板卡运行后，为对应板选择 JTAG target/device 与配套 `.ltx`。可在 Hardware Manager 用 `rx_lock` 上升沿及预触发位置查看进入锁定的局部过程，或用现有批处理抓取稳态 CSV。

```powershell
& $vivado -mode batch -source scripts/capture_external_rx_ila.tcl -tclargs -target $jtagTarget -device $jtagDevice -ltx $ltx -out $rawCsv
python Tool/python/decode_qpsk_waveforms.py $rawCsv --out $decodedCsv
```

画星座图时按各级的 `*_valid` 筛选。`timing_i/q` 是载波恢复输入，`carrier_i/q` 是输出，两者的 valid 时刻有流水线延迟。`frequency_est_hz` 按标称 2 Msym/s 由环路频率字换算。记录实验条件、板卡和镜像版本时保留原始 CSV 与解包 CSV。

板 A 的 J11 接 STM32 SPI 从机，按 AX7020 手册的默认 3.3 V Bank 35 接线。

| J11 | FPGA | STM32 |
| --- | --- | --- |
| PIN1 | GND | GND |
| PIN5 | F20 `ber_data` | MOSI |
| PIN7 | G20 `ber_sck` | SCK |
| PIN9 | H18 `ber_nss` | NSS |

SPI Mode 0、5 MHz，每次 NSS 低电平传输 72 字节，MSB first。内容依次为实际判决的 64 bit 同步字与 512 bit payload。初次捕获从下一完整帧开始导出，失锁时丢弃未收齐帧。

QSPI `BOOT.BIN` 与 `boot.bif` 放在各自的产物目录。TX 版封装现有 `FSBL.elf` 和 TX bitstream，FSBL 配置 PL 后 CPU 进入等待。RX 版及回环版还封装 `dma_transfer.elf`，用于原始 ADC 搬运。应按所需角色选择该目录下的 `BOOT.BIN`。上电运行后加载同目录的 `.ltx` 即可采集 ILA。

### 4. 初始化 PS/FCLK

```powershell
& "D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat" scripts/init_ps7_fclk.tcl -target <xsct_target>
```

本工程 PL 主采样/debug 时钟依赖 PS `FCLK_CLK0`。只下载 PL bitstream 但 PS/FCLK 没运行时，Vivado 可能显示 FPGA DONE，但随后报：

- `debug hub core was not detected`
- `design has no supported debug core(s)`
- ILA count 为 `0`

如果还需要让 PS 端裸机程序实际运行，可下载 ELF：

```powershell
& "D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat" scripts/download_ps_app.tcl -target <xsct_target>
```

默认 ELF 是最新 external-RX smoke build 的 `baremetal_dma_rx_smoke.elf`；可用 `-elf <path>` 覆盖。若 `download_ps_app.tcl -list` 没有列出 APU/Cortex-A9 target，则还不能下载运行 PS 程序，需要先解决 PS JTAG target 可见性。

若用 Vitis GUI Debug 临时下载板 A 的实验镜像，在下载配置中选对应角色的 `.bit` 并使用现有 PS 平台。历史生成的 Vitis 下载脚本曾指向 `new_interface_rx`，切换到板 A 时应核对实际下载的文件。只用 Vivado 加载 PL 时，可用上面的 XSCT 脚本初始化 PS/FCLK。

### 5. RX 输入预检与完整检查

```powershell
# 只看 ADC 输入活动
powershell -ExecutionPolicy Bypass -File scripts/check_external_rx_board.ps1 -Mode external_rx_ber -Target <target> -SignalOnly

# 输入存在后，做完整 lock/valid 检查
powershell -ExecutionPolicy Bypass -File scripts/check_external_rx_board.ps1 -Mode external_rx_ber -Target <target>

# 如果板 A 已通过 QSPI 启动或已由 Vitis 配置，直接抓 ILA
powershell -ExecutionPolicy Bypass -File scripts/check_external_rx_board.ps1 -Mode external_rx_ber -Target <target> -NoProgram
```

如果物理链路不确定，先用 `-SignalOnly -MinAdcAcRms 20 -MinAdcBandPowerRatio 0.5`。若 ADC span/RMS 仍只有个位数，优先查外部输入、RX 模拟链路、ADC 供电/偏置/连接。若已由 Vitis 烧入接收端 bit 并初始化 PS/FCLK，后续抓取建议加 `-NoProgram`，避免重烧 PL 后丢失当前 PS/FCLK 状态。

## PS/FCLK 没跑起来的常见原因

当前症状若是 PL 下载成功但 XSCT `targets` 为空，常见原因包括：

- 板子 PS 侧没有上电、复位未释放，或电源时序异常。
- JTAG 链只看到 PL/FPGA device，没看到 ARM DAP/APU；可能是 JTAG 线、驱动、链路枚举或目标选择问题。
- 启动模式/BOOT 跳线让 PS 停在异常状态，或外部 boot 介质/FSBL 没启动。
- 没运行 FSBL/`ps7_init`，导致 `FCLK_CLK0` 没打开；这会直接让 ILA/debug_hub 无时钟。
- PS7 init 脚本和当前硬件平台不匹配，或 XSA/硬件平台不是这块板生成的。
- 多块板同时连接时选错了 XSCT target，实际初始化了另一块板或没有选中 APU。
- hw_server/cs_server 状态脏；可以关闭 Vivado/Vitis 后重新枚举，必要时重插 JTAG/重启板电源。

## Vivado/Vitis 权限提示

如果普通沙箱内运行 Vivado/Vitis 出现 `.hdi.isWriteableTest`、`rundef.js Access denied`、临时目录不可写等权限问题，用提升权限重跑同一条命令。此类错误通常不是 RTL 或脚本逻辑问题。

## 脚本分组

- 仿真：`run_qpsk_*_sim.tcl`、`run_pl_comm_top_external_rx*_sim.tcl`
- 集成/综合/实现：`check_rx_integration.tcl`、`run_synth_check.tcl`、`run_impl_check.tcl`
- 模式/约束切换：`set_qpsk_rx_board_mode.tcl`、`select_qpsk_board_io_constraints.tcl`（AX7020 时同步启用 J11 scope XDC）
- bitstream：`run_external_rx_bitstream.tcl`、`run_original_interface_tx_bitstream.tcl`、`run_new_interface_rx_bitstream.tcl`
- 烧录/抓取：`program_bitstream.tcl`、`program_external_rx_bitstream.tcl`、`capture_external_rx_ila.tcl`
- 板级检查：`check_external_rx_board.ps1`、`wait_external_rx_signal.ps1`、`run_two_board_external_link.ps1`
- PS/XSA/Vitis：`init_ps7_fclk.tcl`、`download_ps_app.tcl`、`export_current_xsa.tcl`、`test_vitis_xsa_build.tcl`
- 工程恢复：`rebuild_project_current.tcl`
- RX 源/IP 基线：`add_rx_chain_sources.tcl`（加入当前 13 个 RX RTL 和 3 个生成 IP，并移除旧解调器/XCI/J11 引用）
