`include "ELEM_defines.vh"
//=================================================================
// filter_ctrl_top.v —— Filter 子功能的顶层:FP16 的 1D 卷积 + 输出平方的分组累加 + 按门限挑出滑窗
//   (docs/Filter算子-操作与配置.md 把最后一步叫峰值检测,下面沿用这个叫法)。
//
//   谁例化它:filter_shell(实例名 u_ctrl_top)。
//   它例化:  filter_s0_top   u_s0_top             阶段 0:权重 DDR → 片上权重缓冲 u_wt_buf
//            filter_s1_top   u_s1_top             阶段 1:读一片输入 → 1D 卷积 → 写回一片输出
//            filter_s2_acc25 u_s2_acc25  平方累加:吃 S1 每个输出的平方,每 25 个求和成一组,写 u_acc25_buf
//                                             (名字带 S2,实际由 S0 的 start 启动、在各次 S1 期间工作)
//            common_misc_center_buf      u_acc25_buf        平方累加缓冲,20 位 × CONV1D_MAX_OUT_NUM;
//                                             定义 T22NM 时换成 SRAM 宏 tpsram_512x20m4b(实例 acc25_buf_mem)
//            filter_s2_top   u_s2_top             阶段 2:读 u_acc25_buf → 峰值检测 → 把命中的索引写回 DDR
//
//   用法:三个阶段是 filter_csr 的三个子功能(CTRL.subfunc = 0 / 1 / 2),软件依次发:
//         S0 一次(装权重,同时启动平方累加)→ S1 若干次(每次一片)→ S2 一次。
//         每个阶段完成都会让 Filter_wdma_done 出一拍,软件靠 CSR 的 done 位知道该阶段结束。
//   三个阶段共用 Filter 的 MCIF 口,按 {stage2_working, stage1_working, stage0_working} 独热选通:
//         S0 只读;S1 读 + 写;S2 只写。不是独热(都不在跑,或同时有两个在跑)时对 MCIF 的输出全 0。
//
//   接口:
//     Filter_S0/S1/S2_start   各 1 拍脉冲。
//     Filter_working          任一 start 置位、任一阶段 done 清零;common_mcif_share 用它把 MCIF 切给 Filter。
//     Filter_wdma_done        = stage0_done | stage1_done | stage2_done。
//     taps_base … valid_start   filter_csr 的字段(含义见 docs/csr/filter_csr.md;CSR v2,)。
//     Filter2mcif_* / mcif2Filter_*  MCIF 读命令 / 读响应 / 写口,握手规则与包格式见 common_mcif_share.v 头注。
//
//   几个字段的细节:
//     slice_pos     这一片的位置:1 = 首片、2 = 末片,0 / 3 = 中间片
//     valid_start   首片第一拍里有效样本的起点
//     pad_left      首片左边的补零数(与 valid_start 相加后使用,见 filter_s1_buf.v)
//     抽头一共读几拍 = tap_groups × 每组拍数,filter_s0_top 自己算(不另设寄存器,免得软件写的值与乘积不一致)
//     tap 数 = CONV1D_Tin × wt_group_num(filter_s1_top 的 wt_num 口接 0,两个 fsm 都不读);步长固定为 1。
//
//   目录:
//     1. Filter_working、寄存器别名
//     2. 三个阶段的 MCIF 线与选通
//     3. u_s0_top(权重装载)
//     4. u_s1_top(一片卷积)
//     5. 平方累加 filter_s2_acc25 与 u_acc25_buf(T22NM 时为 SRAM 宏)
//     6. u_s2_top(峰值检测)
//=================================================================

module filter_ctrl_top
#(
    parameter TOUT      = 16,                     // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT = $clog2(TOUT),              // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW    = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    // Filter weight-BRAM depth knob (threaded from elem_group / filter_shell).
    // Defaults == global macros (zero regression).
    parameter ELEM_FILTER_WT_DEPTH     = `CONV1D_WT_DEPTH,          // u_wt_buf 深度(字数,一字 = 一个权重组)
    parameter ELEM_FILTER_WT_LOG2DEPTH = `log2_CONV1D_WT_DEPTH,     // u_wt_buf 地址位宽
    parameter CONV1D_BRAM_WT_WIDTH     = `CONV1D_BRAM_WT_WIDTH,     // u_wt_buf 字宽 = 21 个 FP16 = 336 位
    parameter CONV1D_MAX_OUT_NUM       = `CONV1D_MAX_OUT_NUM,       // u_acc25_buf 深度(512)
    parameter MAX_DAT_DW               = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW                = `MAX_FP_DW,                // Filter 内部 FP20 的位宽(20)
    parameter Tb                       = `Tb,                       // 恒 1(宏 `Tb),只出现在位宽式子里
    parameter log2_AXI_BURST_LEN       = `log2_AXI_BURST_LEN,       // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_CONV1D_MAX_OUT_NUM  = `log2_CONV1D_MAX_OUT_NUM,  // u_acc25_buf 地址位宽(9)
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM    // 8;px / wt_tout_slice_num / wt_group_num 的位宽
)
(
    input                                           clk,                         // 时钟
    input                                           rst_n,                       // 复位,低有效

    input                                           Filter_S0_start,             // 1 拍脉冲(子功能 s0):装权重,同时启动平方累加
    input                                           Filter_S1_start,             // 1 拍脉冲(子功能 s1):算一片卷积
    input                                           Filter_S2_start,             // 1 拍脉冲(子功能 s2):峰值检测
    output reg                                      Filter_working,              // 任一 start 置 1、Filter_wdma_done 清 0;common_mcif_share 用它分 MCIF
    output                                          Filter_wdma_done,            // = stage0_done | stage1_done | stage2_done,每个阶段完成出一拍


    input      [31:0]                               taps_base,                   // addr:抽头的字节基址(S0)
    input      [31:0]                               in_base,                     // addr:本片输入的字节基址(S1)
    input      [31:0]                               out_base,                    // addr:本片输出的字节基址(S1)
    input      [31:0]                               hits_base,                   // addr:S2 写命中位置的字节基址
    input      [31:0]                               in_len,                      // shape:本片输入样本数(S1)
    input      [31:0]                               out_len,                     // shape:本片输出样本数(S1)
    input      [7:0]                                pad_left,                    // shape:首片左边的补零数(S1)
    input      [7:0]                                tap_groups,                  // shape:抽头组数,每组 21 个(S0、S1)
    input      [19:0]                               threshold,                   // mode.threshold:S2 的门限系数(FP20)
    input      [1:0]                                slice_pos,                   // mode.slice:0 中间片 / 1 首片 / 2 末片(3 按中间片)
    input      [4:0]                                valid_start,                 // mode.slice:首片第一拍里从第几路起是有效样本

    // rd CMD to MCIF
    output reg                                      Filter2mcif_rd_req_vld,      // 按 {stage2, stage1, stage0}_working 独热选 S0 或 S1;否则为 0
    input                                           Filter2mcif_rd_req_rdy,      // MCIF 读请求:就绪
    output reg [log2_AXI_BURST_LEN+32+32-1:0]       Filter2mcif_rd_req_pkt,      // {拍数-1, 基址[31:0], 偏移[31:0]},ARADDR = 基址 + 偏移(字节)

    // rd response from MCIF
    input                                           mcif2Filter_rd_resp_vld,     // MCIF 读响应(数据):有效
    output reg                                      mcif2Filter_rd_resp_rdy,     // 独热选通,同 rd_req_vld
    input      [AXI_DW-1:0]                         mcif2Filter_rd_resp_pkt,     // 读回的一拍 = TOUT 个 FP16,S0、S1 都接
    output reg                                      Filter2mcif_rd_fifo_pop,     // 读响应握手那拍为 1,MCIF 据此归还 1 个读 credit;独热选通

    // write path to MCIF
    output reg                                      Filter2mcif_wr_req_vld,      // 独热选 S1 或 S2 的写口;否则为 0
    input                                           Filter2mcif_wr_req_rdy,      // MCIF 写请求(命令 / 数据):就绪
    output reg [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] Filter2mcif_wr_req_pkt,      // 最高位 1 = 命令 {1, 0…, 基址, nonposted, 拍数-1, 偏移},0 = 数据 {0…, 一拍数据}
    input                                           Filter2mcif_wr_rsp_complete  // nonposted 突发最后一拍 W 握手的单拍脉冲(不是 B 响应);按 working 门控后给 S1 / S2
);

