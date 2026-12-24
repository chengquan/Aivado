//=================================================================
// common_dma_codec —— DMA 边界上的格式编解码插口:DRAM 里的格式 FMT_MEM 和算子内部的格式 FMT_ENG 之间的换算。
//   谁例化它:common_dma_wr(写:引擎 → DRAM,编码)、common_dma_rd 的使用者(读:DRAM → 引擎,解码)。
//
//   格式编号同 common/fmt/acc_fmt.vh(INT4 0、INT8 1、FP16 2 …)。现在两边格式总是相同,只有直通这一种:
//     out = in,组合、零延迟,和没有这个模块逐位、逐拍相同。
//
//   这个插口是**等宽**的(进出都是 DW 位、一拍进一拍出),所以只能做「元素位数不变」的换算(例如 FP16 ↔ BF16)。
//   两边元素位数不同(DRAM 里 FP8、引擎吃 FP16)时一拍 DRAM 数据要变成两拍引擎数据,拍数变了,这个接口里没有握手,
//   不能硬塞进来 —— 要换成带握手的变速件,设计见 docs/B6-逐算子精度-设计.md §2.5
//   (比例 R = 引擎位数 / DRAM 位数只许 1、2、4;R = 1 时退化成这里的直通;写方向要求每行引擎拍数是 R 的倍数)。
//   算子对外的访存口位宽是构建期常数,精度只改一拍里有几个元素(作者确认)。
//
//   两边格式不同而这里还没有那一支时,在展开时就报错停下:例化一个不存在的模块 common_dma_codec_missing,
//   综合和仿真都一样(不靠 initial $display,那只在仿真里生效,综合时会悄悄变成直通)。
//=================================================================
module common_dma_codec #(
    parameter DW      = 256,  // 一拍的位宽(进出相同)
    parameter FMT_MEM = 2,    // DRAM 里的格式编号
    parameter FMT_ENG = 2     // 算子内部的格式编号
) (
    input  [DW-1:0] in,       // 一拍(写:引擎给的;读:DRAM 读回的)
    output [DW-1:0] out       // 换算后的一拍
);

generate
    if (FMT_MEM == FMT_ENG) begin: g_same
        assign out = in;
    end else begin: g_missing
        common_dma_codec_missing u_missing ();  // 没有这一对格式的编解码件:展开时报错
    end
endgenerate

endmodule
