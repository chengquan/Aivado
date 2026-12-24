`timescale 1ns/1ps
//=================================================================
// lean_axi_qram —— 对拍用的行为级 AXI4 DRAM,端口和存储的排法同 tb/common/axi4_ram_wide.v(32 位字的数组 mem,
//   测试台照样用 u_ram.mem[…] 走后门),不同的是读写命令都可以排队:
//     · AR / AW 各有 16 深的队列,不用等上一个 burst 发完就能收下一条命令(axi4_ram_wide 一次只处理一笔);
//     · +rgap=<n>  两个读 burst 之间至少空 n 拍(默认 1 = axi4_ram_wide 最快时的样子;0 = 下一个 burst 的第一拍可以紧跟上一个的最后一拍);
//     · +rlat=<n>  AR 握手到这个 burst 的第一拍读数据至少 n 拍(默认 1);
//     · +wlat=<n>  AW 握手到开始收这个 burst 的写数据至少 n 拍(默认 0);
//     · +arstall=<0..127> / +awstall=<0..127>  ARREADY / AWREADY 每拍为 0 的概率(/128,默认 0);
//     · +blat=<n>  一个写 burst 的最后一拍收下之后至少 n 拍才给 BVALID(默认 0);
//     · +bqmax=<n>  最多允许 n 个写响应(B)在途,到了就不再收 W(默认 15;上限 1000);
//     · +wearly=1  没有写在进行时 WREADY 也是 1(AXI 允许从机这样做,寄存器片就是)。这时如果真有 W 送过来(它的 AW 还没握手),
//         这一拍被丢掉并计数 —— 上游(汇流模块)不应当在 AW 握手之前送 W;用来测它的写锁定(formal/README.md §2.17)。
//   读数据按 AR 收到的次序回(不乱序),RID 是那条 AR 的 ID;写数据按 AW 的次序收。只支持 INCR。
//   给被测设计的信号都是寄存器,在时钟下降沿更新;握手在上升沿那一刻记下来,紧接着的下降沿结算。
//   用它的台:tb_mvm_lean.v(编译宏 LEAN_QRAM)。池化的台 tb_pool_lean.v 里有一份按字节存的同样的模型。
//=================================================================
module lean_axi_qram
#(
     parameter integer DATA_WIDTH = 256
    ,parameter [31:0]  MEM_BASE   = 32'h80000000
    ,parameter [31:0]  MEM_SIZE   = 32'h04800000
)
(
     input                       clk_i
    ,input                       rst_i
    ,input                       awvalid_i
    ,input  [31:0]               awaddr_i
    ,input  [3:0]                awid_i
    ,input  [7:0]                awlen_i
    ,input  [1:0]                awburst_i
    ,input                       wvalid_i
    ,input  [DATA_WIDTH-1:0]     wdata_i
    ,input  [DATA_WIDTH/8-1:0]   wstrb_i
    ,input                       wlast_i
    ,input                       bready_i
    ,input                       arvalid_i
    ,input  [31:0]               araddr_i
    ,input  [3:0]                arid_i
    ,input  [7:0]                arlen_i
    ,input  [1:0]                arburst_i
    ,input                       rready_i
    ,output reg                  awready_o
    ,output reg                  wready_o
    ,output reg                  bvalid_o
    ,output [1:0]                bresp_o
    ,output reg [3:0]            bid_o
    ,output reg                  arready_o
    ,output reg                  rvalid_o
    ,output reg [DATA_WIDTH-1:0] rdata_o
    ,output [1:0]                rresp_o
    ,output reg [3:0]            rid_o
    ,output reg                  rlast_o
);
    localparam integer BEAT_BYTES = DATA_WIDTH / 8;
    localparam integer MEM_WORDS  = MEM_SIZE / 4;
    localparam integer QN = 16;
    reg [31:0] mem [0:MEM_WORDS-1];


    integer rgap, rlat, wlat, arstall, awstall, blat, qseed;
    reg [31:0] qlfsr;
    initial begin
        if (!$value$plusargs("rgap=%d", rgap)) rgap = 1;
        if (!$value$plusargs("rlat=%d", rlat)) rlat = 1;
        if (!$value$plusargs("wlat=%d", wlat)) wlat = 0;
        if (!$value$plusargs("arstall=%d", arstall)) arstall = 0;
        if (!$value$plusargs("awstall=%d", awstall)) awstall = 0;
        if (!$value$plusargs("blat=%d", blat)) blat = 0;
        if (!$value$plusargs("bqmax=%d", bqmax)) bqmax = QN - 1;
        if (!$value$plusargs("wearly=%d", wearly)) wearly = 0;
        if (bqmax > BQN - 24) bqmax = BQN - 24;
        if (!$value$plusargs("seed=%d", qseed)) qseed = 1;
        qlfsr = 32'h2468_ace1 ^ (qseed * 32'h9E37_79B9); if (qlfsr == 0) qlfsr = 32'h1;
        awready_o = 0; wready_o = 0; bvalid_o = 0; bid_o = 0; arready_o = 0; rvalid_o = 0; rdata_o = 0; rid_o = 0; rlast_o = 0;
    end

    // 上升沿记下握手
    reg ev_ar = 0, ev_r = 0, ev_aw = 0, ev_w = 0, ev_wlast = 0, ev_b = 0;
    reg [31:0] ev_araddr = 0, ev_awaddr = 0; reg [7:0] ev_arlen = 0, ev_awlen = 0; reg [3:0] ev_arid = 0, ev_awid = 0;
    reg [DATA_WIDTH-1:0] ev_wdata = 0; reg [DATA_WIDTH/8-1:0] ev_wstrb = 0;
    always @(posedge clk_i) begin
        ev_ar = arvalid_i && arready_o; ev_araddr = araddr_i; ev_arlen = arlen_i; ev_arid = arid_i;
        ev_r  = rvalid_o && rready_i;
        ev_aw = awvalid_i && awready_o; ev_awaddr = awaddr_i; ev_awlen = awlen_i; ev_awid = awid_i;
        ev_w  = wvalid_i && wready_o; ev_wdata = wdata_i; ev_wstrb = wstrb_i; ev_wlast = wlast_i;
        ev_b  = bvalid_o && bready_i;
    end

    reg [31:0] arq_addr [0:QN-1]; reg [7:0] arq_len [0:QN-1]; reg [3:0] arq_id [0:QN-1]; integer arq_t [0:QN-1];
    reg [31:0] awq_addr [0:QN-1]; reg [3:0] awq_id [0:QN-1]; integer awq_t [0:QN-1];
    localparam integer BQN = 1024;
    reg [3:0]  bq_id [0:BQN-1];
    integer bqmax, max_bq = 0, wearly, n_wearly = 0;
    integer arq_wp = 0, arq_rp = 0, arq_n = 0, awq_wp = 0, awq_rp = 0, awq_n = 0, bq_wp = 0, bq_rp = 0, bq_n = 0;
    integer cyc = 0, r_idle = 1000, k, bi;
    reg        r_act = 0, w_act = 0, last_was_rlast = 0;
    reg [31:0] r_addr = 0, w_addr = 0; reg [7:0] r_left = 0; reg [3:0] r_id = 0, w_id = 0;
    integer    bq_t [0:BQN-1];
    integer    nb2b = 0, max_arq = 0, n_ar = 0, qk;     // 统计:紧接的 burst 数、AR 队列最多排了几条、AR 总数

    always @(negedge clk_i) begin
        if (rst_i) begin
            arq_wp = 0; arq_rp = 0; arq_n = 0; awq_wp = 0; awq_rp = 0; awq_n = 0; bq_wp = 0; bq_rp = 0; bq_n = 0;
            r_act = 0; w_act = 0; r_idle = 1000; last_was_rlast = 0;
            awready_o = 0; wready_o = 0; bvalid_o = 0; arready_o = 0; rvalid_o = 0; rlast_o = 0;
        end else begin
            cyc = cyc + 1;
            if (ev_ar) begin
                arq_addr[arq_wp] = ev_araddr & ~(BEAT_BYTES - 1); arq_len[arq_wp] = ev_arlen; arq_id[arq_wp] = ev_arid; arq_t[arq_wp] = cyc;
                arq_wp = (arq_wp + 1) % QN; arq_n = arq_n + 1; n_ar = n_ar + 1;
                if (arq_n + (r_act ? 1 : 0) > max_arq) max_arq = arq_n + (r_act ? 1 : 0);
            end
            last_was_rlast = 0;
            if (ev_r) begin
                if (r_left == 0) begin r_act = 0; r_idle = 0; last_was_rlast = 1; end
                else begin r_addr = r_addr + BEAT_BYTES; r_left = r_left - 1; end
            end else if (!r_act) r_idle = r_idle + 1;
            if (ev_aw) begin
                awq_addr[awq_wp] = ev_awaddr & ~(BEAT_BYTES - 1); awq_id[awq_wp] = ev_awid; awq_t[awq_wp] = cyc;
                awq_wp = (awq_wp + 1) % QN; awq_n = awq_n + 1;
            end
            if (ev_w && !w_act) n_wearly = n_wearly + 1;      // +wearly:AW 还没握手就送来的 W,丢掉并计数
            else if (ev_w) begin
                if (w_addr >= MEM_BASE && w_addr < MEM_BASE + MEM_SIZE)
                    for (bi = 0; bi < BEAT_BYTES; bi = bi + 1)
                        if (ev_wstrb[bi]) mem[((w_addr - MEM_BASE) >> 2) + (bi >> 2)][(bi % 4) * 8 +: 8] = ev_wdata[bi * 8 +: 8];
                w_addr = w_addr + BEAT_BYTES;
                if (ev_wlast) begin w_act = 0; bq_id[bq_wp] = w_id; bq_t[bq_wp] = cyc; bq_wp = (bq_wp + 1) % BQN; bq_n = bq_n + 1; if (bq_n > max_bq) max_bq = bq_n; end
            end
            if (ev_b) begin bq_rp = (bq_rp + 1) % BQN; bq_n = bq_n - 1; end
            if (!r_act && arq_n > 0 && (cyc - arq_t[arq_rp]) >= rlat - 1 && r_idle >= rgap) begin
                r_act = 1; r_addr = arq_addr[arq_rp]; r_left = arq_len[arq_rp]; r_id = arq_id[arq_rp];
                arq_rp = (arq_rp + 1) % QN; arq_n = arq_n - 1;
                if (last_was_rlast) nb2b = nb2b + 1;
            end
            if (!w_act && awq_n > 0 && (cyc - awq_t[awq_rp]) >= wlat) begin
                w_act = 1; w_addr = awq_addr[awq_rp]; w_id = awq_id[awq_rp];
                awq_rp = (awq_rp + 1) % QN; awq_n = awq_n - 1;
            end
            for (qk = 0; qk < 14; qk = qk + 1) qlfsr = {qlfsr[30:0], qlfsr[31] ^ qlfsr[21] ^ qlfsr[1] ^ qlfsr[0]};
            arready_o = (arq_n < QN - 1) && !({25'd0, qlfsr[6:0]} < arstall);
            awready_o = (awq_n < QN - 1) && !({25'd0, qlfsr[13:7]} < awstall);
            rvalid_o  = r_act;
            rid_o     = r_id;
            rlast_o   = (r_left == 0);
            if (r_act) begin
                rdata_o = {DATA_WIDTH{1'b0}};
                if (r_addr >= MEM_BASE && r_addr < MEM_BASE + MEM_SIZE)
                    for (k = 0; k < DATA_WIDTH / 32; k = k + 1) rdata_o[k * 32 +: 32] = mem[((r_addr - MEM_BASE) >> 2) + k];
            end
            wready_o  = (w_act && (bq_n < bqmax)) || (wearly != 0 && !w_act);
            bvalid_o  = (bq_n > 0) && (cyc - bq_t[bq_rp]) >= blat;
            bid_o     = bq_id[bq_rp];
        end
    end

    lean_axi_check #(.BB(BEAT_BYTES), .DW(DATA_WIDTH), .NAME("dram")) u_chk (
        .clk(clk_i), .rst_n(~rst_i),
        .arvalid(arvalid_i), .arready(arready_o), .araddr(araddr_i), .arlen(arlen_i), .rvalid(rvalid_o), .rready(rready_i), .rlast(rlast_o),
        .awvalid(awvalid_i), .awready(awready_o), .awaddr(awaddr_i), .awlen(awlen_i),
        .wvalid(wvalid_i), .wready(wready_o), .wlast(wlast_i), .wdata(wdata_i), .bvalid(bvalid_o), .bready(bready_i));

    final $display("LEAN-QRAM: rgap=%0d rlat=%0d wlat=%0d | AR total %0d, most queued at once %0d | read bursts starting right after the previous one: %0d | most B pending %0d | W beats that arrived before their AW (dropped): %0d",
                   rgap, rlat, wlat, n_ar, max_arq, nb2b, max_bq, n_wearly);

    // 响应出错注入(总线出错位 STATUS.berr 的对拍用;缺省 0 = 从不注入,行为不变):
    //   +rerr_beat=N  第 N 次读数据握手(从 1 数)那一拍 RRESP = SLVERR(2'b10);
    //   +berr_resp=N  第 N 次写响应握手那一拍 BRESP = SLVERR。
    integer inj_rerr_beat, inj_berr_resp, inj_r_n, inj_b_n;
    initial begin
        if (!$value$plusargs("rerr_beat=%d", inj_rerr_beat)) inj_rerr_beat = 0;
        if (!$value$plusargs("berr_resp=%d", inj_berr_resp)) inj_berr_resp = 0;
        inj_r_n = 0; inj_b_n = 0;
    end
    always @(posedge clk_i) begin
        if (rvalid_o && rready_i) inj_r_n = inj_r_n + 1;
        if (bvalid_o && bready_i) inj_b_n = inj_b_n + 1;
    end
    assign rresp_o = (inj_rerr_beat != 0 && inj_r_n + 1 == inj_rerr_beat) ? 2'b10 : 2'b00;
    assign bresp_o = (inj_berr_resp != 0 && inj_b_n + 1 == inj_berr_resp) ? 2'b10 : 2'b00;

endmodule
