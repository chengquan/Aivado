// acc_qwen_serve.c —— A5 5A 常驻服务版(aivado_agent 板端搭档)。
//   薄壳:单一真源 acc_qwen.c,此处只开 SERVE 开关(不 fork 源码)。
//   build: bash build_qwen.sh acc_qwen_serve   (默认 DEFS 已含 -DHW_RMS -DKV_CACHE)
#define SERVE 1
#include "acc_qwen.c"
