`timescale 1ns/1ps
// Real generated DDS/FIR models only. Vectors and runner: check_rx_dsp_ips.py.
module tb_rx_dsp_ips;
    reg clk=0;
    always #5 clk=~clk;
    reg rst_n=0;
    reg [31:0] phase=0, tag_id=0;
    reg dv=0;
    wire signed [15:0] cosine, sine;
    wire [63:0] tag;
    wire dov;
    rx_dds_wrapper #(.TAG_W(64), .IP_LATENCY(6)) dds (
        .clk(clk), .rst_n(rst_n), .en(1'b1), .s_phase(phase),
        .s_tag({tag_id,phase}), .s_valid(dv), .m_cos(cosine), .m_sin(sine),
        .m_tag(tag), .m_valid(dov)
    );
    reg signed [19:0] ri=0, rq=0;
    reg rv=0;
    wire signed [19:0] oi, oq;
    wire rov;
    rx_rrc_filter rrc(.clk(clk),.rst_n(rst_n),.en(1'b1),.s_i(ri),.s_q(rq),
        .s_valid(rv),.m_i(oi),.m_q(oq),.m_valid(rov));
    reg [63:0] expected_tag[0:1023];
    integer dcycle[0:1023], rcycle[0:255];
    integer expected_i[0:255], expected_q[0:255];
    integer cycle=0, din=0, dout=0, rin=0, rout=0;
    integer expected_cos, expected_sin, di, dq;
    real theta;
    reg d_done=0, r_done=0;
    always @(posedge clk) begin
        cycle=cycle+1;
        if(rst_n) begin
            if(dv) begin expected_tag[din]={tag_id,phase};dcycle[din]=cycle;din=din+1;end
            if(rv) begin rcycle[rin]=cycle;rin=rin+1;end
            #1;
            if(dov) begin
                if(dout>=din || tag!==expected_tag[dout] || cycle-dcycle[dout]!=5)
                    $fatal(1,"[FAIL] DDS tag/count/latency output=%0d cycle=%0d",dout,cycle);
                theta=6.283185307179586*tag[31:16]/65536.0;
                expected_cos=$rtoi(32767.0*$cos(theta));
                expected_sin=$rtoi(32767.0*$sin(theta));
                di=$signed(cosine)-expected_cos;dq=$signed(sine)-expected_sin;
                if((^{cosine,sine})===1'bx || di>4 || di< -4 || dq>4 || dq< -4)
                    $fatal(1,"[FAIL] DDS phase/tag data mismatch tag=%h cos=%0d sin=%0d",tag,cosine,sine);
                dout=dout+1;
            end
            if(rov) begin
                if(rout>=rin || cycle-rcycle[rout]!=18)
                    $fatal(1,"[FAIL] RRC count/latency output=%0d cycle=%0d",rout,cycle);
                di=$signed(oi)-expected_i[rout];dq=$signed(oq)-expected_q[rout];
                if((^{oi,oq})===1'bx || di!=0 || dq!=0)
                    $fatal(1,"[FAIL] RRC convolution output=%0d actual=(%0d,%0d) expected=(%0d,%0d)",rout,oi,oq,expected_i[rout],expected_q[rout]);
                rout=rout+1;
            end
        end
    end
    initial begin repeat(15)@(negedge clk);rst_n=1;end
    integer d, gap;
    initial begin
        wait(rst_n);
        for(d=0;d<500;d=d+1)begin
            @(negedge clk);dv=1;tag_id=d;phase=32'h13579bdf*d+32'hc0000000;
            if(d>=250)begin
                @(negedge clk);dv=0;
                gap=(d<350)?49:((d*17)%79+1);
                repeat(gap)@(negedge clk);
            end
        end
        @(negedge clk);dv=0;repeat(30)@(negedge clk);d_done=1;
    end
    integer fd, parsed, ai, aq, ei, eq, rgap, r;
    initial begin
        wait(rst_n);
        fd=$fopen("rrc_vectors.txt","r");
        if(!fd)$fatal(1,"[FAIL] missing RRC vectors");
        for(r=0;r<200;r=r+1)begin
            parsed=$fscanf(fd,"%d %d %d %d %d\n",ai,aq,ei,eq,rgap);
            if(parsed!=5)$fatal(1,"[FAIL] malformed RRC vectors");
            expected_i[r]=ei;expected_q[r]=eq;
            @(negedge clk);ri=ai;rq=aq;rv=1;
            @(negedge clk);rv=0;repeat(rgap-1)@(negedge clk);
        end
        $fclose(fd);repeat(30)@(negedge clk);r_done=1;
    end
    initial begin
        wait(d_done && r_done);@(negedge clk);
        if(din!=500 || dout!=500 || rin!=200 || rout!=200)
            $fatal(1,"[FAIL] missing final samples DDS=%0d/%0d RRC=%0d/%0d",dout,din,rout,rin);
        $display("[PASS] real DDS: 500 phases/tags, continuous+sparse+drain; real RRC: 200 exact convolution samples, fixed AXIS latency");
        $finish;
    end
    initial begin #1000000;$fatal(1,"[FAIL] timeout");end
endmodule