//=== 1. Filter_working、寄存器别名 =============================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Filter_working <= 1'b0;
    else
        if (Filter_S0_start | Filter_S1_start | Filter_S2_start)
            Filter_working <= 1'b1;
        else
            if (Filter_wdma_done)
                Filter_working <= 1'b0;

wire [32-1:0]                     wt_in_base_addr = taps_base;
wire [32-1:0]                     feature_in_base_addr = in_base;
wire [20-1:0]                     FP20_factor = threshold;
wire [32-1:0]                     slice_Dat_In_Num = in_len;
wire [32-1:0]                     feature_out_base_addr = out_base;
wire [log2_CONV1D_MAX_WT_NUM-1:0] Px = pad_left;
wire [32-1:0]                     index_out_base_addr = hits_base;
wire [7:0]                        wt_group_num = tap_groups;
wire [32-1:0]                     slice_Dat_Out_Num = out_len;
wire [LOG2_TOUT-1:0]              input_vld_start_index = valid_start[LOG2_TOUT-1:0];

wire [32-1:0] slice_Dat_In_Num_div_Tout = (slice_Dat_In_Num + TOUT - 1) >> LOG2_TOUT;
wire [32-1:0] slice_Dat_Out_Num_div_Tout = (slice_Dat_Out_Num + TOUT - 1) >> LOG2_TOUT;
//=== 2. 三个阶段的 MCIF 线与选通 ===============================================
// S2 没有读口,所以读侧只有 stage0 / stage1 两组线。
wire stage0_start = Filter_S0_start;
wire stage0_done;
wire stage0_working;

