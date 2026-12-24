`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_dma_wt_f2w —— F2W 模式的权重 loader:发权重读命令,把读回来的拍(FP16 直接用;INT4 先解压成 FP16)按顺序写进 WT BUF
//   (一行 = 一个输入通道对 TOUT 个输出通道的权重),并上报写到了哪一行。
//   上级:gemm_dma_wt_top(实例 u_f2w)。下级:gemm_int4_dequant u_int4_dequant(INT4 → FP16)、
//         common_misc_hs_fifo u_resp_skid(256 深,一格装一对拍)。
//   主要参数:TOUT(一行 = TOUT 个 FP16)、S_WT_BUF_LOG2BITS(WT BUF 容量,决定行号位宽)、AXI_BURST_LEN(一条命令的拍数)。
//   与 gemm_dma_wt_trp 是同一种结构的两个模式;源自 ops/conv/dma/convfp_dma_wt.v + convfp_wt2buf.v,基本是重写。
//
//   读命令(内 → 外):cmd_burst(burst 序号,偏移 += 一个满 burst 的字节数)→ cmd_chout(输出通道组,0..n_groups-1,
//     偏移 += wt_gstride)。每个输出通道组读 read_beats 拍:
//       FP16(int4_en = 0):wt_rows 拍(= 输入通道数),命令恒发满 burst(最后一个 burst 可能多读)。
//       INT4(int4_en = 1):(wt_rows >> 7) × 33 拍 —— 每 128 个输入通道一段,段内 [1 拍 scale][32 拍 INT4 权重];
//                          最后一个 burst 按实际拍数发,不多读。
//     rd_req_pkt = {拍数-1, wt_base, 偏移}。
//   INT4 时响应拍先分类:i4_beat 数一个输出通道组内的第几拍,i4_mod33 数段内第几拍(0 = scale 拍);
//     gemm_int4_dequant 锁存 scale 拍,把每个权重拍展开成 4 个 FP16 拍、一次吐一对。
//   写侧(FP16 时是原始响应,INT4 时是解压器吐出的一对)先进 skid FIFO,working 时出队。计数器(内 → 外):
//     beat(0..AXI_BURST_LEN-1,pair 时一次 +2)→ chin_burst(burst 序号,行偏移 += AXI_BURST_LEN)
//     → chout(输出通道组,行偏移 += rows_per_chout)。
//     写行号 = beat + chin_ofs + chout_ofs;rows_per_chout = wt_rows 向上取整到 TOUT 的倍数(每个输出通道组占的行数)。
//     每个 burst 恒按 AXI_BURST_LEN 拍数。最后一个 burst 里超出 wt_rows 的拍:本组行数以内的写成 0;超出本组行数的
//     不写也不上报(那些行属于下一个输出通道组,见第 5 段)。
//
//   握手:
//     读命令  rd_req_vld = cmd_vld(start & mode 置位,最后一条命令被收下时清);cmd_last 是那一拍(组合),上层据此追加 bias 读。
//     读响应  bias_resp_phase 那一拍归上层,不进分类计数、解压器和写侧。
//             FP16:rd_resp_rdy = skid FIFO 不满(与 working 无关),vld 在 mode | working 时放行。
//             INT4:rd_resp_rdy = 解压器的 in_rdy;解压器的输出握手直接接写侧的 FIFO。
//     写口    出队的下一拍 wt_wr_en 有效;pair 模式(INT4)第二写口同拍写下一行(wt_wr_en2)。
//     进度    写使能的下一拍 wr_wt_addr_updt = 1,wr_wt_addr_dma = 刚写的行号(pair 时报奇的那一行)—— 每写一次报一次。
//     done    最后一个输出通道组收完的下一拍(寄存);working 由 start & mode 置位、done 清。
//     busy    = cmd_vld | working。
//   宏 TRP_OP_MUTEX(没有任何构建定义它):start & mode 那一拍把读命令和写侧的计数器清零。
//   GEMM_WT_RD_DW = 两行(宽装载):FP16(int4_en = 0)时读命令改发到读口 2(rd2_*,一拍 = 相邻两行),拍数减半
//     (一个 burst 仍是 AXI_BURST_LEN 行 = 同样的字节数),响应整拍进 skid FIFO 当成一对,写侧按 pair 走(主口偶行、第二写口奇行)。
//     INT4 和 bias 照旧走读口 1。= 256 时读口 2 的输出恒 0、输入不看,电路与没有这个参数时相同。
//
//   文件结构:1. 读命令计数与命令包  2. INT4 拍分类与解压器  3. 写侧 skid FIFO 与 working
//             4. 写侧计数器  5. 每组行数、越界判断、done  6. BUF 写口与进度上报
//=================================================================
module gemm_dma_wt_f2w
#(
    parameter TOUT                 = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_WT_BUF_LOG2BITS    = 16,                        // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT            = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW               = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_WIDTH      = (`s_MAX_WT_DW * TOUT),     // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH      = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH = $clog2(S_WT_BRAM_DEPTH),   // WT BUF 行地址位宽
    parameter AXI_BURST_LEN        = `AXI_BURST_LEN,            // 一条读命令最多几拍(默认 128)
    parameter log2_AXI_BURST_LEN   = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch       = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel    = `log2_Matrix_pixel,        // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
    parameter GEMM_WT_PREFETCH     = 0,                         // >0:多 head 的 op 里,本 head 的读命令发完就先发下一个 head 的前这么多条(1 或 2;0 = 不预取,交付)
    parameter GEMM_WT_RD_DW        = 0                        // 权重装载收数宽度:两行(2 × Tout × 16)= FP16 时一拍两行(读口 2);其他值(0 / 一行)= 一拍一行
)
(
    input                                     clk,              // 时钟
    input                                     rst_n,            // 复位,低有效
    input                                     start,            // 批 的启动脉冲,一拍;与 mode 同为 1 才启动本 loader
    input                                     mode,             // 1 = F2W 模式(= aw_mode),本 loader 是当前的那一个
    input                                     int4_en,          // 1 = 权重是 INT4(每 32 拍权重前一拍 scale),解压成 FP16 再写
    input                                     wt_rd2_ok,        // 1 = 本 op 的权重地址按宽拍对齐,可以走读口 2(不对齐的 op 自动退回一拍一行)
    input                                     wt_pf_ok,         // 1 = 还有下一个 head、且本 op 能预取(F2W、FP16、不开 bias;gemm_ctrl_top 给)
    input      [32-1:0]                       wt_pf_base,       // 下一个 head 的权重基址 = 本 head 的 + wt_hstride
    output                                    busy,             // = cmd_vld | working:命令没发完或写侧没收完
    output                                    done,             // 最后一个输出通道组收完的下一拍,一拍脉冲

    // 形状与地址(CSR)
    input      [log2_Matrix_pixel-1:0]        wt_rows,       // 输入通道数 k(wt_rows):每个输出通道组写这么多行
    input      [log2_Matrix_ch-LOG2_TOUT-1:0] n_groups,   // 输出通道组数 = ceil(n_pad / TOUT)
    input      [32-1:0]                       wt_base,     // 本 批 的权重基址(字节)
    input      [32-1:0]                       wt_gstride,   // 相邻输出通道组的地址步长(字节,CSR wt_gstride)

    // 读命令 → MCIF(经 gemm_dma_wt_top 选通)
    output                                    rd_req_vld,       // = cmd_vld
    input                                     rd_req_rdy,       // MCIF 读请求就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,       // {len = 拍数-1, wt_base, 偏移}
    output                                    cmd_last,         // 最后一条权重命令被收下的那一拍(组合)

    // 读响应 ← MCIF
    input                                     bias_resp_phase,  // 1 = 上层在等 bias 那一拍,这一拍不归本 loader
    input                                     rd_resp_vld,      // MCIF 读响应有效
    output                                    rd_resp_rdy,      // INT4 = 解压器 in_rdy(或丢弃);FP16 = skid FIFO 不满
    input      [AXI_DW-1:0]                   rd_resp_pkt,      // FP16:一个输入通道对 TOUT 个输出通道的权重;INT4:scale 拍或 4·TOUT 个 INT4

    // 读口 2(GEMM_WT_RD_DW = 两行 且 FP16 时用;一拍 = 相邻两行,低半是偶行)
    output                                    rd2_req_vld,      // 读命令有效
    input                                     rd2_req_rdy,      // 读命令就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd2_req_pkt,      // {len = 宽拍拍数-1, wt_base, 偏移}
    input                                     rd2_resp_vld,     // 读响应有效
    output                                    rd2_resp_rdy,     // = skid FIFO 不满
    input      [2*AXI_DW-1:0]                 rd2_resp_pkt,     // 两行权重

    // → WT BUF
    output reg                                wt_wr_en,         // 主写口写使能,出队的下一拍
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     wt_wr_addr,       // 主写口行号 = 输出通道组号·每组行数 + 输入通道号(pair 时为偶)
    output reg [AXI_DW-1:0]                   wt_wr_data,       // 一行:一个输入通道的 TOUT 个 FP16 权重;越界拍为 0
    output reg                                wt_wr_en2,        // 第二写口写使能,只在 pair 模式(INT4)与主口同拍为 1
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     wt_wr_addr2,      // 第二写口行号 = 主口 + 1(奇)
    output reg [AXI_DW-1:0]                   wt_wr_data2,      // 第二写口那一行;越界拍为 0
    output reg                                wr_wt_addr_updt,  // 写使能的下一拍,每写一次报一次
    output reg [S_LOG2_WT_BRAM_DEPTH-1:0]     wr_wt_addr_dma    // 刚写的行号(pair 时报奇的那一行)
);

