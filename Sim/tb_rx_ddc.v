`timescale 1ns/1ps
module tb_rx_ddc;
    reg clk=0; always #5 clk=~clk;
    reg rst_n=0,en=0,s_valid=0;
    reg signed [11:0] s_sample=0;
    wire signed [17:0] m_i,m_q; wire m_valid;
    rx_ddc dut(.clk(clk),.rst_n(rst_n),.en(en),.s_sample(s_sample),.s_valid(s_valid),
        .cfg_phase_inc(32'h11eb851f),.m_i(m_i),.m_q(m_q),.m_valid(m_valid));
    reg [31:0] phase=0;
    integer ei[0:65535],eq[0:65535],due[0:65535];
    integer sent=0,got=0,cycle=0,n,c,di,dq;
    real theta, residual, corr_i=0,corr_q=0,angle_r;
    always @(posedge clk) begin
        cycle=cycle+1;
        if(rst_n && en && s_valid) begin
            theta=6.283185307179586*phase[31:16]/65536.0;
            ei[sent]=$rtoi(s_sample*$cos(theta)); eq[sent]=$rtoi(-s_sample*$sin(theta));
            due[sent]=cycle+5; sent=sent+1; phase=phase+32'h11eb851f;
        end
        #1;
        if(rst_n && en) begin
            if(m_valid !== (got<sent && due[got]==cycle)) $fatal(1,"[FAIL] DDC valid/latency");
            if(m_valid) begin
                di=m_i-ei[got]; dq=m_q-eq[got];
                if((^{m_i,m_q})===1'bx || di>2 || di< -2 || dq>2 || dq< -2)
                    $fatal(1,"[FAIL] DDC phase/sample tag/sign at %0d",got);
                angle_r=6.283185307179586*residual*got/100000000.0;
                corr_i=corr_i+m_i*$cos(angle_r)+m_q*$sin(angle_r);
                corr_q=corr_q+m_q*$cos(angle_r)-m_i*$sin(angle_r);
                got=got+1;
            end
        end else if(m_valid) $fatal(1,"[FAIL] disabled DDC valid");
    end
    initial begin
        repeat(15) @(negedge clk); rst_n=1;
        for(c=0;c<3;c=c+1) begin
            en=0; s_valid=0; repeat(15) @(negedge clk);
            sent=0;got=0;phase=0;corr_i=0;corr_q=0;
            residual=(c==0)?0:((c==1)?3000:-3000); en=1;
            for(n=0;n<40000;n=n+1) begin
                @(negedge clk); s_valid=1;
                s_sample=$rtoi(900*$cos(6.283185307179586*(7000000+residual)*n/100000000.0));
                if(n%7==0) begin @(negedge clk);s_valid=0;repeat(2)@(negedge clk);end
            end
            @(negedge clk);s_valid=0;repeat(20)@(negedge clk);
            if(got!=40000 || corr_i/got<448 || corr_i/got>451 || corr_q/got>2 || corr_q/got< -2)
                $fatal(1,"[FAIL] DDC residual rotation/drain CFO=%f I=%f Q=%f count=%d",residual,corr_i/got,corr_q/got,got);
        end
        $display("[PASS] DDC 0/+3/-3kHz rotation, exact sample alignment, sparse valid and drain");$finish;
    end
    initial begin #3000000;$fatal(1,"[FAIL] DDC timeout");end
endmodule
