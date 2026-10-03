# QPSK RX 完整链路实现规范

状态：Draft-1（模块接口与算法边界已冻结；IP 实际延迟需在生成 IP 后回填）

目标工具：Vivado 2020.2

目标器件：xc7z020clg400-2

系统时钟：100 MHz，所有 RX 模块共用同一时钟，不创建新的 10 MHz 或 2 MHz 时钟域。

本文件是后续逐文件实现的唯一接口和行为依据。实现者不得自行修改模块端口、数据格式、符号方向、采样率或同步字。需要修改本规范时，应先修改本文件，再修改 RTL。

## 1. 本阶段目标

实现可以完成原理验证的实时 QPSK 接收链：

    AD9215
      -> ADC frontend
      -> 7 MHz DDC
      -> 100 MHz / 10 MHz 抽取
      -> RX-RRC
      -> AGC
      -> Gardner timing recovery
      -> QPSK carrier recovery
      -> hard slicer
      -> short sync detection / quadrant resolution
      -> corrected 2-bit symbol output

保留现有 raw ADC DMA 支路：

    AD9215
      -> ad9215_capture
      -> stream_async_fifo
      -> stream_pkt_gen
      -> axis_to_dma_pkt
      -> AXI DMA

本阶段明确不实现：

- 完整帧协议；
- header 和 payload length；
- byte packing；
- CRC；
- FEC；
- PS 侧新数据通道；
- legacy/formal RX 切换；
- 旧 qpsk_rx_fixed_demod debug 接口。

## 2. 顶层替换原则

新模块 qpsk_rx_demod 直接替换 qpsk_rx_fixed_demod。

不保留运行时或参数化选择开关。旧文件在新链路完成集成后从工程 sources 中移除，历史版本由 Git 保存。

旧 debug 端口和旧 96-bit debug bus 全部删除。新 RX 模块不为兼容旧 ILA 布局保留任何端口。

raw ADC DMA 路径不得因 RX demod 修改而改变：

- 不改变 cap_data 和 cap_valid 的产生方式；
- 不将 demod 的流控反馈给 ADC capture；
- 不将 DMA ready 反馈给 demod；
- 不改变 stream_async_fifo、packetizer、tkeep 或 tlast 行为。

## 3. 顶层模块接口

顶层模块名和端口固定如下：

    module qpsk_rx_demod #(
        parameter integer ADC_DW  = 10,
        parameter integer PHASE_W = 32
    ) (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,

        input  wire [ADC_DW-1:0]       s_adc,
        input  wire                    s_valid,

        input  wire [PHASE_W-1:0]      cfg_phase_inc,

        output wire [1:0]              m_sym,
        output wire                    m_valid,
        output wire                    m_lock,
        output wire                    m_sync
    );

端口语义：

- clk：100 MHz RX 处理时钟。
- rst_n：低有效复位，异步拉低。
- en：整个 RX 链路使能。en=0 时清除控制状态和 valid 状态。
- s_adc：AD9215 offset-binary 10-bit 数据。
- s_valid：ADC 样本有效。正常运行时每个 clk 周期有效。
- cfg_phase_inc：标称 7 MHz DDC 频率字。
- m_sym：完成载波恢复和四象限修正后的 2-bit QPSK payload symbol。
- m_valid：m_sym 有效脉冲，只在同步完成后的 PRBS payload 区间产生。
- m_lock：信号、定时、载波和同步均锁定。
- m_sync：检测并确认一个同步字时产生一个 clk 周期脉冲。

100 MHz、32-bit phase accumulator 下，7 MHz 默认频率字为：

    cfg_phase_inc = 32'h11EB851F

顶层锁定定义固定为：

    m_lock = manager_rx_lock
           && signal_present
           && timing_lock
           && carrier_lock
           && sync_lock

## 4. 时钟、valid 和流控规则

### 4.1 单时钟原则

所有模块均由 clk=100 MHz 驱动。

10 MHz 和约 2 MHz 表示 valid 的事件速率，不得通过分频产生新时钟。

### 4.2 不可回压原则

ADC 到 slicer 的信号处理链不允许 backpressure。

自定义 DSP 模块统一使用：

    s_data / s_i / s_q
    s_valid
    m_data / m_i / m_q
    m_valid

不得因为内部运算繁忙而拒绝输入样本。

Xilinx IP 内部可以使用 AXI-Stream，但 wrapper 对外不暴露 ready。所选 IP 配置必须满足目标吞吐：

- DDC DDS：每时钟接受一个 phase；
- decimation FIR：每时钟接受一个复数输入样本的 I、Q 分量；
- RRC FIR：接受 10 MHz valid 事件流。

如果 IP 的输入 tready 在有效输入期间拉低，视为配置错误。wrapper 应在仿真区域加入检查，但不得依赖丢样继续运行。

IP 输出 tready 在下游保证持续接收时接常量 1。

### 4.3 valid 规则

- 模块只在 s_valid=1 时接受并推进输入样本状态。
- NCO 只在对应输入 valid 事件上推进。
- m_valid 必须与对应输出数据严格对齐。
- m_valid=0 时，下游不得解释输出数据。
- 模块固定流水延迟不要求跨模块硬编码；下游必须以 m_valid 为准。
- I 和 Q 必须共享同一个 valid，不允许独立丢失或产生。

### 4.4 reset 和 enable

