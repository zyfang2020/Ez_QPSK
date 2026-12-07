# QPSK RX 小模型逐文件派发清单

归档说明：以下是 RX 首次实施时的任务分解。当前接口见 [RX 链路规范](../RX_CHAIN_SPEC.md)，当前验证命令见 [仿真手册](../../Sim/README.md)。

配套规范：docs/RX_CHAIN_SPEC.md

用途：按照本文件顺序，把任务逐个交给小模型。除明确标注的修改任务外，每次只允许小模型修改一个文件。

## 1. 总执行顺序

不能直接从第 9 节模块全部盲写。完整顺序固定为：

1. 生成系数和同步字资产脚本。
2. 运行资产脚本并核验输出。
3. 编写 Vivado IP 创建脚本。
4. 运行 Vivado，生成 DDS/FIR IP。
5. 根据真实 XCI/VE0/仿真结果回填 IP 参数。
6. 按 RX_CHAIN_SPEC.md 第 9 节顺序实现 RTL。
7. 修改 TX 测试源。
8. 编写单元 testbench。
9. 编写端到端 testbench。
10. 修改顶层和工程 Tcl。
11. 移除旧 demod/debug。
12. 统一审查和回归。

第 5 步完成后，才可以开始 rx_dds_wrapper、rx_decim_fir 和 rx_rrc_filter。

## 2. 每次派发的通用规则

给小模型的每条任务都附加下面这段：

    工程路径为 D:\Project\ProjectVivado\Ez_QPSK。

    先完整阅读 docs/RX_CHAIN_SPEC.md，并重点遵守本任务指定章节。

    你只负责指定文件，不得修改、创建或删除其他文件。不得修改规范文件。

    要求：
    1. 目标为 Vivado 2020.2 / xc7z020clg400-2。
    2. 使用可综合 Verilog，不使用 real、动态数组或仿真数学函数实现 RTL。
    3. 不得修改规范规定的 module 名、端口、参数、位宽或符号方向。
    4. 所有模块共用 100 MHz 时钟，只用 valid 表示采样事件，不增加新时钟域。
    5. 不增加 ready 端口，不得通过停顿输入解决吞吐问题。
    6. signed 扩展、rounding、saturation 必须显式实现。
    7. 不逐元素 reset 大型数组或 sample history。
    8. 不添加 DONT_TOUCH。
    9. 只实现当前文件职责，不复制相邻模块算法。
    10. 完成后报告固定 latency、主要 accumulator 位宽、缩位位置和可能的溢出边界。
    11. 最后运行 git diff -- <指定文件>，确认只修改了指定文件。

若小模型要求修改相邻文件，拒绝该修改；先记录问题，等对应文件的独立任务处理。

## 3. 准备任务

### 任务 P1：资产生成脚本

目标文件：

    Tool/python/gen_rx_assets.py

复制给小模型：

    请只创建 Tool/python/gen_rx_assets.py。

    阅读 docs/RX_CHAIN_SPEC.md 第 5、7、8、9.4、9.5 和 12 节。

    脚本职责：
    1. 生成 100 MHz 输入、10 倍抽取的抗混叠 FIR 系数。
    2. 指标为 passband edge=1.5 MHz、stopband start=5.0 MHz、passband ripple<=0.10 dB、stopband>=60 dB。
    3. 生成 10 MHz、2 Msym/s、5 SPS、beta=0.50、span=8、41 taps 的 RX-RRC。
    4. 系数量化为 signed 18-bit Q1.17。
    5. 验证规范固定同步字 64'h3897_DDCA_927A_314C 的 symbol balance、循环移位相关和四象限相关。
    6. 不允许脚本自行替换规范中的同步字。
    7. 输出以下文件：
       IP/coeff/rx_decim_100m_to_10m.coe
       IP/coeff/rx_rrc_beta050_5sps.coe
       artifacts/rx_assets/rx_decim_response.csv
       artifacts/rx_assets/rx_rrc_response.csv
       artifacts/rx_assets/rx_sync_report.txt
    8. 脚本必须可重复运行并自动创建输出目录。
    9. 控制台打印 tap 数、量化后 DC gain、passband ripple、stopband attenuation、RRC 能量和同步字最坏相关值。
    10. 生成物不在本任务中手工创建，只编写脚本。

    只修改这一个文件，完成后说明依赖的 Python 库和运行命令。

完成后由主执行者运行：

    python Tool/python/gen_rx_assets.py

检查：

