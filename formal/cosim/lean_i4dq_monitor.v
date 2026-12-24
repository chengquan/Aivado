// lean_i4dq_monitor —— INT4 权重解压器 gemm_int4_dequant 的握手监视器(Int4Flow.lean;formal/README.md §2.27):只读,文件末尾 bind 到 gemm_int4_dequant。
//   规格是 formal/AivadoFormal/Int4Flow.lean 的抽象状态:还欠着的对的队列 q(每项 = 拍、半拍 0 / 2、scale)和下一个权重拍会用的 scale cur。
//     · 上游握手、是 scale 拍:cur := 包;
//     · 上游握手、是权重拍 w:q 后面接 (w, 0, cur)、(w, 2, cur);
//     · 下游握手(int4_en 时一次带走一对):RTL 这拍吐的 (wt_hold, emit, scale_reg) 必须是 q 的头(Int4Flow.out_is_head),q 去头。
//   查:Q1 吐的不是队头(拍、半拍或 scale 不对 —— 丢拍、重拍、乱序、scale 串组都在这里);Q2 队列空着却在吐;
//       Q3 结束时队列里还有没吐的(只在每次 op 之间的空闲期、仿真结束时看)。
//   只在 int4_en = 1 时记;直通时不看。结束时(有过 INT4 的拍)打一行 LEAN-MON i4dq <实例>: … PASS / FAIL。
module lean_i4dq_monitor #(
    parameter AXI_DW = 256
) (
    input               clk,
    input               rst_n,
    input               int4_en,
    input               in_vld,
    input               in_rdy,
    input  [AXI_DW-1:0] in_pkt,
    input               in_is_scale,
    input               out_vld,
    input               out_rdy,
    input  [AXI_DW-1:0] hold,
    input  [1:0]        emit,
    input  [AXI_DW-1:0] sreg
);
    reg [AXI_DW-1:0] q_w [$];
    reg [1:0]        q_h [$];
    reg [AXI_DW-1:0] q_s [$];
    reg [AXI_DW-1:0] cur;
    integer nin_s = 0, nin_w = 0, nout = 0, nQ1 = 0, nQ2 = 0;

    always @(posedge clk) if (rst_n && int4_en) begin
        // 先看这拍的输出(用这拍开始时的队列),再把这拍收下的输入接到队尾 —— 与 Int4Flow.refine_step 的次序一致
        if (out_vld && out_rdy) begin
            nout = nout + 1;
            if (q_w.size() == 0) begin
                nQ2 = nQ2 + 1;
                if (nQ2 <= 3) $display("LEAN-MON i4dq Q2 %m: output pair %0d while the spec queue is empty", nout);
            end else begin
                if (hold !== q_w[0] || emit !== q_h[0] || sreg !== q_s[0]) begin
                    nQ1 = nQ1 + 1;
                    if (nQ1 <= 3) $display("LEAN-MON i4dq Q1 %m: output pair %0d: half %0d / scale lane0 %h, spec half %0d / scale lane0 %h%s",
                                           nout, emit, sreg[15:0], q_h[0], q_s[0][15:0], (hold !== q_w[0]) ? " (different weight beat)" : "");
                end
                void'(q_w.pop_front()); void'(q_h.pop_front()); void'(q_s.pop_front());
            end
        end
        if (in_vld && in_rdy) begin
            if (in_is_scale) begin
                nin_s = nin_s + 1;
                cur = in_pkt;
            end else begin
                nin_w = nin_w + 1;
                q_w.push_back(in_pkt); q_h.push_back(2'd0); q_s.push_back(cur);
                q_w.push_back(in_pkt); q_h.push_back(2'd2); q_s.push_back(cur);
            end
        end
    end

    final if (nin_w > 0) begin
        $display("LEAN-MON i4dq %m: scale beats=%0d weight beats=%0d pairs out=%0d left=%0d | Q1=%0d Q2=%0d Q3=%0d",
                 nin_s, nin_w, nout, q_w.size(), nQ1, nQ2, (q_w.size() != 0));
        if (nQ1 == 0 && nQ2 == 0 && q_w.size() == 0 && nout == 2 * nin_w) $display("LEAN-MON i4dq %m: PASS");
        else                                                            $display("LEAN-MON i4dq %m: FAIL");
    end
endmodule

bind gemm_int4_dequant lean_i4dq_monitor #(.AXI_DW(AXI_DW)) u_lean_i4dq (
    .clk(clk), .rst_n(rst_n), .int4_en(int4_en), .in_vld(in_vld), .in_rdy(in_rdy), .in_pkt(in_pkt), .in_is_scale(in_is_scale),
    .out_vld(out_vld), .out_rdy(out_rdy), .hold(wt_hold), .emit(emit), .sreg(scale_reg));
