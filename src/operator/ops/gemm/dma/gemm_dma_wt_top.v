`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_dma_wt_top —— 权重读 DMA 的外壳:两个权重 loader(TRP / F2W)按模式二选一,权重读完后追加一拍 bias 的读并锁存。
//   上级:gemm_dma(实例 u_dma_wt_top)。
//   下级:gemm_dma_wt_trp u_trp(TRP 的读命令 + 写 WT BUF)、gemm_dma_wt_f2w u_f2w(F2W 的读命令 + INT4 解压 + 写 WT BUF)。
//   与 conv 的 ops/conv/dma/conv_dma_wt.v 只共用「命令 + 响应」的骨架,其余各不相同。
//
//   两个 loader 各自数命令、数响应、写 WT BUF、报进度和忙;本模块只做下面几件事:
//   · 读命令:两个 loader 的 rd_req_vld 相或(同一时刻只有当前模式的那个在发),命令包按 {aw_mode,abt_mode} 选。
//     当前 loader 的最后一条权重命令被收下(cmd_last)且 bias_en = 1 时进入 bias_phase,追加一条 {拍数-1 = 0, bias_base_addr, 偏移 0}。
//   · 读响应:rd_resp_vld 同时给两个 loader,各自按自己的 mode 收;rd_resp_rdy 是两边的 rdy 相或(INT4 时只看 F2W 的)。
//     当前 loader 写完最后一拍权重(done)且 bias_en = 1 时进入 bias_resp_phase,下一拍响应锁进 bias_reg,不进 loader。
//   · WT BUF 的写口(主口与第二写口)和进度上报按 {aw_mode,abt_mode} 选;两位同为 1 或同为 0 时全部为 0。
//   · dma_wt_busy = 任一 loader 忙 | bias_phase | bias_resp_phase。gemm_ctrl_top 等它为 0 才放行下一个 批 的 start、
//     head 推进和 op 完成,所以 批 的 start 到来时恰有一个模式位为 1,并且模式位在 dma_wt_busy = 1 期间不变。
//
//   bias 那一拍的到达时刻两头都要管住:
//   · 不能太早:bias 的读命令若紧跟最后一条权重命令发出,它的数据可能紧接在最后一拍权重后面回来,被还在收权重的 loader
//     当成权重收走,bias_resp_phase 就永远等不到它。所以 bias 命令压到 bias_resp_phase = 1 才交给 MCIF(bias_cmd_hold)。
//   · 不能太晚:计算若不等 bias,前面几拍输出会加上上一次留下的 bias_reg。所以带 bias 的 批 由 bias_pending
//     压住权重读(gemm_top),收下 bias 那一拍才开始算。
//   代价是开 bias 的 批 晚开始一个 bias 读的往返;不开 bias 的 批 不受影响。
//   覆盖:formal/cosim/run_mvm.sh 的 MVMSET=31 / 32(太晚)、33(太早);问题编号 S27,见 docs/Lean查出并解决的问题.md。
//   int4_en 与 bias_en 同开由 MVMSET=35 覆盖;交付固件里 INT4 的投影不开硬件 bias。
//
//   宏 TRP_OP_MUTEX(没有任何构建定义它):start 那拍清掉 bias_phase。另两个 TRP_* 宏在 gemm_dma_wt_trp 里。
//
//   文件结构:1. 两个 loader  2. 读命令:选通与 bias 命令  3. 读响应:bias 相位、bias 锁存与 rdy
//             4. 写口与进度按模式选、busy  5. 调试探针
//=================================================================
module gemm_dma_wt_top
#(
    parameter TOUT                 = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_WT_BUF_LOG2BITS    = 16,                        // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT            = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW               = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter S_TIN                = TOUT,                      // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_WT_BRAM_WIDTH      = (`s_MAX_WT_DW * TOUT),     // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH      = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH = $clog2(S_WT_BRAM_DEPTH),   // WT BUF 行地址位宽
    parameter Tb                   = `Tb,                       // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN   = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch       = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel    = `log2_Matrix_pixel,        // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
    parameter s_MAX_WT_DW          = `s_MAX_WT_DW,              // 一个权重元素的位宽(FP16 = 16)
    parameter GEMM_WT_PREFETCH     = 0,  // 下一个 head 预取的读命令条数(0 = 不预取;见 gemm_dma_wt_f2w)
    parameter GEMM_WT_RD_DW        = 0                        // 权重装载收数宽度(F2W loader 的读口 2,见 gemm_dma_wt_f2w)
)
(
    input                                     clk,                  // 时钟
    input                                     rst_n,                // 复位,低有效
    input                                     abt_mode,             // 1 = TRP 模式(= abt_working)
    input                                     aw_mode,             // 1 = F2W 模式(= aw_working)
    input                                     int4_en,              // 1 = F2W 的权重是 INT4,每 32 拍权重前有一拍 scale
    input                                     wt_rd2_ok,            // 1 = 本 op 的权重地址按宽拍对齐(宽装载可用)
    input                                     wt_pf_ok,             // 1 = 还有下一个 head、可以预取它的权重读(gemm_ctrl_top 给)
    input      [31:0]                         wt_pf_base,           // 下一个 head 的权重基址

    // from CSR
    input                                     start,                // 批 的启动脉冲,一拍
    input      [log2_Matrix_ch-1:0]           k_pad,                 // 输入通道数,已向上取整到 TOUT 的倍数(TRP 用)
    input      [log2_Matrix_pixel-1:0]        wt_rows,           // wt_rows:abt 下是 n(key token 数),aw 下是 k(输入通道数)
    input      [log2_Matrix_ch-LOG2_TOUT-1:0] k_groups,        // 输入通道组数 = ceil(k_pad / TOUT)(TRP 用)
    input      [log2_Matrix_ch-LOG2_TOUT-1:0] n_groups,       // 输出通道组数 = ceil(n_pad / TOUT)(F2W 用)
    input      [32-1:0]                       wt_base,         // 本 批 的权重基址(字节):初值 CSR wt_base,每个 批 加 wt_hstride
    input      [32-1:0]                       wt_gstride,       // CSR wt_gstride:权重相邻通道组的地址步长(字节)

    // per-channel bias
    input                                     bias_en,              // 1 = 权重读完后追加读 1 拍 bias
    input      [31:0]                         bias_base_addr,       // 本批 bias 那一拍的 DRAM 地址(字节):初值 CSR bias_base,每批加一拍

    // rd CMD to MCIF
    output                                    rd_req_vld,           // MCIF 读请求:有效(bias 命令被压住的那几拍为 0)
    input                                     rd_req_rdy,           // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,           // {len = 拍数-1, 基址[31:0], 偏移[31:0]};bias 那条是 {0, bias_base_addr, 0}

    // rd response from MCIF
    input                                     rd_resp_vld,          // MCIF 读响应(数据):有效
    output                                    rd_resp_rdy,          // 两个 loader 的 rdy 相或(INT4 时只看 F2W 的);bias 相位时 = bias_en
    input      [AXI_DW-1:0]                   rd_resp_pkt,          // 一拍读数据:权重拍,或末尾的 bias 拍(TOUT 个 FP16)
    output                                    rd_fifo_pop,          // 每收下一拍给一拍,归还 MCIF 的读 credit
    // 读口 2:GEMM_WT_RD_DW = 两行 时 F2W 的 FP16 权重走这里(一拍两行);= 一行时输出恒 0
    output                                    rd2_req_vld,          // 读命令有效
    input                                     rd2_req_rdy,          // 读命令就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd2_req_pkt,          // {len = 宽拍拍数-1, 基址, 偏移}
    input                                     rd2_resp_vld,         // 读响应有效
    output                                    rd2_resp_rdy,         // F2W skid FIFO 不满
    input      [2*AXI_DW-1:0]                 rd2_resp_pkt,         // 两行权重(低半偶行)
    output                                    rd2_fifo_pop,         // 每收下一拍给一拍,归还读口 2 的 credit

    // wt to BUF
    output reg                                dma2buf_WT_wr_en,     // WT BUF 主写口写使能,一拍写一行
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     dma2buf_WT_wr_addr,   // WT BUF 写行号(最低位选偶 / 奇 bank)
    output reg [S_TIN*s_MAX_WT_DW-1:0]        dma2buf_WT_wr_data,   // 一行权重:TOUT 个 FP16(TRP 一行 = 一个 key token,F2W 一行 = 一个输入通道)
    // wt to BUF, second write port (INT4 pair; 0 for TRP / FP16)
    output reg                                dma2buf_WT_wr_en2,    // 第二写口写使能,只在 F2W + INT4 时与主口同拍为 1
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     dma2buf_WT_wr_addr2,  // 第二写口行号 = 主口 + 1(奇)
    output reg [S_TIN*s_MAX_WT_DW-1:0]        dma2buf_WT_wr_data2,  // 第二写口那一行的 TOUT 个 FP16

    // wt information to BUF
    output reg                                wr_wt_addr_updt,      // 一拍:wr_wt_addr_dma 有新值(TRP 每个 burst 一次,F2W 每写一拍一次)
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     wr_wt_addr_dma,       // 权重 DMA 最近一次上报的已写行号(INT4 报奇的那一行)

    // per-channel bias out
    output     [`MAX_BN_DW*TOUT*Tb-1:0]       bias_dat,             // bias_en 时是锁存的那一拍 bias(TOUT 个 FP16),否则全 0

    output                                    dma_wt_busy,          // 任一 loader 忙 | bias 命令或 bias 那一拍还没完;为 0 时 gemm_ctrl_top 才放行下一个 批
    output reg                                bias_pending          // 带 bias_en 的 start 置 1,bias 那一拍收下清 0;为 1 时 gemm_top 不放行权重读
);

