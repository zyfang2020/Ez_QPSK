`timescale 1ns/1ps
module tb_rx_adc_frontend;
    reg clk=0; always #5 clk=~clk;
    reg rst_n=0, en=0, s_valid=0;
    reg [9:0] s_adc=512;
    wire signed [11:0] m_sample;
    wire m_valid;
    integer n, v, checked=0;
    real input_power=0, output_power=0;
    rx_adc_frontend dut(.clk(clk),.rst_n(rst_n),.en(en),.s_adc(s_adc),
        .s_valid(s_valid),.m_sample(m_sample),.m_valid(m_valid));
    task sample;
        input integer value, valid;
        begin
            @(negedge clk); s_adc=value; s_valid=valid;
            @(posedge clk); #1;
            if(m_valid !== (en && valid)) $fatal(1,"[FAIL] frontend valid");
            if(m_valid) begin
                if((^m_sample)===1'bx || m_sample>1023 || m_sample< -1023)
                    $fatal(1,"[FAIL] frontend range/X");
                checked=checked+1;
            end
        end
    endtask
    task restart;
        begin en=0; sample(512,0); en=1; end
    endtask
    initial begin
        repeat(5) @(negedge clk); rst_n=1; en=1;
        sample(0,1); if(m_sample!==-12'sd512) $fatal(1,"[FAIL] negative endpoint");
        restart; sample(1023,1);
        if(m_sample!==12'sd511) $fatal(1,"[FAIL] positive endpoint");
        restart;
        for(n=0;n<13000;n=n+1) sample(700,1);
        if(m_sample>1 || m_sample< -1) $fatal(1,"[FAIL] DC removal");
        // Invalid ADC bus values must not change the DC estimator.
        for(n=0;n<2000;n=n+1) sample(0,0);
        sample(700,1); if(m_sample>1 || m_sample< -1) $fatal(1,"[FAIL] invalid updated DC");
        restart;
        for(n=0;n<13000;n=n+1) sample(320,1);
        if(m_sample>1 || m_sample< -1) $fatal(1,"[FAIL] negative DC removal");
        restart;
        for(n=0;n<1000;n=n+1) sample(512,1);
        if(m_sample!==0) $fatal(1,"[FAIL] midpoint");
        for(n=0;n<10000;n=n+1) begin
            v=$rtoi(300*$sin(6.283185307179586*0.07*n)); sample(512+v,1);
            if(n>=1000) begin input_power=input_power+v*v;
                output_power=output_power+$itor(m_sample)*$itor(m_sample); end
        end
        if(output_power/input_power<0.99 || output_power/input_power>1.01)
            $fatal(1,"[FAIL] 7MHz attenuation");
        restart; sample(512,0);
        $display("[PASS] frontend DC, polarity, endpoints, valid, enable, 7MHz; samples=%0d",checked);
        $finish;
    end
    initial begin #2000000; $fatal(1,"[FAIL] frontend timeout"); end
endmodule
