//-----------------------------------------------------------------
// dram128.v —— 128bit 行为级 AXI4 burst DRAM(接 conv_shell 的 M_AXI)。
//   tb 专用、自包含。支持 INCR 突发读写,字节寻址内部存储。
//   不依赖 SoC 的降位器,直接吃 128bit 主口。
//-----------------------------------------------------------------
module dram128
#(
     parameter [31:0] MEM_BASE = 32'h80000000
    ,parameter        MEM_BYTES = 32'h00800000   // 8MB 足够小卷积测试
    ,parameter        ID_W = 4
    ,parameter        DW   = 128
)
(
     input              clk
    ,input              rst_n
    // 写地址
    ,input  [ID_W-1:0]  awid
    ,input  [31:0]      awaddr
    ,input  [7:0]       awlen
    ,input              awvalid
    ,output             awready
    // 写数据
    ,input  [DW-1:0]    wdata
    ,input  [DW/8-1:0]  wstrb
    ,input              wlast
    ,input              wvalid
    ,output             wready
    // 写响应
    ,output reg [ID_W-1:0] bid
    ,output [1:0]       bresp
    ,output reg         bvalid
    ,input              bready
    // 读地址
    ,input  [ID_W-1:0]  arid
    ,input  [31:0]      araddr
    ,input  [7:0]       arlen
    ,input              arvalid
    ,output reg         arready
    // 读数据
    ,output reg [ID_W-1:0] rid
    ,output reg [DW-1:0] rdata
    ,output [1:0]       rresp
    ,output reg         rlast
    ,output reg         rvalid
    ,input              rready
);
    reg [1:0] bresp_q, rresp_q;
    localparam BYTES_PER_BEAT = DW/8;   // 16
    // 字节寻址存储
    reg [7:0] mem [0:MEM_BYTES-1];

    integer i;
    // ---- 字节读写助手(供 tb 直接预载/读回)----
    // 写一个字节(绝对地址)
    task wr_byte; input [31:0] a; input [7:0] d;
        begin if(a>=MEM_BASE && a<MEM_BASE+MEM_BYTES) mem[a-MEM_BASE]=d; end
    endtask
    function [7:0] rd_byte; input [31:0] a;
        begin if(a>=MEM_BASE && a<MEM_BASE+MEM_BYTES) rd_byte=mem[a-MEM_BASE]; else rd_byte=8'h0; end
    endfunction

    // =============== 写通道(组合 ready,标准握手)===============
    reg [31:0] wr_addr;
    reg        wr_active;       // 已接 AW,正在收 W
    reg [ID_W-1:0] wr_id;

    // 组合 ready:能接 AW(空闲且无未完成 B) / 能接 W(已接 AW)
    assign awready = !wr_active && !bvalid;
    assign wready  = wr_active;

    always @(posedge clk or negedge rst_n)
    if(~rst_n) begin
        bvalid<=1'b0; bresp_q<=2'b0; bid<=0;
        wr_active<=1'b0; wr_addr<=0; wr_id<=0;
    end
    else begin
        // AW 握手:接受写地址
        if(awready && awvalid) begin
            wr_addr  <=awaddr;
            wr_id    <=awid;
            wr_active<=1'b1;
        end

        // W 握手:写数据(valid&ready 同拍消费)
        if(wready && wvalid) begin
            for(i=0;i<BYTES_PER_BEAT;i=i+1)
                if(wstrb[i]) mem[(wr_addr-MEM_BASE)+i] <= wdata[i*8 +: 8];
            wr_addr<=wr_addr+BYTES_PER_BEAT;
            if(wlast) begin
                wr_active<=1'b0;
                bvalid<=1'b1; bresp_q<=2'b0; bid<=wr_id;   // 末拍发写响应
            end
        end

        // B 握手
        if(bvalid && bready) bvalid<=1'b0;
    end

    // =============== 读通道 ===============
    reg [31:0] rd_addr;
    reg [7:0]  rd_cnt;
    reg        rd_active;
    reg [ID_W-1:0] rd_id;

    always @(posedge clk or negedge rst_n)
    if(~rst_n) begin
        arready<=1'b0; rvalid<=1'b0; rlast<=1'b0; rdata<=0; rresp_q<=2'b0; rid<=0;
        rd_active<=1'b0; rd_addr<=0; rd_cnt<=0; rd_id<=0;
    end
    else begin
        // 接受读地址
        if(!rd_active && arvalid && !rvalid) begin
            arready  <=1'b1;
            rd_addr  <=araddr;
            rd_cnt   <=arlen;
            rd_id    <=arid;
            rd_active<=1'b1;
        end
        else arready<=1'b0;

        // 发读数据
        if(rd_active && (!rvalid || rready)) begin
            rvalid<=1'b1;
            rid<=rd_id; rresp_q<=2'b0;
            for(i=0;i<BYTES_PER_BEAT;i=i+1)
                rdata[i*8 +: 8] <= mem[(rd_addr-MEM_BASE)+i];
            rlast <= (rd_cnt==0);
            if(rd_cnt==0) rd_active<=1'b0;
            rd_addr<=rd_addr+BYTES_PER_BEAT;
            rd_cnt <=rd_cnt-1;
        end
        else if(rvalid && rready) begin
            rvalid<=1'b0;
            rlast <=1'b0;
        end
    end


    // 响应出错注入(STATUS.berr 的对拍用;缺省 0 = 从不注入,行为不变):
    //   +rerr_beat=N  第 N 次读数据握手(从 1 数)那一拍 RRESP = SLVERR;+berr_resp=N  第 N 次写响应握手那一拍 BRESP = SLVERR。
    integer inj_rerr_beat, inj_berr_resp, inj_r_n, inj_b_n;
    initial begin
        if (!$value$plusargs("rerr_beat=%d", inj_rerr_beat)) inj_rerr_beat = 0;
        if (!$value$plusargs("berr_resp=%d", inj_berr_resp)) inj_berr_resp = 0;
        inj_r_n = 0; inj_b_n = 0;
    end
    always @(posedge clk) begin
        if (rvalid && rready) inj_r_n = inj_r_n + 1;
        if (bvalid && bready) inj_b_n = inj_b_n + 1;
    end
    assign rresp = (inj_rerr_beat != 0 && inj_r_n + 1 == inj_rerr_beat) ? 2'b10 : rresp_q;
    assign bresp = (inj_berr_resp != 0 && inj_b_n + 1 == inj_berr_resp) ? 2'b10 : bresp_q;

endmodule