wire stage1_start = Filter_S1_start;
wire stage1_working;
wire stage1_done;
wire stage2_start = Filter_S2_start;
wire stage2_working;
wire stage2_done;

assign Filter_wdma_done = stage0_done | stage1_done | stage2_done;

// rd CMD to MCIF
wire                                stage0_Filter2mcif_rd_req_vld, stage1_Filter2mcif_rd_req_vld;
wire                                stage0_Filter2mcif_rd_req_rdy, stage1_Filter2mcif_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] stage0_Filter2mcif_rd_req_pkt, stage1_Filter2mcif_rd_req_pkt;
// rd response from MCIF
wire              stage0_mcif2Filter_rd_resp_vld, stage1_mcif2Filter_rd_resp_vld;
wire              stage0_mcif2Filter_rd_resp_rdy, stage1_mcif2Filter_rd_resp_rdy;
wire [AXI_DW-1:0] stage0_mcif2Filter_rd_resp_pkt, stage1_mcif2Filter_rd_resp_pkt;
wire              stage0_Filter2mcif_rd_fifo_pop, stage1_Filter2mcif_rd_fifo_pop;

wire                                      stage1_wr_req_vld;
wire                                      stage1_wr_req_rdy;
wire [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] stage1_wr_req_pkt;
wire                                      stage1_wr_rsp_complete;

wire                                      stage2_wr_req_vld;
wire                                      stage2_wr_req_rdy;
wire [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] stage2_wr_req_pkt;
wire                                      stage2_wr_rsp_complete;

assign stage0_Filter2mcif_rd_req_rdy = stage0_working & Filter2mcif_rd_req_rdy;
assign stage1_Filter2mcif_rd_req_rdy = stage1_working & Filter2mcif_rd_req_rdy;

assign stage0_mcif2Filter_rd_resp_vld = stage0_working & mcif2Filter_rd_resp_vld;
assign stage1_mcif2Filter_rd_resp_vld = stage1_working & mcif2Filter_rd_resp_vld;

assign stage0_mcif2Filter_rd_resp_pkt = mcif2Filter_rd_resp_pkt;
assign stage1_mcif2Filter_rd_resp_pkt = mcif2Filter_rd_resp_pkt;

assign stage1_wr_req_rdy = stage1_working  & Filter2mcif_wr_req_rdy;
assign stage1_wr_rsp_complete = stage1_working  & Filter2mcif_wr_rsp_complete;
assign stage2_wr_req_rdy = stage2_working  & Filter2mcif_wr_req_rdy;
assign stage2_wr_rsp_complete = stage2_working  & Filter2mcif_wr_rsp_complete;