wire go = start & mode;           // 本 loader 启动
wire pair_mode = mode & int4_en;  // INT4:分类、解压,写侧一次写一对
localparam WIDE_EN = (GEMM_WT_RD_DW == 2 * AXI_DW);
wire wide = WIDE_EN & mode & ~int4_en & wt_rd2_ok;  // 宽装载:FP16 走读口 2,一拍两行
wire pair_w = pair_mode | wide;         // 写侧按一对走

// 每个输出通道组读多少拍。CSR k 仍写真实的输入通道数,阵列按它做归约。
wire [log2_Matrix_pixel-1:0] i4_read_beats = (wt_rows >> 7) * 16'd33;                   // INT4:(输入通道数 / 128) × 33
wire [log2_Matrix_pixel-1:0] read_beats = int4_en ? i4_read_beats : wt_rows;
wire [log2_Matrix_pixel-1:0] read_beats_minus1 = read_beats - 1'b1;
wire [log2_Matrix_pixel-1:0] cmd_bursts_minus1 = read_beats_minus1 >> log2_AXI_BURST_LEN;  // 每组的命令条数 - 1

//=== 1. 读命令计数与命令包:cmd_burst(内)→ cmd_chout(外) ===================
reg                         cmd_vld;
reg [log2_Matrix_pixel-1:0] cmd_burst;
reg [32-1:0]                cmd_burst_ofs;
reg [log2_Matrix_ch-1:0]    cmd_chout;
reg [32-1:0]                cmd_chout_ofs;

