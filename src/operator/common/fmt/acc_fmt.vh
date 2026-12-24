//=================================================================
// acc_fmt.vh -- 加速器里数据格式的统一编码、权重缩放方式、格式分组掩码与查询函数。
//   在模块体内(端口表之后)`include,每个模块各得一份 localparam / function,不定义任何宏。
//   使用者:共享格式库 common/fmt/ 的 fmt_* 模块;Python 侧同一套名字和数在 models/mx/mx_formats.py 的
//   ACC_FMT / WT_SCALE(check_vh() 逐项比对本文件),models/dse.py 与 gui/ops_builtin.json 按名字引用。
//
// 格式选择的方式:模块带参数 WT_FMT_SET(16 位掩码,第 ACC_FMT_x 位 = 编进格式 x),
//   结构上的取舍用 generate if (WT_FMT_SET & FMT_SET_...),运行时的格式判断用 fmt_in()(属于哪一组)或 fmt_is()(是哪一种),
//   掩码里只有一种格式时两者都是常数,综合后没有任何按格式的选择逻辑。
//=================================================================

// ---- 格式编码(fmt 端口、WT_FMT_SET 的位号)----
localparam [3:0] ACC_FMT_INT4       = 4'd0;   // 整数 4 位
localparam [3:0] ACC_FMT_INT8       = 4'd1;   // 整数 8 位
localparam [3:0] ACC_FMT_FP16       = 4'd2;   // IEEE 半精度
localparam [3:0] ACC_FMT_BF16       = 4'd3;   // bfloat16
localparam [3:0] ACC_FMT_FP8_E4M3   = 4'd4;   // FP8 E4M3(OCP),配 TENSOR / CHANNEL 缩放
localparam [3:0] ACC_FMT_FP8_E5M2   = 4'd5;   // FP8 E5M2(OCP),配 TENSOR / CHANNEL 缩放
localparam [3:0] ACC_FMT_FP20       = 4'd6;   // 内部 20 位浮点(fp 库)
localparam [3:0] ACC_FMT_MXINT8     = 4'd7;   // OCP MX:INT8 元素,32 块 E8M0
localparam [3:0] ACC_FMT_MXFP8_E4M3 = 4'd8;   // OCP MX:E4M3 元素,32 块 E8M0
localparam [3:0] ACC_FMT_MXFP8_E5M2 = 4'd9;   // OCP MX:E5M2 元素,32 块 E8M0
localparam [3:0] ACC_FMT_MXFP6_E3M2 = 4'd10;  // OCP MX:E3M2 元素,32 块 E8M0
localparam [3:0] ACC_FMT_MXFP6_E2M3 = 4'd11;  // OCP MX:E2M3 元素,32 块 E8M0
localparam [3:0] ACC_FMT_MXFP4      = 4'd12;  // OCP MX:E2M1 元素,32 块 E8M0
localparam [3:0] ACC_FMT_NVFP4      = 4'd13;  // NVFP4:E2M1 元素,16 块 E4M3 + FP32 张量缩放

// ---- 权重缩放方式 ----
localparam [2:0] WT_SCALE_NONE    = 3'd0;  // 无缩放
localparam [2:0] WT_SCALE_TENSOR  = 3'd1;  // 整个张量一个 FP32 缩放
localparam [2:0] WT_SCALE_CHANNEL = 3'd2;  // 每个输出通道一个 FP32 缩放
localparam [2:0] WT_SCALE_BLK32   = 3'd3;  // 每 32 个元素一个块缩放(OCP MX 的 E8M0)
localparam [2:0] WT_SCALE_BLK16   = 3'd4;  // 每 16 个元素一个块缩放(NVFP4 的 E4M3)
localparam [2:0] WT_SCALE_GRP     = 3'd5;  // 每个输出通道、每 G 个输入通道一个 FP16 系数(gemm 的 INT4,G = 128,组长由算子参数给)

