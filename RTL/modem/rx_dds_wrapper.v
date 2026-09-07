// -----------------------------------------------------------------------------
// AXI-stream isolation wrapper for the generated qpsk_rx_dds IP.
// -----------------------------------------------------------------------------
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

wire [31:0] ip_m_axis_data_tdata;
wire        ip_m_axis_data_tvalid;
wire        ip_s_axis_phase_tvalid;

// This no-TREADY DDS uses phase TVALID as an internal pipeline advance.
// Feed a phase on every clock (including bubbles/disable) so its six stages
// have a fixed clock latency.  Only the delayed metadata marks real samples;
// dummy phases neither advance the caller's NCO nor escape as valid outputs.
assign ip_s_axis_phase_tvalid = 1'b1;
assign m_cos = $signed(ip_m_axis_data_tdata[15:0]);
assign m_sin = $signed(ip_m_axis_data_tdata[31:16]);

// The DDS direct-phase interface is fixed at 16 bits.  The high phase bits
// preserve the 32-bit accumulator's cycle count without rounding the LUT input.
qpsk_rx_dds u_qpsk_rx_dds (
    .aclk                   (clk),
    .s_axis_phase_tvalid    (ip_s_axis_phase_tvalid),
    .s_axis_phase_tdata     (s_phase[31:16]),
    .m_axis_data_tvalid     (ip_m_axis_data_tvalid),
    .m_axis_data_tdata      (ip_m_axis_data_tdata)
);

generate
    if (IP_LATENCY == 0) begin : g_zero_latency_tag
        assign m_tag = s_tag;
        assign m_valid = en && ip_m_axis_data_tvalid && s_valid;
    end else begin : g_delayed_tag
        reg [TAG_W-1:0] tag_pipe [0:IP_LATENCY-1];
        reg [IP_LATENCY-1:0] valid_pipe;
        integer idx;

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                valid_pipe <= {IP_LATENCY{1'b0}};
                for (idx = 0; idx < IP_LATENCY; idx = idx + 1) begin
                    tag_pipe[idx] <= {TAG_W{1'b0}};
                end
            end else if (!en) begin
                valid_pipe <= {IP_LATENCY{1'b0}};
                for (idx = 0; idx < IP_LATENCY; idx = idx + 1) begin
                    tag_pipe[idx] <= {TAG_W{1'b0}};
                end
            end else begin
                tag_pipe[0] <= s_tag;
                valid_pipe[0] <= s_valid;
                for (idx = 1; idx < IP_LATENCY; idx = idx + 1) begin
                    tag_pipe[idx] <= tag_pipe[idx-1];
                    valid_pipe[idx] <= valid_pipe[idx-1];
                end
            end
        end

        assign m_tag = tag_pipe[IP_LATENCY-1];
        assign m_valid = en && ip_m_axis_data_tvalid && valid_pipe[IP_LATENCY-1];
    end
endgenerate

endmodule