- 脚本正常退出；
- 两个 COE 文件存在；
- 抽取 FIR 达到指标；
- RRC 为 41 taps；
- 同步字报告没有旋转/循环移位完全匹配；
- 不接受 NaN、系数全零或量化溢出。

### 任务 P2：Vivado IP 创建脚本

目标文件：

    scripts/create_rx_dsp_ips.tcl

复制给小模型：

    请只创建 scripts/create_rx_dsp_ips.tcl。

    阅读 docs/RX_CHAIN_SPEC.md 第 4、5、9.2、9.4、9.5 和 12 节。

    脚本必须面向 Vivado 2020.2 和 xc7z020clg400-2，并使用已经生成的：
    IP/coeff/rx_decim_100m_to_10m.coe
    IP/coeff/rx_rrc_beta050_5sps.coe

    创建三个 IP：
    1. qpsk_rx_dds
       - DDS Compiler 6.0
       - phase-to-sin/cos
       - wrapper 接收 32-bit phase；DDS direct phase LUT 使用 s_phase[31:16] 的 16 bit
       - sin/cos signed 16 bit
       - 每时钟一个输入
    2. qpsk_rx_decim_fir
       - FIR Compiler 7.2
       - signed 18-bit input
       - signed 18-bit coefficients
       - decimation=10
       - full precision output
       - 每时钟一个输入
    3. qpsk_rx_rrc_fir
       - FIR Compiler 7.2
       - signed 20-bit input
       - signed 18-bit coefficients
       - 41 taps
       - single-rate
       - full precision output

    要求：
    - IP 输出目录固定放在 IP/generated。
    - 脚本可重复执行。
    - 已存在同名 IP 时检查并按脚本配置重新生成，不能依赖 GUI 当前状态。
    - generate_target all。
    - export_ip_user_files 或生成仿真所需文件。
    - 最后打印各 IP 的 CONFIG 属性和生成路径。

    只修改这一个文件。不要修改工程、RTL、规范或其他 Tcl。

完成后运行：

    & "D:\Program_Files\Xilinx\Vivado\2020.2\bin\vivado.bat" -mode batch -source scripts/create_rx_dsp_ips.tcl

若属性名在 Vivado 2020.2 不存在，只修正该 Tcl 文件，不让小模型修改 RTL 规避。

### 任务 P3：回填 IP 事实

目标文件：

    docs/RX_CHAIN_SPEC.md

此任务只在三个 IP 成功生成后执行。

复制给小模型：

    只修改 docs/RX_CHAIN_SPEC.md 第 12 节中的 TBD 字段。

    只读检查以下生成内容：
    - IP/generated 下的 XCI
    - 对应 VEO/VHO instantiation template
    - synthesis/simulation model 中声明的端口

    回填：
    - DDS_IP_LATENCY
    - DDS_HAS_INPUT_TREADY
    - DDS_OUTPUT_TDATA_LAYOUT
    - DECIM_IP_LATENCY
    - DECIM_OUTPUT_W
    - DECIM_OUTPUT_BINARY_POINT
    - RRC_IP_LATENCY
    - RRC_OUTPUT_W
    - RRC_OUTPUT_BINARY_POINT

    不得修改规范的其他接口、算法或数值。

    每个回填值后增加一行来源注释，写明 XCI/VEO 文件路径和对应属性或端口。

    如果仅靠静态文件无法确定 latency，不得猜测；保留 TBD，并明确需要哪一个最小仿真来测量。

如果仍有 latency TBD，先编写 IP latency testbench，不得开始 wrapper。

## 4. RTL 模块任务顺序

准备任务完成后，严格按下面顺序派发。

### 任务 R1

目标：

    RTL/modem/rx_adc_frontend.v

使用通用规则，并补充：

    实现 docs/RX_CHAIN_SPEC.md 第 9.1 节。
    不实现 AGC、滤波、NCO、lock 或 debug。
    DC state 只在 en && s_valid 时更新。
    大型历史数组不是本模块需要的结构，不得添加。

### 任务 R2

目标：

    RTL/modem/rx_dds_wrapper.v

前置条件：

- 第 12.1 节 DDS TBD 已全部回填。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.2 节。
    只能实例化生成的 qpsk_rx_dds，不得重新写 sin/cos LUT。
    TAG_W 必须可参数化。
    tag shift latency 必须严格等于规范回填的 DDS_IP_LATENCY。
    若 IP 有 input tready，在 translate_off 区域检查有效输入期间不得拉低。

### 任务 R3

目标：

    RTL/modem/rx_ddc.v

前置条件：

