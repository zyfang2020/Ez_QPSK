`timescale 1ns/1ps
module tb_rx_agc;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst_n = 0, s_valid = 0;
    reg signed [19:0] s_i = 0, s_q = 0;
    wire signed [17:0] m_i, m_q;
    wire m_valid, present;
    integer k, inputs=0, outputs=0;
    reg expected_valid;
    rx_agc dut (.clk(clk), .rst_n(rst_n), .en(1'b1),
        .s_i(s_i), .s_q(s_q), .s_valid(s_valid),
        .m_i(m_i), .m_q(m_q), .m_valid(m_valid), .signal_present(present));
    always @(posedge clk) begin
        expected_valid=rst_n && s_valid;
        if(expected_valid)inputs=inputs+1;
        #1;
        if(m_valid!==expected_valid)$fatal(1,"[FAIL] AGC valid alignment");
        if(m_valid)begin
            outputs=outputs+1;
            if((^{m_i,m_q,present})===1'bx)$fatal(1,"[FAIL] AGC X");
            if(s_i!=0 && m_i!=0 && s_i[19]!==m_i[17])$fatal(1,"[FAIL] AGC I polarity");
            if(s_q!=0 && m_q!=0 && s_q[19]!==m_q[17])$fatal(1,"[FAIL] AGC Q polarity");
        end
    end
    task samples;
        input integer amplitude, length;
        begin
            for (k=0; k<length; k=k+1) begin
                @(negedge clk);
                s_i = (k % 2) ? amplitude : -amplitude;
                s_q = (k % 3) ? amplitude : -amplitude;
                s_valid = 1;
                @(negedge clk); s_valid = 0;
                repeat(8) @(negedge clk);
            end
        end
    endtask
    initial begin
        repeat(10) @(negedge clk); rst_n = 1;
        samples(4, 5000);
        if(present || dut.gain_shift != 0) $fatal(1,"[FAIL] noise acquired");
        samples(80, 10000);
        if(!present || dut.gain_shift != 6) $fatal(1,"[FAIL] low signal not acquired");
        samples(200, 10000);
        if(!present || dut.gain_shift != 6 || m_i == 0) $fatal(1,"[FAIL] 200 signal not amplified");
        samples(4, 15000);
        if(present || dut.gain_shift != 0) $fatal(1,"[FAIL] noise keeps AGC alive");
        samples(524287, 10000);
        if(!present || dut.gain_shift>=0)$fatal(1,"[FAIL] AGC high amplitude gain");
        // Worst initial power is 2*(2^19-1)^2. With tau=1024 samples,
        // reaching 1024 takes about 20600 samples, then 256 for OFF debounce.
        samples(0, 25000);
        if(present || m_i!==0 || m_q!==0)$fatal(1,"[FAIL] AGC zero release");
        if(inputs!=outputs || outputs<60000)$fatal(1,"[FAIL] AGC count/drain");
        $display("[PASS] AGC noise rejection, signal acquisition, gain and release");
        $finish;
    end
    initial begin #8000000;$fatal(1,"[FAIL] AGC timeout");end
endmodule
