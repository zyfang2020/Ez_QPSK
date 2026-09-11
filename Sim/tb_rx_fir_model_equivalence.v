`timescale 1ns/1ps
// Bounded cycle-by-cycle comparison with the actual generated FIR IPs.
// Exercise continuous decimation, non-multiple-of-ten gaps, sparse RRC,
// extreme signed values, impulse/random history, restart and final drain.
module tb_rx_fir_model_equivalence;
    reg clk=0;always #5 clk=~clk;
    reg dv=0,rv=0;
    reg [23:0] di=0,ri=0;
    wire dr,rr,dmr,rmr,dv_real,rv_real,dv_model,rv_model;
    wire [39:0] d_real,r_real,d_model,r_model;
    integer n,seed=34213,dc=0,rc=0,ds=0,rs=0;
    reg signed [17:0] dx;
    reg signed [19:0] rx;
    qpsk_rx_decim_fir d_ip(clk,dv,dr,di,dv_real,d_real);
    qpsk_rx_rrc_fir r_ip(clk,rv,rr,ri,rv_real,r_real);
    rx_fir_sim_model d_ref(clk,dv,dmr,di,dv_model,d_model);
    rx_fir_sim_model #(.INPUT_W(20),.OUTPUT_W(39),.TAPS(41),
        .DECIMATION(1),.LATENCY(19),.COEFF_FILE("rrc_model.hex"))
        r_ref(clk,rv,rmr,ri,rv_model,r_model);
    always @(posedge clk)begin
        if(dv)begin ds=ds+1;if(dr!==1'b1)$fatal(1,"[FAIL] model check decim ready");end
        if(rv)begin rs=rs+1;if(rr!==1'b1)$fatal(1,"[FAIL] model check RRC ready");end
        #1;
        if(dv_real!==dv_model || rv_real!==rv_model)
            $fatal(1,"[FAIL] FIR model valid real=%b%b model=%b%b input=%d/%d",dv_real,rv_real,dv_model,rv_model,ds,rs);
        if(dv_real)begin
            if(d_real[35:0]!==d_model[35:0])$fatal(1,"[FAIL] decim model data n=%d real=%h model=%h",dc,d_real,d_model);
            dc=dc+1;
        end
        if(rv_real)begin
            if(r_real[38:0]!==r_model[38:0])$fatal(1,"[FAIL] RRC model data n=%d real=%h model=%h",rc,r_real,r_model);
            rc=rc+1;
        end
    end
    initial begin
        repeat(15)@(negedge clk);
        for(n=0;n<2000;n=n+1)begin
            @(negedge clk);
            // A burst interrupted with partial decimation groups pending.
            dv=(n<503 || (n>=550 && n<1207) || n>=1291);
            rv=(n%13==0 && !(n>=500 && n<700));
            dx=$random(seed);rx=$random(seed);
            if(n<120)begin dx=(n==0)?131071:0;rx=(n==0)?524287:0;end
            if(n%71==0)begin dx=-131072;rx=-524288;end
            di={{6{dx[17]}},dx};ri={{4{rx[19]}},rx};
        end
        @(negedge clk);dv=0;rv=0;
        repeat(100)@(negedge clk);
        if(dc!=ds/10 || rc!=rs || dc<100 || rc<100)$fatal(1,"[FAIL] FIR model count/drain");
        $display("[PASS] FIR model equivalence: decim=%d RRC=%d, bit-exact full precision and cycle-exact valid",dc,rc);
        $finish;
    end
    initial begin #50000;$fatal(1,"[FAIL] model equivalence timeout");end
endmodule
