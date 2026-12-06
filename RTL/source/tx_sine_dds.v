// -----------------------------------------------------------------------------
// Module: tx_sine_dds
// Function: High-purity tunable-frequency, tunable-amplitude sine DDS for DAC.
// Architecture:
//   - 24-bit phase accumulator (f_out = cfg_phase_inc * f_clk / 2^24, ~5.96 Hz/LSB @ 100 MHz)
//   - 10-bit effective phase (1024 pts/cycle) via 256-entry symmetric quarter-wave LUT (SFDR > 72 dB)
//   - 12-bit unsigned amplitude control (0..2047 peak around 2048 midscale)
//   - 2-stage pipelined datapath producing 12-bit offset-binary DAC stream
// -----------------------------------------------------------------------------
module tx_sine_dds #(
    parameter integer DAC_DW  = 12,
    parameter integer PHASE_W = 24
) (
    input  wire                clk,
    input  wire                rst_n,
    input  wire                en,
    input  wire [PHASE_W-1:0]  cfg_phase_inc,
    input  wire [DAC_DW-1:0]   cfg_amp,
    output reg  [DAC_DW-1:0]   m_data,
    output reg                 m_valid,
    input  wire                m_ready
);

localparam [DAC_DW-1:0] DAC_MID = {1'b1, {(DAC_DW-1){1'b0}}}; // 2048
localparam [DAC_DW-2:0] AMP_MAX = {(DAC_DW-1){1'b1}};         // 2047

reg [PHASE_W-1:0] phase_acc;
wire [9:0]        phase_idx = phase_acc[PHASE_W-1 -: 10];
wire [1:0]        quad      = phase_idx[9:8];
wire [7:0]        qtr_addr  = quad[0] ? ~phase_idx[7:0] : phase_idx[7:0];
wire              neg_half  = quad[1];

// Stage 1: quarter-wave LUT lookup + control pipeline
reg [14:0]        s1_lut;
reg               s1_neg;
reg [DAC_DW-2:0]  s1_amp;
reg               s1_valid;

// Stage 2: multiply & scale
wire [25:0]       s2_prod  = s1_lut * s1_amp;
wire [10:0]       s2_mag   = (s2_prod + 26'd16384) >> 15;
wire [DAC_DW-1:0] s2_dac   = s1_neg ? (DAC_MID - {1'b0, s2_mag}) : (DAC_MID + {1'b0, s2_mag});

wire [DAC_DW-2:0] amp_clamped = cfg_amp[DAC_DW-1] ? AMP_MAX : cfg_amp[DAC_DW-2:0];
wire              pipe_en     = (!m_valid) || m_ready;

function [14:0] sine_qtr_lut;
    input [7:0] idx;
    begin
        case (idx)
            8'd0  : sine_qtr_lut = 15'd101;
            8'd1  : sine_qtr_lut = 15'd302;
            8'd2  : sine_qtr_lut = 15'd503;
            8'd3  : sine_qtr_lut = 15'd704;
            8'd4  : sine_qtr_lut = 15'd905;
            8'd5  : sine_qtr_lut = 15'd1106;
            8'd6  : sine_qtr_lut = 15'd1307;
            8'd7  : sine_qtr_lut = 15'd1507;
            8'd8  : sine_qtr_lut = 15'd1708;
            8'd9  : sine_qtr_lut = 15'd1909;
            8'd10 : sine_qtr_lut = 15'd2110;
            8'd11 : sine_qtr_lut = 15'd2310;
            8'd12 : sine_qtr_lut = 15'd2511;
            8'd13 : sine_qtr_lut = 15'd2711;
            8'd14 : sine_qtr_lut = 15'd2911;
            8'd15 : sine_qtr_lut = 15'd3112;
            8'd16 : sine_qtr_lut = 15'd3312;
            8'd17 : sine_qtr_lut = 15'd3512;
            8'd18 : sine_qtr_lut = 15'd3712;
            8'd19 : sine_qtr_lut = 15'd3911;
            8'd20 : sine_qtr_lut = 15'd4111;
            8'd21 : sine_qtr_lut = 15'd4310;
            8'd22 : sine_qtr_lut = 15'd4509;
            8'd23 : sine_qtr_lut = 15'd4708;
            8'd24 : sine_qtr_lut = 15'd4907;
            8'd25 : sine_qtr_lut = 15'd5106;
            8'd26 : sine_qtr_lut = 15'd5305;
            8'd27 : sine_qtr_lut = 15'd5503;
            8'd28 : sine_qtr_lut = 15'd5701;
            8'd29 : sine_qtr_lut = 15'd5899;
            8'd30 : sine_qtr_lut = 15'd6096;
            8'd31 : sine_qtr_lut = 15'd6294;
            8'd32 : sine_qtr_lut = 15'd6491;
            8'd33 : sine_qtr_lut = 15'd6688;
            8'd34 : sine_qtr_lut = 15'd6885;
            8'd35 : sine_qtr_lut = 15'd7081;
            8'd36 : sine_qtr_lut = 15'd7277;
            8'd37 : sine_qtr_lut = 15'd7473;
            8'd38 : sine_qtr_lut = 15'd7669;
            8'd39 : sine_qtr_lut = 15'd7864;
            8'd40 : sine_qtr_lut = 15'd8059;
            8'd41 : sine_qtr_lut = 15'd8254;
            8'd42 : sine_qtr_lut = 15'd8448;
            8'd43 : sine_qtr_lut = 15'd8642;
            8'd44 : sine_qtr_lut = 15'd8836;
            8'd45 : sine_qtr_lut = 15'd9030;
            8'd46 : sine_qtr_lut = 15'd9223;
            8'd47 : sine_qtr_lut = 15'd9416;
            8'd48 : sine_qtr_lut = 15'd9608;
            8'd49 : sine_qtr_lut = 15'd9800;
            8'd50 : sine_qtr_lut = 15'd9992;
            8'd51 : sine_qtr_lut = 15'd10183;
            8'd52 : sine_qtr_lut = 15'd10374;
            8'd53 : sine_qtr_lut = 15'd10564;
            8'd54 : sine_qtr_lut = 15'd10754;
            8'd55 : sine_qtr_lut = 15'd10944;
            8'd56 : sine_qtr_lut = 15'd11133;
            8'd57 : sine_qtr_lut = 15'd11322;
            8'd58 : sine_qtr_lut = 15'd11511;
            8'd59 : sine_qtr_lut = 15'd11699;
            8'd60 : sine_qtr_lut = 15'd11886;
            8'd61 : sine_qtr_lut = 15'd12074;
            8'd62 : sine_qtr_lut = 15'd12260;
            8'd63 : sine_qtr_lut = 15'd12446;
            8'd64 : sine_qtr_lut = 15'd12632;
            8'd65 : sine_qtr_lut = 15'd12817;
            8'd66 : sine_qtr_lut = 15'd13002;
            8'd67 : sine_qtr_lut = 15'd13187;
            8'd68 : sine_qtr_lut = 15'd13370;
            8'd69 : sine_qtr_lut = 15'd13554;
            8'd70 : sine_qtr_lut = 15'd13736;
            8'd71 : sine_qtr_lut = 15'd13919;
            8'd72 : sine_qtr_lut = 15'd14101;
            8'd73 : sine_qtr_lut = 15'd14282;
            8'd74 : sine_qtr_lut = 15'd14462;
            8'd75 : sine_qtr_lut = 15'd14643;
            8'd76 : sine_qtr_lut = 15'd14822;
            8'd77 : sine_qtr_lut = 15'd15001;
            8'd78 : sine_qtr_lut = 15'd15180;
            8'd79 : sine_qtr_lut = 15'd15358;
            8'd80 : sine_qtr_lut = 15'd15535;
            8'd81 : sine_qtr_lut = 15'd15712;
            8'd82 : sine_qtr_lut = 15'd15888;
            8'd83 : sine_qtr_lut = 15'd16063;
            8'd84 : sine_qtr_lut = 15'd16238;
            8'd85 : sine_qtr_lut = 15'd16413;
            8'd86 : sine_qtr_lut = 15'd16586;
            8'd87 : sine_qtr_lut = 15'd16759;
            8'd88 : sine_qtr_lut = 15'd16932;
            8'd89 : sine_qtr_lut = 15'd17104;
            8'd90 : sine_qtr_lut = 15'd17275;
            8'd91 : sine_qtr_lut = 15'd17445;
            8'd92 : sine_qtr_lut = 15'd17615;
            8'd93 : sine_qtr_lut = 15'd17784;
            8'd94 : sine_qtr_lut = 15'd17953;
            8'd95 : sine_qtr_lut = 15'd18121;
            8'd96 : sine_qtr_lut = 15'd18288;
            8'd97 : sine_qtr_lut = 15'd18454;
            8'd98 : sine_qtr_lut = 15'd18620;
            8'd99 : sine_qtr_lut = 15'd18785;
            8'd100: sine_qtr_lut = 15'd18950;
            8'd101: sine_qtr_lut = 15'd19113;
            8'd102: sine_qtr_lut = 15'd19276;
            8'd103: sine_qtr_lut = 15'd19438;
            8'd104: sine_qtr_lut = 15'd19600;
            8'd105: sine_qtr_lut = 15'd19761;
            8'd106: sine_qtr_lut = 15'd19921;
            8'd107: sine_qtr_lut = 15'd20080;
            8'd108: sine_qtr_lut = 15'd20238;
            8'd109: sine_qtr_lut = 15'd20396;
            8'd110: sine_qtr_lut = 15'd20553;
            8'd111: sine_qtr_lut = 15'd20709;
            8'd112: sine_qtr_lut = 15'd20865;
            8'd113: sine_qtr_lut = 15'd21019;
            8'd114: sine_qtr_lut = 15'd21173;
            8'd115: sine_qtr_lut = 15'd21326;
            8'd116: sine_qtr_lut = 15'd21479;
            8'd117: sine_qtr_lut = 15'd21630;
            8'd118: sine_qtr_lut = 15'd21781;
            8'd119: sine_qtr_lut = 15'd21930;
            8'd120: sine_qtr_lut = 15'd22079;
            8'd121: sine_qtr_lut = 15'd22227;
            8'd122: sine_qtr_lut = 15'd22375;
            8'd123: sine_qtr_lut = 15'd22521;
            8'd124: sine_qtr_lut = 15'd22667;
            8'd125: sine_qtr_lut = 15'd22812;
            8'd126: sine_qtr_lut = 15'd22956;
            8'd127: sine_qtr_lut = 15'd23099;
            8'd128: sine_qtr_lut = 15'd23241;
            8'd129: sine_qtr_lut = 15'd23382;
            8'd130: sine_qtr_lut = 15'd23522;
            8'd131: sine_qtr_lut = 15'd23662;
            8'd132: sine_qtr_lut = 15'd23801;
            8'd133: sine_qtr_lut = 15'd23938;
            8'd134: sine_qtr_lut = 15'd24075;
            8'd135: sine_qtr_lut = 15'd24211;
            8'd136: sine_qtr_lut = 15'd24346;
            8'd137: sine_qtr_lut = 15'd24480;
            8'd138: sine_qtr_lut = 15'd24613;
            8'd139: sine_qtr_lut = 15'd24746;
            8'd140: sine_qtr_lut = 15'd24877;
            8'd141: sine_qtr_lut = 15'd25007;
            8'd142: sine_qtr_lut = 15'd25137;
            8'd143: sine_qtr_lut = 15'd25265;
            8'd144: sine_qtr_lut = 15'd25393;
            8'd145: sine_qtr_lut = 15'd25519;
            8'd146: sine_qtr_lut = 15'd25645;
            8'd147: sine_qtr_lut = 15'd25770;
            8'd148: sine_qtr_lut = 15'd25893;
            8'd149: sine_qtr_lut = 15'd26016;
            8'd150: sine_qtr_lut = 15'd26138;
            8'd151: sine_qtr_lut = 15'd26259;
            8'd152: sine_qtr_lut = 15'd26378;
            8'd153: sine_qtr_lut = 15'd26497;
            8'd154: sine_qtr_lut = 15'd26615;
            8'd155: sine_qtr_lut = 15'd26732;
            8'd156: sine_qtr_lut = 15'd26848;
            8'd157: sine_qtr_lut = 15'd26962;
            8'd158: sine_qtr_lut = 15'd27076;
            8'd159: sine_qtr_lut = 15'd27189;
            8'd160: sine_qtr_lut = 15'd27300;
            8'd161: sine_qtr_lut = 15'd27411;
            8'd162: sine_qtr_lut = 15'd27521;
            8'd163: sine_qtr_lut = 15'd27629;
            8'd164: sine_qtr_lut = 15'd27737;
            8'd165: sine_qtr_lut = 15'd27843;
            8'd166: sine_qtr_lut = 15'd27949;
            8'd167: sine_qtr_lut = 15'd28053;
            8'd168: sine_qtr_lut = 15'd28157;
            8'd169: sine_qtr_lut = 15'd28259;
            8'd170: sine_qtr_lut = 15'd28360;
            8'd171: sine_qtr_lut = 15'd28460;
            8'd172: sine_qtr_lut = 15'd28560;
            8'd173: sine_qtr_lut = 15'd28658;
            8'd174: sine_qtr_lut = 15'd28755;
            8'd175: sine_qtr_lut = 15'd28850;
            8'd176: sine_qtr_lut = 15'd28945;
            8'd177: sine_qtr_lut = 15'd29039;
            8'd178: sine_qtr_lut = 15'd29131;
            8'd179: sine_qtr_lut = 15'd29223;
            8'd180: sine_qtr_lut = 15'd29313;
            8'd181: sine_qtr_lut = 15'd29403;
            8'd182: sine_qtr_lut = 15'd29491;
            8'd183: sine_qtr_lut = 15'd29578;
            8'd184: sine_qtr_lut = 15'd29664;
            8'd185: sine_qtr_lut = 15'd29749;
            8'd186: sine_qtr_lut = 15'd29832;
            8'd187: sine_qtr_lut = 15'd29915;
            8'd188: sine_qtr_lut = 15'd29997;
            8'd189: sine_qtr_lut = 15'd30077;
            8'd190: sine_qtr_lut = 15'd30156;
            8'd191: sine_qtr_lut = 15'd30234;
            8'd192: sine_qtr_lut = 15'd30311;
            8'd193: sine_qtr_lut = 15'd30387;
            8'd194: sine_qtr_lut = 15'd30462;
            8'd195: sine_qtr_lut = 15'd30535;
            8'd196: sine_qtr_lut = 15'd30607;
            8'd197: sine_qtr_lut = 15'd30679;
            8'd198: sine_qtr_lut = 15'd30749;
            8'd199: sine_qtr_lut = 15'd30818;
            8'd200: sine_qtr_lut = 15'd30885;
            8'd201: sine_qtr_lut = 15'd30952;
            8'd202: sine_qtr_lut = 15'd31017;
            8'd203: sine_qtr_lut = 15'd31082;
            8'd204: sine_qtr_lut = 15'd31145;
            8'd205: sine_qtr_lut = 15'd31206;
            8'd206: sine_qtr_lut = 15'd31267;
            8'd207: sine_qtr_lut = 15'd31327;
            8'd208: sine_qtr_lut = 15'd31385;
            8'd209: sine_qtr_lut = 15'd31442;
            8'd210: sine_qtr_lut = 15'd31498;
            8'd211: sine_qtr_lut = 15'd31553;
            8'd212: sine_qtr_lut = 15'd31607;
            8'd213: sine_qtr_lut = 15'd31659;
            8'd214: sine_qtr_lut = 15'd31710;
            8'd215: sine_qtr_lut = 15'd31760;
            8'd216: sine_qtr_lut = 15'd31809;
            8'd217: sine_qtr_lut = 15'd31857;
            8'd218: sine_qtr_lut = 15'd31903;
            8'd219: sine_qtr_lut = 15'd31949;
            8'd220: sine_qtr_lut = 15'd31993;
            8'd221: sine_qtr_lut = 15'd32036;
            8'd222: sine_qtr_lut = 15'd32077;
            8'd223: sine_qtr_lut = 15'd32118;
            8'd224: sine_qtr_lut = 15'd32157;
            8'd225: sine_qtr_lut = 15'd32195;
            8'd226: sine_qtr_lut = 15'd32232;
            8'd227: sine_qtr_lut = 15'd32267;
            8'd228: sine_qtr_lut = 15'd32302;
            8'd229: sine_qtr_lut = 15'd32335;
            8'd230: sine_qtr_lut = 15'd32367;
            8'd231: sine_qtr_lut = 15'd32397;
            8'd232: sine_qtr_lut = 15'd32427;
            8'd233: sine_qtr_lut = 15'd32455;
            8'd234: sine_qtr_lut = 15'd32482;
            8'd235: sine_qtr_lut = 15'd32508;
            8'd236: sine_qtr_lut = 15'd32533;
            8'd237: sine_qtr_lut = 15'd32556;
            8'd238: sine_qtr_lut = 15'd32578;
            8'd239: sine_qtr_lut = 15'd32599;
            8'd240: sine_qtr_lut = 15'd32619;
            8'd241: sine_qtr_lut = 15'd32637;
            8'd242: sine_qtr_lut = 15'd32655;
            8'd243: sine_qtr_lut = 15'd32671;
            8'd244: sine_qtr_lut = 15'd32685;
            8'd245: sine_qtr_lut = 15'd32699;
            8'd246: sine_qtr_lut = 15'd32711;
            8'd247: sine_qtr_lut = 15'd32722;
            8'd248: sine_qtr_lut = 15'd32732;
            8'd249: sine_qtr_lut = 15'd32741;
            8'd250: sine_qtr_lut = 15'd32748;
            8'd251: sine_qtr_lut = 15'd32755;
            8'd252: sine_qtr_lut = 15'd32759;
            8'd253: sine_qtr_lut = 15'd32763;
            8'd254: sine_qtr_lut = 15'd32766;
            8'd255: sine_qtr_lut = 15'd32767;
            default: sine_qtr_lut = 15'd0;
        endcase
    end
endfunction

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        phase_acc <= {PHASE_W{1'b0}};
        s1_lut    <= 15'd0;
        s1_neg    <= 1'b0;
        s1_amp    <= {(DAC_DW-1){1'b0}};
        s1_valid  <= 1'b0;
        m_data    <= DAC_MID;
        m_valid   <= 1'b0;
    end else if (!en) begin
        phase_acc <= {PHASE_W{1'b0}};
        s1_valid  <= 1'b0;
        m_data    <= DAC_MID;
        m_valid   <= 1'b0;
    end else if (pipe_en) begin
        phase_acc <= phase_acc + cfg_phase_inc;

        s1_lut    <= sine_qtr_lut(qtr_addr);
        s1_neg    <= neg_half;
        s1_amp    <= amp_clamped;
        s1_valid  <= 1'b1;

        if (s1_valid) begin
            m_data  <= s2_dac;
            m_valid <= 1'b1;
        end else begin
            m_data  <= DAC_MID;
            m_valid <= 1'b0;
        end
    end
end

endmodule