wire cmd_fire = cmd_vld & (wide ? rd2_req_rdy : rd_req_rdy) & mode;  // 一条权重命令被收下(宽装载时看读口 2)
wire cmd_burst_last = (cmd_burst == cmd_bursts_minus1);
wire cmd_chout_last = (cmd_chout == n_groups - 1);
assign cmd_last = cmd_fire & cmd_burst_last & cmd_chout_last;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        cmd_burst     <= 0;
        cmd_burst_ofs <= 0;
        cmd_chout     <= 0;
        cmd_chout_ofs <= 0;
    end
`ifdef TRP_OP_MUTEX
    else if (go)
    begin
        cmd_burst     <= 0;
        cmd_burst_ofs <= 0;
        cmd_chout     <= 0;
        cmd_chout_ofs <= 0;
    end
`endif
    else if (cmd_fire)
    begin
        cmd_burst     <= cmd_burst_last ? 0 : cmd_burst + 1;
        cmd_burst_ofs <= cmd_burst_last ? 0 : cmd_burst_ofs + (AXI_BURST_LEN * AXI_DW / 8);
        if (cmd_burst_last)
        begin
            cmd_chout     <= cmd_chout_last ? 0 : cmd_chout + 1;
            cmd_chout_ofs <= cmd_chout_last ? 0 : cmd_chout_ofs + wt_gstride;
        end
    end

