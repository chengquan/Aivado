//=================================================================
// common_misc_ecc120_secded_pack.sv —— 120 位数据 + 8 位 SECDED 校验,打包在一个 128 位字里。
//
// 打包布局(本文件所有函数 / 模块共用):
//   校验位在每个 16 位槽的 bit0:word[0] = ecc[0](总奇偶),word[16*k] = ecc[k](k=1..7,
//   汉明校验位,对应规范 SEC 码字的逻辑位置 2^(k-1));
//   其余 120 位自低到高依次是 data[0..119]。
//
// 目录:
//   1. 编译单元作用域的两个函数(extract_data120_from_packed128_func、
//      ecc120_secded_pack16_encode_func)
//   2. common_misc_ecc120_secded_pack  —— 只取数据位
//   3. common_misc_ecc120_encoder      —— 编码器
//   4. common_misc_ecc120_decoder —— 解码器(纠 1 检 2)
//
// 设计里只例化了第 4 个(解码器):ops/conv/buf/conv_buf.v、
//   group/matrix 的 LN/stage0/ln_stage_0.v。
//   1~3 在仓库里没有任何调用 / 例化。
// 同一算法、常数不同的 64 位版本:common_misc_ecc57_secded_pack.sv。
//=================================================================

//=== 1. 编译单元作用域的函数(没有调用者)=========================
function automatic logic [119:0] extract_data120_from_packed128_func;
    input logic [127:0] word_in;  // 一个打包后的 128 位存储字(数据位 + 校验位)

    integer i;
    integer di;

    begin
        extract_data120_from_packed128_func = '0;
        di = 0;

        for (i = 0; i < 128; i = i + 1) begin
            case (i)
                0, 16, 32, 48, 64, 80, 96, 112: begin
                    // skip ECC bits
                end

                default: begin
                    extract_data120_from_packed128_func[di] = word_in[i];
                    di = di + 1;
                end
            endcase
        end
    end
endfunction

function automatic logic [127:0] ecc120_secded_pack16_encode_func;
    input logic [119:0] data_in;  // 要编码的 120 位数据
    input logic         data_known;  // 1 = data_in 每一位都是确定值(仿真里含 X 时为 0,输出全 X)

    integer pos;
    integer di;
    integer p;

    logic [126:0] sec_word;
    logic [7:0]   ecc_out;
    logic         parity_bit;

    begin
        sec_word = '0;
        ecc_out  = '0;
        ecc120_secded_pack16_encode_func = '0;

        if (!data_known) begin
            sec_word = '0;
            ecc_out  = '0;
            ecc120_secded_pack16_encode_func = '0;
        end
        else begin
            // ------------------------------------------------------------
            // Step 1: build canonical 127-bit SEC word
            // logical positions: 1..127
            // parity positions : 1,2,4,8,16,32,64
            // ------------------------------------------------------------
            di = 0;
            for (pos = 1; pos <= 127; pos = pos + 1) begin
                if (!((pos == 1)  ||
                      (pos == 2)  ||
                      (pos == 4)  ||
                      (pos == 8)  ||
                      (pos == 16) ||
                      (pos == 32) ||
                      (pos == 64))) begin
                    sec_word[pos-1] = data_in[di];
                    di = di + 1;
                end
            end

            // ------------------------------------------------------------
            // Step 2: calculate 7 Hamming parity bits
            // ecc_out[1] <-> logical position 1
            // ecc_out[2] <-> logical position 2
            // ecc_out[3] <-> logical position 4
            // ecc_out[4] <-> logical position 8
            // ecc_out[5] <-> logical position 16
            // ecc_out[6] <-> logical position 32
            // ecc_out[7] <-> logical position 64
            // ------------------------------------------------------------
            for (p = 0; p < 7; p = p + 1) begin
                parity_bit = 1'b0;

                for (pos = 1; pos <= 127; pos = pos + 1) begin
                    if ((pos & (1 << p)) != 0) begin
                        if (pos != (1 << p))
                            parity_bit = parity_bit ^ sec_word[pos-1];
                    end
                end

                ecc_out[p+1]           = parity_bit;
                sec_word[(1 << p) - 1] = parity_bit;
            end

            // ------------------------------------------------------------
            // Step 3: overall parity
            // ------------------------------------------------------------
            ecc_out[0] = ^sec_word;

            // ------------------------------------------------------------
            // Step 4: pack into custom 128-bit layout
            // ECC bit locations:
            //   word[0]   = ecc[0]
            //   word[16]  = ecc[1]
            //   word[32]  = ecc[2]
            //   word[48]  = ecc[3]
            //   word[64]  = ecc[4]
            //   word[80]  = ecc[5]
            //   word[96]  = ecc[6]
            //   word[112] = ecc[7]
            // ------------------------------------------------------------
            di = 0;
            for (pos = 0; pos < 128; pos = pos + 1) begin
                case (pos)
                    0   : ecc120_secded_pack16_encode_func[pos] = ecc_out[0];
                    16  : ecc120_secded_pack16_encode_func[pos] = ecc_out[1];
                    32  : ecc120_secded_pack16_encode_func[pos] = ecc_out[2];
                    48  : ecc120_secded_pack16_encode_func[pos] = ecc_out[3];
                    64  : ecc120_secded_pack16_encode_func[pos] = ecc_out[4];
                    80  : ecc120_secded_pack16_encode_func[pos] = ecc_out[5];
                    96  : ecc120_secded_pack16_encode_func[pos] = ecc_out[6];
                    112 : ecc120_secded_pack16_encode_func[pos] = ecc_out[7];
                    default: begin
                        ecc120_secded_pack16_encode_func[pos] = data_in[di];
                        di = di + 1;
                    end
                endcase
            end
        end
    end