// ---- 格式分组(掩码,位号同上)----
localparam [15:0] FMT_SET_E2M1    = (16'd1 << ACC_FMT_MXFP4) | (16'd1 << ACC_FMT_NVFP4);             // E2M1 元素
localparam [15:0] FMT_SET_E3M2    = (16'd1 << ACC_FMT_MXFP6_E3M2);                                     // E3M2 元素
localparam [15:0] FMT_SET_E2M3    = (16'd1 << ACC_FMT_MXFP6_E2M3);                                     // E2M3 元素
localparam [15:0] FMT_SET_E4M3    = (16'd1 << ACC_FMT_MXFP8_E4M3) | (16'd1 << ACC_FMT_FP8_E4M3);     // E4M3 元素
localparam [15:0] FMT_SET_E5M2    = (16'd1 << ACC_FMT_MXFP8_E5M2) | (16'd1 << ACC_FMT_FP8_E5M2);     // E5M2 元素
localparam [15:0] FMT_SET_I8ELEM  = (16'd1 << ACC_FMT_MXINT8);                                         // INT8 元素(×2^-6)
localparam [15:0] FMT_SET_FP8ELEM = FMT_SET_E4M3 | FMT_SET_E5M2;                                       // 有指数左移和特殊值的元素
localparam [15:0] FMT_SET_BLK32   = FMT_SET_I8ELEM | (16'd1 << ACC_FMT_MXFP8_E4M3) | (16'd1 << ACC_FMT_MXFP8_E5M2)
                                  | FMT_SET_E3M2 | FMT_SET_E2M3 | (16'd1 << ACC_FMT_MXFP4);            // E8M0 块缩放
localparam [15:0] FMT_SET_BLK16   = (16'd1 << ACC_FMT_NVFP4);                                          // E4M3 块缩放
localparam [15:0] FMT_SET_CHANNEL = (16'd1 << ACC_FMT_FP8_E4M3) | (16'd1 << ACC_FMT_FP8_E5M2);       // FP32 行缩放
localparam [15:0] FMT_SET_BLK     = FMT_SET_BLK32 | FMT_SET_BLK16;                                     // 带块缩放
localparam [15:0] FMT_SET_OSCALE  = FMT_SET_BLK16 | FMT_SET_CHANNEL;                                   // 要乘 FP32 输出缩放
localparam [15:0] FMT_SET_LIB     = FMT_SET_BLK32 | FMT_SET_BLK16 | FMT_SET_CHANNEL;                   // 库能算的全部权重格式

// fmt_in -- 格式 f 是否属于分组 grp,只在编进来的格式(set)里判断。
//   set 与 grp 不相交 → 常数 0;set 全在 grp 里 → 常数 1;否则是 f 的 4 输入函数。
function automatic fmt_in;
    input [15:0] set;  // 编进来的格式(WT_FMT_SET)
    input [15:0] grp;  // 分组掩码(FMT_SET_*)
    input [3:0]  f;    // 运行时的格式编码
    begin
        if ((set & grp) == 16'd0)       fmt_in = 1'b0;
        else if ((set & ~grp) == 16'd0) fmt_in = 1'b1;
        else                            fmt_in = set[f] & grp[f];
    end
endfunction

// fmt_is -- 运行时的格式 f 是不是 code 这一种,只在编进来的格式(set)里判断。
//   code 不在 set 里 → 常数 0;set 只有 code 一种 → 常数 1;否则就是 f == code(和直接比较是同一个电路,
//   B6-0 用它代替算子壳里的 wt_fmt == 常数:fmt_in 的 set[f] & grp[f] 写法逻辑相同,Vivado 却换了 LUT 映射)。
function automatic fmt_is;
    input [15:0] set;   // 编进来的格式(WT_FMT_SET)
    input [3:0]  code;  // 要判断的那一种(ACC_FMT_*)
    input [3:0]  f;     // 运行时的格式编码
    begin
        if (!set[code])                       fmt_is = 1'b0;
        else if (set == (16'd1 << code))      fmt_is = 1'b1;
        else                                  fmt_is = (f == code);
    end
endfunction

// fmt_bits -- 一个元素占的位数(块缩放另算)。
function automatic integer fmt_bits;
    input [3:0] f;  // 格式编码
    begin
        case (f)
            ACC_FMT_INT4, ACC_FMT_MXFP4, ACC_FMT_NVFP4:  fmt_bits = 4;
            ACC_FMT_MXFP6_E3M2, ACC_FMT_MXFP6_E2M3:      fmt_bits = 6;
            ACC_FMT_FP16, ACC_FMT_BF16:                  fmt_bits = 16;
            ACC_FMT_FP20:                                fmt_bits = 20;
            default:                                     fmt_bits = 8;
        endcase
    end
endfunction

// fmt_is_blk -- 格式带块缩放(OCP MX 的 32 块或 NVFP4 的 16 块)。
function automatic fmt_is_blk;
    input [3:0] f;  // 格式编码
    begin
        fmt_is_blk = FMT_SET_BLK[f];
    end
endfunction

// fmt_scale_bits -- 一个块缩放占的位数(E8M0 / E4M3 都是 8),没有块缩放给 0。
function automatic integer fmt_scale_bits;
    input [3:0] f;  // 格式编码
    begin
        fmt_scale_bits = fmt_is_blk(f) ? 8 : 0;
    end
endfunction
