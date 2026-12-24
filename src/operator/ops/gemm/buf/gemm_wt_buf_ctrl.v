`include "MATRIX_defines.vh"

//=================================================================
// gemm_wt_buf_ctrl —— 权重读口:FSM 给的行地址打两拍后去读 WT BUF,读出一行交给阵列。
//   上级:gemm_buf。无下级(存储体在 gemm_buf 里)。
//   主要参数:TOUT(一行 = TOUT 个 FP16)、S_WT_BUF_LOG2BITS(WT BUF 容量,决定行地址位宽)。
//   对应 conv 的 ops/conv/buf/conv_buf_wt_ctrl.v;conv 那边有 `ifdef MULTI_WT_BUF 的多 BRAM 分支,这里只有单 BRAM 的写法:
//     s_WT_BRAM_NUM = 1 时 rd_wt_buf_index 恒 0,按 BRAM 选通的那套逻辑(mem_rd_sel_d)恒选第 0 块。
//
//   延迟:读握手(rd_wt_vld & rd_wt_rdy)→ BUF2MAC_wt_vld / BUF2MAC_wt 共 4 拍:
//     地址与使能各两级寄存 → 存储体同步读 1 拍 → 输出寄存。没有反压。
//   与 gemm_dat_buf_ctrl 的 4 拍相同,gemm_fsm_dat / gemm_fsm_wt 据此把旁带信号延 s_TOTAL_BUF_RD_LATENCY(= 4)拍。
//=================================================================
module gemm_wt_buf_ctrl
#(
    parameter TOUT                 = 16,                                         // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_WT_BUF_LOG2BITS    = 16,                                            // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter S_TIN                = TOUT,                                          // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_WT_BRAM_WIDTH      = (`s_MAX_WT_DW * TOUT),                         // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH      = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH = $clog2(S_WT_BRAM_DEPTH),                       // WT BUF 行地址位宽
    parameter S_LOG2_WT_BUF_DEPTH  = (S_LOG2_WT_BRAM_DEPTH + `s_log2_WT_BRAM_NUM),  // WT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter s_MAX_WT_DW          = `s_MAX_WT_DW,                                  // 一个权重元素的位宽(FP16 = 16)
    parameter s_WT_BRAM_NUM        = `s_WT_BRAM_NUM,                                // WT BUF 块数,宏 s_WT_BRAM_NUM(1)
    parameter s_log2_WT_BRAM_NUM   = `s_log2_WT_BRAM_NUM                            // WT BUF 块号位宽(块数 1 时为 0)
)
(
    input                                            clk,             // 时钟
    input                                            rst_n,           // 复位,低有效

    // rd_wt_addr from FSM
    input                                            rd_wt_vld,       // 权重读请求握手,与 rdy 同为 1 才读
    input                                            rd_wt_rdy,       // 权重读请求握手,与 vld 同为 1 才读
    input      [S_LOG2_WT_BUF_DEPTH-1:0]             rd_wt_addr,      // WT BUF 读行号:逐行 +1,换 stripe 回到本输出通道组的起点

    // wt signal to/from logic memorys
    output reg [s_WT_BRAM_NUM-1:0]                   mem_rd_en,       // WT BUF 读使能,握手后第 2 拍(块数恒 1,只有 1 位)
    output     [S_LOG2_WT_BUF_DEPTH-1:0]             mem_rd_addr,     // WT BUF 读行号(含 bank 位,在 gemm_buf 里拆)
    input      [s_WT_BRAM_NUM-1:0]                   mem_rd_dat_vld,  // 存储体读出有效,读使能后一拍;model_sw = 1 时恒 0
    input      [s_WT_BRAM_NUM*S_TIN*s_MAX_WT_DW-1:0] mem_rd_dat,      // 读出的一行:TOUT 个 FP16(定义 WT_ECC_FP16 时是纠错后的)

    // wt to MAC
    output reg                                       BUF2MAC_wt_vld,  // 读请求握手后第 4 拍为 1
    output reg [S_TIN*s_MAX_WT_DW-1:0]               BUF2MAC_wt       // WT BUF 的一行:TOUT 个 FP16
);

//////////////////// read wt  ///////////////////////
wire [s_log2_WT_BRAM_NUM-1:0]   rd_wt_buf_index = 0;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] rd_wt_addr_in_bram = rd_wt_addr[S_LOG2_WT_BUF_DEPTH-1:s_log2_WT_BRAM_NUM];

reg [s_WT_BRAM_NUM-1:0] mem_rd_sel_d[1:0];
genvar i;
generate
    for (i = 0; i < s_WT_BRAM_NUM; i = i + 1)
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
        fsm2buf_wt_rd_en_d[0] <= rd_wt_vld & rd_wt_rdy;
        fsm2buf_wt_rd_en_d[1] <= fsm2buf_wt_rd_en_d[0];
    end


reg [S_LOG2_WT_BUF_DEPTH-1:0] fsm2buf_wt_rd_addr_d[1:0];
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
    for (i = 0; i < s_WT_BRAM_NUM; i = i + 1)
    begin:read_buf_en
        always @(*)
            mem_rd_en[i] = fsm2buf_wt_rd_en_d[1] & mem_rd_sel_d[1][i];
    end
endgenerate


assign mem_rd_addr = fsm2buf_wt_rd_addr_d[1];


reg [S_TIN*s_MAX_WT_DW-1:0] mem_rd_dat_merged;
integer b;
always @(*)
begin
    mem_rd_dat_merged = 0;
    for (b = 0; b < s_WT_BRAM_NUM; b = b + 1)
    begin
        mem_rd_dat_merged = mem_rd_dat_merged | ((mem_rd_dat_vld[b]) ? mem_rd_dat[S_TIN*s_MAX_WT_DW*b+:S_TIN*s_MAX_WT_DW] : 0);
    end
end

reg [S_TIN*s_MAX_WT_DW-1:0] tp_BUF2MAC_wt;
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
