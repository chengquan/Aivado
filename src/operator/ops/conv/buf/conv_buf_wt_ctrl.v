`include "CONV_defines.vh"
//=================================================================
// conv_buf_wt_ctrl —— 权重读地址拆成(块号, 块内地址),并把各块读回的数据合并、寄存后交给 MAC。
//   被 conv_buf 例化(MULTI_WT_BUF 的两个分支各一处);SRAM 本体在上层。
//
//   rd_wt_addr 的低 LOG2_WT_BRAM_NUM 位选块,其余是块内地址;只有被选中的那一块给 mem_rd_en。
//   各块读回的数据按各自的 mem_rd_dat_vld 相或合并(同一拍只有一块有效)。
//   时序:读请求握手(rd_wt_addr_vld & rdy)之后第 4 拍 BUF2MAC_wt_vld=1
//     (读使能和地址各寄存 2 拍 + 上层 SRAM 读 1 拍 + 输出寄存 1 拍)。之后没有反压。
//   BUF2MAC_wt = 一行权重 = 某个输出通道在某个 tap 上的 TIN 个权重。
//
//   ⚠ 输入 wt_tout_cnt_first 没有人读。
//=================================================================
module conv_buf_wt_ctrl #
(
    parameter TOUT             = 8,                                                          // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter TIN              = 16,                                                         // 输入通道并行度(conv_top 传)
    parameter WT_DW            = 8,                                                          // 权重位宽:INT8 档 8,FP 档 4
    parameter AXI_DW           = 8 * TOUT,                                                   // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter WT_BRAM_NUM      = ((AXI_DW / WT_DW / TIN) > 0 ? (AXI_DW / WT_DW / TIN) : 1),  // ≥1保护(窄AXI靠wt2buf factor攒笔补足)
    parameter LOG2_WT_BRAM_NUM = $clog2(WT_BRAM_NUM),                                        // 权重 SRAM 块号位宽
    // WT total bit budget (log2) — the settable knob; default == global macro.
    parameter WT_BUF_LOG2BITS           = 20,                                                    // 权重 SRAM 总位数的 log2(容量旋钮,默认 20)
    parameter SINGLE_WT_BRAM_DEPTH      = (1 << WT_BUF_LOG2BITS) / (WT_DW * TIN) / WT_BRAM_NUM,  // 每块权重 SRAM 的行数(一行 `I8_WT_BRAM_WIDTH 位)
    parameter LOG2_SINGLE_WT_BRAM_DEPTH = $clog2(SINGLE_WT_BRAM_DEPTH),                          // 每块权重 SRAM 的块内地址位宽
    parameter LOG2_WT_BUF_DEPTH         = LOG2_SINGLE_WT_BRAM_DEPTH + LOG2_WT_BRAM_NUM           // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
)
(
    input                                      clk,                // 时钟
    input                                      rst_n,              // 复位,低有效

    // rd_wt_addr from FSM
    input                                      rd_wt_addr_vld,     // 权重读请求握手,与 rdy 同为 1 才读
    input                                      rd_wt_addr_rdy,     // 权重读请求握手,与 vld 同为 1 才读
    input      [LOG2_WT_BUF_DEPTH-1:0]         rd_wt_addr,         // 权重读地址 = 权重 SRAM 行号(低 LOG2_WT_BRAM_NUM 位是块号)
    input                                      wt_tout_cnt_first,  // 读组内第 0 个输出通道那一行的握手拍(没有人读)

    // wt signal to/from logic memorys
    output reg [WT_BRAM_NUM-1:0]               mem_rd_en,          // 各块读使能,握手后第 2 拍,同一拍只有一位为 1
    output     [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] mem_rd_addr,        // 块内读地址,各块共用
    input      [WT_BRAM_NUM-1:0]               mem_rd_dat_vld,     // 各块读出有效,读使能后一拍
    input      [WT_BRAM_NUM*TIN*WT_DW-1:0]     mem_rd_dat,         // 各块读出拼在一起,第 i 块在第 i 段(每段 TIN·8 位)

    // wt to MAC
    output reg                                 BUF2MAC_wt_vld,     // 读请求握手后第 4 拍为 1
    output reg [TIN*WT_DW-1:0]                 BUF2MAC_wt          // 一行权重:某个输出通道在某个 tap 上的 TIN 个激活
);
//////////////////// read wt  ///////////////////////
// 块号 = rd_wt_addr 的低 LOG2_WT_BRAM_NUM 位。用掩码而不是位选:WT_BRAM_NUM = 1(INT8 档)时
//   LOG2_WT_BRAM_NUM = 0,位选会写成 rd_wt_addr[-1:0],Verilator 把它当成 [1:0],只给 4 块里的 1 块读使能。
localparam [LOG2_WT_BUF_DEPTH-1:0] WT_IDX_MASK = WT_BRAM_NUM - 1;  // 0 when single BRAM(V2001 赋值自动截断,勿用 SV 尺寸转换)
wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] rd_wt_buf_index = rd_wt_addr & WT_IDX_MASK;

wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] rd_wt_addr_in_bram = rd_wt_addr[LOG2_WT_BUF_DEPTH-1:LOG2_WT_BRAM_NUM];

reg [WT_BRAM_NUM-1:0] mem_rd_sel_d[1:0];
genvar i;
generate
    for (i = 0; i < WT_BRAM_NUM; i = i + 1)
    begin:read_buf_

        always @(posedge clk or negedge rst_n)
            if (~rst_n)
            begin
                mem_rd_sel_d[0][i] <= 0;
                mem_rd_sel_d[1][i] <= 0;
            end
            else
            begin
                mem_rd_sel_d[0][i] <= rd_wt_buf_index == i;
                mem_rd_sel_d[1][i] <= mem_rd_sel_d[0][i];
            end
    end
endgenerate

reg [1:0] fsm2buf_wt_rd_en_d;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        fsm2buf_wt_rd_en_d[0] <= 0;
        fsm2buf_wt_rd_en_d[1] <= 0;
    end
    else
    begin
        fsm2buf_wt_rd_en_d[0] <= rd_wt_addr_vld & rd_wt_addr_rdy;
        fsm2buf_wt_rd_en_d[1] <= fsm2buf_wt_rd_en_d[0];
    end


reg [LOG2_WT_BUF_DEPTH-1:0] fsm2buf_wt_rd_addr_d[1:0];
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        fsm2buf_wt_rd_addr_d[0] <= 0;
        fsm2buf_wt_rd_addr_d[1] <= 0;
    end
    else
    begin
        fsm2buf_wt_rd_addr_d[0] <= rd_wt_addr_in_bram;
        fsm2buf_wt_rd_addr_d[1] <= fsm2buf_wt_rd_addr_d[0];
    end

generate
    for (i = 0; i < WT_BRAM_NUM; i = i + 1)
    begin:read_buf_en
        always @(*)
            mem_rd_en[i] = fsm2buf_wt_rd_en_d[1] & mem_rd_sel_d[1][i];
    end
endgenerate


assign mem_rd_addr = fsm2buf_wt_rd_addr_d[1];


reg [TIN*WT_DW-1:0] mem_rd_dat_merged;
integer b;
always @(*)
begin
    mem_rd_dat_merged = 0;
    for (b = 0; b < WT_BRAM_NUM; b = b + 1)
    begin
        mem_rd_dat_merged = mem_rd_dat_merged | ((mem_rd_dat_vld[b]) ? mem_rd_dat[TIN*WT_DW*b+:TIN*WT_DW] : 0);
    end
end

reg [TIN*WT_DW-1:0] tp_BUF2MAC_wt;
always @(posedge clk)
    tp_BUF2MAC_wt <= mem_rd_dat_merged;

always @(posedge clk or negedge rst_n)
    if (!rst_n)
        BUF2MAC_wt_vld <= 0;
    else
        BUF2MAC_wt_vld <= |mem_rd_dat_vld;

always @(*)
    BUF2MAC_wt = tp_BUF2MAC_wt;

endmodule