- rst_n=0 时清除控制寄存器、valid pipeline、lock 和计数器。
- en=0 时行为等价于接收机同步清空，m_valid/m_lock/m_sync 必须为 0。
- 大型 sample history、FIR delay memory 和插值历史不得逐元素 reset。
- 历史数据通过 valid flush、填充计数或 history_valid 失效。
- 禁止为信号处理模块添加 DONT_TOUCH。

## 5. 固定数据格式

以下格式是本阶段的固定合同。

| 位置 | 格式 | 有效事件速率 |
| --- | --- | --- |
| ADC 输入 | unsigned 10 bit | 100 MHz |
| rx_adc_frontend 输出 | signed 12 bit | 100 MHz |
| rx_ddc 输出 I/Q | signed 18 bit | 100 MHz |
| rx_decim_fir 输出 I/Q | signed 20 bit | 10 MHz |
| rx_rrc_filter 输出 I/Q | signed 20 bit | 10 MHz |
| rx_agc 输出 I/Q | signed 18 bit | 10 MHz |
| rx_timing_gardner 输出 I/Q | signed 18 bit | 约 2 MHz |
| rx_carrier_recovery 输出 I/Q | signed 18 bit | 约 2 MHz |
| rx_qpsk_slicer 输出 | 2 bit | 约 2 MHz |
| phase accumulator | unsigned 32 bit | 模块内部 |
| DDS sin/cos | signed 16 bit Q1.15 | 模块内部 |
| FIR coefficient | signed 18 bit Q1.17 | IP 内部 |
| interpolator mu | unsigned 16 bit Q0.16 | 模块内部 |

### 5.1 定点处理原则

- 所有算术移位必须使用 signed 值。
- 位宽扩展必须显式符号扩展。
- 模块边界缩位必须执行 round-to-nearest。
- rounding 后执行对称 saturation。
- 禁止仅凭经验直接选取乘积中间位。
- 模块内部 accumulator 必须保留 guard bits。
- 不允许 signed/unsigned 隐式混合参与比较或加减。

对有符号值缩小 SHIFT 位时，规范行为为：

    rounded = value + sign_adjusted_round_constant
    shifted = arithmetic_shift_right(rounded, SHIFT)
    output  = saturate(shifted)

正负 rounding 必须保持近似对称，不得使负值系统性偏向 0。

## 6. 复数、NCO 和符号约定

### 6.1 DDC 约定

接收实数 ADC 信号 x，DDC 使用：

    I = x * cos(theta)
    Q = x * (-sin(theta))

即乘以：

    exp(-j * theta)

载波高于标称 7 MHz 时，DDC 输出应呈正方向残余相位旋转。本约定必须由 rx_ddc 单元测试验证。

### 6.2 复数去旋转约定

carrier recovery 使用 NCO phase phi 对输入进行 exp(-j*phi) 去旋转：

    I_out = I_in * cos(phi) + Q_in * sin(phi)
    Q_out = Q_in * cos(phi) - I_in * sin(phi)

正的 residual frequency 应使 carrier NCO frequency word向正方向增加。

### 6.3 QPSK mapping

TX/RX 统一使用：

| symbol | I | Q |
| --- | --- | --- |
| 2'b00 | + | + |
| 2'b01 | - | + |
| 2'b11 | - | - |
| 2'b10 | + | - |

slicer 输出固定为：

    m_sym = {q_negative, i_negative}

即：

    q_negative = (Q < 0)
    i_negative = (I < 0)

I=0 或 Q=0 时按非负处理。

## 7. 周期同步和 PRBS 测试块

本阶段不定义完整帧，只定义固定周期的验证块：

    32 QPSK sync symbols
    256 QPSK PRBS7 payload symbols
    repeat

固定常量：

    SYNC_SYMBOLS    = 32
    PAYLOAD_SYMBOLS = 256
    BLOCK_SYMBOLS   = 288
    PRBS7_SEED      = 7'h5D

### 7.1 同步字

冻结的 32-symbol 同步字为：

    SYNC_WORD = 64'h3897_DDCA_927A_314C

发送顺序为 MSB first。第 k 个同步 symbol 为：

    SYNC_WORD[63 - 2*k -: 2]

k 从 0 到 31。

对应 symbol 序列为：

    00 11 10 00 10 01 01 11
    11 01 11 01 11 00 10 10
    10 01 00 10 01 11 10 10
    00 11 00 01 01 00 11 00

该序列包含每个 QPSK symbol 各 8 次。任何修改必须先重新验证循环移位自相关和四象限旋转相关。

### 7.2 PRBS7 payload

PRBS7 多项式和移位方向保持当前工程约定：

    x^7 + x^6 + 1

状态更新：

    next = {cur[5:0], cur[6] ^ cur[5]}

payload 第一个 symbol 使用：

    cur = 7'h5D
    symbol = cur[1:0]

输出当前 symbol 后更新 cur。

每个 block 的 payload 开始时重新加载 7'h5D，使仿真和硬件检查均可重复。

### 7.3 同步检测门限

同步捕获：

    32 symbols 中至少匹配 30 symbols

锁定后的预计位置确认：

    32 symbols 中至少匹配 28 symbols

无噪声单元测试：

    必须 32/32 匹配

连续两个预计同步字未达到跟踪门限：

    sync_lock 清零

## 8. 四象限修正规则

rx_sync_resolver 必须同时尝试四种去旋转候选。

设 raw symbol 为：

    raw = {q, i}

