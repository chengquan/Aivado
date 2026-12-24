// acc_qwen_i4kv.c -- INT4+KV 变体薄壳(单一真源 acc_qwen.c, DEFS 给定义)
//
// 定位:实验变体,不交付。INT4xKV 功能 8/8 过金标准(commit f5d8816),
//   但 0.98s/token 比 datreuse-FP16 的 0.81 慢 20% -- 架构级否决(反量化展开链 1.49cyc/拍
//   > FP16 取数 1.24, 且天花板=BUF FP16 全宽写入拍数)。负结果详见 docs/踩坑总账。
// 变体靠 build_qwen.sh 的 DEFS 区分, 不靠源文件:_n1 配置就是本薄壳换一组 DEFS;
//   两种配置的产物 build/acc_qwen_i4kv{,_n1}.{bin,elf} 保留作实验证据。
#include "acc_qwen.c"