- R1、R2 已完成。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 6.1 和 9.3 节。
    rx_dds_wrapper 的 tag 携带 signed 12-bit ADC sample。
    不得假定 DDS latency，必须依赖 wrapper 对齐后的 tag。
    验证 Q 路使用负 sin。

### 任务 R4

目标：

    RTL/modem/rx_decim_fir.v

前置条件：

- 第 12.2 节全部回填。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.4 节。
    I/Q 分别实例化 qpsk_rx_decim_fir。
    两个 IP 的 ready、valid 和 latency 必须一致。
    对 full-precision 输出执行规范定义的 rounding/saturation。

### 任务 R5

目标：

    RTL/modem/rx_rrc_filter.v

前置条件：

- 第 12.3 节全部回填。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.5 节。
    I/Q 分别实例化 qpsk_rx_rrc_fir。
    不得在 RTL 内再次硬编码另一组 RRC 系数。
    确保稀疏输入 valid 能正确驱动 FIR IP。

### 任务 R6

目标：

    RTL/modem/rx_agc.v

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.6 节。
    AGC 只能使用受限 block shift，不实现除法器。
    signal_present 必须包含迟滞。
    无信号时不得逐步放大到持续饱和。

### 任务 R7

目标：

    RTL/modem/rx_farrow_interp.v

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.7 节。
    必须使用四点三次 Lagrange/Farrow。
    不得把实现降级为线性插值。
    I/Q 共用完全相同的 mu 和 valid pipeline。

### 任务 R8

目标：

    RTL/modem/rx_timing_gardner.v

前置条件：

- R7 已完成。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.8 节。
    输入为约5 SPS，内部生成2 SPS early/mid/late，每symbol输出一个mid。
    timing NCO 必须覆盖标称 2.000 Msym/s 以及相对偏差 +/-100 ppm
    （1.9998/2.0002 Msym/s）。符号率偏差由 Gardner PI 环积分项调节
    timing NCO interval 来跟踪，不增加独立符号率估计或跟踪模块。
    timing_lock 不得只使用固定等待计数。

### 任务 R9

目标：

    RTL/modem/rx_carrier_recovery.v

前置条件：

- R2 已完成。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 6.2 和 9.9 节。
    acquisition 使用QPSK四次方频率鉴别器。
    tracking 使用decision-directed Costas。
    使用 rx_dds_wrapper，不得手写16点相位LUT。
    捕获范围至少覆盖正负50 kHz。
    本模块不得尝试解决90度固定象限歧义。

### 任务 R10

目标：

    RTL/modem/rx_qpsk_slicer.v

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 6.3 和 9.10 节。
    输出固定为 {q_negative, i_negative}。
    I或Q为0时按非负处理。

### 任务 R11

目标：

    RTL/modem/rx_sync_resolver.v

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 7、8 和 9.11 节。
    同步字必须直接使用64'h3897_DDCA_927A_314C。
    同时检查四种rotation。
    只在256-symbol payload区间输出m_valid。
    不实现CRC、header或byte packing。

### 任务 R12

目标：

    RTL/modem/rx_acquisition_manager.v

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 9.12 节。
    状态只能是WAIT_SIGNAL、TIMING_ACQ、CARRIER_ACQ、SYNC_SEARCH、TRACK。
    不在本模块重新计算DSP metric。
    本模块是控制FSM，不是debug模块。

### 任务 R13

目标：

    RTL/modem/qpsk_rx_demod.v

前置条件：

- R1 至 R12 全部完成。

补充提示：

    实现 docs/RX_CHAIN_SPEC.md 第 3 和 9.13 节。
    只实例化和连接模块，不在顶层实现算法。
    对外只提供s_adc/s_valid/cfg_phase_inc和m_sym/m_valid/m_lock/m_sync。
    不增加旧debug端口。

## 5. TX 修改任务

### 任务 T1

目标：

    RTL/source/qpsk_test_gen.v

复制给小模型：

    只修改 RTL/source/qpsk_test_gen.v。

    阅读 docs/RX_CHAIN_SPEC.md 第 7 和 10 节。

    保留现有Gray、PRBS和constant模式的用途。
    将frame mode修改为：
    - 32-symbol固定同步字；
    - 256-symbol PRBS7 payload；
    - 周期循环；
    - payload开始时PRBS seed重新加载7'h5D。

    同步字固定为64'h3897_DDCA_927A_314C，MSB-first，每次输出2 bit。
    状态只在en && m_ready时推进。
    不修改QPSK mapper或TX-RRC。

## 6. testbench 任务