四个候选的 corrected symbol 固定为：

    ROT_0:   { q,  i}
    ROT_90:  {~i,  q}
    ROT_180: {~q, ~i}
    ROT_270: { i, ~q}

这里的 ROT_x 表示对接收到的 raw symbol 应用对应去旋转候选，不表示 TX 的旋转方向。

同步检测选择 match count 最大的候选。若多个候选同分且均超过门限，不得锁定；必须继续搜索。

锁定后，payload 中所有 symbol 使用已选择的 rotation 修正。

## 9. 模块清单和固定接口

### 9.1 rx_adc_frontend

职责：

- offset-binary 转 two's-complement；
- 慢速 DC IIR；
- 输出 signed 12-bit；
- 不实现 AGC；
- 不实现载波或滤波。

接口：

    module rx_adc_frontend (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire [9:0]              s_adc,
        input  wire                    s_valid,
        output wire signed [11:0]      m_sample,
        output wire                    m_valid
    );

DC estimator 建议格式：

    centered width = 11
    DC_FRAC         = 12
    DC_SHIFT        = 10
    dc_state width  >= 24

更新形式：

    centered = signed({1'b0, s_adc}) - 512
    dc_error = centered - dc_estimate
    dc_state = dc_state + (dc_error << DC_FRAC >> DC_SHIFT)
    output   = centered - integer_part(dc_state)

输出执行 12-bit saturation。

### 9.2 rx_dds_wrapper

职责：

- 隔离 DDS Compiler AXI-Stream 接口；
- 输入 phase，输出 Q1.15 sin/cos；
- 同步延迟一个可参数化 tag，用于补偿 IP latency；
- 对外不暴露 ready。

接口：

    module rx_dds_wrapper #(
        parameter integer PHASE_W    = 32,
        parameter integer TAG_W      = 1,
        parameter integer IP_LATENCY = 0
    ) (
        input  wire                         clk,
        input  wire                         rst_n,
        input  wire                         en,
        input  wire [PHASE_W-1:0]           s_phase,
        input  wire [TAG_W-1:0]             s_tag,
        input  wire                         s_valid,
        output wire signed [15:0]           m_cos,
        output wire signed [15:0]           m_sin,
        output wire [TAG_W-1:0]             m_tag,
        output wire                         m_valid
    );

DDS Compiler 6.0 的直接 phase-LUT 输入宽度上限为 16 bit。为保持 DDC
32-bit phase accumulator 的频率分辨率，wrapper 对外接口仍保持
`PHASE_W=32`，并在连接 qpsk_rx_dds 时固定使用 `s_phase[31:16]`。
这等价于以一个完整周期的 1/65536 分辨率查表；低 16 bit 不 rounding，
最大静态相位量化误差小于 1 LSB。不得改为 DDS 内部 phase generator，
因为本链路需要每个 valid 事件直接输入外部 accumulator 的 phase。

IP_LATENCY 必须在 DDS IP 生成后根据真实输出 latency 回填。本文件不得猜测 latency。

当前无 TREADY 的 DDS 在 phase TVALID 为 0 时停止内部推进。
wrapper 必须将 IP 的 phase TVALID 固定为 1（无样本的时钟输入占位相位），
使 DDS 始终按 clk 推进；真实 `s_valid` 和 tag 单独延迟 6 级后标记输出。
调用者 NCO 仍仅在真实输入 valid 时推进，不能因占位输入改变其相位状态。
此方式保证连续、稀疏输入和最后一个样本均具有相同的固定延迟。

如果 IP 提供 input tready，仿真时必须检查：

    s_valid && !ip_s_axis_tready

该条件出现即仿真失败。

### 9.3 rx_ddc

职责：

- 32-bit phase accumulator；
- 调用 rx_dds_wrapper；
- 将 ADC real sample 通过 tag 延迟对齐到 sin/cos；
- 完成实数到复数 DDC；
- 输出 signed 18-bit I/Q。

接口：

    module rx_ddc (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire signed [11:0]      s_sample,
        input  wire                    s_valid,
        input  wire [31:0]             cfg_phase_inc,
        output wire signed [17:0]      m_i,
        output wire signed [17:0]      m_q,
        output wire                    m_valid
    );

phase accumulator 只在 s_valid 时增加 cfg_phase_inc。

DDC 使用本规范 6.1 的符号约定。

12 x 16-bit 乘积按 Q1.15 解释，右移 15 位后 round/saturate 到 18 bit。

### 9.4 rx_decim_fir

职责：

- 实例化两个配置相同的 FIR Compiler；
- I/Q 各一个；
- 100 MHz 输入，decimation=10；
- 输出约 10 MHz valid；
- full precision 结果 round/saturate 到 signed 20-bit。

接口：

    module rx_decim_fir (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire signed [17:0]      s_i,
        input  wire signed [17:0]      s_q,
        input  wire                    s_valid,
        output wire signed [19:0]      m_i,
        output wire signed [19:0]      m_q,
        output wire                    m_valid
    );

FIR 目标：

    input sample rate = 100 MHz
    decimation        = 10
    passband edge     = 1.5 MHz
    stopband start    = 5.0 MHz
    passband ripple   <= 0.10 dB
    stopband          >= 60 dB
    coefficient       = signed 18-bit Q1.17

I/Q FIR ready 必须同时为 1。任何不一致视为错误。

生成的 FIR IP 没有 reset/ACLKEN。wrapper 必须以实际 AXIS `m_axis_data_tvalid`
作为输出 valid 的权威来源，并在 reset 或 `en=0` 后用 accepted-sample fill
状态使旧 FIR history 失效。当前 87 个非零 taps 在 FIR Compiler 中带 6 个
前置零 padding，最老非零系数位于 delay 92；decim 只有在 93 个新输入样本
覆盖有效历史后才允许输出数据。不得通过补造 valid 或删除断言掩盖丢失。

### 9.5 rx_rrc_filter

职责：

- 实例化两个配置相同的 RX-RRC FIR；
- 输入 valid 约 10 MHz；
- 输出 valid 约 10 MHz；
- 输出 signed 20-bit I/Q。

接口：

    module rx_rrc_filter (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire signed [19:0]      s_i,
        input  wire signed [19:0]      s_q,
        input  wire                    s_valid,
        output wire signed [19:0]      m_i,
        output wire signed [19:0]      m_q,
        output wire                    m_valid
    );

RRC 固定参数：

    sample rate      = 10 MHz
    symbol rate      = 2 MHz
    samples/symbol   = 5
    beta             = 0.50
    span             = 8 symbols
    taps             = 41
    coefficient      = signed 18-bit Q1.17

系数由 gen_rx_assets.py 生成，RTL 和 Tcl 不得重新手写另一组系数。

RRC IP 同样没有 reset/ACLKEN。reset 或 `en=0` 后必须按 accepted valid
样本重新建立 history，有效的 41 个新输入样本覆盖旧历史前不得输出
`m_valid`。IP 必须继续正常接收新样本，不允许为 warm-up 增加 backpressure。

### 9.6 rx_agc

职责：

- 根据 I^2+Q^2 建立慢速功率估计；
- 使用 block shift 做幅度归一化；
- 不使用除法；
- 无信号时限制最大增益；
- 输出 signal_present；
- 输出 signed 18-bit I/Q。

接口：

    module rx_agc (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire signed [19:0]      s_i,
        input  wire signed [19:0]      s_q,
        input  wire                    s_valid,
        output wire signed [17:0]      m_i,
        output wire signed [17:0]      m_q,
        output wire                    m_valid,
        output wire                    signal_present
    );

固定初始参数：

    POWER_IIR_SHIFT   = 10
    TARGET_MAG_MSB    = 14
    MIN_GAIN_SHIFT    = -6
    MAX_GAIN_SHIFT    = +6
    SIGNAL_ON_COUNT   = 64 valid samples
    SIGNAL_OFF_COUNT  = 256 valid samples
    SIGNAL_ON_POWER   = 4096 (pre-gain RRC complex power)
    SIGNAL_OFF_POWER  = 1024 (pre-gain RRC complex power)

功率门限使用放大前的 RRC 整数采样单位，名义复数 RMS 开/关门限为
64/32；实际判定还受功率 IIR 的建立时间及整数舍入影响。位宽扩展不等于
幅度放大。顶层显式设置相同门限，板级噪声底须在后续硬件验收中确认。

signal_present 必须有迟滞。门限数值允许作为 parameter 暴露，但默认值只能由顶层统一设置，小模块不得自适应修改。

当前实现把输入缩放、平方、功率 IIR 与增益更新拆成独立时序级，
`s_valid -> m_valid` 固定为 2 clocks；功率与增益反馈使用 5 级 valid tag，
并在下一个输出样本前提交。后级只能以 `m_valid` 采样，不得假定组合直通。

### 9.7 rx_farrow_interp

职责：

- 四点三次 Lagrange 插值；
- I/Q 使用相同 mu；
- mu 格式为 unsigned Q0.16；
- 输入四个相邻采样；
- 输出 signed 18-bit。

接口：

    module rx_farrow_interp (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire signed [17:0]      s_i_m1,
        input  wire signed [17:0]      s_i_0,
        input  wire signed [17:0]      s_i_p1,
        input  wire signed [17:0]      s_i_p2,
        input  wire signed [17:0]      s_q_m1,
        input  wire signed [17:0]      s_q_0,
        input  wire signed [17:0]      s_q_p1,
        input  wire signed [17:0]      s_q_p2,
        input  wire [15:0]             s_mu,
        input  wire                    s_valid,
        output wire signed [17:0]      m_i,
        output wire signed [17:0]      m_q,
        output wire                    m_valid
    );

mu 表示 s_0 与 s_p1 之间的位置：

    mu = 0      -> s_0
    mu -> 1.0   -> s_p1

使用四点 Lagrange：

    c_m1 = -mu*(mu-1)*(mu-2)/6
    c_0  =  (mu+1)*(mu-1)*(mu-2)/2
    c_p1 = -(mu+1)*mu*(mu-2)/2
    c_p2 =  (mu+1)*mu*(mu-1)/6

所有系数和乘积使用固定点实现，不得使用 real。

当前 Horner 插值器为固定 11-clock valid 流水。末级对称舍入除法保持精确
`/1536` 语义：先计算 `(abs(value)+768)>>9`，再用 reciprocal multiply 精确
完成 unsigned `/3`，最后恢复符号并饱和到 18 bit。

### 9.8 rx_timing_gardner

职责：

- 输入约 5 SPS；
- 通过 timing NCO 和 rx_farrow_interp 产生内部 2 SPS；
- 产生 early/mid/late；
- Gardner TED；
- PI loop filter；
- 每个 symbol 输出一个 mid sample；
- 输出 timing_lock。

接口：

    module rx_timing_gardner (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire                    clear,
        input  wire                    track_mode,
        input  wire signed [17:0]      s_i,
        input  wire signed [17:0]      s_q,
        input  wire                    s_valid,
        output wire signed [17:0]      m_i,
        output wire signed [17:0]      m_q,
        output wire                    m_valid,
        output wire                    timing_lock
    );

内部 nominal interval：

    input samples per symbol      = 5.0
    input samples per half-symbol = 2.5

Gardner error 固定为：

    e = Re{(early - late) * conj(mid)}
      = (early_i - late_i) * mid_i
      + (early_q - late_q) * mid_q

track_mode=0 使用捕获环路系数，track_mode=1 使用窄带跟踪系数。

Gardner 定时环同时负责初始采样相位恢复和小幅符号率偏差跟踪。
PI 环的积分项通过持续调整 timing NCO 的 half-symbol interval 补偿
TX/RX 符号钟偏差；不增加独立的符号率估计器、符号率跟踪环或新模块。

具体 PI 系数必须以 shift-add 参数实现，并在单元测试中覆盖：

    2.000 Msym/s
    1.9998 Msym/s (-100 ppm)
    2.0002 Msym/s (+100 ppm)

timing_lock 不得仅依赖经过的时间。至少同时检查：

- TED error 的滑动绝对值；
- timing interval 未触及上下限；
- 连续有效 symbol 数。

当前实现的锁定统计使用 256-symbol IIR，同时要求
`mean(abs(TED)) <= 2*mean(mid_power)` 和
`abs(mean(TED)) <= mean(mid_power)/8`，并设置非零功率下限。
原始 TED 存在随机数据自噪声，不能直接与固定小整数比较。
先积累 1024 symbols 的统计，再要求连续 64 symbols 满足上述条件；
等待计数不能代替误差与 interval 检查。

PI 初值为捕获 `KP_SHIFT=16, KI_SHIFT=26`，跟踪
`KP_SHIFT=18, KI_SHIFT=29`。积分累加保留额外 12 个小数位，
输出到 Q16.16 interval 前对称舍入，以免每次微小修正被丢弃。
向无符号 32-bit 时间戳加有符号修正时，必须先显式符号扩展到 32 bit，
再做模加法。

当前 TED、功率统计、PI 与 interval 更新使用 6 级反馈流水；symbol-rate
`m_i/m_q/m_valid` 仍在 early/mid/late triplet 完成时输出。反馈状态依靠当前
约 50 个 100 MHz clocks 的相邻 symbol 间隔，在下一次调度使用前完成提交。

### 9.9 rx_carrier_recovery

职责：

- 输入 Gardner 恢复后的 symbol-rate I/Q；
- acquisition 模式使用 QPSK 四次方频率鉴别器；
- tracking 模式使用 decision-directed Costas；
- 使用 32-bit residual NCO；
- 使用 rx_dds_wrapper 产生低速 sin/cos；
- 输出 carrier_lock；
- 输出仍允许存在 0/90/180/270 度固定象限歧义。

接口：

    module rx_carrier_recovery (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire                    clear,
        input  wire                    track_mode,
        input  wire signed [17:0]      s_i,
        input  wire signed [17:0]      s_q,
        input  wire                    s_valid,
        output wire signed [17:0]      m_i,
        output wire signed [17:0]      m_q,
        output wire                    m_valid,
        output wire                    carrier_lock
    );

复数去旋转使用本规范 6.2。

捕获频率鉴别器：

    z[k] = x[k]^4
    d[k] = z[k] * conj(z[k-1])
    freq_error = imag(d[k])

在当前最大 residual CFO=35 kHz、Rs 约 2 MHz 下，四次方相邻相位差不超过约 0.44 rad，处于鉴别器单调工作区。

track_mode=0：

- 使用 freq_error 驱动宽带 frequency loop；
- Costas phase correction 可以关闭或使用较宽参数；
- 目标捕获范围至少 +/-50 kHz。

track_mode=1：

- 使用 decision-directed Costas error：

      phase_error = sign(I)*Q - sign(Q)*I

- 使用窄带 PI；
- frequency word 有边界；
- phase accumulator 允许自然回绕。

`track_mode` 必须随输入 I/Q 一起通过 DDS tag 延迟，环路不得用当前周期的
mode 处理 DDS pipeline 中由旧 mode 发起的样本。进入 tracking 前保留
acquisition 得到的 frequency word，并经过短暂稳定 handoff。捕获态比例支路
承担的稳态 phase advance 必须在 handoff 时转移到 frequency integrator，使
窄带跟踪从实际 CFO 附近开始；模式切换不得清零 NCO 或产生未对齐的突变。

若 acquisition 的残余频率与幅度已经连续满足进入条件，但归一化 Costas
phase error 仍不满足锁定条件，不得放宽 phase 门限或提前置锁。实现必须在
保持 acquisition 模式时，将比例支路承担的 phase advance 预转移到 frequency
integrator，使星座离开判决轴附近的相位相关稳态；随后仍须重新满足完整的
frequency/phase/magnitude 连续条件，才能拉高 `carrier_lock`。

carrier_lock 至少检查：

- 四次方鉴频器残余 frequency error 的绝对值滑动平均；该观测在
  acquisition/tracking 中必须保持相同物理含义；
- 相对星座幅度归一化的 Costas phase error 滑动平均；
- 连续稳定 symbol 数；
- NCO frequency word 未触及配置边界。

锁定必须使用独立的进入/退出门限及连续计数形成迟滞。acquisition 只有在
残余频率已经进入 tracking 的可靠捕获范围后才允许置锁；tracking 中不得
把 Costas 积分步长当作独立残余频率测量。

当前 carrier 数学在 DDS 输出之后使用 14 级 valid/tag 流水，依次隔离复数
旋转、四次方、归一化、差分鉴频和环路状态更新；结合 6-clock DDS wrapper，
`s_valid -> m_valid` 固定为 20 clocks。`track_mode`、旋转结果和 lock metric
必须与同一 transaction 的 valid 对齐。

### 9.10 rx_qpsk_slicer

职责：

- 对 carrier-recovered I/Q 做硬判决；
- 使用本规范 6.3 mapping；
- 固定 valid 延迟。

接口：

    module rx_qpsk_slicer (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire signed [17:0]      s_i,
        input  wire signed [17:0]      s_q,
        input  wire                    s_valid,
        output wire [1:0]              m_sym,
        output wire                    m_valid
    );

### 9.11 rx_sync_resolver

职责：

- 搜索 32-symbol 同步字；
- 同时计算四种 rotation；
- 锁定 quadrant；
- 在 payload 区间输出修正后的 symbol；
- 生成 sync_lock 和 sync pulse；
- 在预计同步位置重新确认；
- 连续两次确认失败后清锁。

接口：

    module rx_sync_resolver (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire                    clear,
        input  wire [1:0]              s_sym,
        input  wire                    s_valid,
        output wire [1:0]              m_sym,
        output wire                    m_valid,
        output wire                    m_sync,
        output wire                    sync_lock
    );

未 sync_lock 时：

- 每个 s_valid 推进 32-symbol shift register；
- 对四个 rotation 计算 match count；
- 唯一最佳且 match>=30 时锁定。

锁定后：

- 同步字本身不作为 payload 输出；
- 随后的 256 symbols 输出 m_valid；
- 第 256 个 payload 后等待预计同步字；
- 预计同步字期间 m_valid=0；
- 确认通过时产生 m_sync；
- 确认失败一次时保持 rotation，但记录 miss；
- 连续失败两次时 sync_lock=0 并恢复全窗口搜索。

### 9.12 rx_acquisition_manager

职责：

- 管理 signal、timing、carrier、sync 的启动顺序；
- 控制 clear 和 track_mode；
- 管理分级回退；
- 生成最终 lock。

接口：

    module rx_acquisition_manager (
        input  wire                    clk,
        input  wire                    rst_n,
        input  wire                    en,
        input  wire                    signal_present,
        input  wire                    timing_lock,
        input  wire                    carrier_lock,
        input  wire                    sync_lock,
        output wire                    timing_clear,
        output wire                    timing_track_mode,
        output wire                    carrier_clear,
        output wire                    carrier_track_mode,
        output wire                    sync_clear,
        output wire                    rx_lock
    );

状态固定为：

    WAIT_SIGNAL
    TIMING_ACQ
    CARRIER_ACQ
    SYNC_SEARCH
    TRACK

基本转换：

    WAIT_SIGNAL:
        signal_present -> TIMING_ACQ

    TIMING_ACQ:
        !signal_present -> WAIT_SIGNAL
        timing_lock     -> CARRIER_ACQ

    CARRIER_ACQ:
        !signal_present -> WAIT_SIGNAL
        !timing_lock    -> TIMING_ACQ
        carrier_lock    -> SYNC_SEARCH

    SYNC_SEARCH:
        !signal_present -> WAIT_SIGNAL
        !timing_lock    -> TIMING_ACQ
        !carrier_lock   -> CARRIER_ACQ
        sync_lock       -> TRACK

    TRACK:
        !signal_present -> WAIT_SIGNAL
        !timing_lock    -> TIMING_ACQ
        !carrier_lock   -> CARRIER_ACQ
        !sync_lock      -> SYNC_SEARCH

进入更早状态时必须清除所有依赖于后级的状态。

TRACK 中：

    timing_track_mode  = 1
    carrier_track_mode = 1
    rx_lock            = 1

其他状态 rx_lock=0。

### 9.13 qpsk_rx_demod

职责仅限：

- 实例化上述模块；
- 串接 data/valid；
- 连接 acquisition manager；
- 输出 m_sym/m_valid/m_lock/m_sync；
- 不在顶层堆放 DSP 算法；
- 不暴露旧 debug。

m_valid 必须同时满足：

    sync resolver payload valid
    acquisition manager rx_lock

`m_lock` 还必须由 acquisition manager 的 `rx_lock` 门控，不能在四个子锁
首次同时为 1、但 manager 尚未进入 TRACK 的提前周期拉高。

## 10. TX 测试源修改规范

修改现有 qpsk_test_gen 的 frame mode，不改变其他模式的基本用途。

frame mode 固定输出：

    32 sync symbols
    256 PRBS7 payload symbols
    repeat

要求：

- frame counter 至少 9 bit；
- sync 使用本规范 SYNC_WORD；
- sync 按 MSB-first 两位一组输出；
- payload 第一个 symbol 使用 seed=7'h5D 的低两位；
- 每个 block payload 开始时重新加载 seed；
- symbol 状态只在 en && m_ready 时推进；
- TX 现有 mapper 和 RRC mapping 不改变。

## 11. 小模型实现规则

每个小模型一次只负责一个指定文件。

固定提示要求：

1. 只能修改指定文件。
2. 必须完整阅读本规范中对应模块章节。
3. 不得修改 module 名、端口、位宽或参数语义。
4. 目标为 Vivado 2020.2 可综合 Verilog。
5. 不得使用 real、shortreal、动态数组或仿真数学函数实现 RTL。
6. 不得添加新时钟域。
7. 不得添加 ready 端口。
8. 必须显式处理 signed、rounding 和 saturation。
9. 不得逐元素 reset 大型数组。
10. 不得添加 DONT_TOUCH。
11. 不得把相邻模块职责复制进当前文件。
12. 完成时必须报告固定 latency、主要 accumulator 位宽和溢出边界。

单个文件完成后只做：

- 语法检查；
- elaboration；
- 端口合同检查；
- signed/width warning 检查；
- 可综合性检查。

完整算法评审和系统参数调优在全部文件完成后统一进行。

## 12. IP 生成要求

需要创建三个逻辑 IP 配置：

### 12.1 qpsk_rx_dds

行为要求：

    function          = phase to sin/cos
    wrapper phase input = 32 bit external accumulator
    DDS LUT phase input = s_phase[31:16] (16 bit, MSB slice)
    output sin width  = 16 bit signed
    output cos width  = 16 bit signed
    output format     = Q1.15
    throughput        = 1 sample / clk
    clock             = 100 MHz

生成 IP 后必须把以下实际值回填本节：

    DDS_IP_LATENCY = 6
    # 来源：IP/generated/qpsk_rx_dds/qpsk_rx_dds.xci:94，MODELPARAM_VALUE.C_LATENCY=6；Sim/tb_rx_dsp_ips.v 使用真实 IP 验证六级时钟流水，前提为 IP phase TVALID 恒为 1。
    DDS_HAS_INPUT_TREADY = false
    # 来源：IP/generated/qpsk_rx_dds/qpsk_rx_dds.xci:93，MODELPARAM_VALUE.C_HAS_TREADY=0；IP/generated/qpsk_rx_dds/qpsk_rx_dds.veo:58-62 无 s_axis_phase_tready。
    DDS_OUTPUT_TDATA_LAYOUT = m_axis_data_tdata[31:16]=signed sine, [15:0]=signed cosine (two's-complement Q1.15)
    # 来源：IP/generated/qpsk_rx_dds/qpsk_rx_dds.xci:99/110 为 32-bit 总线和 16-bit 输出；IP/generated/qpsk_rx_dds/demo_tb/tb_qpsk_rx_dds.vhd:221-222 给出分量切片。

在这三个值回填前，不派发 rx_dds_wrapper 实现任务。

### 12.2 qpsk_rx_decim_fir

行为要求：

    input width       = 18 bit signed
    coefficient width = 18 bit signed
    decimation        = 10
    throughput        = 1 input sample / clk
    output            = full precision

生成后回填：

    DECIM_IP_LATENCY = 14
    # 来源：Sim/tb_rx_filters.v 的真实生成 IP 仿真，AXIS 输出在对应输入接受后 13 个完整时钟出现，按包含接受周期的流水约定为 14 级；XCI:118 的 C_LATENCY=12 仅为内核值。
    DECIM_OUTPUT_W = 36
    # 来源：IP/generated/qpsk_rx_decim_fir/qpsk_rx_decim_fir.xci:135，C_OUTPUT_WIDTH=36；AXIS 总线为 40 bit，payload 为 [35:0]（IP/generated/qpsk_rx_decim_fir/demo_tb/tb_qpsk_rx_decim_fir.vhd:259）。
    DECIM_OUTPUT_BINARY_POINT = 17
    # 来源：IP/generated/qpsk_rx_decim_fir/qpsk_rx_decim_fir.xci:155 绑定 rx_decim_100m_to_10m.coe，:171 的输入 binary point 为 0；Tool/python/gen_rx_assets.py:38 的 COEFF_FRAC=17。COE 模式的 XCI fractional-bits=0 是 GUI 元数据，硬件不自动缩放。

### 12.3 qpsk_rx_rrc_fir

行为要求：

    input width       = 20 bit signed
    coefficient width = 18 bit signed
    rate change       = none
    taps              = 41
    output            = full precision

生成后回填：

    RRC_IP_LATENCY = 19
    # 来源：Sim/tb_rx_dsp_ips.v 的真实生成 IP 仿真，AXIS 外部 valid 为 19 级时钟流水；IP/generated/qpsk_rx_rrc_fir/qpsk_rx_rrc_fir.xci:118 的 C_LATENCY=17 为内核值，不含此处实测的额外 2 级接口延迟。
    RRC_OUTPUT_W = 39
    # 来源：IP/generated/qpsk_rx_rrc_fir/qpsk_rx_rrc_fir.xci:135，C_OUTPUT_WIDTH=39；IP/generated/qpsk_rx_rrc_fir/qpsk_rx_rrc_fir.veo:63 为 40-bit AXIS 总线，valid payload 为 [38:0]。
    RRC_OUTPUT_BINARY_POINT = 17
    # 来源：IP/generated/qpsk_rx_rrc_fir/qpsk_rx_rrc_fir.xci:155 绑定 rx_rrc_beta050_5sps.coe，:171 的输入 binary point 为 0；Tool/python/gen_rx_assets.py:38 的 COEFF_FRAC=17。COE 模式的 XCI fractional-bits=0 是 GUI 元数据，硬件不自动缩放。

IP 必须通过 scripts/create_rx_dsp_ips.tcl 从干净工程重建。不得依赖当前 Ez_QPSK.xpr 中已缺失的历史 XCI 引用。

## 13. 单元测试要求

### 13.1 frontend

- ADC=512 时输出最终趋近 0；
- 固定 DC offset 能被消除；
- 7 MHz 正弦不被 DC loop 明显衰减；
- 正负方向正确；
- 输出不溢出。

### 13.2 DDC

- 7 MHz 实数正弦下变到接近 DC；
- 7 MHz+3 kHz 产生正确方向的 3 kHz complex rotation；
- 7 MHz-3 kHz 方向相反；
- sin/cos 与 tag 严格对齐。

### 13.3 filters

- impulse response 与软件系数一致；
- I/Q latency 相同；
- decimation 输出计数正确；
- RRC matched response 的 symbol sampling 点 ISI 满足测试容限；
- reset 或 `en=0` 后旧 FIR history 不得泄漏，填充有效历史后必须恢复输出。

### 13.4 Gardner

- 初始 timing offset 覆盖一个 symbol 全范围；
- symbol rate 覆盖 2.000 Msym/s 和 +/-100 ppm
  （1.9998/2.0002 Msym/s）；
- 输出 symbol rate 与输入参考长期一致；
- timing lock 后不持续 slip；
- carrier 固定相位变化不破坏定时恢复。

### 13.5 carrier recovery

- 初始 phase 覆盖 0 到 360 度；
- 非零 CFO 至少包含一组模 90 度不等价的初相交叉；当前固定为
  `+/-35 kHz` 下分别验证 `0` 和 `67` 度；
- CFO 覆盖 0、+/-3 kHz、+/-15 kHz、+/-35 kHz、+/-50 kHz；
- 正负 correction 方向正确；
- tracking 中加入慢 drift 不掉锁；
- 覆盖 lock 后立即切换和延迟一个 288-symbol block 切换两种 handoff；
- handoff 前后保持连续锁定，星座不得贴近 I/Q 判决轴；
- 输出只允许剩余固定 90 度倍数歧义。

### 13.6 sync resolver

- 四种 quadrant 均恢复为相同 payload；
- 任意 symbol 起始位置均能搜索；
- 无噪声必须 32/32；
- 允许捕获门限内的 symbol error；
- payload 不得被输出为 sync；
- 连续两次预计 sync miss 后失锁；
- 再次出现同步字后可重捕获。

## 14. 端到端验收

完整 RX 至少通过以下场景：

1. 无扰动数字回环：
   - 10000 payload symbols；
   - 0 symbol errors。

2. 固定 impairments：
   - 任意初相；
   - ADC DC offset；
   - 初始 timing offset；
   - 3 kHz CFO。

3. random external：
   - +/-15 kHz CFO；
   - +/-35 kHz CFO；
   - 符号率偏差 +100 ppm（2.0002 Msym/s）；
   - 幅度和 DC 缓慢漂移；
   - ADC quantization noise。

4. clock drift：
   - 分别覆盖 -100 ppm 和 +100 ppm
     （1.9998/2.0002 Msym/s）；
   - 长度至少 20000 locked payload symbols，使 100 ppm 偏差在无跟踪时
     累计约 2 个完整 symbol 的定时漂移；
   - 不允许 timing lock drop。

5. late start：
   - 前段仅 DC 和 noise；
   - 信号出现后不复位；
   - 能自动进入 TRACK。

6. signal loss/reacquisition：
   - TRACK 中断开信号；
   - m_lock 清零；
   - 信号恢复后重新同步。

## 15. 综合和实现验收

- Vivado 2020.2 synthesis 成功；
- implementation 后 100 MHz WNS >= 0；
- hold violation 为 0；
- 不产生新的 CDC；
- FIR/DDS input ready 在有效流期间不拉低；
- raw DMA top-level regression 继续通过；
- 不依赖生成目录中的历史文件；
- source、XCI/COE 或可重建 Tcl 均纳入源码基线；
- 不提交 bitstream、runs、sim cache 或其他生成物。

## 16. 推荐实现顺序

实现任务按以下顺序派发：

1. Tool/python/gen_rx_assets.py
2. scripts/create_rx_dsp_ips.tcl
3. 回填本规范第 12 节 IP 参数
4. RTL/modem/rx_adc_frontend.v
5. RTL/modem/rx_dds_wrapper.v
6. RTL/modem/rx_ddc.v
7. RTL/modem/rx_decim_fir.v
8. RTL/modem/rx_rrc_filter.v
9. RTL/modem/rx_agc.v
10. RTL/modem/rx_farrow_interp.v
11. RTL/modem/rx_timing_gardner.v
12. RTL/modem/rx_carrier_recovery.v
13. RTL/modem/rx_qpsk_slicer.v
14. RTL/modem/rx_sync_resolver.v
15. RTL/modem/rx_acquisition_manager.v
16. RTL/modem/qpsk_rx_demod.v
17. 修改 RTL/source/qpsk_test_gen.v
18. 编写单元 testbench
19. 编写端到端 testbench
20. 修改 RTL/top/pl_comm_top.v
21. 修改 RTL/top/pl_comm_top_fixed_cfg.v
22. 更新 rebuild、simulation 和 bitstream Tcl
23. 移除 qpsk_rx_fixed_demod 和旧 debug source/constraints
24. 完整审查、回归、综合和实现
