`timescale 1ns/1ps
module tb_rx_farrow_interp;
    reg clk=0; always #5 clk=~clk;
    reg rst_n=0,en=0,s_valid=0;
    reg signed [17:0] a,b,c,d,e,f,g,h;
    reg [15:0] mu=0;
    wire signed [17:0] m_i,m_q; wire m_valid;
    rx_farrow_interp dut(.clk(clk),.rst_n(rst_n),.en(en),.s_valid(s_valid),.s_mu(mu),
        .s_i_m1(a),.s_i_0(b),.s_i_p1(c),.s_i_p2(d),
        .s_q_m1(e),.s_q_0(f),.s_q_p1(g),.s_q_p2(h),.m_i(m_i),.m_q(m_q),.m_valid(m_valid));
    function integer reference;
        input integer x0,x1,x2,x3,u;
        real t,y; integer r;
        begin
            t=u/65536.0;
            y=-t*(t-1)*(t-2)*x0/6+(t+1)*(t-1)*(t-2)*x1/2
              -(t+1)*t*(t-2)*x2/2+(t+1)*t*(t-1)*x3/6;
            r=(y<0)?-$rtoi(-y+0.5):$rtoi(y+0.5);
            reference=(r>131071)?131071:((r< -131072)?-131072:r);
        end
    endfunction
    localparam integer LATENCY = 11;
    integer n,seed=4711,ri,rq,di,dq,checked=0,k;
    integer expected_i[0:LATENCY-1];
    integer expected_q[0:LATENCY-1];
    reg expected_valid[0:LATENCY-1];
    initial begin
        a=0;b=0;c=0;d=0;e=0;f=0;g=0;h=0;
        for(k=0;k<LATENCY;k=k+1)begin
            expected_i[k]=0;expected_q[k]=0;expected_valid[k]=0;
        end
        repeat(5)@(negedge clk);rst_n=1;en=1;
        for(n=0;n<12000;n=n+1) begin
            @(negedge clk);
            a=$random(seed);b=$random(seed);c=$random(seed);d=$random(seed);
            e=$random(seed);f=$random(seed);g=$random(seed);h=$random(seed);
            mu=(n<3)?((n==0)?0:((n==1)?32768:65535)):$random(seed);
            if(n%10==0) begin a=-131072;b=131071;c=131071;d=-131072;end
            // The three directed mu endpoints must all be accepted.
            s_valid=(n<3 || n%7!=0); en=(n<3 || n%101!=0);
            ri=reference(a,b,c,d,mu);rq=reference(e,f,g,h,mu);
            @(posedge clk);#1;
            if(!en)begin
                if(m_valid!==1'b0)$fatal(1,"[FAIL] Farrow valid while disabled");
                for(k=0;k<LATENCY;k=k+1)expected_valid[k]=0;
            end else begin
                if(m_valid!==expected_valid[LATENCY-1])$fatal(1,"[FAIL] Farrow pipelined valid");
            end
            if(m_valid)begin
                di=m_i-expected_i[LATENCY-1];dq=m_q-expected_q[LATENCY-1];
                if((^{m_i,m_q})===1'bx || di>1 || di< -1 || dq>1 || dq< -1)
                    $fatal(1,"[FAIL] Farrow cubic ref n=%d actual=%d,%d expected=%d,%d",n,m_i,m_q,expected_i[LATENCY-1],expected_q[LATENCY-1]);
                checked=checked+1;
            end
            if(en)begin
                for(k=LATENCY-1;k>0;k=k-1)begin
                    expected_i[k]=expected_i[k-1];
                    expected_q[k]=expected_q[k-1];
                    expected_valid[k]=expected_valid[k-1];
                end
                expected_i[0]=ri;expected_q[0]=rq;expected_valid[0]=s_valid;
            end
        end
        $display("[PASS] Farrow cubic, endpoints, random full scale, saturation, valid/enable; checked=%d",checked);$finish;
    end
    initial begin #200000;$fatal(1,"[FAIL] Farrow timeout");end
endmodule