// ---- 下一个 head 的预取(GEMM_WT_PREFETCH > 0;= 0 时 pf_phase 恒 0,下面全部退化成原来的写法)----
//   本 head 的最后一条命令被收下(cmd_last)时还有下一个 head(wt_pf_ok):锁存下一个 head 的基址,接着按同一组计数器
//   发它的前 PF_N 条命令,发够就停,等下一个 head 的 go 再从停下的地方接着发(计数器不清零,所以每条命令正好发一次)。
//   读回来的数在 skid FIFO 里排在本 head 的数后面:写侧 working 清零后不再取,下一个 head 的 go 之后先取它们 ——
//   下一个 head 起跑时前 PF_N 个 burst 已经在路上或在 FIFO 里,省掉一个读往返。
//   FIFO 容量:预取最多 PF_N 个 burst(窄 64 格 / 宽 32 格一个),PF_N ≤ 2 时 ≤ 128 格,本 head 剩下的数还有一半 FIFO 可用,
//   读响应不会因为预取顶住共享读通道。busy 不算预取的命令(等的是下一个 head 的 go,算进去就互相等死)。
//   TRP、INT4、bias 不预取(bias 那一拍要紧跟本 head 的权重);head 推进的正确性见 HeadLoop.lean 的 hl_prefetch_*。
localparam integer PF_N = GEMM_WT_PREFETCH;
localparam         PF_EN = (PF_N > 0);
reg        pf_phase_r;   // 1 = 正在 / 已经发了下一个 head 的命令,还没等到它的 go
reg        pf_all;       // 预取时把下一个 head 的命令全发完了(小 head):go 时不再发
reg [1:0]  pf_cnt;       // 预取已发的条数
reg [31:0] pf_base_q;    // 下一个 head 的基址(锁存;head 推进以后 wt_pf_base 会再往后走一个)
wire       pf_phase = PF_EN & pf_phase_r;
generate if (PF_N > 2) begin : g_pf_too_deep
    GEMM_WT_PREFETCH_must_be_0_1_or_2 u_err ();   // 故意不存在的模块:预取多了会占掉 skid FIFO 的一半以上