//=== 1. 两个 loader ==========================================================
reg bias_phase;       // 1 = 权重命令已发完,bias 那条命令还没被 MCIF 收下
reg bias_resp_phase;  // 1 = 权重拍已写完,bias 那一拍还没收下

wire                                trp_busy, trp_done, trp_req_vld, trp_cmd_last, trp_resp_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] trp_req_pkt;
wire                                trp_wr_en, trp_wr_addr_updt;
wire [S_LOG2_WT_BRAM_DEPTH-1:0]     trp_wr_addr, trp_wr_addr_dma;
wire [S_WT_BRAM_WIDTH-1:0]          trp_wr_data;
gemm_dma_wt_trp #(
    .TOUT               (TOUT),
    .S_WT_BUF_LOG2BITS  (S_WT_BUF_LOG2BITS),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_trp
(
    .clk             (clk),
    .rst_n           (rst_n),
    .start           (start),
    .mode            (abt_mode),
    .busy            (trp_busy),
    .done            (trp_done),
    .k_pad            (k_pad),
    .wt_rows      (wt_rows),
    .k_groups   (k_groups),
    .wt_base    (wt_base),
    .wt_gstride  (wt_gstride),
    .rd_req_vld      (trp_req_vld),
    .rd_req_rdy      (rd_req_rdy),
    .rd_req_pkt      (trp_req_pkt),
    .cmd_last        (trp_cmd_last),
    .bias_resp_phase (bias_resp_phase),
    .rd_resp_vld     (rd_resp_vld),
    .rd_resp_rdy     (trp_resp_rdy),
    .rd_resp_pkt     (rd_resp_pkt),
    .wt_wr_en        (trp_wr_en),
    .wt_wr_addr      (trp_wr_addr),
    .wt_wr_data      (trp_wr_data),
    .wr_wt_addr_updt (trp_wr_addr_updt),
    .wr_wt_addr_dma  (trp_wr_addr_dma)
);