always @(*)
    case ({stage2_working, stage1_working, stage0_working})
    3'b001: begin
                Filter2mcif_rd_req_vld  = stage0_Filter2mcif_rd_req_vld ;
                Filter2mcif_rd_req_pkt  = stage0_Filter2mcif_rd_req_pkt ;
                mcif2Filter_rd_resp_rdy = stage0_mcif2Filter_rd_resp_rdy;
                Filter2mcif_rd_fifo_pop = stage0_Filter2mcif_rd_fifo_pop;
                Filter2mcif_wr_req_vld  = 0                             ;
                Filter2mcif_wr_req_pkt  = 0                             ;
            end
    3'b010: begin
                Filter2mcif_rd_req_vld  = stage1_Filter2mcif_rd_req_vld ;
                Filter2mcif_rd_req_pkt  = stage1_Filter2mcif_rd_req_pkt ;
                mcif2Filter_rd_resp_rdy = stage1_mcif2Filter_rd_resp_rdy;
                Filter2mcif_rd_fifo_pop = stage1_Filter2mcif_rd_fifo_pop;
                Filter2mcif_wr_req_vld  = stage1_wr_req_vld             ;
                Filter2mcif_wr_req_pkt  = stage1_wr_req_pkt             ;
            end
    3'b100: begin
                Filter2mcif_rd_req_vld  = 0                             ;
                Filter2mcif_rd_req_pkt  = 0                             ;
                mcif2Filter_rd_resp_rdy = 0                             ;
                Filter2mcif_rd_fifo_pop = 0                             ;
                Filter2mcif_wr_req_vld  = stage2_wr_req_vld             ;
                Filter2mcif_wr_req_pkt  = stage2_wr_req_pkt             ;
            end
    default: begin
                Filter2mcif_rd_req_vld  = 0                             ;
                Filter2mcif_rd_req_pkt  = 0                             ;
                mcif2Filter_rd_resp_rdy = 0                             ;
                Filter2mcif_rd_fifo_pop = 0                             ;
                Filter2mcif_wr_req_vld  = 0                             ;
                Filter2mcif_wr_req_pkt  = 0                             ;
            end
    endcase

//=== 3. u_s0_top(权重装载)========================================================
// rd_wt_* 是权重缓冲的读口:S1 给地址(第几组),S0 里的 u_wt_buf 下一拍给出整组权重和 wt_out_vld。
wire                                rd_wt_en;
wire [ELEM_FILTER_WT_LOG2DEPTH-1:0] rd_wt_addr;
wire [CONV1D_BRAM_WT_WIDTH-1:0]     rd_wt_out;
wire                                wt_out_vld;

filter_s0_top #(
    .TOUT                 (TOUT),
    .ELEM_FILTER_WT_DEPTH (ELEM_FILTER_WT_DEPTH),
    .ELEM_FILTER_WT_LOG2DEPTH(ELEM_FILTER_WT_LOG2DEPTH), .CONV1D_BRAM_WT_WIDTH(CONV1D_BRAM_WT_WIDTH), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN), .log2_CONV1D_MAX_WT_NUM(log2_CONV1D_MAX_WT_NUM)) u_s0_top
(
    .clk               (clk),
    .rst_n             (rst_n),

    .start             (stage0_start),
    .working           (stage0_working),
    .done              (stage0_done),

    .wt_in_base_addr   (wt_in_base_addr),
    .wt_group_num      (wt_group_num),

    // rd CMD to MCIF
    .rd_req_vld        (stage0_Filter2mcif_rd_req_vld),
    .rd_req_pkt        (stage0_Filter2mcif_rd_req_pkt),
    .rd_req_rdy        (stage0_Filter2mcif_rd_req_rdy),
    .rd_resp_vld       (stage0_mcif2Filter_rd_resp_vld),
    .rd_resp_rdy       (stage0_mcif2Filter_rd_resp_rdy),
    .rd_resp_pkt       (stage0_mcif2Filter_rd_resp_pkt),
    .rd_fifo_pop       (stage0_Filter2mcif_rd_fifo_pop),

    .rd_wt_en          (rd_wt_en),
    .rd_wt_addr        (rd_wt_addr),
    .rd_wt_out         (rd_wt_out),
    .wt_out_vld        (wt_out_vld)
);

//=== 4. u_s1_top(一片卷积)========================================================
// square_dat_out / square_out_vld:S1 每算出一个输出点,给出它的 FP20 平方,送平方累加。
// ⚠ .wt_num(Kx)这个连接在 S1 里没有读者(见文件头)。
wire [MAX_FP_DW-1:0] square_dat_out;
wire                 square_out_vld;

