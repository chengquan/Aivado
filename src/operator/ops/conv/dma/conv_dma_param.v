`include "CONV_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// conv_dma_param —— 把 per-channel requant 参数表从 DRAM 读进 conv_buf_param 的装载 DMA。
//
//   只有 INT8 档有;读请求包的格式 {length, base, offset} 与 BN 参数的读命令(POST/conv_post_bn.v 的 u_bn_rdma,common_dma_rd)的相同。
//   谁例化:conv_top(实例 g_pc.u_pc_paramdma),在那里它占用 BN 那一路 MCIF 读槽(pc_mode=1 时切给它)。
//           单元 tb:tb_paramdma。它例化:common_dma_rd u_cmd(命令侧)。
//
//   DRAM 里的表(软件打包,models/pack_pc_params.py):每个输出通道组一行,行与行紧挨着。
//       一行占 ROW_PAD = BEATS_PER_GROUP*AXI_DW 位 = ROW_PAD/8 字节,低 ROW_DW 位是真数据,其余是补位。
//       行内位布局 {mult, bias, shift}(shift 在低位),与 conv_buf_param 文件头写的一致。
//       默认位宽下 ROW_DW = 39*TOUT、AXI_DW = 8*TOUT,所以 BEATS_PER_GROUP 恒为 5(与 TOUT 无关)。
//
//   命令侧:start(单拍)后 rd_req_vld 一直为 1,每握手一次(rd_req_vld & rd_req_rdy)发一条读命令:
//           长度 BEATS_PER_GROUP 拍,地址 = param_base + 组号*(ROW_PAD/8);发满 n_groups 条后 rd_req_vld 落下。
//   响应侧:rd_resp_rdy 恒 1 —— 本模块从不让 MCIF 等。第 b 拍放进行的 [AXI_DW*b +: AXI_DW]。
//           收满一行后的【下一拍】打出 wr_vld(单拍)+ wr_group + wr_row,直接写进 parambuf(那边没有 rdy)。
//   done  :最后一组那一行的 wr_vld 同拍,单拍脉冲(= wr_vld & wr_group==n_groups-1)。
//
//   用的时候要知道:
//   · n_groups / param_base 在装载期间必须稳定(每拍都在用,没有锁存)。
//   · 响应侧只数 rd_resp_vld,不看自己是否在工作 —— 别人的响应拍进来也会被拼进行里;
//     conv_top 用 pc_mode 把 rd_resp_vld 门掉来保证这一点。
//   · start 只清拍计数和组计数,不清已经拼了一半的行;装载中途再来 start 的行为没有验证过。
//=================================================================
module conv_dma_param #
(
    parameter TOUT               = 8,                                     // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT          = $clog2(TOUT),                          // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter log2_CH            = `log2_CH,                              // 通道数 / 通道号的位宽
    parameter MULT_DW            = 18,                                    // 逐通道 mult 的位宽,有符号(默认 18)
    parameter BIAS_DW            = 16,                                    // 逐通道 bias 的位宽,有符号(默认 16)
    parameter SHFT_DW            = 5,                                     // 逐通道 shift 的位宽,无符号(5)
    parameter ROW_DW             = TOUT * (MULT_DW + BIAS_DW + SHFT_DW),  // 一行真数据的位宽:39*TOUT(TOUT=8 → 312,32 → 1248)
    parameter AXI_DW             = 8 * TOUT,                              // MCIF 读数据一拍的位宽(INT8 档的 AXI 宽,8*TOUT;conv_top 传 PC_AXI_DW)
    parameter BEATS_PER_GROUP    = (ROW_DW + AXI_DW - 1) / AXI_DW,        // 一行几拍:ceil(39/8) = 5
    parameter ROW_PAD            = BEATS_PER_GROUP * AXI_DW,              // 一行在 DRAM 里占的位数:40*TOUT(TOUT=8 → 320)
    parameter GRP_AW             = log2_CH - LOG2_TOUT,                   // 组号位宽
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN                    // 读写命令长度字段的位宽(128 拍 → 7)
)
(
    input                                     clk,          // 时钟
    input                                     rst_n,        // 复位,低有效

    // ---- 来自 conv_top 的控制 ----
    input                                     start,        // 单拍脉冲:开始装载(conv_top 给的是 pc_mode & dma_WT_start)
    input      [GRP_AW-1:0]                   n_groups,     // 要装的组数(conv_top 接 CHout_div_Tout)
    input      [31:0]                         param_base,   // 参数表在 DRAM 里的字节地址

    // ---- MCIF 读命令:vld/rdy 握手,pkt = {length, base, offset} ----
    output                                    rd_req_vld,   // = 还有命令没发完:start 置 1,最后一组的命令握手后清 0
    input                                     rd_req_rdy,   // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,   // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]} = {BEATS_PER_GROUP-1, param_base, 组号*ROW_PAD/8}

    // ---- MCIF 读响应:一拍 AXI_DW 位;rd_resp_rdy 恒 1 ----
    input                                     rd_resp_vld,  // 读回一拍有效;本模块不看自己是否在工作,靠上层用 pc_mode 门掉
    output                                    rd_resp_rdy,  // 恒 1,从不让 MCIF 等
    input      [AXI_DW-1:0]                   rd_resp_pkt,  // 读回的一拍参数:一行的第 b 拍放进 [AXI_DW*b +: AXI_DW]

    // ---- 写 conv_buf_param:wr_vld 单拍,无 rdy ----
    output reg                                wr_vld,       // 单拍:一行拼好,在这一行最后一拍到达的下一拍
    output reg [GRP_AW-1:0]                   wr_group,     // 这一行的组号,从 0 起依次加 1
    output reg [ROW_PAD-1:0]                  wr_row,       // 低 ROW_DW 位是真数据,高位是补位

    output                                    done          // 单拍:最后一组已写出
);
    localparam BEAT_AW = $clog2(BEATS_PER_GROUP);

    //=== 命令侧:公共读 DMA,一层:每组一条 BEATS_PER_GROUP 拍的读命令,偏移每组加一行(ROW_PAD / 8 字节) ===
    // ⚠ n_groups == 0 时最后一组永远等不到,命令发不完(下面的 done 同理永不出现)。只有 CHout = 0 才会这样;没有在仿真里试过。
    wire [15:0] cmd_groups = n_groups;  // 组数,补到 16 位
    localparam [31:0]                   ROW_BYTES = ROW_PAD / 8;          // 相邻两组的行在 DRAM 里差几个字节
    localparam [log2_AXI_BURST_LEN-1:0] CMD_LEN   = BEATS_PER_GROUP - 1;  // 每条命令的拍数 - 1
    common_dma_rd #(
        .LEN_W     (log2_AXI_BURST_LEN),
        .PIX_BYTES (AXI_DW / 8),
        .NLVL      (1),
        .BLVL      (-1),
        .CW        (16)
    ) u_cmd (
        .clk        (clk),
        .rst_n      (rst_n),
        .start      (start),
        .busy       (),
        .base       (param_base),
        .lvl_n      (cmd_groups),
        .lvl_stride (ROW_BYTES),
        .len_fix    (CMD_LEN),
        .rd_req_vld (rd_req_vld),
        .rd_req_rdy (rd_req_rdy),
        .rd_req_pkt (rd_req_pkt),
        .done       ()
    );

    //=== 响应侧:BEATS_PER_GROUP 拍拼成一行 ===
    assign rd_resp_rdy = 1'b1;                // 恒收:下游 parambuf 没有 rdy,本模块也就不反压 MCIF
    wire resp_fire = rd_resp_vld & rd_resp_rdy;

    reg  [BEAT_AW:0]   beat;        // 行内第几拍,0..BEATS_PER_GROUP-1(声明成 BEAT_AW+1 位,多一位)
    reg  [GRP_AW-1:0]  resp_group;  // 正在拼的那一行的组号
    reg  [ROW_PAD-1:0] row_acc;     // 已到的各拍;最高一拍也写进来但没人读(wr_row 直接取 rd_resp_pkt)
    wire               beat_last = (beat == BEATS_PER_GROUP - 1);

    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            beat <= 0; resp_group <= 0; row_acc <= 0; wr_vld <= 1'b0; wr_group <= 0; wr_row <= 0;
        end else begin
            wr_vld <= 1'b0;
            if (start) begin beat <= 0; resp_group <= 0; end
            if (resp_fire) begin
                // 低位先到:第 b 拍 → [AXI_DW*b +: AXI_DW]
                row_acc[AXI_DW*beat +: AXI_DW] <= rd_resp_pkt;
                if (beat_last) begin
                    beat <= 0;
                    wr_vld   <= 1'b1;
                    wr_group <= resp_group;
                    // 刚到的最后一拍 + 之前攒下的低几拍 = 完整一行
                    wr_row  <= {rd_resp_pkt, row_acc[ROW_PAD-AXI_DW-1:0]};
                    resp_group <= resp_group + 1'b1;
                end else
                    beat <= beat + 1'b1;
            end
        end

    //=== done + 调试探针 ===
    // done:最后一组那一行写出的同一拍
    assign done = wr_vld & (wr_group == n_groups - 1);

    // ILA dbg7:DMA 读侧——地址(param_base / 命令偏移)对不对 + 返回 beat 内容对不对。
    //   beat0 的 rd_resp_pkt[4:0]=shift[lane0] 该=24;param_base 该=0x81E0C6B0(L0)。
    `ACC_DBG_PROBE wire [31:0] dbg7_parambase = param_base;
    `ACC_DBG_PROBE wire [31:0] dbg7_cmdoff    = rd_req_pkt[31:0];  // 当前命令的字节偏移
    `ACC_DBG_PROBE wire [31:0] dbg7_resp_lo   = rd_resp_pkt[31:0];
    `ACC_DBG_PROBE wire        dbg7_resp_fire = rd_resp_vld & rd_resp_rdy;
    `ACC_DBG_PROBE wire        dbg7_req_fire  = rd_req_vld & rd_req_rdy;
    `ACC_DBG_PROBE wire [2:0]  dbg7_beat      = beat[2:0];

endmodule