wire                                f2w_busy, f2w_done, f2w_req_vld, f2w_cmd_last, f2w_resp_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] f2w_req_pkt;
wire                                f2w_wr_en, f2w_wr_en2, f2w_wr_addr_updt;
wire [S_LOG2_WT_BRAM_DEPTH-1:0]     f2w_wr_addr, f2w_wr_addr2, f2w_wr_addr_dma;
wire [S_WT_BRAM_WIDTH-1:0]          f2w_wr_data, f2w_wr_data2;
gemm_dma_wt_f2w #(
    .TOUT               (TOUT),
    .S_WT_BUF_LOG2BITS  (S_WT_BUF_LOG2BITS),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel),
    .GEMM_WT_RD_DW      (GEMM_WT_RD_DW),
    .GEMM_WT_PREFETCH   (GEMM_WT_PREFETCH)
) u_f2w
(
    .clk             (clk),
    .rst_n           (rst_n),
    .start           (start),
    .mode            (aw_mode),
    .int4_en         (int4_en),
    .wt_rd2_ok       (wt_rd2_ok),
    .wt_pf_ok        (wt_pf_ok),
    .wt_pf_base       (wt_pf_base),
    .busy            (f2w_busy),
    .done            (f2w_done),
    .wt_rows      (wt_rows),
    .n_groups  (n_groups),
    .wt_base    (wt_base),
    .wt_gstride  (wt_gstride),
    .rd_req_vld      (f2w_req_vld),
    .rd_req_rdy      (rd_req_rdy),
    .rd_req_pkt      (f2w_req_pkt),
    .cmd_last        (f2w_cmd_last),
    .bias_resp_phase (bias_resp_phase),
    .rd_resp_vld     (rd_resp_vld),
    .rd_resp_rdy     (f2w_resp_rdy),
    .rd_resp_pkt     (rd_resp_pkt),
    .rd2_req_vld     (rd2_req_vld),
    .rd2_req_rdy     (rd2_req_rdy),
    .rd2_req_pkt     (rd2_req_pkt),
    .rd2_resp_vld    (rd2_resp_vld),
    .rd2_resp_rdy    (rd2_resp_rdy),
    .rd2_resp_pkt    (rd2_resp_pkt),
    .wt_wr_en        (f2w_wr_en),
    .wt_wr_addr      (f2w_wr_addr),
    .wt_wr_data      (f2w_wr_data),
    .wt_wr_en2       (f2w_wr_en2),
    .wt_wr_addr2     (f2w_wr_addr2),
    .wt_wr_data2     (f2w_wr_data2),
    .wr_wt_addr_updt (f2w_wr_addr_updt),
    .wr_wt_addr_dma  (f2w_wr_addr_dma)
);

