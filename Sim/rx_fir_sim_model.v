`timescale 1ns/1ps
// Simulation only. Full integer convolution with generated, verified COE/MIF
// packing. Never include in synthesis. check_rx_chain.py --fast-fir compares
// this model with both real generated IPs before using it in the RX matrix.
module rx_fir_sim_model #(
    parameter INPUT_W=18, OUTPUT_W=36, TAPS=99, DECIMATION=10, LATENCY=14,
    parameter COEFF_FILE="decim_model.hex"
)(
    input wire aclk,
    input wire s_axis_data_tvalid,
    output wire s_axis_data_tready,
    input wire [23:0] s_axis_data_tdata,
    output wire m_axis_data_tvalid,
    output wire [39:0] m_axis_data_tdata
);
    reg signed [17:0] coeff[0:TAPS-1];
    reg signed [INPUT_W-1:0] history[0:TAPS-1];
    reg signed [OUTPUT_W-1:0] data_pipe[0:LATENCY-1];
    reg [LATENCY-1:0] valid_pipe=0;
    reg signed [63:0] accumulator;
    integer k,phase=0;
    initial begin
        $readmemh(COEFF_FILE,coeff);
        for(k=0;k<TAPS;k=k+1)history[k]=0;
        for(k=0;k<LATENCY;k=k+1)data_pipe[k]=0;
    end
    always @(posedge aclk)begin
        valid_pipe <= {valid_pipe[LATENCY-2:0],1'b0};
        for(k=1;k<LATENCY;k=k+1)data_pipe[k]<=data_pipe[k-1];
        if(s_axis_data_tvalid)begin
            for(k=TAPS-1;k>0;k=k-1)history[k]=history[k-1];
            history[0]=$signed(s_axis_data_tdata[INPUT_W-1:0]);
            if(phase==DECIMATION-1)begin
                accumulator=0;
                for(k=0;k<TAPS;k=k+1)
                    accumulator=accumulator+$signed(history[k])*$signed(coeff[k]);
                data_pipe[0]<=accumulator[OUTPUT_W-1:0];
                valid_pipe[0]<=1'b1;
                phase=0;
            end else phase=phase+1;
        end
    end
    assign s_axis_data_tready=1'b1;
    assign m_axis_data_tvalid=valid_pipe[LATENCY-1];
    assign m_axis_data_tdata={{(40-OUTPUT_W){data_pipe[LATENCY-1][OUTPUT_W-1]}},data_pipe[LATENCY-1]};
endmodule
