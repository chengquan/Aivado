`include "CONV_defines.vh"
//=================================================================
// dw_engine -- depthwise 卷积引擎:取数 FSM + 行缓冲 + 取窗 + 计算 FSM + 写回 skid FIFO。
//   一个 start 脉冲 = 一次调用,内部连算 NG 个通道组,每组 DW_LANES 个通道。
//
// 谁例化它:dw_shell(dw_shell.v 的 u_eng)、convdw_shell(ops/convdw/convdw_shell.v
//   的 u_dw_eng)、tb/tb_dw_engine.v。它例化 dw_mac_array(u_mac)。
//   全部在 clk 上;rst_n 低有效异步复位。三个存储器(linebuf / wbuf / pbuf)不带复位。
//
// 布局前提(与现有特征图布局一致,所以不需要任何通道重排):
//   通道组主序,组内行主序,每个"像素"打包 DW_LANES 个通道 = DW_LANES 字节 = 一拍 AXI。
//   DW_LANES=32、AXI_DW=256 时:1 像素 = 32B = 1 拍。
//   padding 两个方向都由本引擎补零:横向按 Px(窗口列落在 [0,Win) 之外),
//   纵向按 Py/Hin(输入行号落在 [0,Hin) 之外的行不去取,只把那个槽标成 slot_pad)。
//   Py=0 且 Hin 不小于要取的行数时没有行被判成 padding,等同于「纵向边界已经在数据里」的用法。
//
// 每个通道组依次取三样东西,全部经同一个 MCIF 读口,落点由 fetch_dest 选:
//   权重 KK 拍 → wbuf(第 k 拍 = 第 k 个 tap 的 DW_LANES 个权重);
//   requant 参数 PARAM_BEATS 拍 → pbuf(位序见 5 段的 shift_bus / bias_bus / mult_bus);
//   输入行 → linebuf[{槽号, 列}],槽号 = 行号低 LOG2_LBR 位。
//
// 数值:窗口内 K*K 个像素喂给 dw_mac_array,每通道独立加权和 + per-channel requant
//   (复用 common_core_requant,与 convint8 同一模块 → 逐位一致)。
//
// 接口:
//   配置    start 是一拍脉冲;其余配置输入是电平,整次调用期间必须保持不变。
//           done 是一拍脉冲(最后一个 nonposted 写的 wr_rsp_complete 回来之后)。
//           err 是电平:start 那拍 cfg_bad(Win>MAX_W、Win/Wout/Hout 为 0、in_base/out_base/
//           两个行步长不是每拍字节数的整数倍)就只置 err、不启动,done 不会来;下一次 start 清。
//   流输入  stream_mode=1 时输入行不走 MCIF,从 stream_vld/stream_dat 按拍落进行缓冲
//           (stream_vld & stream_rdy 同拍成交);权重/参数仍走 MCIF。stream_rdy 由行信用给出,
//           上游被它反压。stream_mode=0 时这三根线不参与。
//   MCIF 读 rd_req_pkt = {拍数-1, 基址, 字节偏移},rd_req_vld 保持到 rd_req_rdy;
//           rd_resp_rdy 恒 1(落点一拍收一项,不反压读回数据)。
//   MCIF 写 命令拍与数据拍共用 wr_req 口:wr_req_pkt 最高位 = 1 是命令拍
//           {1, 0…, nonposted, 拍数-1, 地址},否则低 AXI_DW 位是数据拍。
//           整次调用只有最后一块标 nonposted,wr_rsp_complete 是它落地的回执。
//
// 会改变行为的参数 / 宏:
//   DW_LANES  每拍并行通道数 = 每拍字节数。⚠ 默认值三处不同(这里 32、dw_mac_array 64、
//             dw_shell = 总线宽/8),实际值总由上层覆盖,别依赖默认。
//   K         核边长;MAX_W 支持的最大行宽(2 的幂);LB_ROWS 行缓冲槽数(2 的幂且 > K)。
//   PF_AHEAD  取数可领先计算几行,默认取宏 `DW_PF_AHEAD(5);0 = 退回串行。
//
// 延迟:comp_vld(寄存)→ 行缓冲同步读 1 拍(comp_vld_d = MAC 的 in_vld)→ dw_mac_array 2 拍,
//   comp_vld 到 mac_out_vld 共 3 拍。MAC 不能停,靠 skid FIFO + 信用(skid_room)保证不丢拍。
//
// 文件分段:
//   1. 常量与存储器(分页常量、行缓冲、wbuf / pbuf)
//   2. 取数侧:状态、4KB 切块、行信用、一笔传输覆盖几行
//   3. 计算侧:状态、写切块、rows_ready
//   4. 读回数据的落点(存储器写入 + 落点游标 + stream_rdy)
//   5. 取窗、参数拆位 → dw_mac_array
//   6. 写回:skid FIFO + 信用发射
//   7. 取数 FSM
//   8. 计算 FSM
//
//=== 结构:取数与计算【两个独立 FSM】,靠行信用互锁(delay-hiding)=================
// 为什么拆成两个:一行的计算只有 Wout 拍(112),而一次 burst 的 DDR 往返是几十到上百拍;
//   单状态机串行(读一行 → 等读完 → 算一行 → 写)会把往返全部暴露在关键路径上。
//   阵列不是瓶颈(一拍一像素),要做的是把取数延迟藏到计算后面:
//   fetch FSM  独占读口,只要还有信用就一直往前灌行(可以领先计算好几行);
//   comp  FSM  独占写口,等窗口要的 K 行到位就开算。
//   信用:fetch_row(下一个要取的行号)与 win_base_row(= oy*Sy,窗口最老那一行)之差 < FETCH_WIN。
//   PF_AHEAD=0 时 FETCH_WIN 退化成 K,取数必须全部完成计算才能开始 = 逐字回到串行版,
//     所以同一份代码就能做 A/B 对照,不用留两条路径。
//
// 两个让取模和地址都变免费的选择:
//   LB_ROWS 取 2 的幂(8)→ 槽号 = 行号低 3 位,不需要 mod K 的除法器;
//   MAX_W   取 2 的幂(128)→ 地址 = {槽号, 列} 拼接,不需要 slot*Win 的乘法器。
//   代价只是行缓冲从 3 行涨到 8 行(512→1024 项 × 256bit),BRAM 36→72,片上有 912 块。
//
// 读写同时访问 linebuf 是【安全的】:计算只读 [win_base_row, win_base_row+K) 这 K 行,
//   取数只写 fetch_row ≥ win_base_row+K 的行 —— 槽号不同 = 地址不同,BRAM 双口同拍读写不同地址没有问题。
//
//=== 实现约束(行为级 tb 看不出来,违反了要到综合 / 上板才暴露)========================
// ① 行缓冲深度由「支持的最大行宽 × 槽数」定,和地址位宽无关:按 `log2_W+2(=18)位地址开
//    是 2^18×256bit = 64Mbit,ZU9EG 只有 32.1Mbit,布不下。
// ② AXI 4KB:本设计【没有任何地方拆 burst】(mcif_rd_1r 把 len 直送 ARLEN),全靠各 DMA
//    自己只发「128 拍 = 4KB、偏移 4KB 整数倍」的 burst(与卷积的 BN 参数读命令相同)。一行 112 像素 = 3584B
//    从任意地址发出会跨 4KB 页 = 违反 AXI4 → 整条 fabric 卡死。读/写都按页边界切块。
// ③ 写完成同步:最后一个 burst 标 nonposted,用 wr_rsp_complete 同步(全项目约定)。
// ④ 16 位 % K 会综合出真除法器 —— 靠 LB_ROWS / MAX_W 取 2 的幂绕开。
// ⑤ MAC 是固定延迟【无背压】流水线,写 FIFO 只 4 深,满了那拍输出会静静丢掉 → skid FIFO + credit。
// ⑥ 行缓冲必须【同步读】:9 个异步读口 = 分布式 RAM 21.5k LUT;寄存输出后推成 BRAM。
// ⑦ CSR 前端的地址握手与响应【不能同拍】—— 见 common_axi_lite_xbar_1ton.v 文件头(互联 r_busy 会失步);生成的 dw_csr 照这个约定。
//=================================================================
`ifndef DW_PF_AHEAD
  `define DW_PF_AHEAD 5