//=== 2. 读命令:选通与 bias 命令 ==============================================
// bias 命令要等响应侧把权重拍写完(bias_resp_phase = 1)才交给 MCIF,压住的那几拍 rd_req_vld 为 0(见文件头)。
wire cmd_vld = trp_req_vld | f2w_req_vld | bias_phase;
wire bias_cmd_hold = bias_phase & ~bias_resp_phase;
wire bias_req_fire = bias_phase & bias_resp_phase & rd_req_rdy;  // bias 那条命令被 MCIF 收下
wire wt_cmd_done = trp_cmd_last | f2w_cmd_last;                  // 最后一条权重命令被收下
assign rd_req_vld = cmd_vld & ~bias_cmd_hold;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        bias_phase <= 1'b0;
`ifdef TRP_OP_MUTEX
    else if (start)
        bias_phase <= 1'b0;
`endif
    else if (bias_req_fire)
        bias_phase <= 1'b0;
    else if (wt_cmd_done & bias_en)
        bias_phase <= 1'b1;

// 拼接顺序与第 4 段、gemm_ctrl_top 相同:{aw_mode, abt_mode}。两位同为 0 或同为 1 时 len 和偏移为 0。
reg [log2_AXI_BURST_LEN+32+32-1:0] wt_req_pkt;
always @(*)
    case ({aw_mode, abt_mode})
        2'b01:   wt_req_pkt = trp_req_pkt;
        2'b10:   wt_req_pkt = f2w_req_pkt;
        default: wt_req_pkt = {{log2_AXI_BURST_LEN{1'b0}}, wt_base, 32'd0};
    endcase
assign rd_req_pkt = bias_phase ? {{log2_AXI_BURST_LEN{1'b0}}, bias_base_addr, 32'd0} : wt_req_pkt;

//=== 3. 读响应:bias 相位、bias 锁存与 rdy ======================================
// 当前 loader 写完最后一拍权重后进入 bias_resp_phase,收下 bias 那一拍后退出;这期间两个 loader 都不收响应。
wire wt_resp_done = (abt_mode & trp_done) | (aw_mode & f2w_done);
wire bias_beat_fire = bias_resp_phase & rd_resp_vld & rd_resp_rdy;  // bias 那一拍被收下(formal/cosim 的监视器按名读它)

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        bias_resp_phase <= 1'b0;
    else if (bias_beat_fire)
        bias_resp_phase <= 1'b0;
    else if (wt_resp_done & bias_en)
        bias_resp_phase <= 1'b1;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        bias_pending <= 1'b0;
    else if (start & bias_en)
        bias_pending <= 1'b1;
    else if (bias_beat_fire)
        bias_pending <= 1'b0;

// ⚠ 整次 批 只读一拍 bias(TOUT 个通道),gemm_gelu 把它加到每一拍输出上:批 里若有多个输出通道组
//   (n_groups > 1),各组加的是同一拍 bias。固件是否只在单组时打开 bias_en 未核实。
localparam BIAS_W = `MAX_BN_DW * TOUT * Tb;  // 一拍 = TOUT 个 FP16 = AXI_DW
reg [BIAS_W-1:0] bias_reg;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        bias_reg <= {BIAS_W{1'b0}};
    else if (bias_beat_fire)
        bias_reg <= rd_resp_pkt[BIAS_W-1:0];
assign bias_dat = bias_en ? bias_reg : {BIAS_W{1'b0}};

// rdy:INT4 时只看 F2W loader(解压器的 in_rdy),bias 相位时 = bias_en;
//   否则两个 loader 的 rdy 相或,bias 相位时再或上 bias_en(F2W 的 rdy 是它的 skid FIFO 不满,不随模式)。
wire f2w_int4 = aw_mode & int4_en;
assign rd_resp_rdy = f2w_int4 ? (bias_resp_phase ? bias_en : f2w_resp_rdy)
                              : (trp_resp_rdy | f2w_resp_rdy | (bias_resp_phase & bias_en));
assign rd_fifo_pop  = rd_resp_vld & rd_resp_rdy;
assign rd2_fifo_pop = rd2_resp_vld & rd2_resp_rdy;

//=== 4. 写口与进度按模式选、busy ===============================================
always @(*)
    case ({aw_mode, abt_mode})
        2'b01: begin
            dma2buf_WT_wr_en    = trp_wr_en;
            dma2buf_WT_wr_addr  = trp_wr_addr;
            dma2buf_WT_wr_data  = trp_wr_data;
            dma2buf_WT_wr_en2   = 0;  // TRP 不用第二写口
            dma2buf_WT_wr_addr2 = 0;
            dma2buf_WT_wr_data2 = 0;
            wr_wt_addr_updt     = trp_wr_addr_updt;
            wr_wt_addr_dma      = trp_wr_addr_dma;
        end
        2'b10: begin
            dma2buf_WT_wr_en    = f2w_wr_en;
            dma2buf_WT_wr_addr  = f2w_wr_addr;
            dma2buf_WT_wr_data  = f2w_wr_data;
            dma2buf_WT_wr_en2   = f2w_wr_en2;  // INT4 pair 时一次写两行
            dma2buf_WT_wr_addr2 = f2w_wr_addr2;
            dma2buf_WT_wr_data2 = f2w_wr_data2;
            wr_wt_addr_updt     = f2w_wr_addr_updt;
            wr_wt_addr_dma      = f2w_wr_addr_dma;
        end
        default: begin
            dma2buf_WT_wr_en    = 0;
            dma2buf_WT_wr_addr  = 0;
            dma2buf_WT_wr_data  = 0;
            dma2buf_WT_wr_en2   = 0;
            dma2buf_WT_wr_addr2 = 0;
            dma2buf_WT_wr_data2 = 0;
            wr_wt_addr_updt     = 0;
            wr_wt_addr_dma      = 0;
        end
    endcase

assign dma_wt_busy = trp_busy | f2w_busy | bias_phase | bias_resp_phase;

//=== 5. 调试探针 =============================================================
// 只在 ACC_DBG_PROBE 展开为 mark_debug 时引到 ILA。
// dma_wt_busy 一直为 1、把 op 的完成拖住时,看是哪一项:
`ACC_DBG_PROBE wire        dbg_dmaWtBusy  = dma_wt_busy;
`ACC_DBG_PROBE wire        dbg_trpBusy    = trp_busy;
`ACC_DBG_PROBE wire        dbg_f2wBusy    = f2w_busy;
`ACC_DBG_PROBE wire        dbg_biasPhase  = bias_phase;
`ACC_DBG_PROBE wire        dbg_biasRphase = bias_resp_phase;
// 权重与 bias 响应的握手、模式位:
`ACC_DBG_PROBE wire        dbg_wtTRPmode    = abt_mode;
`ACC_DBG_PROBE wire        dbg_wtF2Wmode    = aw_mode;
`ACC_DBG_PROBE wire        dbg_i4Active     = f2w_int4;
`ACC_DBG_PROBE wire        dbg_biasEn       = bias_en;
`ACC_DBG_PROBE wire        dbg_wtRespDone   = wt_resp_done;
`ACC_DBG_PROBE wire        dbg_biasBeatFire = bias_beat_fire;
`ACC_DBG_PROBE wire        dbg_wtRespVldTop = rd_resp_vld;
`ACC_DBG_PROBE wire        dbg_wtAggRdy     = rd_resp_rdy;
// 读命令读到了哪里(权重读落到意外地址时用):基址 / bias 地址 / 偏移的高位、请求握手。
`ACC_DBG_PROBE wire [11:0] dbg_wbBase  = wt_base[31:20];
`ACC_DBG_PROBE wire [11:0] dbg_wbBias  = bias_base_addr[31:20];
`ACC_DBG_PROBE wire [7:0]  dbg_wbCmdHi = wt_req_pkt[31:24];
`ACC_DBG_PROBE wire        dbg_wbReqV  = rd_req_vld;
`ACC_DBG_PROBE wire        dbg_wbReqR  = rd_req_rdy;

endmodule