RTL 文件完成后再派 testbench，不让实现模块的小模型同时编写测试。

顺序：

1. Sim/tb_rx_adc_frontend.v
2. Sim/tb_rx_ddc.v
3. Sim/tb_rx_filters.v
4. Sim/tb_rx_agc.v
5. Sim/tb_rx_farrow_interp.v
6. Sim/tb_rx_timing_gardner.v
7. Sim/tb_rx_carrier_recovery.v
8. Sim/tb_rx_sync_resolver.v
9. Sim/tb_qpsk_rx_demod_end2end.v

通用 testbench 提示：

    只创建指定testbench文件。
    读取docs/RX_CHAIN_SPEC.md中对应模块和验收章节。
    testbench必须自检查，失败打印[FAIL]并结束，通过打印[PASS]。
    不允许只生成波形、不做自动判定。
    不依赖旧qpsk_rx_fixed_demod内部层次信号。

端到端 testbench 必须覆盖：

- 无扰动；
- 四种初始象限；
- 任意symbol timing offset；
- 0、正负3、正负15、正负35 kHz；
- 2.000 Msym/s 以及 +/-100 ppm（1.9998/2.0002 Msym/s）；
- ADC DC；
- 幅度变化；
- quantization noise；
- late start；
- signal loss/reacquisition；
- payload symbol逐个比较。

## 7. 顶层集成任务

单元测试和端到端测试通过后再改顶层。

### 任务 I1

目标：

    RTL/top/pl_comm_top.v

要求：

- 删除 qpsk_rx_fixed_demod 实例；
- 实例化 qpsk_rx_demod；
- 删除旧 debug wire 和 96-bit bus；
- raw DMA 分支保持不变；
- demod 输入继续直接 tap cap_data/cap_valid；
- 不连接任何 ready 回 ADC；
- 产生 rx_sym、rx_valid、rx_lock、rx_sync。

### 任务 I2

目标：

    RTL/top/pl_comm_top_fixed_cfg.v

要求：

- 删除旧 rx_demod_bit 和旧 debug bus；
- 使用新的 rx_sym/rx_valid/rx_lock/rx_sync；
- loopback测试模式选择新的周期sync+PRBS source；
- 不修改PS/BD/DMA结构。

### 任务 I3

工程 Tcl 和 source 清理由主模型统一完成，不交给多个小模型并行修改：

- scripts/rebuild_project_current.tcl；
- simulation Tcl；
- bitstream Tcl；
- BD module reference；
- ILA probe；
- J11旧debug约束；
- XPR中的历史缺失IP引用；
- 从sources移除qpsk_rx_fixed_demod.v。

## 8. 每个任务完成后的处理

每完成一个文件：

1. 检查 git diff -- <文件>。
2. 如果修改了其他文件，先撤销其他文件的改动。
3. 检查module端口是否和规范逐字一致。
4. 做语法/elaboration检查。
5. 记录小模型报告的latency和位宽。
6. 不在此阶段调环路参数。
7. 将文件保留，继续下一任务。

以下情况必须暂停后续任务：

- 小模型认为规范接口无法实现；
- DDS/FIR input ready 不能保持；
- IP latency仍为TBD；
- FIR输出binary point无法确定；
- 某模块需要改变上游数据位宽；
- 发现DDC、Costas或rotation符号约定冲突。

这些属于规范问题，不能由小模型在单个文件里自行绕过。

## 9. 最简派发方式

准备任务完成后，实现第 9 节模块时，可以重复使用下面这一条，只替换章节和文件：

    工程路径为 D:\Project\ProjectVivado\Ez_QPSK。

    请完整阅读 docs/RX_CHAIN_SPEC.md，并实现其中第 <章节号> 节规定的模块。

    你只负责 <目标文件>，不得修改、创建或删除其他文件，也不得修改规范。

    严格保持规范给出的module名、端口、位宽、时钟、valid、符号方向、rounding和saturation规则。使用Vivado 2020.2可综合Verilog，不增加ready、新时钟域、DONT_TOUCH或大型数组逐项reset。

    完成后：
    1. 自查端口与规范逐字一致；
    2. 说明固定latency；
    3. 说明关键accumulator位宽和缩位位置；
    4. 运行git diff -- <目标文件>；
    5. 确认只修改该文件。

因此，准备任务完成后可以直接按照：

    9.1 -> 9.2 -> 9.3 -> 9.4 -> 9.5 -> 9.6
    -> 9.7 -> 9.8 -> 9.9 -> 9.10 -> 9.11 -> 9.12 -> 9.13

逐个交给小模型。