endfunction

//=== 2. 只取数据位的模块(没有例化者)=============================
module common_misc_ecc120_secded_pack (
    input logic  [127:0] word_in,  // 打包字,布局见文件头
    output logic [119:0] data_out  // 去掉校验位后的数据,自低到高
);

    integer i, di;

    always_comb begin
        data_out = '0;
        di = 0;

        for (i = 0; i < 128; i = i + 1) begin
            case (i)
                0, 16, 32, 48, 64, 80, 96, 112: begin
                    // skip ECC bits
                end
                default: begin
                    data_out[di] = word_in[i];
                    di = di + 1;
                end
            endcase
        end
    end

endmodule


//=== 3. 编码器(没有例化者)=======================================
module common_misc_ecc120_encoder (
    input logic  [119:0] data_in,     // 待编码数据,自低到高填进非校验位
    input logic          data_known,  // =0 时 ecc_out / word_out 全 0,不编码
    output logic [7:0]   ecc_out,     // ecc_out[7:1]=Hamming, ecc_out[0]=overall parity
    output logic [127:0] word_out     // 打包字,布局见文件头
);

    integer pos, di, p;
    logic [126:0] sec_word;  // canonical SEC word, logical positions 1..127
    logic         parity_bit;

    function automatic bit is_hamming_pos(input int x);
        begin
            is_hamming_pos = (x == 1)  ||
                             (x == 2)  ||
                             (x == 4)  ||
                             (x == 8)  ||
                             (x == 16) ||
                             (x == 32) ||
                             (x == 64);
        end
    endfunction

    always_comb begin
        sec_word = '0;
        ecc_out  = '0;
        word_out = '0;

        if (!data_known) begin
            sec_word = '0;
            ecc_out  = '0;
            word_out = '0;
        end
        else begin
            // ------------------------------------------------------------
            // Step 1: build canonical 127-bit SEC word
            // logical positions: 1..127
            // parity positions : 1,2,4,8,16,32,64
            // ------------------------------------------------------------
            di = 0;
            for (pos = 1; pos <= 127; pos = pos + 1) begin
                if (!is_hamming_pos(pos)) begin
                    sec_word[pos-1] = data_in[di];
                    di = di + 1;
                end
            end

            // ------------------------------------------------------------
            // Step 2: calculate 7 Hamming parity bits
            // ecc_out[1] <-> logical position 1
            // ecc_out[2] <-> logical position 2
            // ecc_out[3] <-> logical position 4
            // ecc_out[4] <-> logical position 8
            // ecc_out[5] <-> logical position 16
            // ecc_out[6] <-> logical position 32
            // ecc_out[7] <-> logical position 64
            // ------------------------------------------------------------
            for (p = 0; p < 7; p = p + 1) begin
                parity_bit = 1'b0;
                for (pos = 1; pos <= 127; pos = pos + 1) begin
                    if ((pos & (1 << p)) != 0) begin
                        if (pos != (1 << p))
                            parity_bit = parity_bit ^ sec_word[pos-1];
                    end
                end
                ecc_out[p+1]           = parity_bit;
                sec_word[(1 << p) - 1] = parity_bit;
            end

            // ------------------------------------------------------------
            // Step 3: overall parity
            // ------------------------------------------------------------
            ecc_out[0] = ^sec_word;

            // ------------------------------------------------------------
            // Step 4: pack into custom 128-bit layout
            //
            // ECC bit locations:
            //   word[0]   = ecc[0]
            //   word[16]  = ecc[1]
            //   word[32]  = ecc[2]
            //   word[48]  = ecc[3]
            //   word[64]  = ecc[4]
            //   word[80]  = ecc[5]
            //   word[96]  = ecc[6]
            //   word[112] = ecc[7]
            //
            // all remaining 120 bits are data_in[0]..data_in[119], filled
            // from low bit to high bit in ascending order, skipping ECC slots
            // ------------------------------------------------------------
            di = 0;
            for (pos = 0; pos < 128; pos = pos + 1) begin
                case (pos)
                    0   : word_out[pos] = ecc_out[0];
                    16  : word_out[pos] = ecc_out[1];
                    32  : word_out[pos] = ecc_out[2];
                    48  : word_out[pos] = ecc_out[3];
                    64  : word_out[pos] = ecc_out[4];
                    80  : word_out[pos] = ecc_out[5];
                    96  : word_out[pos] = ecc_out[6];
                    112 : word_out[pos] = ecc_out[7];
                    default: begin
                        word_out[pos] = data_in[di];
                        di = di + 1;
                    end
                endcase
            end
        end
    end
