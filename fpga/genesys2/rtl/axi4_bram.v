//-----------------------------------------------------------------
// axi4_bram.v —— 可综合的 AXI4 slave 片上内存(阶段①替代 DDR3)
//-----------------------------------------------------------------
// 协议子集与 tb 的 axi4_ram_wide 一致(biriscv_soc 的 mem_* 口):
//   AXI4 burst(INCR/WRAP,FIXED 按 INCR 处理),无 size 信号(恒整拍),
//   ID 透传,读数据同步一拍(BRAM 时序,rvalid 与数据对齐)。
// 初始化:MEM_INIT_FILE 为 make_hex.py 产物(word 下标 @ 格式,基址已减),
//   Vivado 综合支持 initial $readmemh → 程序烤进 bitstream。
// 容量:MEM_KB(默认 256KB = 64K words,16 个 BRAM36)。地址取模落回本存储,
//   软件侧 0x80000000 起的低 MEM_KB 有效(链接脚本控制在界内)。
//-----------------------------------------------------------------
module axi4_bram
#(
     parameter integer DATA_WIDTH    = 32
    ,parameter integer MEM_KB        = 256
    ,parameter         MEM_INIT_FILE = ""
)
(
     input                       clk_i      // 时钟
    ,input                       rst_i      // 复位,高有效
    // 写地址/数据/响应
    ,input                       awvalid_i  // 写地址通道:有效
    ,input  [ 31:0]              awaddr_i   // 写地址通道:首拍地址
    ,input  [  3:0]              awid_i     // 写地址通道:事务 ID
    ,input  [  7:0]              awlen_i    // 写地址通道:突发拍数 - 1
    ,input  [  1:0]              awburst_i  // 写地址通道:突发类型
    ,output                      awready_o  // 写地址通道:就绪
    ,input                       wvalid_i   // 写数据通道:有效
    ,input  [DATA_WIDTH-1:0]     wdata_i    // 写数据通道:数据
    ,input  [DATA_WIDTH/8-1:0]   wstrb_i    // 写数据通道:字节选通
    ,input                       wlast_i    // 写数据通道:突发的最后一拍
    ,output                      wready_o   // 写数据通道:就绪
    ,output                      bvalid_o   // 写响应通道:有效
    ,output [  1:0]              bresp_o    // 写响应通道:响应码
    ,output [  3:0]              bid_o      // 写响应通道:事务 ID
    ,input                       bready_i   // 写响应通道:就绪
    // 读地址/数据
    ,input                       arvalid_i  // 读地址通道:有效
    ,input  [ 31:0]              araddr_i   // 读地址通道:首拍地址
    ,input  [  3:0]              arid_i     // 读地址通道:事务 ID
    ,input  [  7:0]              arlen_i    // 读地址通道:突发拍数 - 1
    ,input  [  1:0]              arburst_i  // 读地址通道:突发类型
    ,output                      arready_o  // 读地址通道:就绪
    ,output                      rvalid_o   // 读数据通道:有效
    ,output [DATA_WIDTH-1:0]     rdata_o    // 读数据通道:数据
    ,output [  1:0]              rresp_o    // 读数据通道:响应码
    ,output [  3:0]              rid_o      // 读数据通道:事务 ID
    ,output                      rlast_o    // 读数据通道:突发的最后一拍
    ,input                       rready_i   // 读数据通道:就绪
);

localparam BEAT_BYTES = DATA_WIDTH / 8;
localparam MEM_WORDS  = (MEM_KB * 1024) / BEAT_BYTES;
localparam ADDR_LSB   = $clog2(BEAT_BYTES);
localparam IDX_W      = $clog2(MEM_WORDS);

reg [DATA_WIDTH-1:0] mem [0:MEM_WORDS-1];

initial begin
    if (MEM_INIT_FILE != "")
        $readmemh(MEM_INIT_FILE, mem);
end

