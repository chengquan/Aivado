// tb_dw_csr.v -- 生成的 dw_csr(scripts/gen_csr.py 从 specs/dw.json 生成)的单元测试。
//
// 由 scripts/test_gen_csr.py 先生成 dw_csr.v 再用 iverilog 编译运行;最后一行印 PASS 或 FAIL n。
// 测的是 docs/算子重构-模板与路线.md 里定下的寄存器规矩:
//   1. 复位值:STATUS=0、CYCLES=0、ID = {FMT_SET, 版本, 算子编号}、FMT = 各掩码里编号最小的格式
//   2. 分组寄存器读回写入值,字段按位段送到端口;ng 写 0 当 1
//   3. start:一拍脉冲、带出 subfunc、置 busy、清 done;CTRL 读回不含 start 位
//   4. done:done_i 置 1、清 busy、冻结 CYCLES;读不清、写别的寄存器(含不带 start 的 CTRL)不清,只有 start 清
//   5. err:err_i 锁存,只有 start 清;FMT 里有不支持的格式、或引擎的配置检查 start_ok_i 为 0 时 start 不出脉冲、err=1、busy=0
//   6. 只读 / 保留地址写无效,保留地址读 0
//   7. AXI 时序:ARREADY 那拍 RVALID 不高,AWREADY 那拍 BVALID 不高(xbar 的隐含约定)
`timescale 1ns/1ps
module tb_dw_csr;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    reg         awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg  [31:0] awaddr = 0, wdata = 0, araddr = 0;
    wire        awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;
    wire        start;
    wire [3:0]  subfunc, act_fmt, wt_fmt, out_fmt;
    reg         done_i = 0, err_i = 0, berr_i = 0;
    reg         start_ok_i = 1;   // 引擎的配置检查(起 dw 也接):0 = 不起跑、置 err、不 busy
    wire        done_o;
    wire [31:0] in_base, out_base, wt_base, param_base, in_line_stride, out_line_stride;
    wire [31:0] ig_stride, og_stride, wg_stride, pg_stride, win, wout, hout, hin;
    wire [3:0]  sy, sx, px, py;
    wire [15:0] ng;
    wire        relu;

    dw_csr u_dut (
        .clk(clk), .rst_n(rst_n),
        .S_AXI_AWVALID(awvalid), .S_AXI_AWREADY(awready), .S_AXI_AWADDR(awaddr),
        .S_AXI_WDATA(wdata), .S_AXI_WVALID(wvalid), .S_AXI_WREADY(wready), .S_AXI_WSTRB(4'hF),
        .S_AXI_BRESP(bresp), .S_AXI_BVALID(bvalid), .S_AXI_BREADY(bready),
        .S_AXI_ARVALID(arvalid), .S_AXI_ARREADY(arready), .S_AXI_ARADDR(araddr),
        .S_AXI_RDATA(rdata), .S_AXI_RRESP(rresp), .S_AXI_RVALID(rvalid), .S_AXI_RREADY(rready),
        .start(start), .subfunc(subfunc), .act_fmt(act_fmt), .wt_fmt(wt_fmt), .out_fmt(out_fmt),
        .done_i(done_i), .err_i(err_i), .berr_i(berr_i), .done_o(done_o), .start_ok_i(start_ok_i),
        .in_base(in_base), .out_base(out_base), .wt_base(wt_base), .param_base(param_base),
        .in_line_stride(in_line_stride), .out_line_stride(out_line_stride),
        .ig_stride(ig_stride), .og_stride(og_stride), .wg_stride(wg_stride), .pg_stride(pg_stride),
        .win(win), .wout(wout), .hout(hout), .hin(hin),
        .sy(sy), .sx(sx), .px(px), .py(py), .ng(ng), .relu(relu)
    );

    integer errors = 0;
    integer starts = 0;                 // start 脉冲计数(每拍采样)
    integer start_len = 0, start_len_max = 0;
    always @(posedge clk) begin
        if (start) begin starts = starts + 1; start_len = start_len + 1; end
        else start_len = 0;
        if (start_len > start_len_max) start_len_max = start_len;
        if (arready && rvalid) begin errors = errors + 1; $display("FAIL: ARREADY 与 RVALID 同拍"); end
        if (awready && bvalid) begin errors = errors + 1; $display("FAIL: AWREADY 与 BVALID 同拍"); end
    end

    task check(input [255:0] what, input [31:0] got, input [31:0] exp);
        if (got !== exp) begin
            errors = errors + 1;
            $display("FAIL: %0s got %08h exp %08h", what, got, exp);
        end
    endtask

    task wr(input [31:0] a, input [31:0] d);
        begin
            @(negedge clk); awaddr = a; wdata = d; awvalid = 1; wvalid = 1; bready = 1;
            @(posedge clk); while (!awready) @(posedge clk);
            @(negedge clk); awvalid = 0; wvalid = 0;
            while (!bvalid) @(posedge clk);
            @(negedge clk); bready = 0;
        end
    endtask

    reg [31:0] rd_val;
    task rd(input [31:0] a);
        begin
            @(negedge clk); araddr = a; arvalid = 1; rready = 1;
            @(posedge clk); while (!arready) @(posedge clk);
            @(negedge clk); arvalid = 0;
            while (!rvalid) @(posedge clk);
            rd_val = rdata;
            @(negedge clk); rready = 0;
        end
    endtask

    task pulse_done; begin @(negedge clk); done_i = 1; @(negedge clk); done_i = 0; end endtask
    task pulse_err;  begin @(negedge clk); err_i = 1;  @(negedge clk); err_i = 0;  end endtask
    task pulse_berr; begin @(negedge clk); berr_i = 1; @(negedge clk); berr_i = 0; end endtask

    // 看门狗:握手卡死时也要印出 FAIL 并结束,不能让 iverilog 一直跑
    initial begin
        #200000;
        $display("FAIL timeout(握手卡死)");
        $finish;
    end

    integer c0;
    initial begin
        repeat (3) @(posedge clk);
        rst_n = 1;

        // 1. 复位值
        rd(32'h04); check("STATUS reset", rd_val, 0);
        rd(32'h0C); check("CYCLES reset", rd_val, 0);
        rd(32'h08); check("ID", rd_val, {16'h0002, 8'd1, 8'd9});   // INT8 = 位 1;版本 1;dw = 9
        rd(32'h10); check("FMT 复位 = INT8/INT8/INT8", rd_val, 32'h111);

        // 2. 分组寄存器
        wr(32'h40, 32'h1000_0000); wr(32'h44, 32'h2000_0000); wr(32'h48, 32'h3000_0000); wr(32'h4C, 32'h4000_0000);
        wr(32'h50, 32'd640); wr(32'h54, 32'd320); wr(32'h58, 32'h100); wr(32'h5C, 32'h200);
        wr(32'h60, 32'h300); wr(32'h64, 32'h400);
        wr(32'h80, 32'd20); wr(32'h84, 32'd10); wr(32'h88, 32'd9); wr(32'h8C, 32'd19);
        wr(32'h90, 32'h0031_0201);           // py=3 px=1 sx=2 sy=1
        wr(32'hC0, 32'h1);
        rd(32'h40); check("in_base rd", rd_val, 32'h1000_0000);
        rd(32'h90); check("stride_pad rd", rd_val, 32'h0031_0201);
        check("in_base", in_base, 32'h1000_0000); check("out_base", out_base, 32'h2000_0000);
        check("wt_base", wt_base, 32'h3000_0000); check("param_base", param_base, 32'h4000_0000);
        check("in_line_stride", in_line_stride, 640); check("out_line_stride", out_line_stride, 320);
        check("ig", ig_stride, 32'h100); check("og", og_stride, 32'h200);
        check("wg", wg_stride, 32'h300); check("pg", pg_stride, 32'h400);
        check("win", win, 20); check("wout", wout, 10); check("hout", hout, 9); check("hin", hin, 19);
        check("sy", sy, 1); check("sx", sx, 2); check("px", px, 1); check("py", py, 3);
        check("relu", relu, 1);
        check("ng=0 当 1", ng, 1);
        wr(32'h94, 32'd5);  check("ng=5", ng, 5);

        // 3. start(不写 FMT,用复位值 INT8/INT8/INT8 起跑)
        check("act_fmt", act_fmt, 1); check("wt_fmt", wt_fmt, 1); check("out_fmt", out_fmt, 1);
        wr(32'h00, 32'h30);                   // 只写 subfunc,不起跑
        check("subfunc", subfunc, 3);
        rd(32'h00); check("CTRL 读回 subfunc", rd_val, 32'h30);
        c0 = starts;
        wr(32'h00, 32'h01);                   // subfunc=0, start
        check("一次 start 一个脉冲", starts - c0, 1);
        check("start 只一拍", start_len_max, 1);
        rd(32'h00); check("CTRL 读回不含 start", rd_val, 32'h00);
        rd(32'h04); check("start 后 busy", rd_val, 32'b100);
        repeat (10) @(posedge clk);
        rd(32'h0C); if (rd_val < 10) begin errors = errors + 1; $display("FAIL: CYCLES 没在数 %0d", rd_val); end

        // 4. done
        pulse_done;
        rd(32'h04); check("done 后", rd_val, 32'b001);
        rd(32'h0C); c0 = rd_val;
        repeat (5) @(posedge clk);
        rd(32'h0C); check("done 后 CYCLES 冻结", rd_val, c0);
        rd(32'h04); check("读不清 done", rd_val, 32'b001);
        wr(32'h40, 32'h5); wr(32'h00, 32'h20);    // 写别的寄存器 + 不带 start 的 CTRL
        rd(32'h04); check("写别的不清 done", rd_val, 32'b001);
        check("不带 start 的 CTRL 改 subfunc", subfunc, 2);
        c0 = starts;
        wr(32'h00, 32'h01);
        check("第二次 start", starts - c0, 1);
        rd(32'h04); check("start 清 done", rd_val, 32'b100);
        pulse_done;

        // 5. err
        pulse_err;
        rd(32'h04); check("err 锁存", rd_val, 32'b011);
        rd(32'h04); check("err 读不清", rd_val, 32'b011);
        wr(32'h00, 32'h01);
        rd(32'h04); check("start 清 err", rd_val, 32'b100);
        pulse_done;
        wr(32'h10, 32'h112);                  // act_fmt = FP16(编号 2),dw 不支持
        c0 = starts;
        wr(32'h00, 32'h01);
        check("格式不支持不起跑", starts - c0, 0);
        rd(32'h04); check("格式不支持 -> err, 不 busy, 不 done", rd_val, 32'b010);
        wr(32'h10, 32'h111);
        wr(32'h00, 32'h01);
        rd(32'h04); check("格式改回后起跑", rd_val, 32'b100);
        pulse_done;
        c0 = starts;
        wr(32'h00, 32'h11);        // subfunc 1:dw 只有子功能 0
        check("子功能号不在表里不起跑", starts - c0, 0);
        rd(32'h04); check("子功能号不在表里 -> err", rd_val, 32'b010);
        wr(32'h00, 32'h01); pulse_done;
        // 5a. 引擎的配置检查不过(start_ok_i = 0):和格式不支持一样,不起跑、err=1、busy=0;检查过了照常起跑
        start_ok_i = 0; c0 = starts;
        wr(32'h00, 32'h01);
        check("配置检查不过不起跑", starts - c0, 0);
        rd(32'h04); check("配置检查不过 -> err, 不 busy, 不 done", rd_val, 32'b010);
        start_ok_i = 1;
        wr(32'h00, 32'h01);
        rd(32'h04); check("配置改对后起跑", rd_val, 32'b100);
        pulse_done;
        // 5b. 引擎的 err 是电平、要等它自己看到下一个 start 才落(mx_fsm 就是这样:配置不合法时 err 一直挂着,
        //     start 那拍之后才清)。上一次留下的 err 不能算到这一次头上:这一次跑完 STATUS 应是只有 done。
        //     板上 MX 自测连跑两次,第二次的第一个用例数据全对却报 rc=2,就是这条。
        @(negedge clk); err_i = 1;             // 上一次的配置错误,电平挂着
        rd(32'h04); check("err 电平挂着", rd_val, 32'b011);
        fork
            wr(32'h00, 32'h01);
            begin wait (start === 1'b1); @(posedge clk); #1 err_i = 0; end   // 引擎在 start 那拍的沿上清 err
        join
        pulse_done;
        rd(32'h04); check("旧 err 不带进新的一次", rd_val, 32'b001);
        // 5c. berr(总线出错):一拍 berr_i 锁进 STATUS[3];引擎照常给 done;只有 start 清;done 之后才到的(迟到的写响应)也记
        pulse_berr;
        rd(32'h04); check("done 之后到的 berr 也锁存", rd_val, 32'b1001);
        wr(32'h00, 32'h01);
        rd(32'h04); check("start 清 berr", rd_val, 32'b0100);
        pulse_berr;
        rd(32'h04); check("busy 期间 berr 锁存", rd_val, 32'b1100);
        pulse_done;
        rd(32'h04); check("berr 后照常 done", rd_val, 32'b1001);
        rd(32'h04); check("berr 读不清", rd_val, 32'b1001);
        wr(32'h00, 32'h01);
        rd(32'h04); check("start 清 berr", rd_val, 32'b0100);
        pulse_done;

        // 6. 只读 / 保留
        wr(32'h08, 32'hFFFF_FFFF); rd(32'h08); check("ID 只读", rd_val, {16'h0002, 8'd1, 8'd9});
        wr(32'h04, 32'h0);         rd(32'h04); check("STATUS 只读", rd_val, 32'b001);
        wr(32'h14, 32'hDEAD_BEEF); rd(32'h14); check("保留 reg5 读 0", rd_val, 0);
        wr(32'hFC, 32'hDEAD_BEEF); rd(32'hFC); check("未用 mode 寄存器读 0", rd_val, 0);
        check("done_o 跟 STATUS.done", done_o, 1'b1);
        // 7. 窗口内 0x100 以上不是 0x00..0xFC 的别名(旧固件写旧地址不会改到新寄存器)
        rd(32'h0C0); c0 = rd_val;
        wr(32'h1C0, 32'h0);        rd(32'h0C0); check("写 0x1C0 不改 relu(0x0C0)", rd_val, c0);
        rd(32'h108); check("0x108 读 0(不是 ID 的别名)", rd_val, 0);
        c0 = starts; wr(32'h200, 32'h01);
        check("写 0x200 不起跑", starts - c0, 0);
        check("bresp", bresp, 0); check("rresp", rresp, 0);

        if (errors == 0) $display("PASS");
        else             $display("FAIL %0d", errors);
        $finish;
    end
endmodule