endmodule

//=== 4. 解码器 ===================================================
// 纯组合(always_comb),无时钟,输入到输出 0 拍。
//   data_out / ecc_out                             :从 word_in 原样拆出的数据和校验位;
//   data_corrected / ecc_corrected / word_corrected:纠正后的数据、校验位、重新打包的整字;
//   syndrome[6:0]:汉明伴随式(= 出错的逻辑位置,0 = 没有);overall_check = ^word_in。
// 判定(Step 5):
//   syndrome=0  overall=0 → 无错
//   syndrome≠0  overall=1 → 单比特错,纠正(数据位或汉明校验位);err_detected=err_corrected=1
//   syndrome=0  overall=1 → 只有总奇偶位自己错,纠正它;同样报 err_corrected=1(数据并没有变)
//   syndrome≠0  overall=0 → 偶数个比特错,不可纠;err_detected=err_uncorrectable=1,数据原样输出
// ⚠ always_comb 里的 $display 没有任何开关包着:仿真里每次检出错误都会打印(组合块每重算
//   一次打一次),综合时被忽略。
module common_misc_ecc120_decoder (
    input logic  [127:0] word_in,           // 收到的打包字,布局见文件头

    output logic [119:0] data_out,          // extracted raw data
    output logic [7:0]   ecc_out,           // extracted raw ecc

    output logic [119:0] data_corrected,    // corrected data
    output logic [7:0]   ecc_corrected,     // corrected ecc
    output logic [127:0] word_corrected,    // corrected packed 128-bit word

    output logic [6:0]   syndrome,          // Hamming syndrome
    output logic         overall_check,     // full received word parity check

    output logic         err_detected,      // 有任何错(含只有总奇偶位错)
    output logic         err_corrected,     // 单比特错已纠;只有总奇偶位错时也为 1
    output logic         err_uncorrectable  // 偶数个比特错,不可纠,数据原样输出
);

    integer i;
    integer pos;
    integer di;
    integer p;
    integer didx;

    logic [119:0] data_rx;
    logic [7:0]   ecc_rx;

    logic [126:0] sec_word_rx;
    logic         parity_bit;

    // ------------------------------------------------------------
    // Hamming parity positions in canonical SEC word
    // logical positions: 1,2,4,8,16,32,64
    // ------------------------------------------------------------
    function automatic bit is_hamming_pos(input int x);
        begin
            is_hamming_pos = (x == 1)  ||
                             (x == 2)  ||
                             (x == 4)  ||
                             (x == 8)  ||
                             (x == 16) ||
                             (x == 32) ||
                             (x == 64);
        end
    endfunction

    // ------------------------------------------------------------
    // Map canonical SEC position 1..127 to data index 0..119
    // Return -1 if the position is a Hamming parity position.
    // ------------------------------------------------------------
    function automatic int secpos_to_dataidx(input int secpos);
        integer cnt;
        integer k;
        begin
            cnt = 0;
            secpos_to_dataidx = -1;

            for (k = 1; k <= 127; k = k + 1) begin
                if (!is_hamming_pos(k)) begin
                    if (k == secpos)
                        secpos_to_dataidx = cnt;
                    cnt = cnt + 1;
                end
            end
        end
    endfunction

    always_comb begin
        // ------------------------------------------------------------
        // Default values
        // ------------------------------------------------------------
        data_rx = '0;
        ecc_rx  = '0;

        data_out       = '0;
        ecc_out        = '0;
        data_corrected = '0;
        ecc_corrected  = '0;
        word_corrected = word_in;

        syndrome      = '0;
        overall_check = 1'b0;

        err_detected      = 1'b0;
        err_corrected     = 1'b0;
        err_uncorrectable = 1'b0;

        sec_word_rx = '0;
        parity_bit  = 1'b0;
        didx        = -1;

        // ------------------------------------------------------------
        // Step 1: unpack custom packed 128-bit layout
        //
        // ECC bit locations:
        //   word[0]   = ecc[0] overall parity
        //   word[16]  = ecc[1] Hamming parity for SEC pos 1
        //   word[32]  = ecc[2] Hamming parity for SEC pos 2
        //   word[48]  = ecc[3] Hamming parity for SEC pos 4
        //   word[64]  = ecc[4] Hamming parity for SEC pos 8
        //   word[80]  = ecc[5] Hamming parity for SEC pos 16
        //   word[96]  = ecc[6] Hamming parity for SEC pos 32
        //   word[112] = ecc[7] Hamming parity for SEC pos 64
        //
        // All other 120 bits are data bits.
        // ------------------------------------------------------------
        di = 0;
        for (i = 0; i < 128; i = i + 1) begin
            case (i)
                0   : ecc_rx[0] = word_in[i];
                16  : ecc_rx[1] = word_in[i];
                32  : ecc_rx[2] = word_in[i];
                48  : ecc_rx[3] = word_in[i];
                64  : ecc_rx[4] = word_in[i];
                80  : ecc_rx[5] = word_in[i];
                96  : ecc_rx[6] = word_in[i];
                112 : ecc_rx[7] = word_in[i];

                default: begin
                    data_rx[di] = word_in[i];
                    di = di + 1;
                end
            endcase
        end

        data_out       = data_rx;
        ecc_out        = ecc_rx;
        data_corrected = data_rx;
        ecc_corrected  = ecc_rx;

        // ------------------------------------------------------------
        // Step 2: rebuild received canonical SEC word directly
        //
        // sec_word_rx logical positions 1..127:
        //   pos 1,2,4,8,16,32,64 are received Hamming parity bits
        //   all other positions are received data bits
        //
        // This is the important part:
        // decoder checks the received codeword directly.
        // ------------------------------------------------------------
        di = 0;
        for (pos = 1; pos <= 127; pos = pos + 1) begin
            case (pos)
                1   : sec_word_rx[pos-1] = ecc_rx[1];
                2   : sec_word_rx[pos-1] = ecc_rx[2];
                4   : sec_word_rx[pos-1] = ecc_rx[3];
                8   : sec_word_rx[pos-1] = ecc_rx[4];
                16  : sec_word_rx[pos-1] = ecc_rx[5];
                32  : sec_word_rx[pos-1] = ecc_rx[6];
                64  : sec_word_rx[pos-1] = ecc_rx[7];

                default: begin
                    sec_word_rx[pos-1] = data_rx[di];
                    di = di + 1;
                end
            endcase
        end

        // ------------------------------------------------------------
        // Step 3: calculate syndrome directly from received SEC word
        //
        // Each syndrome bit is the XOR of one Hamming check group,
        // including the received parity bit itself.
        //
        // syndrome[0] checks positions with bit0=1
        // syndrome[1] checks positions with bit1=1
        // ...
        // syndrome[6] checks positions with bit6=1
        // ------------------------------------------------------------
        syndrome = '0;

        for (p = 0; p < 7; p = p + 1) begin
            parity_bit = 1'b0;

            for (pos = 1; pos <= 127; pos = pos + 1) begin
                if ((pos & (1 << p)) != 0)
                    parity_bit = parity_bit ^ sec_word_rx[pos-1];
            end

            syndrome[p] = parity_bit;
        end

        // ------------------------------------------------------------
        // Step 4: overall parity check
        //
        // Encoder set ecc[0] = ^sec_word.
        // Therefore, a valid 128-bit packed word should have even parity:
        //   ^word_in == 0
        // Any odd-number bit error makes overall_check = 1.
        // ------------------------------------------------------------
        overall_check = ^word_in;

        // ------------------------------------------------------------
        // Step 5: SECDED decision
        //
        // syndrome = 0, overall = 0 : no error
        // syndrome !=0, overall = 1 : single-bit error in SEC word
        // syndrome = 0, overall = 1 : overall parity bit error only
        // syndrome !=0, overall = 0 : double-bit/even multi-bit error
        // ------------------------------------------------------------

        // No error
        if ((syndrome == 7'd0) && (overall_check == 1'b0)) begin
            err_detected      = 1'b0;
            err_corrected     = 1'b0;
            err_uncorrectable = 1'b0;
        end

        // Single-bit error in data or Hamming parity field
        else if ((syndrome != 7'd0) && (overall_check == 1'b1)) begin
            $display("ECC120 - SEU, correctable: syndrome=%0d, word_in=%h",
                     syndrome, word_in);

            err_detected      = 1'b1;
            err_corrected     = 1'b1;
            err_uncorrectable = 1'b0;

            if (!is_hamming_pos(syndrome)) begin
                // Data-bit error
                didx = secpos_to_dataidx(syndrome);

                if (didx >= 0) begin
                    $display("ECC120 - corrected data bit: data_idx=%0d, sec_pos=%0d",
                             didx, syndrome);

                    data_corrected[didx] = ~data_rx[didx];
                end
                else begin
                    $display("ECC120 - warning: invalid data index for syndrome=%0d",
                             syndrome);
                end
            end
            else begin
                // Hamming parity-bit error
                $display("ECC120 - corrected Hamming parity bit: sec_pos=%0d",
                         syndrome);

                case (syndrome)
                    7'd1  : ecc_corrected[1] = ~ecc_rx[1];
                    7'd2  : ecc_corrected[2] = ~ecc_rx[2];
                    7'd4  : ecc_corrected[3] = ~ecc_rx[3];
                    7'd8  : ecc_corrected[4] = ~ecc_rx[4];
                    7'd16 : ecc_corrected[5] = ~ecc_rx[5];
                    7'd32 : ecc_corrected[6] = ~ecc_rx[6];
                    7'd64 : ecc_corrected[7] = ~ecc_rx[7];
                    default: ;
                endcase
            end
        end

        // Overall parity bit error only
        else if ((syndrome == 7'd0) && (overall_check == 1'b1)) begin
            $display("ECC120 - overall parity error, correctable: word_in=%h",
                     word_in);

            err_detected      = 1'b1;
            err_corrected     = 1'b1;
            err_uncorrectable = 1'b0;

            ecc_corrected[0] = ~ecc_rx[0];
        end

        // Double-bit error or even-number multi-bit error
        else begin
            $display("ECC120 - MBU, uncorrectable: syndrome=%0d, overall_check=%0b, word_in=%h",
                     syndrome, overall_check, word_in);

            err_detected      = 1'b1;
            err_corrected     = 1'b0;
            err_uncorrectable = 1'b1;
        end

        // ------------------------------------------------------------
        // Step 6: repack corrected data/ecc into custom packed word
        // ------------------------------------------------------------
        di = 0;
        for (i = 0; i < 128; i = i + 1) begin
            case (i)
                0   : word_corrected[i] = ecc_corrected[0];
                16  : word_corrected[i] = ecc_corrected[1];
                32  : word_corrected[i] = ecc_corrected[2];
                48  : word_corrected[i] = ecc_corrected[3];
                64  : word_corrected[i] = ecc_corrected[4];
                80  : word_corrected[i] = ecc_corrected[5];
                96  : word_corrected[i] = ecc_corrected[6];
                112 : word_corrected[i] = ecc_corrected[7];

                default: begin
                    word_corrected[i] = data_corrected[di];
                    di = di + 1;
                end
            endcase
        end
    end

endmodule