`endif
module dw_engine #
(
    parameter DW_LANES = 32,                 // 每拍通道数 = 每拍字节数;默认 32,上层总会覆盖
    parameter K        = 3,                  // 核边长;不能超过 4(KX 只取 2 位)
    parameter KK       = K * K,              // 窗口 tap 数 = 每组权重拍数;不能超过 16(bufidx 4 位)
    parameter DAT_DW   = 8,                  // 一个像素 / 权重的位宽(INT8)
    parameter AXI_DW   = DW_LANES * DAT_DW,  // 一个像素一拍
    parameter MULT_DW  = 18,                 // requant 乘数位宽
    parameter BIAS_DW  = 16,                 // requant 偏置位宽;mult 的切位起点按 16 写死
    // 支持的最大行宽(像素)。【必须是 2 的幂】—— 地址靠 {槽号,列} 拼接。
    //   MobileNetV2 最宽的 depthwise 是 112 → 128 够用。Win > MAX_W 时置 err 拒算。
    parameter MAX_W = 128,  // 单位像素 = 行缓冲每槽的列数
    // 行缓冲槽数。【必须是 2 的幂】且 > K —— 槽号 = 行号低位,取模免费。
    parameter LB_ROWS = 8,  // 槽号 = 行号低 log2(LB_ROWS) 位
    // 取数可以领先「窗口当前需要的 K 行」多少行。0 = 退回串行(A/B 对照用)。
    parameter PF_AHEAD = `DW_PF_AHEAD,         // 默认取宏 `DW_PF_AHEAD(5)
    parameter LOG2_BL  = `log2_AXI_BURST_LEN,  // MCIF 包里拍数-1 字段的位宽(burst 128 → 7)
    parameter log2_W   = `log2_W,              // Win / Wout / 列计数的位宽(16)
    parameter log2_H   = `log2_H               // Hout / 行号计数的位宽(16)
)
(
    input                                clk,                                         // 时钟
    input                                rst_n,                                       // 复位,低有效

    // ---- 配置(由外层 CSR 壳给)----
    input                                start,                                       // 一拍脉冲,开始一次调用(来自寄存器组 reg0[0])
    output reg                           done,                                        // 一拍脉冲:最后一块写的 wr_rsp_complete 之后
    output reg                           err,                                         // 配置越界/未对齐:done 永不拉高(壳里的寄存器文件在起跑时就按 cfg_ok 拒了,到不了这里)
    output                               cfg_ok,                                      // = ~cfg_bad(组合):壳接 dw_csr 的 start_ok_i,不合法的配置起跑时就拒、置 err、不 busy
    input      [31:0]                    in_base,                                     // 第 0 组输入首地址;第 g 组 + g*ig_stride
    input      [31:0]                    out_base,                                    // 第 0 组输出首地址;第 g 组 + g*og_stride
    input      [31:0]                    wt_base,                                     // 第 0 组权重首地址(K*K 拍);第 g 组 + g*wg_stride
    input      [31:0]                    param_base,                                  // 第 0 组 requant 参数首地址;第 g 组 + g*pg_stride
    input      [log2_W-1:0]              Win,                                         // 输入宽(像素)
    input      [log2_W-1:0]              Wout,                                        // 输出宽(像素)
    input      [log2_H-1:0]              Hout,                                        // 输出高(行)
    input      [3:0]                     Sy,                                          // 步长(1 或 2)
    input      [3:0]                     Sx,                                          // 横向步长
    input      [3:0]                     Px,                                          // 横向 padding
    //=== 纵向 padding:算子自己补,上游就不必再清边界行 ===========================
    // 若靠「每张激活自带 1px 零边界」提供纵向 padding,CPU 每层都要给边界写零 ——
    // 板上差分测得 569,458 拍 = 5.69ms = 总时间的 32.8%,是最大的单项开销。
    // 所以按 Px 的同一套做法处理:输入行号落在 [0,Hin) 之外就补零,不去取那一行。
    // Py=0 时没有行被判成 padding(不写 reg18 的固件照常工作)。
    input      [3:0]                     Py,                                          // 纵向 padding(行)
    input      [31:0]                    Hin,                                         // 真实输入高度
    input                                relu,                                        // 1 = 输出过 ReLU
    input      [31:0]                    in_line_stride,                              // 一行输入的字节数 = Win*DW_LANES
    input      [31:0]                    out_line_stride,                             // 一行输出的字节数,须是每拍字节数的倍数
    // 多组:一次调用内部连算 NG 个通道组。单组调用约 1490 拍里只有约 330 拍在算(板上测得),
    //   七成是每调用开销(13 个 CSR 写 + 轮询 + 驱动),多组合成一次调用把它摊掉(224 次 → 17 次)。
    input      [15:0]                    NG,                                          // 一次调用连算几组;寄存器组已把 0 改成 1
    input      [31:0]                    ig_stride, og_stride, wg_stride, pg_stride,  // 组间字节步长:输入 / 输出 / 权重 / 参数

    // ---- 算子融合:激活行从【上游算子的输出流】来,不经 DRAM----
    //   stream_mode=0 时这三根线完全不参与(壳里 tie-off),行为与 DRAM 取数逐位一致。
    //   为什么能复用整套落点逻辑:落点本来就是"按拍落"的(rd_resp_vld 一拍一像素组),
    //   而 convint8 的输出流也是一拍 256-bit = 一像素 × 32 通道、按(组→行→列)出 ——
    //   同粒度同布局,只是数据来源换了。
    //   ⚠ 反压:stream_rdy 由【行信用】驱动(cred_rows),这和 MCIF 那条路共用同一个信用机制;
    //     上游卷积的写回本来就把 rdy 反压回数据源,所以不需要新协议。
    input                                stream_mode,                                 // 1 = 输入行从 stream_* 来(融合),0 = 走 MCIF
    input                                stream_vld,                                  // 上游这拍有一个输入像素
    input      [AXI_DW-1:0]              stream_dat,                                  // 一个输入像素:DW_LANES 个 INT8,第 c 通道在 [c*8 +: 8]
    output                               stream_rdy,                                  // 灌行且行信用够时为 1;vld & rdy 同拍成交

    // ---- MCIF 读 ----
    output reg                           rd_req_vld,                                  // 保持到 rd_req_rdy
    input                                rd_req_rdy,                                  // MCIF 读请求:就绪
    output     [LOG2_BL+32+32-1:0]       rd_req_pkt,                                  // {length, base, byte-offset}
    input                                rd_resp_vld,                                 // 一拍读回数据,按 fetch_dest 落进 wbuf / pbuf / linebuf
    output                               rd_resp_rdy,                                 // 恒 1,不反压读回数据
    input      [AXI_DW-1:0]              rd_resp_pkt,                                 // 一拍读回数据

    // ---- MCIF 写 ----
    output                               wr_req_vld,                                  // 有命令拍待发或 skid FIFO 非空
    input                                wr_req_rdy,                                  // MCIF 写请求(命令 / 数据):就绪
    output     [2+LOG2_BL+32+AXI_DW-1:0] wr_req_pkt,                                  // 最高位 1 = 命令拍 {1, 0…, nonposted, 拍数-1, 地址[31:0]};0 = 数据拍,低 AXI_DW 位
    input                                wr_rsp_complete                              // mcif_wr_1w 给:nonposted 那块最后一拍 W 握手的脉冲,不是 B
);

    //=== 1. 常量与存储器 ==========================================================
    // requant 参数一组占几拍:每 lane 5 位 shift + BIAS_DW 位 bias + MULT_DW 位 mult,向上取整到整拍。
    // ⚠ shift 的位宽 5 是字面量(这里、shift_bus、5 段的拆位、dw_mac_array 的 shift_i 都写死 5)。
    localparam PARAM_BEATS = ((DW_LANES * (MULT_DW + BIAS_DW + 5)) + AXI_DW - 1) / AXI_DW;

    // ---- AXI 分页常量:一拍多少字节、一页(4KB)多少拍 ----
    localparam BYTES_PER_BEAT      = AXI_DW / 8;              // 32
    localparam LOG2_BYTES_PER_BEAT = $clog2(BYTES_PER_BEAT);  // 5
    localparam PAGE_BEATS          = 4096 / BYTES_PER_BEAT;   // 一页的拍数:Tout 32 是 128,Tout 16 / 8 是 256 / 512
    localparam BEAT_CNT_W          = $clog2(PAGE_BEATS) + 2;  // 拍计数位宽(要装得下 PAGE_BEATS 本身)
    // 一笔最多几拍:MCIF 包里「拍数 − 1」字段只有 LOG2_BL 位(burst 128 → 7 位)。
    //   PAGE_BEATS 只在 Tout 32 时等于它;Tout 16 / 8 一页 256 / 512 拍,只按页切的话长度的高位被字段截掉
    //   (2026-12-10 冻结回归 D1,formal/README.md 前提 38)。所以每一笔再封顶到 BURST_MAX。
    //   PAGE_BEATS ≤ BURST_MAX 时(Tout 32 / 64)封顶的条件是常数 0,下面 rd_room / wr_room 就是原来的页内余量,电路不变。
    localparam BURST_MAX           = 1 << LOG2_BL;
    localparam CAP_BURST           = (PAGE_BEATS > BURST_MAX) ? 1 : 0;

    // ---- 行缓冲:LB_ROWS 槽 × MAX_W 列,地址 = {槽号, 列}(两者都是 2 的幂 → 拼接即可)----
    localparam LOG2_LBR  = $clog2(LB_ROWS);       // 3
    localparam LOG2_MAXW = $clog2(MAX_W);         // 7
    localparam LB_AW     = LOG2_LBR + LOG2_MAXW;  // 10 → 1024 项
    // 取数领先窗口的上限:既不能超过缓冲容量,也受 PF_AHEAD 限制
    localparam FETCH_WIN = ((K + PF_AHEAD) < LB_ROWS) ? (K + PF_AHEAD) : LB_ROWS;
    reg [AXI_DW-1:0] linebuf [0:(1<<LB_AW)-1];

    // ---------------- 权重 / 参数 ----------------
    reg [AXI_DW-1:0] wbuf [0:KK-1];
    reg [AXI_DW-1:0] pbuf [0:PARAM_BEATS-1];

    //=== 2. 取数侧(独占读口):状态、4KB 切块、行信用、一笔覆盖几行 ================
    // fetch_state:F_IDLE 等 start → F_ISS 发一块 burst → F_WAIT 数拍(本笔跨 4KB 页就回 F_ISS 发下一块)
    //   → F_NEXT 按 fetch_dest 推进(权重 → 参数 → 行)→ F_CHK 逐行决定:取完 / 跳过 padding 行 /
    //   等流 / 发下一笔 / 等信用 → F_FIN 等计算侧到 C_GNEXT 再换组 → F_DONE 等计算侧回 C_IDLE。
    // 三个行计数都是【行号】不是地址:fetch_row = 下一个要取的行(含纵向 padding 的行号),
    //   landed_rows = 已完整落地的行数,win_base_row = oy*Sy = 窗口最老一行。
    localparam F_IDLE = 0, F_ISS = 1, F_WAIT = 2, F_NEXT = 3, F_CHK = 4, F_FIN = 5, F_DONE = 6;
    localparam DEST_WT = 2'd0, DEST_PARAM = 2'd1, DEST_LINEBUF = 2'd2;
    reg  [2:0]            fetch_state;
    reg  [1:0]            fetch_dest;
    reg  [log2_H-1:0]     fetch_row;    // 下一个要取的输入行号(也 = 已取到的行数)
    reg  [log2_H-1:0]     rows_total;   // 本次调用总共要取多少输入行
    reg                   cfg_ready;    // 本组的权重+参数都进来了
    reg  [15:0]           fetch_grp;    // 取数侧的组号
    wire [31:0]           in_base_g = in_base    + fetch_grp * ig_stride;
    wire [31:0]           par_base_g = param_base + fetch_grp * pg_stride;
    reg  [31:0]           rd_base, rd_off;
    reg  [BEAT_CNT_W-1:0] rd_rem, cur_rd_len, beat_cnt;
    reg  [LOG2_BL-1:0]    req_len;
    reg  [31:0]           req_base, req_off;
    reg  [LOG2_LBR+1:0]   nrow_req;     // 本笔传输覆盖几行(发射时锁存,F_NEXT 据此推进 fetch_row)
    reg  [LOG2_LBR-1:0]   land_slot;    // 落点侧:当前落在哪个槽
    reg  [LOG2_MAXW-1:0]  land_col;     // 落点侧:行内列
    reg  [log2_H-1:0]     landed_rows;  // 落点侧:已完整落地的行数
    // 每个槽对应的输入行是不是 padding(行号 <0 或 >=Hin)。窗口读到它就补零。
    reg [LB_ROWS-1:0] slot_pad;  // 每槽:这一行是不是纵向 padding
    reg               pad_adv;   // 取数侧发的"跳过一个 padding 行"脉冲
    // 取数索引 fetch_row 是「含 padding 的行号」;真实输入行 = fetch_row - Py
    wire signed [log2_H:0]   src_row_s = $signed({1'b0, fetch_row}) - $signed({{(log2_H-3){1'b0}}, Py});
    wire                     row_is_pad = (src_row_s < 0) || (src_row_s >= $signed({1'b0, Hin[log2_H-1:0]}));
    wire        [log2_H-1:0] src_row = src_row_s[log2_H-1:0];
    reg         [3:0]        bufidx;  // wbuf/pbuf 写索引  ⚠ 4 位写死:KK 与 PARAM_BEATS 都不能超过 16

    wire [31:0]           rd_abs = rd_base + rd_off;
    wire [BEAT_CNT_W-1:0] rd_beats_to_page = PAGE_BEATS - rd_abs[11:LOG2_BYTES_PER_BEAT];  // 到页边界还剩几拍
    wire [BEAT_CNT_W-1:0] rd_room = (CAP_BURST && rd_beats_to_page > BURST_MAX) ? BURST_MAX : rd_beats_to_page;  // 再封顶到一笔的上限
    wire [BEAT_CNT_W-1:0] rd_len = (rd_rem < rd_room) ? rd_rem : rd_room;

    //=== 一笔传输覆盖多少行 ===========================================================
    // 一组的输入行在内存里是连续的,所以 n 行 = n*Win 拍的一整块,一笔传输发出。
    // 一行一笔时,7x7 那层 9 行要付 9 次 DDR 往返,而一行只有 7 拍数据(RLAT=0 时 427 拍、
    // RLAT=60 时 1497 拍,【71% 的引擎时间是纯延迟】);合成一笔后同样 9 行只付一次。
    // 跨页由 4KB 切块器切开,所以发射侧只需按整行计数,不需要对 Win 做除法/取模。
    //   Tout 16 / 8 时一笔合并读可以超过 BURST_MAX 拍(页内余量 256 / 512 拍),同样由切块器(rd_room)切成几笔,落点照常按拍推进。
    //   信用:发射位置最多到 win_base_row+FETCH_WIN,绝不能压到计算侧正在用的 [win_base_row, win_base_row+K)。
    wire [LOG2_LBR+1:0] cred_rows = (win_base_row + FETCH_WIN > fetch_row) ? (win_base_row + FETCH_WIN - fetch_row) : 0;
    wire [log2_H-1:0]   left_rows = (rows_total > fetch_row) ? (rows_total - fetch_row) : 0;
    // 还必须被「连续真实数据行」限住:一笔 burst 覆盖多行时,靠近末尾会一路读进
    //   纵向 padding 区,而那些行本该补零。逐行判 row_is_pad 挡不住它 —— 判的是起始行。
    //   (形状扫描 tb/sweep_dw_shapes.sh 覆盖这一点:win=56/28 的 s=1 组一笔多行;win=112 一笔只有 1 行,测不到。)
    wire [log2_H-1:0]   real_left = (Hin[log2_H-1:0] > src_row) ? (Hin[log2_H-1:0] - src_row) : 0;
    wire [LOG2_LBR+1:0] cap_left = (left_rows > LB_ROWS) ? cred_rows : left_rows[LOG2_LBR+1:0];
    wire [LOG2_LBR+1:0] cap_real = (real_left > LB_ROWS) ? cred_rows : real_left[LOG2_LBR+1:0];
    wire [LOG2_LBR+1:0] avail_rows_incl_pad = (cred_rows < cap_left) ? cred_rows : cap_left;
    wire [LOG2_LBR+1:0] avail_rows = (avail_rows_incl_pad  < cap_real) ? avail_rows_incl_pad  : cap_real;
    // 本笔起始地址到页边界还剩几拍(用来选最大整行数;单行就超页时退回按行请求,由切块器处理)
    // ⚠ 这里用的是 fetch_row,而真正发出去的读地址用 src_row = fetch_row - Py(F_CHK 里的 rd_off)。
    //   Py≠0 时页内余量是按差了 Py 行的地址估的。只影响「一笔塞几行」的划分:真正发 burst 时
    //   切块器按 rd_base+rd_off 的真实地址再切一次,所以读出的数据不受影响。是否有意未核实。
    wire [31:0]           row_abs = in_base_g + fetch_row * in_line_stride;
    wire [BEAT_CNT_W-1:0] row_beats_to_page = PAGE_BEATS - row_abs[11:LOG2_BYTES_PER_BEAT];
    // avail_rows 最多 LB_ROWS(8),试 8 次就够 —— 选能整块塞进本页的最大行数
    // (第三个条件 <= PAGE_BEATS 已被第二个蕴含:row_beats_to_page 本身不超过 PAGE_BEATS。)
    reg [LOG2_LBR+1:0] nrow_sel;
    integer nn;
    always @(*) begin
        nrow_sel = 0;
        for (nn = 1; nn <= LB_ROWS; nn = nn + 1)
            if (nn <= avail_rows && (nn * Win) <= row_beats_to_page && (nn * Win) <= PAGE_BEATS)
                nrow_sel = nn[LOG2_LBR+1:0];
    end
    // 多行合并读按 Win 拍一行【连续】读,只有行步长紧凑(in_line_stride = Win*每拍字节)时才对;
    //   不紧凑(行之间留空)就退回一笔一行,单行那一笔照常用 in_line_stride(formal/AivadoFormal/DwFetch.lean 的 merged_read_wrong)。
    wire                  rows_packed = (in_line_stride == Win * BYTES_PER_BEAT);
    wire [LOG2_LBR+1:0]   nrow_go = (nrow_sel != 0 && rows_packed) ? nrow_sel : {{LOG2_LBR{1'b0}}, 1'b1};
    wire [BEAT_CNT_W-1:0] nbeat_go = nrow_go * Win[LOG2_MAXW:0];

    //=== 3. 计算侧(独占写口):状态、写切块、rows_ready ===========================
    // comp_state:C_IDLE 等 start → C_WAIT 等 rows_ready → C_WCMD 出一条写命令(按 4KB 页切块)
    //   → C_COMP 命令拍被收走后按信用发射像素,本块数据全被写口收走后回 C_WCMD 或去 C_ADV
    //   → C_ADV 换下一输出行(oy+1、win_base_row+Sy)→ … → C_GNEXT 换组 → C_WRSP 等写完成 → C_DONE。
    localparam C_IDLE = 0, C_WAIT = 1, C_WCMD = 2, C_COMP = 3, C_ADV = 4, C_GNEXT = 5, C_WRSP = 6, C_DONE = 7;
    reg  [2:0]            comp_state;
    reg  [log2_H-1:0]     oy, win_base_row;                       // win_base_row = oy*Sy = 窗口最老那一行的行号
    reg  [15:0]           comp_grp;                               // 计算侧的组号(与 fetch_grp 同步推进:一组算完才换下一组)
    wire [31:0]           out_base_g = out_base + comp_grp * og_stride;
    reg  [log2_W-1:0]     ox;
    reg  [31:0]           wr_off;
    reg  [BEAT_CNT_W-1:0] wr_rem, wr_chunk_len, wr_chunk_ack_cnt, wr_chunk_launch_cnt;
    reg                   wr_complete_seen;
    wire [LOG2_LBR-1:0]   row_head = win_base_row[LOG2_LBR-1:0];  // 槽号 = 行号低位(免费取模)

    wire [31:0]           wr_abs = out_base_g + wr_off;
    wire [BEAT_CNT_W-1:0] wr_beats_to_page = PAGE_BEATS - wr_abs[11:LOG2_BYTES_PER_BEAT];
    wire [BEAT_CNT_W-1:0] wr_room = (CAP_BURST && wr_beats_to_page > BURST_MAX) ? BURST_MAX : wr_beats_to_page;  // 同读侧
    wire [BEAT_CNT_W-1:0] wr_len = (wr_rem < wr_room) ? wr_rem : wr_room;

    // 计算可以开跑的条件:权重/参数就位,且窗口要的 K 行都已灌进缓冲
    wire rows_ready = cfg_ready && ((landed_rows - win_base_row) >= K);  // 用【已落地】行数,不是已请求

    assign rd_req_pkt = {req_len, req_base, req_off};
    assign rd_resp_rdy = 1'b1;                           // 落点恒可写(一拍一项)

    //=== 4. 读回数据的落点:存储器写入 + 落点游标 + stream_rdy ====================
    // 一个 burst 可以横跨多行:落点只靠「列计数到 Win 就翻到下一个槽」推进,
    //   不需要对 Win 做除法/取模。landed_rows = 已经【完整落地】的行数(计算侧的就绪判据用它),
    //   和发射侧的 fetch_row 分开 —— 一个 burst 可能只覆盖半行,两者不同步。
    // ⚠【存储器写入必须单独一个不带复位的 always 块】。把它和 land_slot/land_col/landed_rows 的异步复位
    //   写在同一个 always @(posedge clk or negedge rst_n) 里,Vivado 就推不出 RAM:
    //     ERROR [Synth 8-3391] Unable to infer a block/distributed RAM ...
    //     Failed to dissolve the memory into bits because the number of bits (262144) is too large
    //   —— 它会退而求其次想把 256Kb 摊成触发器,然后直接报错。仿真完全看不出来。
    // 落点数据源二选一:权重/参数恒走 MCIF(融合只换激活来源);激活行在 stream_mode 下走流。
    wire              lb_take = stream_mode & (fetch_dest == DEST_LINEBUF) ? (stream_vld & stream_rdy) : rd_resp_vld;
    wire [AXI_DW-1:0] lb_dat = stream_mode & (fetch_dest == DEST_LINEBUF) ? stream_dat : rd_resp_pkt;
    // 一行落满 → 给取数 FSM 一个"这一行到齐了"的脉冲(stream_mode 下 fetch_row 靠它推进)
    wire row_done_s = lb_take & (fetch_dest == DEST_LINEBUF) & (land_col == Win[LOG2_MAXW-1:0] - 1'b1);
    // 上游只在"本层还要真实行、且信用没用完"时才被允许推数据
    //   ⚠ 必须排掉 pad_adv 那一拍:pad_adv 是【寄存器脉冲】(F_CHK 判定 padding 行的下一拍才高),
    //     而那时 fetch_row 已经前进到真实行、row_is_pad 组合地变 0 → stream_rdy 会拉高、上游同拍推数;
    //     可落点块的优先级是 `else if (pad_adv)` 在前,那一拍【游标不推进】,
    //     而存储器写入块是无条件按 lb_take 写的 → 这一拍数据静默丢失。
    //     症状是一层的最后一两行永远等不到数据(fetch_row 停在 14/16,正好差 1 拍)。
    //     和"MAC 无背压、写 FIFO 满了那拍输出静静丢掉"是同一类:接受信号与游标不一致。
    assign stream_rdy = stream_mode & (fetch_dest == DEST_LINEBUF) & cfg_ready
                        & (fetch_row < rows_total) & ~row_is_pad & ~pad_adv
    //   ⚠ 流路必须比 MCIF 路【多留一行余量】(cred_rows>1 而不是 !=0):
    //     信用是用 fetch_row 算的,而 fetch_row 在 row_done_s 的【下一拍】才更新,于是有一拍用着旧 fetch_row 的窗口、
    //     会多放进一行;FETCH_WIN==LB_ROWS(PF_AHEAD=5 时正好 8==8)时那一行就落到计算侧
    //     还在读的槽上。MCIF 路有几十拍读延迟,永远碰不到这一拍;流路零延迟每次都碰上。
    //     只留 1 行时:PF_AHEAD=1/2/3(FETCH_WIN=4/5/6)全过,=5(FETCH_WIN=8)错 57/6272,
    //     错点全在 oy=7(缓冲首次回绕)的最后两列 —— 正是被覆盖的那一行参与的窗口。
                        & (cred_rows > 1);
    //   padding 行在 F_CHK 也要等 cred_rows 不为 0(见那里的说明);否则多留的这一行只盖得住「紧跟着一行 padding」,
    //     底部两行 padding(Py = 2)时第二行会落在窗口最老一行的槽上(lb_stream_two_pads_collide,formal/README.md)。

    always @(posedge clk) begin
        if (lb_take) begin
            case (fetch_dest)
                DEST_WT:    wbuf[bufidx] <= lb_dat;
                DEST_PARAM:   pbuf[bufidx] <= lb_dat;
                default: linebuf[{land_slot, land_col}] <= lb_dat;
            endcase
        end
    end

    // 落点游标(带复位,但不碰存储器本身)
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin land_slot <= 0; land_col <= 0; landed_rows <= 0; slot_pad <= 0; end
        else begin
            // 换组必须把落点计数清零:每组都从行 0、槽 0 重新开始。取权重/参数那段时间
            //   fetch_dest != DEST_LINEBUF,正好是每组开头,拿它当复位窗口。
            //   漏了它:第 2 组的行落进上一组残留的槽位 —— 第 1 组全对、第 2 组全错。
            //   tb 里【每组的数据都不一样】才测得出来;各组共用一份数据时这个错会静默通过。
            // ⚠ 复位和推进必须【并列】,不能写成 else if:那样 fetch_dest!=DEST_LINEBUF 时会把
            //   推进整个挡掉,NG=1 就全错。
            if (fetch_dest != DEST_LINEBUF) begin land_slot <= 0; land_col <= 0; landed_rows <= 0; end
            // 纵向 padding 行:不占一次 DDR 往返,只把槽标记成"补零"并往前走一行。
            //   land_slot/land_col/landed_rows/slot_pad 只在这个块里被驱动(取数侧只发 pad_adv 脉冲),
            //   否则就是多驱动。
            else if (pad_adv) begin
                slot_pad[land_slot] <= 1'b1;
                land_col  <= 0;
                land_slot <= land_slot + 1'b1;
                landed_rows    <= landed_rows + 1'b1;
            end
            else if (lb_take) begin
                if (land_col == Win[LOG2_MAXW-1:0] - 1'b1) begin
                    slot_pad[land_slot] <= 1'b0;    // 真实数据行:清掉 padding 标记
                    land_col  <= 0;
                    land_slot <= land_slot + 1'b1;      // LB_ROWS 是 2 的幂 → 截位即环回
                    landed_rows    <= landed_rows + 1'b1;         // 这一行完整了
                end else land_col <= land_col + 1'b1;
            end
        end
    end

    //=== 5. 取窗、参数拆位 → dw_mac_array ========================================
    // comp_vld 是寄存器,拉高时 ox 已自增 → 窗口必须用【滞后一拍】的 ox_d。
    reg [log2_W-1:0] ox_d;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) ox_d <= 0; else ox_d <= ox;

    // ---------------- 取窗口喂 dw_mac_array ----------------
    wire [DW_LANES*KK*DAT_DW-1:0] win_bus;
    wire [DW_LANES*KK*DAT_DW-1:0] wt_bus;
    genvar gk, gc;
    generate
        for (gk = 0; gk < KK; gk = gk + 1) begin : gw
            localparam integer KY = gk / K;
            localparam integer KX = gk % K;
            // 槽号 = (row_head + KY) mod LB_ROWS —— LB_ROWS 是 2 的幂,截位即取模
            wire [LOG2_LBR-1:0] slot = row_head + KY[LOG2_LBR-1:0];
            // 列可能因 Px 落到图外 → 补零(纵向 padding 走另一条路:槽上的 slot_pad 标记,见下面 oob_q)
            // ⚠ KX[1:0] 只取 2 位:K 不能超过 4。
            wire signed [LB_AW+2:0] col = $signed({1'b0, ox_d}) * $signed({1'b0, Sx})
                                        + $signed({{LB_AW{1'b0}}, KX[1:0]})
                                        - $signed({{LB_AW{1'b0}}, Px});
            wire col_oob = (col < 0) || (col >= $signed({3'b0, Win}));
            // 地址 = {槽号, 列}:MAX_W 是 2 的幂,不需要 slot*Win 的乘法器
            wire [LB_AW-1:0] lb_raddr = {slot, col[LOG2_MAXW-1:0]};
            // 同步读:异步读会落成分布式 RAM(约 21.5k LUT);寄存输出后推成 BRAM。
            //   代价是窗口数据晚一拍 → in_vld 用 comp_vld_d。
            reg [AXI_DW-1:0] px_q;
            reg              oob_q;
            always @(posedge clk) begin
                px_q  <= linebuf[lb_raddr];
                // 横向越界(Px)或这一行本身就是纵向 padding(Py)→ 都补零
                oob_q <= col_oob | slot_pad[slot];
            end
            wire [AXI_DW-1:0] px = oob_q ? {AXI_DW{1'b0}} : px_q;
            wire [AXI_DW-1:0] wt_tap = wbuf[gk];
            for (gc = 0; gc < DW_LANES; gc = gc + 1) begin : gc_
                assign win_bus[(gc*KK + gk)*DAT_DW +: DAT_DW] = px[gc*DAT_DW +: DAT_DW];
                assign wt_bus [(gc*KK + gk)*DAT_DW +: DAT_DW] = wt_tap[gc*DAT_DW +: DAT_DW];
            end
        end
    endgenerate

    // per-channel 参数按 convint8 parambuf 的位序切出来:
    //   pbuf 各拍首尾相接成 prow,从低位起依次是 DW_LANES 个 shift(各 5 位)、DW_LANES 个 bias、DW_LANES 个 mult。
    // ⚠ mult 的起点写成 DW_LANES*21,21 = 5 + 16 是按 BIAS_DW=16 写死的;改 BIAS_DW 而不改这里会切错位。
    wire [DW_LANES*MULT_DW-1:0]   mult_bus;
    wire [DW_LANES*BIAS_DW-1:0]   bias_bus;
    wire [DW_LANES*5-1:0]         shift_bus;
    wire [PARAM_BEATS*AXI_DW-1:0] prow;
    generate
        for (gk = 0; gk < PARAM_BEATS; gk = gk + 1) begin : pb
            assign prow[gk*AXI_DW +: AXI_DW] = pbuf[gk];
        end
        for (gc = 0; gc < DW_LANES; gc = gc + 1) begin : pc_
            assign shift_bus[gc*5       +: 5      ] = prow[                       5*gc +: 5];
            assign bias_bus [gc*BIAS_DW +: BIAS_DW] = prow[DW_LANES*5      + BIAS_DW*gc +: BIAS_DW];
            assign mult_bus [gc*MULT_DW +: MULT_DW] = prow[DW_LANES*21     + MULT_DW*gc +: MULT_DW];
        end
    endgenerate

    reg comp_vld;
    reg comp_vld_d;  // 同步读晚一拍 → in_vld 也晚一拍
    always @(posedge clk or negedge rst_n)
        if (~rst_n) comp_vld_d <= 1'b0; else comp_vld_d <= comp_vld;
    wire                       mac_out_vld;
    wire [DW_LANES*DAT_DW-1:0] mac_out;
    dw_mac_array #(.DW_LANES(DW_LANES), .K(K), .DAT_DW(DAT_DW),
                   .MULT_DW (MULT_DW), .BIAS_DW(BIAS_DW)) u_mac (
                   .clk     (clk),
                   .rst_n   (rst_n),
                   .in_vld  (comp_vld_d),
                   .win     (win_bus),
                   .wt      (wt_bus),
                   .mult_i  (mult_bus),
                   .bias_i  (bias_bus),
                   .shift_i (shift_bus),
                   .relu    (relu),
                   .out_vld (mac_out_vld),
                   .out     (mac_out));

    //=== 6. 写回:skid FIFO + credit 发射 ========================================
    // mcif_wr_1w 的写数据 FIFO 只有 4 深,满了 wr_req_rdy 就掉;而 MAC 是固定延迟、
    // 【没有背压】的流水线 —— 直接 wr_req_vld=mac_out_vld 会在 rdy 掉时把那拍静静丢掉。
    // 做法:mac_out 先进 skid_fifo;发射一个像素的条件是 skid_cnt + inflight < SKID_DEPTH-1(skid_room)。
    // ⚠ 指针 4 位、下标取 [2:0]、inflight 3 位,都和 SKID_DEPTH=8 绑死;改深度要一起改。
    reg               wcmd_pend, wcmd_np;
    reg [31:0]        wcmd_addr;
    reg [LOG2_BL-1:0] wcmd_len;
    localparam SKID_DEPTH = 8;
    reg  [AXI_DW-1:0] skid_fifo [0:SKID_DEPTH-1];
    reg  [3:0]        skid_wp, skid_rp;
    reg  [2:0]        inflight;  // 已发射未出 MAC 的拍数(comp_vld→mac_out_vld 是 3 拍)
    wire [3:0]        skid_cnt = skid_wp - skid_rp;
    wire              skid_empty = (skid_wp == skid_rp);
    wire              skid_room = ((skid_cnt + {1'b0, inflight}) < (SKID_DEPTH - 1));

    wire [2+LOG2_BL+32+AXI_DW-1:0] wcmd_pkt = {1'b1, {AXI_DW{1'b0}}, wcmd_np, wcmd_len, wcmd_addr};
    wire [2+LOG2_BL+32+AXI_DW-1:0] wdat_pkt = {{(2+LOG2_BL+32){1'b0}}, skid_fifo[skid_rp[2:0]]};
    assign wr_req_vld = wcmd_pend | ~skid_empty;
    assign wr_req_pkt = wcmd_pend ? wcmd_pkt : wdat_pkt;
    wire wdat_ack = ~wcmd_pend & ~skid_empty & wr_req_rdy;

    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            skid_wp <= 0; skid_rp <= 0; inflight <= 0;
        end else begin
            if (mac_out_vld) begin skid_fifo[skid_wp[2:0]] <= mac_out; skid_wp <= skid_wp + 1'b1; end
            if (wdat_ack)    skid_rp <= skid_rp + 1'b1;
            case ({comp_vld, mac_out_vld})
                2'b10: inflight <= inflight + 1'b1;
                2'b01: inflight <= inflight - 1'b1;
                default: ;
            endcase
        end
    end

    // ---- 启动前的配置检查:装不下就【不算】,而不是算错 ----
    wire cfg_bad = (Win > MAX_W) || (Win == 0) || (Wout == 0) || (Hout == 0)
                 || (|in_base[LOG2_BYTES_PER_BEAT-1:0])        || (|out_base[LOG2_BYTES_PER_BEAT-1:0])
                 || (|in_line_stride[LOG2_BYTES_PER_BEAT-1:0]) || (|out_line_stride[LOG2_BYTES_PER_BEAT-1:0])
                 // 融合时一次调用有多组、而一组的像素多于一条(DW_LANES 个)就不支持:conv 按「像素条在外、输出组在内」出数,
                 //   dw 按组主序收,两组的像素在流里交替(formal/AivadoFormal/DwFetch.lean 的 fuse_order_*)。
                 //   交付固件融合时一次只算一组,碰不到;单组、或一组只有一条像素时次序一致。
                 || (stream_mode && (NG != 16'd1) && ({16'd0, Win} * Hin[15:0] > DW_LANES));
    assign cfg_ok = ~cfg_bad;

    //=== 7. 取数 FSM ============================================================
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            fetch_state <= F_IDLE; rd_req_vld <= 1'b0; fetch_dest <= DEST_WT; err <= 1'b0;
            fetch_row <= 0; nrow_req <= 1; bufidx <= 0; beat_cnt <= 0; cfg_ready <= 1'b0; pad_adv <= 1'b0;
        end else begin
            pad_adv <= 1'b0;
            case (fetch_state)
            F_IDLE: if (start) begin
                        err <= 1'b0; cfg_ready <= 1'b0; fetch_row <= 0; nrow_req <= 1; bufidx <= 0;
                        rows_total <= (Hout - 1'b1) * Sy + K;
                        fetch_grp <= 0;
                        if (cfg_bad) err <= 1'b1;          // done 永不拉高 → 固件报 timeout
                        else begin
                            fetch_dest    <= DEST_WT;
                            rd_base <= wt_base; rd_off <= 0; rd_rem <= KK;
                            fetch_state     <= F_ISS;
                        end
                    end
            // 按 4KB 页切块发 burst
            F_ISS:  begin
                        req_base   <= rd_base;
                        req_off    <= rd_off;
                        req_len    <= rd_len - 1'b1;     // 先减再截:rd_len 可以是 128
                        beat_cnt   <= 0;
                        cur_rd_len <= rd_len;
                        rd_req_vld <= 1'b1;
                        fetch_state        <= F_WAIT;
                    end
            F_WAIT: begin
                        if (rd_req_vld & rd_req_rdy) rd_req_vld <= 1'b0;
                        if (rd_resp_vld) begin
                            beat_cnt <= beat_cnt + 1'b1;
                            if (fetch_dest != DEST_LINEBUF) bufidx <= bufidx + 1'b1;  // 落点列计数在 land_col 那边
                            if (beat_cnt == cur_rd_len - 1'b1) begin
                                if (rd_rem > cur_rd_len) begin      // 本笔还有后续块(跨 4KB 页)
                                    rd_rem <= rd_rem - cur_rd_len;
                                    rd_off <= rd_off + (cur_rd_len << LOG2_BYTES_PER_BEAT);
                                    fetch_state    <= F_ISS;
                                end else fetch_state <= F_NEXT;
                            end
                        end
                    end
            F_NEXT: case (fetch_dest)
                    DEST_WT:  begin                                  // 权重齐了 → 取参数
                               fetch_dest    <= DEST_PARAM;
                               rd_base <= par_base_g; rd_off <= 0; rd_rem <= PARAM_BEATS;
                               bufidx  <= 0;
                               fetch_state     <= F_ISS;
                           end
                    DEST_PARAM: begin                                  // 参数齐了 → 开始灌行
                               fetch_dest      <= DEST_LINEBUF;
                               cfg_ready <= 1'b1;
                               fetch_row        <= 0;
                               fetch_state       <= F_CHK;
                           end
                    default: begin
                               fetch_row  <= fetch_row + nrow_req;   // 本笔覆盖 nrow_req 整行
                               fetch_state <= F_CHK;
                           end
                    endcase
            // 信用检查:还有行要取、且没跑得离计算太远,就继续灌
            // 一次请求【尽可能多的行】:一组的输入行在内存里是连续的,所以 n 行 = n*Win 拍
            //   的一整块,只付一次 DDR 往返(原因见第 2 段「一笔传输覆盖多少行」)。
            //   超页的部分由 4KB 切块逻辑切开。
            F_CHK:  if (fetch_row >= rows_total) fetch_state <= F_FIN;
                    // 越界行(纵向 padding)不去取:只标记槽位并推进,省掉一次 DDR 往返
                    // padding 行也要等行信用(下面第一个 else if,和取真实行那一支查 avail_rows 对称):
                    //   取数把信用用完、紧接着碰到 padding 行时(fetch_row = win_base_row + FETCH_WIN),这一行会落进槽
                    //   fetch_row mod LB_ROWS;FETCH_WIN = LB_ROWS = 8 时那正是窗口最老一行(win_base_row)所在的槽 ——
                    //   该槽被标成补零,窗口这一输出行还没发射的像素就按 0 算了那一行(输出错而不超时)。
                    //   只有底部的 padding 行、输入不少于 8 行、取数比计算先到(DRAM 往返短,或写侧被反压)时碰得到。
                    //   不等信用必撞:formal/AivadoFormal/Depthwise.lean 的 dw_pad_no_credit_collides,仿真复现 formal/cosim/run_dw.sh;
                    //   等信用后任何时序都不撞:lb_fixed_safe,完成时间不变;Py = 2 的情形仿真也不撞。
                    //   融合壳 convdw_shell 里 dw 独立跑(reg19 = 2)也走这一支,ops/convdw/tb/tb_convdw_fuse.v 换上读延迟 / 写停顿
                    //   可调的 DRAM 覆盖它。流模式另给真实行多留一行余量(stream_rdy 的 cred_rows > 1):lb_stream_safe_run;
                    //   跑法 formal/cosim/run_fuseq.sh,说明见 formal/README.md。
                    else if (row_is_pad && cred_rows == 0) begin
                        // padding 行也要等行信用:什么都不做,原地等
                    end
                    else if (row_is_pad) begin
                        pad_adv <= 1'b1;            // 只发脉冲;landed_rows/land_slot/slot_pad 归落点块推进
                        fetch_row      <= fetch_row + 1'b1;
                    end
                    // 融合模式:激活不从 DRAM 取,原地等上游把一行推完(stream_rdy 已经在管信用)
                    else if (stream_mode) begin
                        if (row_done_s) fetch_row <= fetch_row + 1'b1;
                    end
                    else if (avail_rows != 0) begin
                        rd_base  <= in_base_g;
                        rd_off   <= src_row * in_line_stride;
                        rd_rem   <= nbeat_go;       // n 行一笔;跨页由切块器再切
                        nrow_req <= nrow_go;
                        fetch_state      <= F_ISS;
                    end
                    // 否则原地等计算腾出信用(win_base_row 前进)
            // 本组的行取完了:等计算侧把这一组算完,再换下一组重新取权重/参数
            F_FIN:  if (comp_state == C_GNEXT) begin
                        if (fetch_grp + 1'b1 < NG) begin
                            fetch_grp        <= fetch_grp + 1'b1;
                            cfg_ready <= 1'b0;      // 新组要重新灌权重+参数
                            fetch_dest      <= DEST_WT;
                            rd_base   <= wt_base + (fetch_grp + 1'b1) * wg_stride;
                            rd_off    <= 0; rd_rem <= KK; bufidx <= 0;
                            fetch_row        <= 0;
                            fetch_state       <= F_ISS;
                        end else fetch_state <= F_DONE;
                    end
            F_DONE: if (comp_state == C_IDLE && ~start) fetch_state <= F_IDLE;   // 等本次调用收尾
            default: fetch_state <= F_IDLE;
            endcase
        end
    end

    //=== 8. 计算 FSM ============================================================
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            comp_state <= C_IDLE; done <= 1'b0; comp_vld <= 1'b0;
            oy <= 0; win_base_row <= 0; ox <= 0; wcmd_pend <= 1'b0; wcmd_np <= 1'b0;
            wr_complete_seen <= 1'b0; wr_chunk_ack_cnt <= 0; wr_chunk_launch_cnt <= 0;
        end else begin
            done <= 1'b0; comp_vld <= 1'b0;
            if (wr_rsp_complete) wr_complete_seen <= 1'b1;
            // 数「真的被写通道收走」的拍,不是「MAC 吐出来」的拍 —— 中间隔着 skid FIFO
            if (wdat_ack)        wr_chunk_ack_cnt <= wr_chunk_ack_cnt + 1'b1;

            case (comp_state)
            C_IDLE: if (start && !cfg_bad) begin
                        oy <= 0; win_base_row <= 0; ox <= 0; wr_complete_seen <= 1'b0; comp_grp <= 0;
                        comp_state <= C_WAIT;
                    end
            C_WAIT: if (rows_ready) begin                  // 窗口要的 K 行到位了
                        ox     <= 0;
                        wr_off <= oy * out_line_stride;
                        wr_rem <= Wout;
                        comp_state    <= C_WCMD;
                    end
            // 写:每块一条命令拍,整次调用的最后一块标 nonposted
            C_WCMD: begin
                        wcmd_addr <= out_base_g + wr_off;
                        wcmd_len  <= wr_len - 1'b1;
                        // nonposted 只标【最后一组 × 最后一行 × 最后一块】:它是整次调用的
                        //   写完成同步点,提前标会让 done 早于实际写落地。
                        wcmd_np   <= (comp_grp == NG - 1) && (oy == Hout - 1) && (wr_rem <= wr_len);
                        wcmd_pend <= 1'b1;
                        wr_chunk_len    <= wr_len;
                        wr_chunk_ack_cnt  <= 0;
                        wr_chunk_launch_cnt       <= 0;
                        wr_off    <= wr_off + (wr_len << LOG2_BYTES_PER_BEAT);
                        wr_rem    <= wr_rem - wr_len;
                        comp_state       <= C_COMP;
                    end
            C_COMP: begin
                        if (wcmd_pend) begin
                            if (wr_req_rdy) wcmd_pend <= 1'b0;
                        end else if (wr_chunk_launch_cnt != wr_chunk_len && skid_room) begin
                            comp_vld <= 1'b1;                 // 有位置才敢发射
                            wr_chunk_launch_cnt <= wr_chunk_launch_cnt + 1'b1;
                            ox  <= ox + 1'b1;                 // ox 跨块连续
                        end else if (wr_chunk_ack_cnt == wr_chunk_len) begin
                            // 本块数据全推出去才动:命令拍和数据拍共用一个 wr_req 端口
                            if (wr_rem == 0) comp_state <= C_ADV;
                            else             comp_state <= C_WCMD;
                        end
                    end
            C_ADV:  if (oy == Hout - 1) comp_state <= C_GNEXT;   // 本组算完
                    else begin
                        oy   <= oy + 1'b1;
                        win_base_row <= win_base_row + Sy;                    // 退休 Sy 行 → 取数侧拿到信用
                        comp_state  <= C_WAIT;
                    end
            // 换组:取数侧看到 C_GNEXT 才去灌下一组的权重/参数(它需要一整组的缓冲重置)
            C_GNEXT: if (comp_grp + 1'b1 < NG) begin
                        comp_grp   <= comp_grp + 1'b1;
                        oy   <= 0; win_base_row <= 0; ox <= 0;
                        comp_state  <= C_WAIT;
                     end else comp_state <= C_WRSP;
            C_WRSP: if (wr_complete_seen) comp_state <= C_DONE;              // 等最后一个 nonposted 落地
            C_DONE: begin done <= 1'b1; comp_state <= C_IDLE; end
            default: comp_state <= C_IDLE;
            endcase
        end
    end

endmodule