filter_s1_top #(
    .TOUT (TOUT),
    .ELEM_FILTER_WT_LOG2DEPTH(ELEM_FILTER_WT_LOG2DEPTH), .CONV1D_BRAM_WT_WIDTH(CONV1D_BRAM_WT_WIDTH), .MAX_DAT_DW(MAX_DAT_DW), .MAX_FP_DW(MAX_FP_DW), .Tb(Tb), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN), .log2_CONV1D_MAX_WT_NUM(log2_CONV1D_MAX_WT_NUM)) u_s1_top
(
    .clk                   (clk),
    .rst_n                 (rst_n),

    .start                 (stage1_start),
    .working               (stage1_working),
    .done                  (stage1_done),

    .slice_pos             (slice_pos),
    .input_vld_start_index (input_vld_start_index),

    .dat_in_base_addr      (feature_in_base_addr),
    .Dat_In_Num            (slice_Dat_In_Num),
    .Dat_In_Num_div_Tout   (slice_Dat_In_Num_div_Tout),
    .dat_out_base_addr     (feature_out_base_addr),
    .Dat_Out_Num           (slice_Dat_Out_Num),
    .Dat_Out_Num_div_Tout  (slice_Dat_Out_Num_div_Tout),
    .wt_num                ({log2_CONV1D_MAX_WT_NUM{1'b0}}),  // S1 的两个 fsm 都不读它(B4 删掉了 CSR 里的 Kx)
    .Px                    (Px),
    .wt_group_num          (wt_group_num),

    // rd CMD to MCIF
    .rd_req_vld            (stage1_Filter2mcif_rd_req_vld),
    .rd_req_pkt            (stage1_Filter2mcif_rd_req_pkt),
    .rd_req_rdy            (stage1_Filter2mcif_rd_req_rdy),
    .rd_resp_vld           (stage1_mcif2Filter_rd_resp_vld),
    .rd_resp_rdy           (stage1_mcif2Filter_rd_resp_rdy),
    .rd_resp_pkt           (stage1_mcif2Filter_rd_resp_pkt),
    .rd_fifo_pop           (stage1_Filter2mcif_rd_fifo_pop),

    .rd_wt_en              (rd_wt_en),
    .rd_wt_addr            (rd_wt_addr),
    .rd_wt_in              (rd_wt_out),
    .wt_in_vld             (wt_out_vld),

    .square_dat_out        (square_dat_out),
    .square_out_vld        (square_out_vld),

    .wr_req_vld            (stage1_wr_req_vld),
    .wr_req_rdy            (stage1_wr_req_rdy),
    .wr_req_pkt            (stage1_wr_req_pkt),
    .wr_rsp_complete       (stage1_wr_rsp_complete)
);


//=== 5. 平方累加 filter_s2_acc25 与 u_acc25_buf(T22NM 时为 SRAM 宏)=============
// 平方累加由 S0 的 start 启动;写口归它,读口归 u_s2_top。读数据在 rd_en 的下一拍有效(acc25_dat_out_vld)。
wire acc25_start = Filter_S0_start;
// acc25_working / acc25_done:接 filter_s2_acc25 的两个输出口,没有读者。留着是因为删掉会让综合映射结果变化(行为不变,但拿不到「网表相同」的证明)。
wire                               acc25_working;
wire                               acc25_done;
wire [log2_CONV1D_MAX_OUT_NUM-1:0] acc25_out_addr;
wire [MAX_FP_DW-1:0]               acc25_out_dat;
wire                               acc25_out_vld;
filter_s2_acc25 #(
    .MAX_FP_DW               (MAX_FP_DW),
    .log2_CONV1D_MAX_OUT_NUM (log2_CONV1D_MAX_OUT_NUM),
    .log2_CONV1D_MAX_WT_NUM  (log2_CONV1D_MAX_WT_NUM)
) u_s2_acc25 (
    .clk            (clk),
    .rst_n          (rst_n),

    .start          (acc25_start),
    .working        (acc25_working),
    .done           (acc25_done),

    .square_in_dat  (square_dat_out),
    .square_in_vld  (square_out_vld),

    .acc25_out_addr (acc25_out_addr),
    .acc25_out_dat  (acc25_out_dat),
    .acc25_out_vld  (acc25_out_vld)
);

wire [log2_CONV1D_MAX_OUT_NUM-1:0] acc25_wr_dat_addr = acc25_out_addr;
wire [MAX_FP_DW-1:0]               acc25_wr_dat_dat = acc25_out_dat;
wire                               acc25_wr_dat_en = acc25_out_vld;

wire [log2_CONV1D_MAX_OUT_NUM-1:0] acc25_rd_dat_addr;
wire                               acc25_rd_dat_en;
wire [MAX_FP_DW-1:0]               acc25_rd_dat_out;
wire                               acc25_dat_out_vld;  // 两 generate 分支都以连续驱动收口(V2001)

`ifndef T22NM

// 20(W)*512(D)=1.*KB
common_misc_center_buf #
(
   .DATA_WIDTH (MAX_FP_DW),
   .DEPTH      (CONV1D_MAX_OUT_NUM),
   .log2_DEPTH (log2_CONV1D_MAX_OUT_NUM)
)u_acc25_buf
(
    .clk        (clk),
    .rst_n      (rst_n),
    // Wr Port
    .wr_en      (acc25_wr_dat_en),
    .wr_addr    (acc25_wr_dat_addr),
    .wr_dat     (acc25_wr_dat_dat),
    // Rd Port
    .rd_en      (acc25_rd_dat_en),
    .rd_addr    (acc25_rd_dat_addr),
    .rd_dat_vld (acc25_dat_out_vld),
    .rd_dat     (acc25_rd_dat_out)
);

`else
// T22NM SRAM macro version
// 20(W) × 512(D)
// ⚠ 地址写死成 [8:0](= 512 深),不跟 log2_CONV1D_MAX_OUT_NUM 走;tpsram_512x20m4b 的模型不在本仓库里,
//   这个分支没有被 lint / 仿真覆盖。
reg acc25_dat_out_vld_q;
always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        acc25_dat_out_vld_q <= 1'b0;
    else
        acc25_dat_out_vld_q <= acc25_rd_dat_en;
end
assign acc25_dat_out_vld = acc25_dat_out_vld_q;

tpsram_512x20m4b acc25_buf_mem (
    .QB       (acc25_rd_dat_out),

    // Port A: write
    .ADRA     (acc25_wr_dat_addr[8:0]),
    .DA       (acc25_wr_dat_dat),
    .WEA      (acc25_wr_dat_en),
    .MEA      (acc25_wr_dat_en),

    .CLK      (clk),

    .RME      (1'b0),
    .RM       (4'b0011),
    .WA       (2'b10),
    .WPULSE   (3'b000),
    .TEST_RNM (1'b0),

    // Low-power control, tie to 0 if unused
    .LS       (1'b0),

    .BC0      (1'b0),
    .BC1      (1'b1),
    .BC2      (1'b0),

    // Port B: read
    .ADRB     (acc25_rd_dat_addr[8:0]),
    .MEB      (acc25_rd_dat_en),

    .TEST1    (1'b0),
    .TESTRWM  (1'b0)
);

`endif

//=== 6. u_s2_top(峰值检测)========================================================
filter_s2_top #(
    .TOUT                    (TOUT),
    .CONV1D_MAX_OUT_NUM      (CONV1D_MAX_OUT_NUM),
    .MAX_DAT_DW              (MAX_DAT_DW),
    .MAX_FP_DW               (MAX_FP_DW),
    .Tb                      (Tb),
    .log2_AXI_BURST_LEN      (log2_AXI_BURST_LEN),
    .log2_CONV1D_MAX_OUT_NUM (log2_CONV1D_MAX_OUT_NUM)
) u_s2_top
(
    .clk              (clk),
    .rst_n            (rst_n),

    .start            (stage2_start),
    .working          (stage2_working),
    .done             (stage2_done),

    .FP20_factor      (FP20_factor),
    .out_base_addr    (index_out_base_addr),
    .acc25_rd_en      (acc25_rd_dat_en),
    .acc25_rd_addr    (acc25_rd_dat_addr),
    .acc25_dat_in_vld (acc25_dat_out_vld),
    .acc25_dat_in     (acc25_rd_dat_out),

    .wr_req_vld       (stage2_wr_req_vld),
    .wr_req_rdy       (stage2_wr_req_rdy),
    .wr_req_pkt       (stage2_wr_req_pkt),
    .wr_rsp_complete  (stage2_wr_rsp_complete)
);

endmodule