end endgenerate
`ifdef TRP_OP_MUTEX
generate if (PF_EN) begin : g_pf_mutex
    GEMM_WT_PREFETCH_conflicts_with_TRP_OP_MUTEX u_err ();   // 那个宏在 go 时清命令计数器,预取接着发的那一半就乱了
end endgenerate
`endif
wire       pf_arm   = PF_EN & cmd_last & ~pf_phase & wt_pf_ok;
wire       pf_stop  = pf_phase & cmd_fire & (pf_cnt + 2'd1 == PF_N[1:0]);
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        pf_phase_r <= 1'b0; pf_all <= 1'b0; pf_cnt <= 2'd0; pf_base_q <= 32'd0;
    end else if (go) begin
        pf_phase_r <= 1'b0; pf_all <= 1'b0; pf_cnt <= 2'd0;
    end else if (pf_arm) begin
        pf_phase_r <= 1'b1; pf_cnt <= 2'd0; pf_base_q <= wt_pf_base;
    end else if (pf_phase & cmd_fire) begin
        pf_cnt <= pf_cnt + 2'd1;
        if (cmd_last) pf_all <= 1'b1;
    end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cmd_vld <= 1'b0;
    else if (go)
        cmd_vld <= PF_EN ? ~(pf_all | (pf_phase & cmd_last)) : 1'b1;   // 预取已经把整个 head 发完了就不再发
    else if (pf_arm)
        cmd_vld <= 1'b1;
    else if (cmd_last | pf_stop)
        cmd_vld <= 1'b0;

// INT4 的最后一个 burst 按实际拍数发(与激活读命令 u_dma_dat 相同);FP16 恒发满 burst。
//   宽装载时一个 burst 的 AXI_BURST_LEN 行是 AXI_BURST_LEN/2 个宽拍(字节数相同,偏移的走法不变)。
wire [log2_AXI_BURST_LEN-1:0] cmd_len = (int4_en & cmd_burst_last) ? read_beats_minus1[log2_AXI_BURST_LEN-1:0] : (AXI_BURST_LEN - 1);
assign rd_req_vld  = cmd_vld & ~wide;
wire [31:0] cmd_base = pf_phase ? pf_base_q : wt_base;  // 预取时用下一个 head 的基址
assign rd_req_pkt  = {cmd_len, cmd_base, cmd_burst_ofs + cmd_chout_ofs};
assign rd2_req_vld = cmd_vld & wide;
localparam [log2_AXI_BURST_LEN-1:0] WIDE_LEN = AXI_BURST_LEN / 2 - 1;  // 一个 burst 的宽拍数 - 1
assign rd2_req_pkt = {WIDE_LEN, cmd_base, cmd_burst_ofs + cmd_chout_ofs};

//=== 2. INT4 拍分类与解压器 =================================================
// i4_beat 数到 i4_read_beats-1 回零,所以 i4_drop 只在 i4_read_beats = 0(wt_rows < 128,INT4 下不合法的形状)时为 1:
//   那时每一拍都直接收下丢掉,不进解压器。
reg  [log2_Matrix_pixel-1:0] i4_beat;   // 一个输出通道组内的第几拍
reg  [5:0]                   i4_mod33;  // 段内第几拍,0 = scale 拍
wire                         i4_real = pair_mode & ~bias_resp_phase & (i4_beat <  i4_read_beats);
wire                         i4_scale = i4_real & (i4_mod33 == 6'd0);
wire                         i4_drop = pair_mode & ~bias_resp_phase & (i4_beat >= i4_read_beats);

wire              skid_in_rdy;  // 写侧 skid FIFO 不满
wire              deq_in_rdy;
wire              deq_out_vld;
wire [AXI_DW-1:0] deq_out_pkt, deq_out_pkt2;
wire              i4_resp_rdy = i4_drop ? 1'b1 : deq_in_rdy;
wire              i4_beat_fire = pair_mode & ~bias_resp_phase & rd_resp_vld & i4_resp_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        i4_beat  <= 0;
        i4_mod33 <= 0;
    end
    else if (i4_beat_fire)
    begin
        if (i4_beat == i4_read_beats - 1'b1)
        begin
            i4_beat  <= 0;
            i4_mod33 <= 0;
        end
        else
        begin
            i4_beat <= i4_beat + 1'b1;
            if (i4_real)
                i4_mod33 <= (i4_mod33 == 6'd32) ? 6'd0 : i4_mod33 + 1'b1;
        end
    end

gemm_int4_dequant #(
    .TOUT   (TOUT),
    .AXI_DW (AXI_DW)
) u_int4_dequant
(
    .clk         (clk),
    .rst_n       (rst_n),
    .int4_en     (pair_mode),
    .in_vld      (i4_real & rd_resp_vld),
    .in_rdy      (deq_in_rdy),
    .in_pkt      (rd_resp_pkt),
    .in_is_scale (i4_scale),
    .out_vld     (deq_out_vld),
    .out_rdy     (skid_in_rdy),
    .out_pkt     (deq_out_pkt),
    .out_vld2    (),  // 与 out_vld 相同,不用
    .out_pkt2    (deq_out_pkt2)
);

assign rd_resp_rdy  = pair_mode ? i4_resp_rdy : (wide ? 1'b0 : skid_in_rdy);  // 宽装载时读口 1 只剩 bias,归上层
assign rd2_resp_rdy = wide & skid_in_rdy;

//=== 3. 写侧 skid FIFO 与 working ===========================================
// 写侧的输入:INT4 时是解压器吐出的一对,FP16 时是 MCIF 的原始响应。
//   FP16 的放行条件是 mode | working:只看 mode 时,mode 若先于写侧收完被清掉,尾部的拍会停在读总线上。
// FIFO 让读响应只要不满就收下(与 working 无关),权重拍不会停在 MCIF 的共享读数据通道上挡住别人;done 按「处理完」算,
//   working 清零时 FIFO 里没有剩拍。深度 256 = 两个满 burst(写死,没有跟 AXI_BURST_LEN 绑定)。
//   一格是一对拍的宽度(2·AXI_DW):pair 模式一格装一对,FP16 时高半不用。
reg               working;
reg               done_r;   // 最后一个输出通道组收完的下一拍(第 5 段)
// 写侧取数的门:working。预取时 FIFO 里本 head 最后一拍后面紧跟着下一个 head 的数,而 working 在 done 那一拍才清 ——
//   done 那一拍(= 收完最后一拍的下一拍)不能再取,否则下一个 head 的第一拍被本 head 收走、写进 BUF,下一个 head 少一拍挂死
//   (2026-12-09 thr_probe 的带 DRAM 排队模型那一档发现的)。不预取时这一拍 FIFO 一定是空的,门和原来一样。
wire              wr_open = working & ~(PF_EN & done_r);
//   宽装载时输入是读口 2 的整拍(高半 = 奇行,低半 = 偶行)。
wire              scat_vld = pair_mode ? deq_out_vld
                           : wide      ? (rd2_resp_vld & (mode | working))
                           :             (rd_resp_vld & (mode | working) & ~bias_resp_phase);
wire [AXI_DW-1:0] scat_pkt  = pair_mode ? deq_out_pkt  : wide ? rd2_resp_pkt[AXI_DW-1:0]        : rd_resp_pkt;
wire [AXI_DW-1:0] scat_pkt2 = wide ? rd2_resp_pkt[2*AXI_DW-1:AXI_DW] : deq_out_pkt2;
wire              skid_out_vld;
wire [AXI_DW-1:0] skid_out_pkt, skid_out_pkt2;
common_misc_hs_fifo #(
    .DATA_WIDTH      (2 * AXI_DW),
    .FIFO_DEPTH      (256),
    .log2_FIFO_DEPTH (8)
) u_resp_skid
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (scat_vld),
    .data_in      ({scat_pkt2, scat_pkt}),
    .data_in_rdy  (skid_in_rdy),
    .data_out_vld (skid_out_vld),
    .data_out     ({skid_out_pkt2, skid_out_pkt}),
    .data_out_rdy (wr_open)
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else if (go)
        working <= 1'b1;
    else if (done)
        working <= 1'b0;

assign busy = (cmd_vld & ~pf_phase) | working;  // 预取的命令不算(见第 1 段)

//=== 4. 写侧计数器:beat → chin_burst → chout =================================
// pair 模式一次处理 2 拍,beat 走 0, 2, …, AXI_BURST_LEN-2 回零。burst 恒 AXI_BURST_LEN 拍、各级偏移都是偶数,
//   所以一对总是 (偶, 奇),不会跨 burst。
wire [log2_AXI_BURST_LEN-1:0] beat_max = AXI_BURST_LEN - 1;  // 一个 burst 的最后一拍
reg  [log2_AXI_BURST_LEN-1:0] beat;
reg  [log2_Matrix_ch-1:0]     chin_burst;
reg  [32-1:0]                 chin_ofs;
reg  [log2_Matrix_pixel-1:0]  chout;
reg  [32-1:0]                 chout_ofs;
wire [32-1:0]                 rows_per_chout;                // 每个输出通道组占的行数,第 5 段

// ⚠ wt_rows 是 log2_Matrix_pixel 位,这里用 log2_Matrix_ch 定宽;两个宏现在相等。
wire [log2_Matrix_ch-1:0]    wt_rows_minus1 = wt_rows - 1;
wire [log2_Matrix_pixel-1:0] chin_bursts_minus1 = wt_rows_minus1 >> log2_AXI_BURST_LEN;  // 每组的 burst 个数 - 1(按 FP16 行数)

wire consume = skid_out_vld & wr_open;         // 从 FIFO 取一拍(或一对)
wire beat_last = pair_w ? (beat == (beat_max - 1'b1)) : (beat == beat_max);
wire chin_burst_last = (chin_burst == chin_bursts_minus1);
wire chout_last = (chout == n_groups - 1);
wire beat_wrap = consume & beat_last;          // 一个 burst 收完
wire chin_wrap = beat_wrap & chin_burst_last;  // 一个输出通道组收完
wire chout_wrap = chin_wrap & chout_last;      // 全部收完

// TRP_OP_MUTEX 时这些计数器在启动那拍清零:它们决定上报给 gemm_buf_wt_ack 的已写行号,上一个 op 若没走完留下余数,
//   上报的行号就和权重 FSM 从 0 开始的读行号对不上,FSM 永远等不到。正常走完的 op 计数器本来就停在 0。
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        beat       <= 0;
        chin_burst <= 0;
        chin_ofs   <= 0;
        chout      <= 0;
        chout_ofs  <= 0;
    end
`ifdef TRP_OP_MUTEX
    else if (go)
    begin
        beat       <= 0;
        chin_burst <= 0;
        chin_ofs   <= 0;
        chout      <= 0;
        chout_ofs  <= 0;
    end
`endif
    else if (consume)
    begin
        beat <= beat_last ? 0 : beat + (pair_w ? 2'd2 : 2'd1);
        if (beat_wrap)
        begin
            chin_burst <= chin_burst_last ? 0 : chin_burst + 1;
            chin_ofs   <= chin_burst_last ? 0 : chin_ofs + AXI_BURST_LEN;
        end
        if (chin_wrap)
        begin
            chout     <= chout_last ? 0 : chout + 1;
            chout_ofs <= chout_last ? 0 : chout_ofs + rows_per_chout;
        end
    end

//=== 5. 每组行数、越界判断、done ============================================
// rows_per_chout = (满 burst 数) × AXI_BURST_LEN + (最后一个 burst 的 TOUT 组数) × TOUT。
//   「余数 - 1」必须先在 log2_AXI_BURST_LEN 位里算完再右移:余数为 0(wt_rows 是整 burst)时得 AXI_BURST_LEN-1,右移后是
//   「最后一个 burst 满」,rows = wt_rows。若和 32 位常数一起算,0 - 1 = 32'hFFFF_FFFF,rows 会变成 2048 + …,
//   第二个输出通道组的权重写到别处,op 挂死(formal/cosim/run_mvm.sh 的 MVMSET=21 覆盖这个情形)。
wire [log2_AXI_BURST_LEN-1:0] last_burst_rows_minus1 = wt_rows[log2_AXI_BURST_LEN-1:0] - 1;
wire [log2_AXI_BURST_LEN-1:0] last_burst_tgrps_minus1 = last_burst_rows_minus1 >> LOG2_TOUT;  // 最后一个 burst 的 TOUT 组数 - 1
assign rows_per_chout = (chin_bursts_minus1 * AXI_BURST_LEN) + ((last_burst_tgrps_minus1 + 1) * TOUT);

// 最后一个 burst 里超出 wt_rows 的拍写 0(pair 的第二拍 beat + 1 单独判断)。
wire out_of_range = chin_burst_last & (beat > wt_rows_minus1[log2_AXI_BURST_LEN-1:0]);
wire out_of_range2 = chin_burst_last & ((beat + 1'b1) > wt_rows_minus1[log2_AXI_BURST_LEN-1:0]);
// 最后一个 burst 里超出本组行数的拍既不写、也不上报:每组行数不到 AXI_BURST_LEN 时,这些拍落在下一个输出通道组的行上,
//   上报的「已写行号」会越过下一组的起点,gemm_buf_wt_ack 就会在下一组的真实权重到来之前放行那些行,计算读到 0。
//   证明与覆盖:formal/AivadoFormal/F2wLoad.lean 的 f2w_fix_own_rows / f2w_fix_group_complete;formal/cosim/run_mvm.sh 的 MVMSET=20 / 24 等。
wire beyond_group = chin_burst_last & ({1'b0, beat} >= ((last_burst_tgrps_minus1 + 1) * TOUT));

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        done_r <= 0;
    else
        done_r <= chout_wrap;
assign done = done_r;

//=== 6. BUF 写口(主 / 第二)与进度上报 =======================================
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        wt_wr_en  <= 1'b0;
        wt_wr_en2 <= 1'b0;
    end
    else
    begin
        wt_wr_en  <= consume & ~beyond_group;
        wt_wr_en2 <= consume & pair_w & ~beyond_group;
    end

always @(posedge clk)
begin
    wt_wr_addr  <= beat + chin_ofs + chout_ofs;
    wt_wr_data  <= out_of_range ? 0 : skid_out_pkt;
    wt_wr_addr2 <= beat + 1'b1 + chin_ofs + chout_ofs;
    wt_wr_data2 <= out_of_range2 ? 0 : skid_out_pkt2;
end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_wt_addr_updt <= 0;
    else
        wr_wt_addr_updt <= wt_wr_en;

// pair 模式上报一对里较高的(奇)那一行:若只报主口的偶行,已写行号最多到倒数第二行,FSM 读最后一行时 gemm_buf_wt_ack 永远不放行。
always @(posedge clk)
    wr_wt_addr_dma <= pair_w ? (wt_wr_addr + 1'b1) : wt_wr_addr;

// 调试探针(只在 ACC_DBG_PROBE 展开为 mark_debug 时引到 ILA):写侧停住时的计数器位置、working、FIFO 出口。
//   提前 done 时计数器停在 0 且 working = 0;漏了 start 时计数器停在上一个 批 的终值。
wire [15:0] dbg_f2wW_pad = beat;  // 先零扩展再取 [6:0]:beat 的位宽随 burst 长度变,窄时直接切 [6:0] 会越界
`ACC_DBG_PROBE wire       dbg_f2wWk     = working;
`ACC_DBG_PROBE wire [6:0] dbg_f2wW      = dbg_f2wW_pad[6:0];
`ACC_DBG_PROBE wire [7:0] dbg_f2wChin   = chin_burst[7:0];
`ACC_DBG_PROBE wire [7:0] dbg_f2wChout  = chout[7:0];
`ACC_DBG_PROBE wire       dbg_f2wSkidOV = skid_out_vld;

endmodule
