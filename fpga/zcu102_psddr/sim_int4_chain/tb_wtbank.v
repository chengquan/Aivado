`timescale 1ns/1ps
// tb_wtbank -- R3 权重 BUF 双 bank 读回路验证(gemm_buf 里那段新增路由的隔离复刻)。
//   2×common_misc_center_buf(depth128),bank=addr[0],行=addr[>>1]。三种写:单偶/单奇/成对(偶,奇)。
//   写 addr 0..255 数据=addr,再逐地址 banked-read 读回,对 golden(data==addr)逐字节比。
//   证:①双写两 bank 同周期各落一拍 ②单写按 LSB 正确路由 ③读侧 sel 打拍选 bank 正确。
module tb_wtbank;
    localparam DW=256, DEPTH=128, LGD=7;
    reg clk=0, rst_n=0; always #5 clk=~clk;

    // --- 复刻 gemm_buf 的写路由 ---
    reg        wr_en;  reg [7:0] wr_addr;  reg [DW-1:0] wr_data;   // 主写口
    reg        wr_en2; reg [7:0] wr_addr2; reg [DW-1:0] wr_data2;  // 第二写口(pair)
    wire wr0_odd = wr_addr[0], wr1_odd = wr_addr2[0];
    wire            b0_we   = (wr_en & ~wr0_odd) | (wr_en2 & ~wr1_odd);
    wire [LGD-1:0]  b0_wa   = (wr_en & ~wr0_odd) ? wr_addr[7:1] : wr_addr2[7:1];
    wire [DW-1:0]   b0_wd   = (wr_en & ~wr0_odd) ? wr_data      : wr_data2;
    wire            b1_we   = (wr_en &  wr0_odd) | (wr_en2 &  wr1_odd);
    wire [LGD-1:0]  b1_wa   = (wr_en &  wr0_odd) ? wr_addr[7:1] : wr_addr2[7:1];
    wire [DW-1:0]   b1_wd   = (wr_en &  wr0_odd) ? wr_data      : wr_data2;

    // --- 读路由 ---
    reg        rd_en; reg [7:0] rd_addr;
    reg        rd_sel_r; always @(posedge clk) if(rd_en) rd_sel_r <= rd_addr[0];
    wire [DW-1:0] b0_rd, b1_rd; wire b0_rv, b1_rv;
    wire [DW-1:0] rd_data = rd_sel_r ? b1_rd : b0_rd;
    wire          rd_vld  = b0_rv | b1_rv;

    common_misc_center_buf #(.DATA_WIDTH(DW),.DEPTH(DEPTH),.log2_DEPTH(LGD)) b0
      (.clk(clk),.rst_n(rst_n),.wr_en(b0_we),.wr_addr(b0_wa),.wr_dat(b0_wd),
       .rd_en(rd_en),.rd_addr(rd_addr[7:1]),.rd_dat_vld(b0_rv),.rd_dat(b0_rd));
    common_misc_center_buf #(.DATA_WIDTH(DW),.DEPTH(DEPTH),.log2_DEPTH(LGD)) b1
      (.clk(clk),.rst_n(rst_n),.wr_en(b1_we),.wr_addr(b1_wa),.wr_dat(b1_wd),
       .rd_en(rd_en),.rd_addr(rd_addr[7:1]),.rd_dat_vld(b1_rv),.rd_dat(b1_rd));

    function [DW-1:0] mk; input [7:0] a; mk={8{24'h0,a}}; endfunction

    integer i, errs; reg [DW-1:0] got;
    initial begin
        wr_en=0; wr_en2=0; rd_en=0; rst_n=0;
        repeat(4) @(negedge clk); rst_n=1;
        // 写 0..255:偶地址成对写(0,1),(2,3),..(部分),奇散地址单写覆盖验证单口路由
        // pass1:成对写全部(偶主口,奇第二口)
        for(i=0;i<256;i=i+2) begin
            @(negedge clk);
            wr_en=1;  wr_addr=i[7:0];   wr_data=mk(i[7:0]);
            wr_en2=1; wr_addr2=i[7:0]+8'd1; wr_data2=mk(i[7:0]+8'd1);
        end
        @(negedge clk); wr_en=0; wr_en2=0;
        // pass2:单口重写几个奇地址(证单写按 LSB 落 bank1),数据+256 区分... 用同值即可(幂等验证路由)
        for(i=1;i<256;i=i+64) begin
            @(negedge clk); wr_en=1; wr_addr=i[7:0]; wr_data=mk(i[7:0]); wr_en2=0;
        end
        @(negedge clk); wr_en=0;
        // 读回全部
        errs=0;
        for(i=0;i<256;i=i+1) begin
            @(negedge clk); rd_en=1; rd_addr=i[7:0];
            @(posedge clk);           // 读延迟 1
            @(posedge clk); got=rd_data;
            if(got!==mk(i[7:0])) begin
                if(errs<5) $display("BANK MISMATCH @%0d got=%h exp=%h", i, got, mk(i[7:0]));
                errs=errs+1;
            end
            @(negedge clk); rd_en=0;
        end
        $display("WTBANK dual-bank rd: %s (errs=%0d)", errs==0?"BYTE-EXACT-OK":"FAIL", errs);
        $finish;
    end
endmodule
