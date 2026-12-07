# PS Software Layout

`sw/` 用于存放 PS 端或配套软件源码，和 `RTL/`、`Sim/` 等硬件/仿真目录分开管理。

PS 端按实验用途使用 Linux Web 测试仪、裸机信号源和最小 DMA 接收示例。当前基线见 [工作进展](../工作进展.md)。

## Linux Web 测试仪

- `linux_ctrl/colab_build_ax7020_linux.py` 和 `linux_ctrl/ax7020-ez-qpsk.dts` 提供 Buildroot/Linux 构建入口及板级设备树。
- `linux_ctrl/siggen_web.py` 通过 `unified_ctrl` 的 AXI-Lite 寄存器控制发射和读取 ADC、星座与 BER；`linux_ctrl/cf_ddns/` 是可选的域名更新程序源码。
- `sd_writer/` 是板内 JTAG 写卡使用的临时裸机程序。打包、换卡和冷启动验证见 [Linux SD 卡流程](../scripts/README.md#6-linux-sd-卡)。

在 Colab 重建镜像时，把本机的 `linux_build.local.json` 与构建脚本放在同一目录。配置需要填写 `ap_passphrase`（8–63 字符）和 `root_password`，可选填 `sta_ssid`、`sta_psk` 设置默认 Wi-Fi 客户端。客户端也可通过 SD 根目录的 `wifi.conf` 配置。私密 JSON 及含有该配置的镜像保留在本机。

## 裸机 DMA 与信号源

- [裸机 DMA 接收](baremetal_dma_rx/README.md)验证从 PL AXIS 到 PS DDR 的采样数据，并通过 UART 输出二进制帧。
- `siggen_ctrl/` 提供 `unified_ctrl` 的裸机控制台和按键控制，由 `scripts/build_siggen_ctrl.ps1` 构建。
- `bit_switcher/` 属于原 SD 多 bitstream 切换方案，供历史复现。

## 命令行 XSA / BSP / 编译冒烟测试

先为目标 profile 完成实现，以下命令从当前 Vivado 工程导出带 bitstream 的 XSA，再构建裸机 DMA 示例。

```powershell
& "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/export_current_xsa.tcl -tclargs -include-bit -out artifacts/xsa/Ez_QPSK_current_with_bit.xsa
& "D:\Program_Files\Xilinx\Vitis\2020.2\bin\xsct.bat" scripts/test_vitis_xsa_build.tcl artifacts/xsa/Ez_QPSK_current_with_bit.xsa Vitis_WS/dma_xsa_smoke
```

该流程会：

1. 从当前 Vivado 工程导出 XSA。
2. 在被 Git 忽略的 `Vitis_WS/` 下创建临时 platform/BSP。
3. 从 XSA 重新生成 standalone BSP 和 FSBL。
4. 使用生成的 BSP 头文件/`libxil.a` 编译并链接 `sw/baremetal_dma_rx/main.c`。

`sw/baremetal_dma_rx/lscript.ld` 是用于命令行 smoke build 的 Zynq DDR linker script；如果后续 PS DDR map 变化，应从 Vitis 重新生成并同步更新。

Vitis GUI/Debug 流程中，`Program FPGA` 应使用同一板卡、同一 profile 导出的 bitstream 和 XSA，使 PS 程序与当前 BD、PL 地址映射保持一致。

只使用 PL/ILA 时，可运行 `ps7_init` 或由 FSBL 初始化 PS 后进入空循环。裸机 QSPI 与 Linux SD 使用各自的 `BOOT.BIN`。更新 PL bitstream 后应重新生成相应用途的启动包。

## Vitis 版本管理口径

- 当前建议 Vivado 和 Vitis 使用同一版本：`2020.2`。
- `Vitis_WS/` 是本机工作区和生成物目录，不作为源码入库。
- Git 中保留 `sw/` 下的手写应用源码和说明文件；standalone platform、BSP、FSBL、`.elf` 等由 Vitis 根据 Vivado 导出的 XSA 重新生成。
- 如果切回历史 Git 节点，应先用该节点的 Vivado 重建脚本恢复硬件工程并重新导出 XSA，再在 Vitis 中刷新或重建 platform / application。