//-------------------------------------------------------------
// 下一拍地址:INCR 直加;WRAP 在 (len+1)*BEAT_BYTES 边界内回卷
//-------------------------------------------------------------
function [31:0] next_addr;
    input [31:0] addr;
    input [ 1:0] burst;
    input [ 7:0] len;
    reg   [31:0] wrap_mask;
    begin
        wrap_mask = ({24'b0, len} << ADDR_LSB) | {32{1'b0}} | ((1 << ADDR_LSB) - 1);
        if (burst == 2'b10)   // WRAP
            next_addr = (addr & ~wrap_mask) | ((addr + BEAT_BYTES) & wrap_mask);
        else                  // INCR / FIXED 均按顺序推进
            next_addr = addr + BEAT_BYTES;
    end
endfunction

//------------- 读通道(同步 BRAM 读:数据滞后地址一拍) -------------
localparam R_IDLE = 2'd0, R_DATA = 2'd1;
reg [ 1:0]           rstate;
reg [31:0]           rd_addr;
reg [ 7:0]           rd_len, rd_cnt;
reg [ 1:0]           rd_burst;
reg [ 3:0]           rd_id;
reg [DATA_WIDTH-1:0] rd_data_q;

wire [IDX_W-1:0] rd_idx_cur  = rd_addr[ADDR_LSB +: IDX_W];
wire [31:0]      rd_addr_nxt = next_addr(rd_addr, rd_burst, rd_len);
wire [IDX_W-1:0] rd_idx_ar   = araddr_i[ADDR_LSB +: IDX_W];

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin
        rstate <= R_IDLE; rd_cnt <= 8'd0;
    end else case (rstate)
        R_IDLE: if (arvalid_i) begin
            rd_addr   <= next_addr(araddr_i, arburst_i, arlen_i);
            rd_len    <= arlen_i;  rd_burst <= arburst_i;
            rd_id     <= arid_i;   rd_cnt   <= 8'd0;
            rstate    <= R_DATA;
        end
        R_DATA: if (rready_i) begin
            if (rd_cnt == rd_len)
                rstate <= R_IDLE;
            else begin
                rd_addr   <= rd_addr_nxt;
                rd_cnt    <= rd_cnt + 8'd1;
            end
        end
        default: rstate <= R_IDLE;
    endcase
end

// BRAM 读口独立成"同步读+使能+无复位"标准模板(读寄存器若挂异步复位,
// Vivado 无法推 BRAM,整块内存会掉进 LUT 分布式 RAM 撑爆器件)
wire             rd_fetch_en  = (rstate == R_IDLE && arvalid_i) ||
                                (rstate == R_DATA && rready_i && rd_cnt != rd_len);
wire [IDX_W-1:0] rd_fetch_idx = (rstate == R_IDLE) ? rd_idx_ar : rd_idx_cur;
always @(posedge clk_i)
    if (rd_fetch_en) rd_data_q <= mem[rd_fetch_idx];

assign arready_o = (rstate == R_IDLE);
assign rvalid_o  = (rstate == R_DATA);
assign rdata_o   = rd_data_q;
assign rlast_o   = (rd_cnt == rd_len);
assign rid_o     = rd_id;
assign rresp_o   = 2'b00;

//------------- 写通道 -------------
localparam W_IDLE = 2'd0, W_DATA = 2'd1, W_RESP = 2'd2;
reg [ 1:0] wstate;
reg [31:0] wr_addr;
reg [ 7:0] wr_len;
reg [ 1:0] wr_burst;
reg [ 3:0] wr_id;

wire [IDX_W-1:0] wr_idx = wr_addr[ADDR_LSB +: IDX_W];
integer bi;

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) wstate <= W_IDLE;
    else case (wstate)
        W_IDLE: if (awvalid_i) begin
            wr_addr <= awaddr_i; wr_len <= awlen_i;
            wr_burst <= awburst_i; wr_id <= awid_i;
            wstate  <= W_DATA;
        end
        W_DATA: if (wvalid_i) begin
            wr_addr <= next_addr(wr_addr, wr_burst, wr_len);
            if (wlast_i) wstate <= W_RESP;
        end
        W_RESP: if (bready_i) wstate <= W_IDLE;
        default: wstate <= W_IDLE;
    endcase
end

// BRAM 逐字节写(byte-enable 推断)
always @(posedge clk_i) begin
    if (wstate == W_DATA && wvalid_i)
        for (bi = 0; bi < BEAT_BYTES; bi = bi + 1)
            if (wstrb_i[bi])
                mem[wr_idx][bi*8 +: 8] <= wdata_i[bi*8 +: 8];
end

assign awready_o = (wstate == W_IDLE);
assign wready_o  = (wstate == W_DATA);
assign bvalid_o  = (wstate == W_RESP);
assign bid_o     = wr_id;
assign bresp_o   = 2'b00;

endmodule
