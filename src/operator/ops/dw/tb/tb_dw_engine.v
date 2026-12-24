`timescale 1ns/1ps
`include "CONV_defines.vh"
//=================================================================
// tb_dw_engine -- 整层 depthwise 的逐位对拍(带行为级内存,不接 AXI)。
//   直接实现 MCIF 的 rd_req/rd_resp 与 wr_req 协议,把 dw_engine 当黑盒驱动,
//   golden 用独立整数算法算整层,逐字节比。
//   跑法:bash src/operator/ops/dw/tb/run_dw_engine.sh
//
// 扩到「板上真形状」:
//   - 参数化 Px(MobileNetV2 的 17 个 depthwise 层【全都】是 k=3 p=1)。
//   - 宽度开到 112(最宽的那层):只跑窄形状时行缓冲深度的错误测不出来。
//   - TB_BOFF 把所有 base 推离 4KB 边界,逼引擎真的去切 burst:一行 112 拍 = 3584B,
//     跨页时必须拆成两条 burst,拆完地址还得接得上。这是行为级内存唯一能验的那一半。
//
// 形状约定(与固件一致):
//   纵向:TB_PY=0(默认)时边界行已经在数据里,tb 直接给 HIN = (HOUT-1)*S+K 行;
//         TB_PY=1 时内存里只放真实行(HIN_R = HIN - 2*PY - HCUT 行),边界由引擎按 Py/Hin 补零。
//   横向 padding 由引擎按 Px 补零 → WOUT = (WIN + 2*Px - K)/S + 1。
//=================================================================
module tb_dw_engine;

`ifndef TB_WIN
  `define TB_WIN 8
`endif
`ifndef TB_HOUT
  `define TB_HOUT 6
`endif
`ifndef TB_S
  `define TB_S 1
`endif
`ifndef TB_PX
  `define TB_PX 0
`endif
`ifndef TB_BOFF
  `define TB_BOFF 0
`endif
// TB_STALL:给读/写通道加随机背压。板上写 FIFO 一满 wr_req_rdy 就掉,而 MAC 是
//   固定延迟、【没有背压】的流水线 —— skid FIFO 就是为这个场景加的,不压根本验不到它。
//   dram128 是串行接写、压力形态跟真 DDR4 差很远,所以这一档必须自己造。
`ifndef TB_STALL
  `define TB_STALL 0
`endif
// TB_RLAT:读请求到第一拍数据的往返延迟(拍)。板上 DDR4 是几十到上百拍,
//   而 delay-hiding 要藏的【正是这个】。读模型若收到请求下一拍就回数据(≈ 零延迟),
//   拿它去选预取深度等于没测:会得出"1 行就够"的假结论。默认给 60 拍,贴近真 DDR。
`ifndef TB_RLAT
  `define TB_RLAT 60
`endif
// TB_NG:一次调用算几个通道组。单组过了【不代表】组循环对 —— 组间基址推进、
//   缓冲/信用重置、nonposted 只标最后一组,这些只有 NG>1 才验得到。
`ifndef TB_NG
  `define TB_NG 1
`endif
// TB_PY:算子自己做纵向 padding。PY=0 时必须和「边界行在数据里」的用法逐字节相同;
//   PY=1 时由引擎补零(上游不需要清边界行)。
`ifndef TB_PY
  `define TB_PY 0
`endif
// TB_HCUT:内存里【少存几行真实数据】,模拟固件把一层切成条带后的【最后一个条带】——
//   那时上文是真实数据(Py=0)但下文已经出图,算子必须靠 Hin 自己把超出的行补零。
//   HCUT=0 时就是整幅图。
//   ⚠ 没有这一维,Py=0 的全部用例都只验到【不补零】的那条路,
//     而按 Hin 补零的边界正是条带切分时要用的(L19dw)。
`ifndef TB_HCUT
  `define TB_HCUT 0
`endif
// TB_STREAM=1:激活行【不从内存取】,由 tb 当作上游算子(convint8)把输出流推进来 ——
//   这是算子融合(§8.9/8.10)那条路的引擎侧验证。权重/参数仍走 MCIF(融合只换激活来源)。
//   判据不变:对同一份 golden 逐字节。TB_STREAM=0 时流口 tie-off,走 DRAM 路。
`ifndef TB_STREAM
  `define TB_STREAM 0
