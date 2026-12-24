// lean_poolrd_monitor —— 池化读命令发生器 pool_rdma 的监视器(PoolRd.lean;formal/README.md §2.31):只读,文件末尾 bind 到 pool_rdma。
//   规格是 formal/AivadoFormal/PoolRd.lean:命令按 (ch, split_h, split_w, h_ky, w_burst)(外 → 内)发,
//   第 i 个 tile 的起始列 = 前面各 tile 的宽减重叠逐个累加(tile_start_sum;RTL 用的是乘法式),起始行同理;
//   一行按 2^LB 拍切(row_bursts_cover),最后一条 (宽 − 1) mod 2^LB + 1 拍;
//   地址 = 基址 + ch·surface + (起始行 + h_ky)·line + (起始列 + 2^LB·w_burst)·像素字节(cmd_addr)。
//   监视器自己按这个次序列出每条命令(tile 起点用累加、不用乘法),握手时比:
//     P1  {拍数 − 1, 基址, 偏移} = 规格的这一条        P2  这次运算的命令发完时规格也正好列完
//   结束时(有过命令)打一行 LEAN-MON poolrd <实例>: … PASS / FAIL。
module lean_poolrd_monitor #(parameter LB = 4, parameter PIX = 32) (
    input clk, input rst_n, input start,
    input [31:0] base, input [31:0] surf, input [31:0] line, input [31:0] nch,
    input [31:0] nw, input [31:0] fw, input [31:0] mw, input [31:0] lw,
    input [31:0] nh, input [31:0] fh, input [31:0] mh, input [31:0] lh,
    input [31:0] ovx, input [31:0] ovy,
    input vld, input rdy, input [LB+63:0] pd
);
    localparam BL = 1 << LB;
    // 规格的游标
    reg        on;
    reg [31:0] ch, sh, sw, ky, wb;      // 计数
    reg [31:0] hs, ws;                  // 当前高度 / 宽度 tile 的起始行 / 列(逐个累加)
    function [31:0] wid(input [31:0] n, input [31:0] f, input [31:0] m, input [31:0] l, input [31:0] i);
        wid = (i == 0) ? f : (i + 1 == n) ? l : m;
    endfunction
    wire [31:0] w_now = wid(nw, fw, mw, lw, sw);
    wire [31:0] h_now = wid(nh, fh, mh, lh, sh);
    wire [31:0] nb    = (w_now - 1) / BL + 1;                    // 这一行几条突发
    wire        lastb = (wb + 1 == nb);
    wire [31:0] elen  = lastb ? (w_now - 1) % BL : BL - 1;
    wire [63:0] eofs  = ch * surf + (hs + ky) * line + (ws + BL * wb) * PIX;
    wire [LB-1:0] p_len = pd[LB+63:64];
    wire [31:0]   p_base = pd[63:32], p_ofs = pd[31:0];
    wire hsk = vld & rdy;
    integer ncmd = 0, nrun = 0, nP1 = 0, nP2 = 0;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin on <= 0; ch <= 0; sh <= 0; sw <= 0; ky <= 0; wb <= 0; hs <= 0; ws <= 0; end
        else if (start) begin
            if (on) nP2 = nP2 + 1;
            on <= 1; ch <= 0; sh <= 0; sw <= 0; ky <= 0; wb <= 0; hs <= 0; ws <= 0;
        end else if (hsk) begin
            ncmd = ncmd + 1;
            if (!on) nP2 = nP2 + 1;
            else begin
                if ({28'd0, p_len} !== {28'd0, elen[LB-1:0]} || p_base !== base || p_ofs !== eofs[31:0]) begin
                    nP1 = nP1 + 1;
                    if (nP1 <= 3) $display("LEAN-MON poolrd P1 %m: cmd %0d (ch %0d tile h%0d w%0d row %0d burst %0d): len=%0d ofs=%h, spec len=%0d ofs=%h",
                                           ncmd, ch, sh, sw, ky, wb, p_len, p_ofs, elen, eofs[31:0]);
                end
                // 前进(内 → 外)
                if (!lastb) wb <= wb + 1;
                else begin
                    wb <= 0;
                    if (ky + 1 != h_now) ky <= ky + 1;
                    else begin
                        ky <= 0;
                        if (sw + 1 != nw) begin sw <= sw + 1; ws <= ws + w_now - ovx; end
                        else begin
                            sw <= 0; ws <= 0;
                            if (sh + 1 != nh) begin sh <= sh + 1; hs <= hs + h_now - ovy; end
                            else begin
                                sh <= 0; hs <= 0;
                                if (ch + 1 != nch) ch <= ch + 1;
                                else begin ch <= 0; on <= 0; nrun = nrun + 1; end
                            end
                        end
                    end
                end
            end
        end
    final if (ncmd > 0) begin
        if (on) nP2 = nP2 + 1;
        $display("LEAN-MON poolrd %m: commands=%0d runs=%0d | P1=%0d P2=%0d", ncmd, nrun, nP1, nP2);
        if (nP1 == 0 && nP2 == 0 && nrun > 0) $display("LEAN-MON poolrd %m: PASS");
        else                                  $display("LEAN-MON poolrd %m: FAIL");
    end
endmodule

bind pool_rdma lean_poolrd_monitor #(.LB($bits(pool2mcif_rd_req_pd) - 64), .PIX(PIXEL_DATA_BYTES)) u_lean_poolrd (
    .clk(clk), .rst_n(rst_n), .start(start), .base(feature_in_base_addr), .surf(feature_in_surface_stride_in),
    .line(feature_in_line_stride_in), .nch(CH_in_div_Tout), .nw(split_w_num), .fw(first_width_in), .mw(middle_width_in),
    .lw(last_width_in), .nh(split_h_num), .fh(first_height_in), .mh(middle_height_in), .lh(last_height_in),
    .ovx(overlap_x), .ovy(overlap_y), .vld(pool2mcif_rd_req_vld), .rdy(pool2mcif_rd_req_rdy), .pd(pool2mcif_rd_req_pd));
