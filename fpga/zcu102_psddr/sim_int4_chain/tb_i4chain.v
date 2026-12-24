`timescale 1ns/1ps
`include "MATRIX_defines.vh"
// tb_i4chain -- R3 集成关:MCIF-INT4 模型 → gemm_dma_wt_f2w(INT4:拍分类 → gemm_int4_dequant 双拍 → pair 写侧)
//   全链串真握手,查 loader 的 done 是否在收满正确对数后触发(观察到的板上挂=done 永不来)。
//   模型每 input-group-128 发 [1 scale + 32 weight beat](loader 自己按 33 拍一段分类);dequant 丢 scale、每 weight-beat 出 4 FP16(2 对);
//   写侧收 Weight_Win=cin 个 FP16、CHout_div_Tout 个输出 tile,应在最后一 tile 末尾 done。读命令通道恒 rdy,只看响应。
//   工况:①cin=512 cout_tiles=1(q_proj chunk)②cin=384 ③多 tile ④最小。
module tb_i4chain;
    localparam AXI_DW = `MAX_DAT_DW*`Tout*`Tb;   // 256
    reg clk=0, rst_n=0; always #5 clk=~clk;

    // ---- 命令参数(每工况设)----
    reg [15:0] CIN, NCHO;                          // Weight_Win=cin, CHout_div_Tout
    // 每 tile 的 INT4 上游 beat 数 = (cin/128)*(1+32);dequant 输出 = cin FP16/tile
    // MCIF 模型:平铺发 NCHO*(cin/128)*33 beat,scale 在每 33 的第 0 拍
    integer up_total;

    // ---- loader(F2W,INT4)----
    reg d_vld; reg [AXI_DW-1:0] d_pkt; wire d_rdy;
    reg sc_start; wire sc_busy, sc_done;
    wire [8:0] a; wire we; wire [AXI_DW-1:0] d;
    wire [8:0] a2; wire we2; wire [AXI_DW-1:0] d2;
    gemm_dma_wt_f2w #(.TOUT(16)) u_f2w(.clk(clk),.rst_n(rst_n),.start(sc_start),.mode(1'b1),.int4_en(1'b1),
        .busy(sc_busy),.done(sc_done),
        .Weight_Win(CIN),.CHout_div_Tout(NCHO[11:0]),.wt_base_addr(32'd0),.WT_line_stride(32'd0),
        .rd_req_vld(),.rd_req_rdy(1'b1),.rd_req_pkt(),.cmd_last(),
        .bias_resp_phase(1'b0),.rd_resp_vld(d_vld),.rd_resp_rdy(d_rdy),.rd_resp_pkt(d_pkt),
        .wt_wr_en(we),.wt_wr_addr(a),.wt_wr_data(d),.wt_wr_en2(we2),.wt_wr_addr2(a2),.wt_wr_data2(d2),
        .wr_wt_addr_updt(),.wr_wt_addr_dma());

    // ---- MCIF INT4 上游模型:平铺发 up_total 拍 ----
    integer up_ptr;
    reg [31:0] lf=32'h1234;
    task drv; begin
        if(up_ptr<up_total) begin
            d_vld = lf[0];                          // 随机断流
            d_pkt = {8{up_ptr[31:0]}};
        end else d_vld=0;
    end endtask
    always @(posedge clk) begin
        lf <= {lf[30:0], lf[31]^lf[21]^lf[1]^lf[0]};
        if(rst_n & d_vld & d_rdy) up_ptr <= up_ptr+1;
    end
    always @(negedge clk) drv;

    integer cyc, stall, last_act, ph, done_cyc;
    task run; input [15:0] cin_i; input [15:0] ncho_i; begin
        CIN=cin_i; NCHO=ncho_i; up_total = ncho_i*(cin_i/128)*33;
        @(negedge clk); rst_n=0; up_ptr=0; sc_start=0;
        repeat(4) @(negedge clk); rst_n=1;
        @(negedge clk); sc_start=1; @(negedge clk); sc_start=0;
        cyc=0; last_act=0; done_cyc=-1;
        begin: wait_done
            repeat(400000) begin
                @(posedge clk); cyc=cyc+1;
                if(we|we2|u_f2w.deq_out_vld) last_act=cyc;
                if(sc_done) begin done_cyc=cyc; disable wait_done; end
                if(cyc-last_act > 2000) begin
                    $display("  [HANG cin=%0d ncho=%0d] cyc=%0d up_ptr=%0d/%0d sc_busy=%b deq_emit=%b w=%0d chin=%0d chout=%0d skid_ov=%b",
                       cin_i,ncho_i,cyc,up_ptr,up_total,sc_busy,u_f2w.u_int4_dequant.emitting,u_f2w.beat,u_f2w.chin_burst,u_f2w.chout,u_f2w.skid_out_vld);
                    disable wait_done;
                end
            end
        end
        if(done_cyc>=0) $display("  [OK cin=%0d ncho=%0d] done @cyc %0d (up %0d beats)", cin_i,ncho_i,done_cyc,up_total);
        else $display("  [FAIL/HANG cin=%0d ncho=%0d]", cin_i,ncho_i);
    end endtask

    initial begin
        $display("== tb_i4chain: dequant->scatter integration, done must fire ==");
        run(16'd512, 16'd1);     // q_proj chunk0 形态
        run(16'd384, 16'd1);     // q_proj chunk1 形态
        run(16'd512, 16'd3);     // 多输出 tile
        run(16'd128, 16'd2);     // 最小
        $display("== tb_i4chain END ==");
        $finish;
    end
endmodule