`endif

    localparam LANES       = 32;
    localparam K           = 3;
    localparam KK          = K * K;
    localparam DAT_DW      = 8;
    localparam AXI_DW      = LANES * DAT_DW;       // 256
    localparam MULT_DW = 18, BIAS_DW = 16;
    localparam LOG2_BL     = `log2_AXI_BURST_LEN;
    localparam S           = `TB_S;
    localparam PX          = `TB_PX;
    localparam PY          = `TB_PY;
    localparam WIN         = `TB_WIN;
    localparam HOUT        = `TB_HOUT;
    localparam WOUT        = (WIN + 2 * PX - K) / S + 1;
    localparam HIN         = (HOUT - 1) * S + K;   // PY=0:纵向边界已含在这 HIN 行里
    localparam HCUT        = `TB_HCUT;
    localparam HIN_R       = HIN - 2 * PY - HCUT;  // PY=1:真实输入行数(算子补边界)
    localparam NROW        = HIN_R;                // 内存里实际存的行数
    localparam PARAM_BEATS = ((LANES * (MULT_DW + BIAS_DW + 5)) + AXI_DW - 1) / AXI_DW;
    localparam NG          = `TB_NG;
    // 组步长:输入/输出各按整幅图推进,权重 K*K 拍,参数一行
    localparam IGS = NROW * WIN * MEMW_C;
    localparam OGS = HOUT * WOUT * MEMW_C;
    localparam WGS = KK * MEMW_C;
    localparam PGS = PARAM_BEATS * MEMW_C;

    // base 全部加 TB_BOFF:非 4KB 对齐 → 逼出 burst 切块
    localparam IN_BASE  = 32'h0001000 + `TB_BOFF;
    localparam WT_BASE  = 32'h0100000 + `TB_BOFF;
    localparam PAR_BASE = 32'h0101000 + `TB_BOFF;
    localparam OUT_BASE = 32'h0200000 + `TB_BOFF;

    reg clk = 0, rst_n = 0;  always #5 clk = ~clk;

    // ---- 行为级内存(地址按字节)----
    localparam MEMW   = AXI_DW / 8;
    localparam MEMW_C = AXI_DW / 8;
    localparam MEMSZ  = 3 * 1024 * 1024;
    reg [7:0] mem [0:MEMSZ-1];

    // ---- DUT 接口 ----
    reg  start; wire done, dut_err;
    wire rd_req_vld; reg rd_req_rdy;
    wire [LOG2_BL+32+32-1:0] rd_req_pkt;
    reg  rd_resp_vld; wire rd_resp_rdy; reg [AXI_DW-1:0] rd_resp_pkt;
    wire wr_req_vld; reg wr_req_rdy;
    wire [2+LOG2_BL+32+AXI_DW-1:0] wr_req_pkt;
    reg                            wr_rsp_complete;
    localparam [0:0] STREAM = `TB_STREAM;
    wire              stream_vld;
    wire [AXI_DW-1:0] stream_dat;
    wire              stream_rdy;

    dw_engine #(.DW_LANES(LANES), .K(K)) dut (
        .clk        (clk),
        .rst_n      (rst_n),
        .start      (start),
        .done       (done),
        .err        (dut_err),
        .in_base    (IN_BASE),
        .out_base   (OUT_BASE),
        .wt_base    (WT_BASE),
        .param_base (PAR_BASE),
        .Win        (WIN[`log2_W-1:0]),
        .Wout       (WOUT[`log2_W-1:0]),
        .Hout       (HOUT[`log2_H-1:0]),
        .Sy         (S[3:0]),
        .Sx         (S[3:0]),
        .Px         (PX[3:0]),
        .Py         (PY[3:0]),
        .Hin        (HIN_R),
        .relu       (1'b0),
        // 融合用的流输入口。TB_STREAM=0 时恒 tie-off(走 DRAM 路)。
        //   ⚠ 悬空【不行】:stream_mode 悬空是 z,lb_take 的三目条件求值成 x,
        //     落点不再确定 → 取数侧照走、数据永不落地 → TIMEOUT。
        .stream_mode     (STREAM[0]),
        .stream_vld      (stream_vld),
        .stream_dat      (stream_dat),
        .stream_rdy      (stream_rdy),
        .in_line_stride  (WIN * MEMW),
        .out_line_stride (WOUT * MEMW),
        .NG              (NG[15:0]),
        .ig_stride       (IGS),
        .og_stride       (OGS),
        .wg_stride       (WGS),
        .pg_stride       (PGS),
        .rd_req_vld      (rd_req_vld),
        .rd_req_rdy      (rd_req_rdy),
        .rd_req_pkt      (rd_req_pkt),
        .rd_resp_vld     (rd_resp_vld),
        .rd_resp_rdy     (rd_resp_rdy),
        .rd_resp_pkt     (rd_resp_pkt),
        .wr_req_vld      (wr_req_vld),
        .wr_req_rdy      (wr_req_rdy),
        .wr_req_pkt      (wr_req_pkt),
        .wr_rsp_complete(wr_rsp_complete));

    // ---- 流输入驱动器(TB_STREAM=1):扮演上游 convint8 的输出流 ----
    //   顺序必须与 convint8 的输出一致:按(通道组 → 行 → 列),一拍 256-bit = 一像素 × 32 通道。
    //   ⚠ 只推【真实行】:图外的行由引擎自己补零(Py/Hin),上游不发 —— 这一点写错的症状是
    //     "只有第一行/最后一行不对"(和条带切分的补零边界同一类)。
    //   ⚠ 必须遵守 stream_rdy:引擎的行信用只有 FETCH_WIN 行,推快了会覆盖还没算完的行。
    // 流驱动器:用【拍计数器】而不是 task 里等握手 —— 后者的 `while(!stream_rdy) @(posedge clk)`
    //   是在边沿【之后】采 stream_rdy,那一拍到底被取走没有无从判断,会丢拍
    //   (表现为 fetch_row 卡在某一行)。
    //   所以 stream_vld/stream_dat 由 sbeat 纯组合算出,sbeat 只在 (stream_vld & stream_rdy) 同拍 +1,
    //   与 DUT 的 lb_take = stream_vld & stream_rdy 是同一个条件,不可能错位。
    integer sbeat;
    localparam integer SBEATS_ROW = WIN;
    localparam integer SBEATS_GRP = NROW * WIN;
    localparam integer SBEATS_ALL = NG * NROW * WIN;
    always @(posedge clk) begin
        if (~rst_n) sbeat <= 0;
        else if (stream_vld & stream_rdy) sbeat <= sbeat + 1;
    end
    integer bg, bh, bw, bc;
    reg [AXI_DW-1:0] s_word;
    always @* begin
        bg = sbeat / SBEATS_GRP;
        bh = (sbeat % SBEATS_GRP) / SBEATS_ROW;
        bw = sbeat % SBEATS_ROW;
        s_word = 0;
        for (bc = 0; bc < LANES; bc = bc + 1)
            s_word[bc*8 +: 8] = gin[((bg*HIN+bh)*WIN+bw)*LANES+bc][7:0];
    end
    assign stream_vld = STREAM[0] & rst_n & (sbeat < SBEATS_ALL);
    assign stream_dat = s_word;

    // ---- 随机背压(TB_STALL=1 时打开)----
    reg [31:0] stall_seed;
    integer    n_wstall;
    initial begin
        stall_seed = 32'h1234_5678; n_wstall = 0;
        if (`TB_STALL) begin
            forever begin
                @(posedge clk);
                // 写通道 60% 可用、读请求 80% 可用:足够把 skid FIFO 压满又不至于跑不完
                wr_req_rdy <= (({$random(stall_seed)} % 100) < 60);
                rd_req_rdy <= (({$random(stall_seed)} % 100) < 80);
                if (wr_req_vld && !wr_req_rdy) n_wstall = n_wstall + 1;
            end
        end
    end

    // ---- 读通道:收到请求后按 length+1 拍返回;顺便统计 burst 数与最大长度 ----
    integer rq_len, rq_addr, rb, ri;
    integer nburst, maxlen, nsplit;
    reg serving;
    initial begin
        rd_req_rdy = 1; rd_resp_vld = 0; serving = 0;
        nburst = 0; maxlen = 0; nsplit = 0;
        forever begin
            @(posedge clk);
            rd_resp_vld <= 0;
            if (rd_req_vld && rd_req_rdy && !serving) begin
                rq_len  = rd_req_pkt[LOG2_BL+64-1 -: LOG2_BL];
                rq_addr = rd_req_pkt[63:32] + rd_req_pkt[31:0];
                nburst  = nburst + 1;
                if (rq_len + 1 > maxlen) maxlen = rq_len + 1;
                // AXI4 铁律:一个 burst 不许跨 4KB 页。引擎自己切,这里断言它切对了。
                if ((rq_addr & 32'hFFFFF000) != ((rq_addr + (rq_len + 1) * MEMW - 1) & 32'hFFFFF000)) begin
                    $display("##### AXI 4KB VIOLATION: addr=%h len=%0d (%0d bytes) #####",
                             rq_addr, rq_len + 1, (rq_len + 1) * MEMW);
                    nsplit = -100000;
                end
                serving = 1;
                repeat (`TB_RLAT) @(posedge clk);     // AR→R 往返延迟
                for (rb = 0; rb <= rq_len; rb = rb + 1) begin
                    @(posedge clk);
                    for (ri = 0; ri < MEMW; ri = ri + 1)
                        rd_resp_pkt[ri*8 +: 8] <= mem[rq_addr + rb*MEMW + ri];
                    rd_resp_vld <= 1;
                end
                @(posedge clk); rd_resp_vld <= 0;
                serving = 0;
            end
        end
    end

    // ---- 写通道:命令拍记地址,数据拍落内存;最后一条 nonposted 要回 complete ----
    integer wa, wi, wcnt, wcmds;
    reg [31:0] cur_wa;
    reg        cur_np;
    integer    wleft;
    initial begin
        wr_req_rdy = 1; wr_rsp_complete = 0; wcnt = 0; wcmds = 0; wleft = 0; cur_np = 0;
        forever begin
            @(posedge clk);
            wr_rsp_complete <= 0;
            if (wr_req_vld && wr_req_rdy) begin
                if (wr_req_pkt[2+LOG2_BL+32+AXI_DW-1]) begin       // 命令拍
                    cur_wa = wr_req_pkt[31:0];
                    cur_np = wr_req_pkt[LOG2_BL+32];               // nonposted 位
                    wleft  = wr_req_pkt[LOG2_BL+32-1 -: LOG2_BL] + 1;
                    wcmds  = wcmds + 1;
                    if ((cur_wa & 32'hFFFFF000) != ((cur_wa + wleft * MEMW - 1) & 32'hFFFFF000)) begin
                        $display("##### AXI 4KB VIOLATION (write): addr=%h len=%0d #####", cur_wa, wleft);
                        nsplit = -100000;
                    end
                end else begin                                     // 数据拍
                    for (wi = 0; wi < MEMW; wi = wi + 1)
                        mem[cur_wa + wi] = wr_req_pkt[wi*8 +: 8];
                    cur_wa = cur_wa + MEMW;
                    wcnt = wcnt + 1;
                    wleft = wleft - 1;
                    // 最后一拍数据被接走时回写完成(与 mcif_wr_1w 的 wr_rsp_complete 同语义)
                    if (wleft == 0 && cur_np) wr_rsp_complete <= 1;
                end
            end
        end
    end

    // ---- golden ----
    integer gin  [0:NG*HIN*WIN*LANES-1];   // 只用前 NROW 行
    integer gwt  [0:NG*KK*LANES-1];
    integer gm[0:NG*LANES-1], gb[0:NG*LANES-1], gs[0:NG*LANES-1];
    integer gold [0:NG*HOUT*WOUT*LANES-1];

    function integer s8; input integer v; integer t;
        begin t = v & 8'hFF; if (t >= 128) t = t - 256; s8 = t; end endfunction
    function integer rq; input integer acc; input integer m; input integer b; input integer sh_;
        integer prod, rbv, x; begin
            prod = acc * m; rbv = (sh_ == 0) ? 0 : (1 <<< (sh_ - 1)); x = ((prod + rbv) >>> sh_) + b;
            if (x > 127) rq = 127; else if (x < -128) rq = -128; else rq = x; end endfunction

    integer h, w, c, k, kx, ky, a, idx, errs, i, ix, iy, g;
    reg [31:0]                   seed;
    reg [PARAM_BEATS*AXI_DW-1:0] prow_tb;  // 必须够装 LANES*(18+16+5)=1248 位,不是一拍 256 位

    initial begin
        seed = 32'hACE1;
        // 每组的数据/权重/参数都不同 —— 组间用同一份的话,基址推进错了也看不出来
        for (g = 0; g < NG; g = g + 1) begin
            // 输入(HIN 行里已经含纵向边界行,tb 不再另做纵向 padding)
            for (h = 0; h < NROW; h = h + 1) for (w = 0; w < WIN; w = w + 1) for (c = 0; c < LANES; c = c + 1) begin
                a = s8($random(seed));
                gin[((g*HIN+h)*WIN+w)*LANES+c] = a;
                mem[IN_BASE + g*IGS + (h*WIN+w)*MEMW + c] = a[7:0];
            end
            // 权重:K*K 拍,每拍 LANES 字节
            for (k = 0; k < KK; k = k + 1) for (c = 0; c < LANES; c = c + 1) begin
                a = s8($random(seed)) >>> 3;
                gwt[(g*KK+k)*LANES+c] = a;
                mem[WT_BASE + g*WGS + k*MEMW + c] = a[7:0];
            end
            // 参数:按 convint8 parambuf 位序 {mult[all] , bias[all] , shift[all]}
            prow_tb = 0;
            for (c = 0; c < LANES; c = c + 1) begin
                gm[g*LANES+c] = 170 + ((c + g) % 20) * 3;
                gs[g*LANES+c] = 15 + ((c + g) % 3);
                gb[g*LANES+c] = ((c + g) % 7) - 3;
                prow_tb[5*c              +: 5      ] = gs[g*LANES+c];
                prow_tb[LANES*5 + 16*c   +: BIAS_DW] = gb[g*LANES+c];
                prow_tb[LANES*21+ 18*c   +: MULT_DW] = gm[g*LANES+c];
            end
            for (i = 0; i < PARAM_BEATS * MEMW; i = i + 1) mem[PAR_BASE + g*PGS + i] = prow_tb[i*8 +: 8];
            // golden:纵向直取,横向按 Px 补零
            for (h = 0; h < HOUT; h = h + 1) for (w = 0; w < WOUT; w = w + 1) for (c = 0; c < LANES; c = c + 1) begin
                a = 0;
                for (ky = 0; ky < K; ky = ky + 1) for (kx = 0; kx < K; kx = kx + 1) begin
                    ix = w * S + kx - PX;        // 横向:Px 补零
                    iy = h * S + ky - PY;        // 纵向:Py 补零(PY=0 时恒等于 h*S+ky)
                    if (ix >= 0 && ix < WIN && iy >= 0 && iy < NROW)
                        a = a + gin[((g*HIN+iy)*WIN + ix)*LANES + c]
                              * gwt[(g*KK+ky*K+kx)*LANES + c];
                end
                gold[((g*HOUT+h)*WOUT+w)*LANES+c] =
                    rq(a, gm[g*LANES+c], gb[g*LANES+c], gs[g*LANES+c]);
            end
        end
    end

    // 周期计数:delay-hiding 的效果只能用它衡量(逐位对了不代表变快了)
    integer ncyc; reg counting;
    initial begin ncyc = 0; counting = 0; end
    always @(posedge clk) if (counting) ncyc = ncyc + 1;

    initial begin
        start = 0; repeat (6) @(posedge clk); rst_n = 1;
        repeat (3) @(posedge clk);
        start = 1; counting = 1; @(posedge clk); start = 0;
        wait (done);
        counting = 0;
        repeat (20) @(posedge clk);

        errs = 0;
        for (g = 0; g < NG; g = g + 1)
        for (h = 0; h < HOUT; h = h + 1) for (w = 0; w < WOUT; w = w + 1) for (c = 0; c < LANES; c = c + 1) begin
            a = mem[OUT_BASE + g*OGS + (h*WOUT+w)*MEMW + c]; if (a >= 128) a = a - 256;
            idx = gold[((g*HOUT+h)*WOUT+w)*LANES+c];
            if (a !== idx) begin
                if (errs<10) $display("[ERR] g=%0d oy=%0d ox=%0d ch=%0d hw=%0d gold=%0d",g,h,w,c,a,idx);
                errs = errs + 1;
            end
        end
        $display("[tb_dwe] WIN=%0d HIN=%0d S=%0d PX=%0d PY=%0d HINR=%0d -> WOUT=%0d HOUT=%0d | rd_burst=%0d(max %0d) wr_cmd=%0d wbeats=%0d | stall=%0d wstalled=%0d | errors=%0d/%0d",
                 WIN, HIN, S, PX, PY, HIN_R, WOUT, HOUT, nburst, maxlen, wcmds, wcnt, `TB_STALL, n_wstall, errs, NG * HOUT * WOUT * LANES);
        // cyc/px 是 delay-hiding 的直接指标:理想 1.0(一拍一像素),串行版远大于 1
        $display("[tb_dwe] CYCLES=%0d  pixels=%0d  cyc/px=%0d.%02d  (PF_AHEAD=%0d RLAT=%0d)",
                 ncyc, NG * HOUT * WOUT, ncyc / (NG * HOUT * WOUT), (ncyc * 100 / (NG * HOUT * WOUT)) % 100,
                 dut.PF_AHEAD, `TB_RLAT);
        if (errs == 0 && wcnt == NG * HOUT * WOUT && nsplit >= 0 && !dut_err)
            $display("===== DW ENGINE PASS (%0d/%0d byte-exact, NG=%0d) =====",NG*HOUT*WOUT*LANES,NG*HOUT*WOUT*LANES,NG);
        else
            $display("##### DW ENGINE FAIL (errors=%0d, wbeats=%0d exp=%0d, err=%0b) #####",
                     errs, wcnt, NG * HOUT * WOUT, dut_err);
        $finish;
    end

    // 卡住时要能一眼看出是【取数侧】还是【计算侧】停了,以及行信用停在哪
    initial begin #200000000;
        $display("##### TIMEOUT (done=%0b err=%0b | fst=%0d cst=%0d fp=%0d base=%0d oy=%0d) #####",
                 done, dut_err, dut.fetch_state, dut.comp_state, dut.fetch_row, dut.win_base_row, dut.oy);
        $finish;
    end

endmodule
