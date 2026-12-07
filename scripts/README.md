# 上板与构建操作手册

本目录放 Vivado/Vitis/板级 bring-up 自动化脚本。除非只做离线分析，建议在工程根目录运行这些命令。

当前实验使用 AX7020 板 A 接口配置。选镜像前核对目标板和实验用途，近期结果见 [工作进展](../工作进展.md)。

默认工具路径：

- Vivado：`D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat`
- XSCT：`D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat`

## 常用流程

### 1. 枚举 JTAG 板子

```powershell
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/list_hw_targets.tcl
& "D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat" scripts/init_ps7_fclk.tcl -list
```

先确认 Vivado 的 target/device 与 FPGA DNA，再把对应的 `-target` 传给烧录和抓取脚本。XSCT 目标号以 XSCT 自身的枚举结果为准。

| 板卡 | FPGA DNA |
| --- | --- |
| 原 AX7020 板 A | `3A1691221322147B` |
| 本次更换 Linux SD 卡的同配置 AX7020 | `2A1692747021384B` |
| 已停用的 HS 板 B | `3A16927471382023` |

Digilent cable serial `210512180081` 标识下载器。板 B 的历史镜像为 `new_interface_rx`，旧联调记录见 [工作历史](../工作历史.md#2026-06-12)。

### 2. 本地仿真回归

RX 主回归、TX、整帧 SPI 和 Web 监测的运行命令统一维护在 [仿真手册](../Sim/README.md)。

### 3. 生成上板镜像

```powershell
$vivado = 'D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat'
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs original_tx_prbs -observe
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs external_rx_ber
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs loopback_prbs_ber
& $vivado -mode batch -source scripts/run_external_rx_bitstream.tcl -tclargs unified_ctrl
```

| Profile | 用途 | 生成目录 |
| --- | --- | --- |
| `original_tx_prbs -observe` | 独立发射，ILA 记录 TX 符号和成型 I/Q | `artifacts/original_tx_prbs_waveforms/` |
| `external_rx_ber` | 独立接收，ILA 记录 RX 与 SPI，J11 输出整帧 SPI | `artifacts/external_rx_ber/` |
| `loopback_prbs_ber` | 同板收发，使用板外模拟回环及整帧 SPI | `artifacts/loopback_prbs_ber/` |
| `unified_ctrl` | 信号源与 Web 监测，PL 支持 AXI4-Lite 配置与采集 | `artifacts/unified_ctrl/` |

各构建命令都会更新本机当前 Vivado 工程，按需要选择一条执行。使用生成的 `.bit` 及同次生成的 `.ltx`（有 ILA 时）。使用既有 QSPI 镜像前，核对 `BOOT.BIN` 中的 FSBL、PL 及 PS 应用与实验角色是否匹配。

经 JTAG 下载 PL 时，使用 `program_bitstream.tcl` 的 `-bit`、`-target` 和 `-device` 指定镜像与目标。需要 ILA 时传入同次构建的 `-ltx`，再按第 4 节确认时钟。

#### 论文波形与整帧误码测试

论文 RX ILA 记录 DDC、RRC、AGC、Gardner、载波恢复前后的 I/Q、载波环频率字、锁定状态和 SPI。每次记录 4096 个 100 MHz 采样点，即 40.96 µs。

板卡运行后，为对应板选择 JTAG target/device 与配套 `.ltx`。可在 Hardware Manager 用 `rx_lock` 上升沿及预触发位置查看进入锁定的局部过程，或用现有批处理抓取稳态 CSV。

```powershell
$jtagTarget = Read-Host 'Vivado target 序号或名称匹配串'
$jtagDevice = Read-Host 'Vivado FPGA device 序号或名称匹配串'
$rawCsv = 'Tool/data/external_rx_ber_ila.csv'
& $vivado -mode batch -source scripts/capture_external_rx_ila.tcl -tclargs -target $jtagTarget -device $jtagDevice -ltx artifacts/external_rx_ber/Ez_QPSK_external_rx_ber.ltx -out $rawCsv
python Tool/python/decode_qpsk_waveforms.py $rawCsv --out Tool/data/external_rx_ber_decoded.csv
```

星座绘制、频率字和数据保存口径见 [数据处理说明](../Tool/README.md#ila-数据解码)。

板 A 的 J11 接 STM32 SPI 从机，按 AX7020 手册的默认 3.3 V Bank 35 接线。

| J11 | FPGA | STM32 |
| --- | --- | --- |
| PIN1 | GND | GND |
| PIN5 | F20 `ber_data` | MOSI |
| PIN7 | G20 `ber_sck` | SCK |
| PIN9 | H18 `ber_nss` | NSS |

SPI Mode 0、5 MHz，每次 NSS 低电平传输 72 字节，MSB first。内容依次为实际判决的 64 bit 同步字与 512 bit payload。初次捕获从下一完整帧开始导出，失锁时丢弃未收齐帧。

#### 示波器码流

AX7020 的 J11 PIN3/F17 为 `scope_tx_bit`，PIN4/F16 为 `scope_rx_bit`。两路按 `sym[1] → sym[0]` 串行输出，每位 25 个 100 MHz 周期，即 250 ns、4 Mbit/s NRZ。用回环镜像对比 RX 锁定后的 payload，并补偿链路延时。板 B profile 不外引这两路。

探测前核对实物管脚和 3.3 V Bank VCCO，采用高阻探头及板上 GND。

### 4. 初始化 PS/FCLK

```powershell
$xsct = 'D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat'
$psTarget = Read-Host 'XSCT Cortex-A9 目标号或名称匹配串'
& $xsct scripts/init_ps7_fclk.tcl -target $psTarget
```

本工程 PL 主采样/debug 时钟依赖 PS `FCLK_CLK0`。只下载 PL bitstream 但 PS/FCLK 没运行时，Vivado 可能显示 FPGA DONE，但随后报：

- `debug hub core was not detected`
- `design has no supported debug core(s)`
- ILA count 为 `0`

如果还需要让 PS 端裸机程序实际运行，可下载 ELF：

```powershell
$psApp = Read-Host '与当前硬件平台匹配的 ELF 路径'
$psInit = Read-Host '与当前硬件平台匹配的 ps7_init.tcl 路径'
& $xsct scripts/download_ps_app.tcl -target $psTarget -elf $psApp -ps7-init $psInit
```

ELF 用 `-elf` 指定，初始化脚本用 `-ps7-init` 指定。选用与当前 `.bit` 和 XSA 对应的文件。XSCT 未列出 APU/Cortex-A9 时，先检查供电、复位、JTAG 链及启动模式。

Vitis GUI Debug 同样需核对下载配置里的实际 `.bit` 和 PS 平台。GUI 流程已初始化时，抓取直接用 `-NoProgram`。

### 5. RX 输入预检与完整检查

```powershell
$jtagTarget = Read-Host 'Vivado target 序号或名称匹配串'
# 只看 ADC 输入活动
& scripts/check_external_rx_board.ps1 -Mode external_rx_ber -Target $jtagTarget -SignalOnly

# 输入存在后，做完整 lock/valid 检查
& scripts/check_external_rx_board.ps1 -Mode external_rx_ber -Target $jtagTarget

# 如果板 A 已通过 QSPI 启动或已由 Vitis 配置，直接抓 ILA
& scripts/check_external_rx_board.ps1 -Mode external_rx_ber -Target $jtagTarget -NoProgram
```

如果物理链路不确定，先用 `-SignalOnly -MinAdcAcRms 20 -MinAdcBandPowerRatio 0.5`。若 ADC span/RMS 仍只有个位数，优先查外部输入、RX 模拟链路、ADC 供电/偏置/连接。若已由 Vitis 烧入接收端 bit 并初始化 PS/FCLK，后续抓取建议加 `-NoProgram`，避免重烧 PL 后丢失当前 PS/FCLK 状态。

调外部信号源时，`wait_external_rx_signal.ps1` 可轮询。该脚本的 `external_rx` 模式使用普通 RX 镜像，可加 `-Target`、`-RunFullCheck` 和 `-MaxAttempts 10 -IntervalSeconds 2`。BER 镜像使用上面的 `check_external_rx_board.ps1 -Mode external_rx_ber`。

### 6. Linux SD 卡

换卡使用 `artifacts/linux_sd/sd_card/` 的成品。把 `BOOT.BIN`、`boot.scr`、`uImage`、`devicetree.dtb`、`uramdisk.image.gz`、`siggen_web.py` 和 `cf_ddns` 放到首个 FAT32 分区的根目录。用电脑读卡器时，先核对盘符和容量，复制后重新挂载并逐文件比对 SHA-256。

卡已插在板上时，可从同硬件配置的 AX7020 通过 JTAG 写卡。先按第 1 节核对连接板的 DNA，保持单板连接。以下流程使用 `Vitis_WS/fsbl_sd_qspi/` 现有 standalone BSP（`xilffs` 启用长文件名）和 `ps7_init.tcl`。

```powershell
& scripts/build_sd_writer.ps1
$xsct = 'D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat'
& $xsct scripts/write_sd_via_jtag.tcl -linux -check-only
& $xsct scripts/write_sd_via_jtag.tcl -linux
```

脚本会复位板卡并在 DDR 运行临时写入程序。`-check-only` 只检查 FAT32 挂载。写入时逐个读回比对并打印 CRC32，最后卸载 SD 卡。只有在确认该卡可清空时才对写入命令加 `-force-mkfs`，重新格式化为 FAT32。

写卡后选择板卡 SD 启动模式，断电再上电。用 115200 8N1 串口确认 U-Boot 和 Linux 启动，再通过板卡 IP 查看 Web 页面及 PL v2.1 状态。板卡无需常连 PC 即可从 SD 启动。

`pack_linux_sd.ps1` 将本地 FSBL、`unified_ctrl` bitstream 和 `u-boot.elf` 打包为 `BOOT.BIN`，再复制 Linux 产物。重新构建时用 `-OutDir` 指定单独的试验目录，并核对输入的设备树、启动脚本和根文件系统版本以及 `cf_ddns` 是否已加入。当前 `raw/` 与修订后的 `sd_card/` 内容有差异。`boot_linux_jtag.tcl` 用于 DDR 临时启动调试。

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

## 工程恢复

日常直接打开本机 `Ez_QPSK.xpr`。在干净源码副本中，从仓库父目录运行以下命令恢复工程：

```powershell
& 'D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat' -mode batch -source Ez_QPSK/scripts/rebuild_project_current.tcl -tclargs --origin_dir Ez_QPSK/scripts --project_name Ez_QPSK
```

工程恢复使用 `add_rx_chain_sources.tcl`。若尚无生成的 DDS/FIR IP，按 [仿真手册](../Sim/README.md#rx-主回归) 准备系数与 XCI。需要单独检查集成、综合或实现时，用 `check_rx_integration.tcl`、`run_synth_check.tcl` 或 `run_impl_check.tcl`。导出 XSA 和验证 BSP 见 [PS 软件说明](../sw/README.md)。
