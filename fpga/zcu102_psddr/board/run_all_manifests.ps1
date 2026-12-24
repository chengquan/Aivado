# run_all_manifests.ps1 —— 纯 PS 平台的 14 份交付清单 + TinyStories(2026-12-09 搬到纯 PS,还没上板),外加十四步对照(融合档 cnn_pso_fuse;INT4 / INT8 权重三步;VGG-16 的 1 MB / 512 KB 两档权重缓存
#   各跑一次测时固件;32×32 阵列上 DSE 选的缓存和交付不同的三份,交付那颗和对照那颗各跑一次),按安全次序在板上跑一遍,
#   每一步的串口 / xsct 输出存成 .txt,最后写一张汇总;板子一挂住就停,不往下跑。
#
#   用法(在仓库根目录或任何地方都行,脚本按自己的位置找仓库):
#     powershell -ExecutionPolicy Bypass -File fpga\zcu102_psddr\board\run_all_manifests.ps1
#       [-OutDir formal\board\data-2026-12-07\cachefix]   日志目录(相对仓库根)
#       [-Only resnet20,vgg16]                             只跑这几步(次序仍按下表)
#       [-From qwen05b]                                    从这一步开始(断点续跑;前面的不跑)
#       [-NoFuse]                                          不跑融合档那一步
#       [-NoVggBuf]                                        不跑 VGG-16 缓存对照那两步
#       [-NoBuf32]                                         不跑 32×32 缓存对照那六步
#       [-NoW4Cmp]                                         不跑 INT4 / INT8 权重对照那三步
#       [-NoRd512]                                         不跑卷积 512 装载的两步对照(vgg16_rd512_timed、resnet50_rd512)
#       [-Ranking]                                         只跑 DSE 硬件排序实验那 37 步(见下面「排序实验」;不带它时 R_* / E2* 那几步不跑)
#       [-Budget]                                          只跑预算切换实验那 9 步(见下面「预算切换实验」;不带它时 B_* 那几步不跑)
#       [-Supp]                                            只跑 12-17 补测那 10 步(见下面「补测」;不带它时 S_* 那几步不跑)
#       [-DryRun]                                          只打印要执行的命令,不碰板子
#
#   次序(为什么这样排):
#     bit 跟着统一重建表 docs/重建清单-2026-12-09.md(2026-12-10 对过):resnet20 烧 p32fb64rd512,vgg16 / resnet50 / vgg16_w4_timed
#       烧 p64w4rd512(p64w4 那颗不在交付里,排序实验另建它,见下);步骤名和 models/dse_validation_prereg.json 的 step 一致,板上日志 board_<步骤>.txt
#       直接给 `python models/dse_validation.py --board-logs <目录>`。登记里另有几步不在这张表里(要另编固件或换 bit 保留权重,手动跑):
#       E1_resnet20_t64rd512(Tin 64 的固件和权重包还没有)、*_rd512 的三个 transformer(load_sd_any 烧的是 256 位基础 bit,
#       装完要 reprogram_keep_weights.tcl 换 rd512 bit)。E2_vgg16_w4_b512emu / E2c_vgg16_int8_b512emu 2026-12-10 编了固件,进了 -Ranking 那几步。
#     CNN 六份 + 融合档:每一步先 boot_ps_program.tcl 烧这份清单的 bit(FSBL 拉起 PS-DDR),再 aivado deploy 经串口灌权重和固件;
#       同一颗 bit 的放在一起(p32fb64rd512 → p32w4 ×2 → p64w4rd512 ×2 → pdw → fuse)。2026-12-09 起 VGG-16 / ResNet-50 交付 INT4 权重
#       (p32w4 / p64w4 = p32 / p64 + CONV_WT_FMT_SET=16'h0001,清单 vgg16 / resnet50 / vgg16_t32 / resnet50_t32);
#       INT8 的四份改名成 *_int8,在下面的对照步骤里跑(docs/rtl-cleanup/2026-12-09-cnn-w4.md)。
#     VGG-16 的 DSE 精确选择(2026-12-10 owner 定加建,外部审稿要「每个工作负载现行 DSE 选的那颗都上板」):vgg16_w4_b512 = p64w4b512rd512(512 KB)
#       + 清单 vgg16_w4_b512 自己的固件(按 512 KB 切批的 INT4 测时版,md5 6efcc3da;不能用按 1 MB 切批的交付固件),紧跟 vgg16_w4_timed(1 MB 那颗)。
#     INT4 / INT8 对照(-NoW4Cmp 不跑):vgg16_w4_timed = p64w4rd512 + INT4 测时固件(-DC8_WTDW=4 -DPROF -DHW_CNT,按 1 MB 切批),
#       和 vgg16_1mb_timed(INT8)比每张的拍数;vgg16_t32_w4_timed = p32w4 + 同样选项按 256 KB 切批,和 vgg16_t32_timed 比;
#       resnet50_int8 = INT8 对照清单在 p64 上原样跑(固件自己印 TCLKRAW),和交付的 resnet50(INT4)比。
#     MX 自测 → Qwen MX → Qwen → Qwen base → DeiT → ViT → GPT-2 → Gemma:LLM / ViT 的权重从 SD 卡灌
#       (load_sd_any.tcl <qwenmx|qwen|qwenbase|deit|vit|gpt2|gemma>,同时烧匹配的 bit、核对 sum32),再 deploy --skip-weights。
#     VGG-16 缓存对照(Gemma 之前):vgg16_1mb_timed = INT8 的 p64(1 MB,清单 vgg16_int8)+ 测时固件(-DPROF -DHW_CNT,按 1 MB 切批),
#       vgg16_buf512 = p64b512(512 KB,不交付)+ 同样选项按 512 KB 切批的测时固件(清单 vgg16_buf512.json)。两步连着跑,
#       各给一行 [TCLKRAW tot_cyc=…](÷130 = 每张的拍数)和 130/130 逐字节判据;和 量 8.33 ms 的方法相同。
#     32×32 缓存对照(也在 Gemma 之前):重标后的 DSE 给三份 32×32 清单选的权重缓存与 256 KB 不同,每一对先跑 256 KB 那颗、
#       紧接着跑 DSE 选的那颗(交付:ResNet-20 用 64 KB 那颗,两份 32×32 VGG / ResNet-50 用 256 KB):
#       vgg16_t32_timed = INT8 的 p32(256 KB,清单 vgg16_t32_int8)+ 测时固件(-DDATREUSE=1 -DPROF -DHW_CNT,按 256 KB 切批),
#         vgg16_t32_buf512 = p32b512(512 KB)+ 同样选项按 512 KB 切批的测时固件(清单 vgg16_t32_buf512.json);各给 [TCLKRAW tot_cyc=…](÷2)和 2/2;
#       resnet50_t32_256k = INT8 清单 resnet50_t32_int8 原样跑一次(固件本来就印 TCLKRAW),
#         resnet50_t32_buf512 = p32b512 + 按 512 KB 切批生成的固件(清单 resnet50_t32_buf512.json);
#       resnet20_buf256 = p32f(256 KB,对照清单 resnet20_buf256.json),resnet20_rd256 = p32fb64(64 KB、256 位卷积装载,清单 resnet20_rd256.json,
#         原交付 resnet20 的拷贝;2026-12-10 以前这两步叫 resnet20_256k / resnet20_buf64,旧日志目录里还是旧名);
#         两步各给 [2IMG … tot_cyc=… N=20] 和 20/20。
#       烧 bit 会复位 PS-DDR,所以每一步都重灌权重(ResNet-50 两步各约 6 分钟)。
#     卷积 512 装载对照(-NoRd512 不跑):vgg16_rd512_timed = p64rd512 + INT8 测时固件(和 vgg16_1mb_timed 同一份,按 1 MB 切批),
#       resnet50_rd512 = p64rd512 + 清单 resnet50_rd512 原样(固件本来就印 TCLKRAW)。
#     DSE 硬件排序实验(-Ranking;改进清单第 53 条,docs/rtl-cleanup/2026-12-10-dse-validation.md §8):VGG-16 / DeiT-S / GPT-2 各约 10 个候选,
#       步骤名 = models/dse_validation_prereg.json 的 ranking 段($RANK,和登记同序;check_all 的 dse-valid 核对两边一致、--prog 固件的 md5 在这里)。
#       已经在上面的步骤(vgg16_w4_timed、vgg16_1mb_timed、deit_small_mx 等 9 步)照用,一份日志两处读;新加的 28 步名字以 R_ / E2 开头。
#       候选里 3 颗 bit 是排序实验另建的(p64w4、deit_mx256、gpt2_mx256,docs/重建清单-2026-12-09.md「排序实验」),其余在重建清单里本来就建或已有;
#       缓存档和 MX 行数在同一颗 bit 上换固件模拟(--prog,-DWT_CACHE_BYTES 切批 / -DMX_CHUNK 分批),忠实性见 models/dse_validation.py 第 9 节。
#       GPT-2 量 T = 63 的预填充(清单 *_p64,固件 -DPROMPT64,[TTFT_RAW cycles=]);deitmx2 / gpt2mx2 要卡上有 deit_m2.bin / gpt2_m2.bin(256 位布局的权重包)。
#       R_gpt2_rd512_p64 用 load_sd_any.tcl gpt2 灌权重、AIVADO_BIT_OVERRIDE 烧 rd512 那颗(步骤表的 Bit 字段);R_deit_fp16_t8 的权重经串口灌(约 7 分钟)。
#       跑完:python models/dse_validation.py --board-logs <OutDir>(Spearman ρ、两两逆序率、top-k、实测遗憾)。
#     预算切换实验(-Budget;2026-12-17,改进清单第 92 条):DSE 在 LUT 等效预算上限下选中、12-16/17 补建的 6 颗 bit 各上板一次,
#       步骤名 = models/dse_budget_prereg.json(final 工作树,上板前提交)的 step。bit 先从各自的子目录拷到 fpga/zcu102_psddr/。
#       p32w4b512rd512 / p32w4b128:VGG-16(清单 vgg16_t32_n130,测时 INT4 固件按 bit 的缓存切批、核对 130 张)+ ResNet-50(resnet50_t32 + 按缓存生成的固件);
#       p64w4b256rd512:VGG-16(和 R_vgg16_w4_rd512_b256 同一份固件,那一步是 1 MB 那颗上的模拟)+ ResNet-50;
#       p64fb64rd512:ResNet-20 的 Tin 64 版(清单 resnet20_t64,R20_TIN=64 打的包 + -DC8_TIN=64 的 r20pack);
#       ResNet-50 的三份固件用 final 工作树的生成器编(_fix:12-15 修过的自检权重偏移 WT_BYTES,本分支的模板还是旧的,INT4 时自检必报 1624 字节不符)。
#       llm_mx256 / llm_mx4r256:Qwen MX,权重是读口 256 位布局的 qwen_mx.bin(SD 卡 load_sd_any.tcl qwenmx2,Bit 字段烧这两颗),
#       固件 = 交付 Qwen MX 的宏去掉 -DMX512、加 -DTOKCYC(每个解码 token 打 [TOKcyc pos=… cyc=…])。
#     补测(-Supp;2026-12-17,改进清单第 92 条后续):预算实验里还没上板的几颗交付 / 重建 bit 各跑一次,外加 LLM 的片上每 token 拍数。
#       vgg16_w4_b512(15.5 档 DSE 选的 512 KB 那颗)、resnet20(交付 p32fb64rd512)、deit_small / vit_small(deit_pso)照用上面的步骤;
#       S_gpt2_* / S_qwen_*:交付清单的宏 + -DTOKCYC(5 token 提示,每个解码 token 打 [TOKcyc pos=… cyc=…]);固件 12-16 编好,
#       12-17 在 WSL 用同样的宏重编,md5 逐字节相同(交付的四份不带 TOKCYC 的也重编核对过,= 清单 firmware_md5)。
#       rd512 两颗(gpt2_rd512_pso / llm_rd512_pso)用 Bit 字段烧,权重照 gpt2 / qwen 从 SD 卡灌(和 R_gpt2_rd512_p64 同一做法)。
#     TinyStories(2026-12-09 搬到纯 PS):烧 zcu102_deit_pso.bit,权重经串口灌(约 7 分钟,没有 SD 卡快灌)。
#     Gemma 放最后:「灌完 Gemma 接着灌 DeiT」两次把 PS 的调试口挂死(DAP / AXI AP transaction error,只能上电复位;
#       docs/性能优化与问题定位-台账.md 第 3 节 、两条)。脚本另外检查:选出来的步骤里 gemma / gemmamx 后面紧跟
#       deit / vit / deitmx / vitmx 时拒绝运行。
#
#   什么时候停(板子挂住,往下跑没有意义,要上电复位):
#     - xsct 那一步报 DAP / AXI AP transaction error / 找不到 A53,或者超时;xsct 别的失败(缺文件、sum32 不对)也停 ——
#       认的是日志里有没有 `STEP: ready` 那一行(三个烧写脚本成功时最后都打它):Vitis 的 xsct.bat 不把 Tcl 的 exit 码传出来,
#       脚本 `exit 1` 它也返回 0(实测),所以不能只看退出码;
#     - deploy 退出码 3 / 4(串口装载器不应答)、1 / 2(串口打不开、缺文件);
#     - deploy 退出码 6 且 go 之后串口一个字都没有(固件一开跑就没声了)。
#     deploy 退出码 5(结果和 golden 不符)或 6 但已经有输出(没跑完):记 FAIL,接着跑下一步(下一步会重新烧 bit)。
#   输出:<OutDir>\board_<步骤>.txt(deploy 的全部输出)、xsct_<步骤>.txt(烧 bit / 灌权重)、run_summary.txt(每步结果)。
#   控制台只打 ASCII(PS 5.1 的控制台装不下中文);日志文件是 UTF-8。
param(
    [string]$OutDir = "formal\board\data-2026-12-07\cachefix",
    [string[]]$Only = @(),
    [string]$From = "",
    [switch]$NoFuse,
    [switch]$NoVggBuf,
    [switch]$NoBuf32,
    [switch]$NoW4Cmp,
    [switch]$NoRd512,
    [switch]$Ranking,
    [switch]$Budget,
    [switch]$Supp,
    [switch]$DryRun
)
$ErrorActionPreference = "Stop"
$ROOT = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path
Set-Location $ROOT
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$env:PYTHONIOENCODING = "utf-8"

#---------------- 步骤表 ----------------
#   Prog = xsct 那一步(boot = boot_ps_program.tcl <bit>;sd = load_sd_any.tcl <名字>);Deploy = aivado deploy 的参数
$PSD = "fpga/zcu102_psddr"
#   --prog 跑的固件不是清单的交付件,开跑前按这里的 md5 核对(Md5 字段)
$FUSE_FW  = "sdk/baremetal/build/mbv2_fuse.bin"
$FUSE_MD5 = "e27fe93de14da4bb81c26fb183ec82c9"   # acc_gen_mobilenetv2_im2col + 交付配方 + -DUSE_FUSE_OP -DFUSE_MIN_HOUT=14(dw / 融合驱动看到起跑被拒就不等满超时;结束前查 STATUS.berr)
$VGG1M_FW  = "sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt.bin"
$VGG1M_MD5 = "713bbb9bbc5f5677525eec8d022f7dbb"  # build_qwen.sh acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=1048576 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_hwcnt
$VGG32_FW  = "sdk/baremetal/build/acc_vgg16_pc_t32_hwcnt.bin"
$VGG32_MD5 = "d9fee2d4c5a6b5dfb929ead79799ec56"  # build_qwen.sh acc_vgg16_pc_t32 '-DDATREUSE=1 -DWT_CACHE_BYTES=262144 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t32_hwcnt
$VGGW4_FW   = "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt.bin"
$VGGW4_MD5  = "da9830d32803419b342abaa14afef7b6"  # build_qwen.sh acc_vgg16_pc_t64 '-DNRUN=130 -DWT_CACHE_BYTES=1048576 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t64_w4_hwcnt
$VGG32W4_FW  = "sdk/baremetal/build/acc_vgg16_pc_t32_w4_hwcnt.bin"
$VGG32W4_MD5 = "df9b3e79839a42f53fbb76e24d3b9c7c"  # build_qwen.sh acc_vgg16_pc_t32 '-DDATREUSE=1 -DWT_CACHE_BYTES=262144 -DC8_WTDW=4 -DPROF -DHW_CNT -DCYC_PER_MS=100000' acc_vgg16_pc_t32_w4_hwcnt
$W4CMP = @("vgg16_w4_timed", "vgg16_t32_w4_timed", "resnet50_int8")
$BUF32 = @("vgg16_t32_timed", "vgg16_t32_buf512", "resnet50_t32_256k", "resnet50_t32_buf512", "resnet20_buf256", "resnet20_rd256")
$RD512 = @("vgg16_rd512_timed", "resnet50_rd512")
#   DSE 硬件排序实验的全部步骤(= models/dse_validation_prereg.json 的 ranking 段,同序);RANKNEW = 只属于排序实验的那几步
$RANK = @("E2_vgg16_w4_b512emu", "vgg16_w4_timed", "R_vgg16_w4_rd512_b256", "R_vgg16_w4_rd512_b128", "R_vgg16_w4_rd256_b512", "R_vgg16_w4_rd256_1m", "R_vgg16_w4_rd256_b256", "vgg16_rd512_timed", "R_vgg16_i8_rd512_b512", "R_vgg16_i8_rd512_b256", "vgg16_t32_w4_timed", "vgg16_1mb_timed", "vgg16_buf512", "E2c_vgg16_int8_b512emu", "vgg16_t32_buf512", "vgg16_t32_timed", "deit_small_mx", "R_deit_mx256", "R_deit_mx_c4", "deit_small", "R_deit_mx256_c4", "R_deit_mx_c2", "R_deit_mx256_c2", "R_deit_mx_c1", "R_deit_fp16_t8", "R_deit_mx256_c1", "R_gpt2_mx_p64", "R_gpt2_mx256_p64", "R_gpt2_mx_p64_c4", "R_gpt2_rd512_p64", "R_gpt2_fp16_p64", "R_gpt2_mx256_p64_c4", "R_gpt2_mx_p64_c2", "R_gpt2_mx256_p64_c2", "R_gpt2_mx_p64_c1", "R_gpt2_mx256_p64_c1", "R_gpt2_mx256")
$RANKNEW = @($RANK | Where-Object { $_ -like "R_*" -or $_ -like "E2*" })
#   预算切换实验的步骤(-Budget;= models/dse_budget_prereg.json 的 step,同序)
$BSTEPS = @("B_vgg16_p32w4b512rd512", "B_resnet50_p32w4b512rd512", "B_vgg16_p32w4b128", "B_resnet50_p32w4b128", "B_vgg16_p64w4b256rd512", "B_resnet50_p64w4b256rd512", "B_resnet20_p64fb64rd512", "B_qwen_mx256", "B_qwen_mx4r256")
#   12-17 补测(-Supp)
$SSTEPS = @("vgg16_w4_b512", "resnet20", "deit_small", "vit_small", "S_gpt2_fp16_tokcyc", "S_gpt2_rd512_tokcyc", "S_gpt2_mx_tokcyc", "S_qwen_fp16_tokcyc", "S_qwen_rd512_tokcyc", "S_qwen_mx_tokcyc")
$STEPS = @(
    @{ Name="resnet20";         Prog=@("boot", "$PSD/zcu102_cnn_pso_p32fb64rd512.bit"); Deploy=@("resnet20") },
    @{ Name="vgg16_t32";        Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4.bit"); Deploy=@("vgg16_t32") },
    @{ Name="resnet50_t32";     Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4.bit"); Deploy=@("resnet50_t32") },
    @{ Name="vgg16";            Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4rd512.bit"); Deploy=@("vgg16") },
    @{ Name="resnet50";         Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4rd512.bit"); Deploy=@("resnet50") },
    @{ Name="mobilenetv2";      Prog=@("boot", "$PSD/zcu102_cnn_pso_pdw.bit");  Deploy=@("mobilenetv2") },
    @{ Name="mobilenetv2_fuse"; Prog=@("boot", "$PSD/zcu102_cnn_pso_fuse.bit"); Deploy=@("mobilenetv2", "--prog", $FUSE_FW); Md5=$FUSE_MD5 },
    @{ Name="mx_selftest";      Prog=@("boot", "$PSD/zcu102_llm_mx_pso.bit");   Deploy=@("mx_selftest") },
    @{ Name="qwen05b_mx";       Prog=@("sd", "qwenmx");   Deploy=@("qwen05b_mx", "--skip-weights") },
    @{ Name="qwen05b";          Prog=@("sd", "qwen");     Deploy=@("qwen05b", "--skip-weights") },
    @{ Name="qwen05b_base";     Prog=@("sd", "qwenbase"); Deploy=@("qwen05b_base", "--skip-weights") },
    @{ Name="deit_small";       Prog=@("sd", "deit");     Deploy=@("deit_small", "--skip-weights") },
    @{ Name="vit_small";        Prog=@("sd", "vit");      Deploy=@("vit_small", "--skip-weights") },
    @{ Name="tinystories";      Prog=@("boot", "$PSD/zcu102_deit_pso.bit");  Deploy=@("tinystories") },   # 2026-12-09 搬到纯 PS(DeiT 那颗 bit;权重走串口)
    @{ Name="gpt2_small";       Prog=@("sd", "gpt2");     Deploy=@("gpt2_small", "--skip-weights") },
    @{ Name="vgg16_w4_timed";   Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4rd512.bit"); Deploy=@("vgg16", "--prog", $VGGW4_FW); Md5=$VGGW4_MD5 },
    @{ Name="vgg16_w4_b512";    Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4b512rd512.bit"); Deploy=@("vgg16_w4_b512") },   # VGG-16 现行 DSE 的精确选择(512 KB;owner 2026-12-10 加建),清单自带按 512 KB 切批的测时固件
    @{ Name="vgg16_1mb_timed";  Prog=@("boot", "$PSD/zcu102_cnn_pso_p64.bit");     Deploy=@("vgg16_int8", "--prog", $VGG1M_FW); Md5=$VGG1M_MD5 },
    @{ Name="resnet50_int8";    Prog=@("boot", "$PSD/zcu102_cnn_pso_p64.bit");     Deploy=@("resnet50_int8") },
    @{ Name="vgg16_rd512_timed"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64rd512.bit"); Deploy=@("vgg16_rd512", "--prog", $VGG1M_FW); Md5=$VGG1M_MD5 },
    @{ Name="resnet50_rd512";   Prog=@("boot", "$PSD/zcu102_cnn_pso_p64rd512.bit"); Deploy=@("resnet50_rd512") },
    @{ Name="vgg16_buf512";     Prog=@("boot", "$PSD/zcu102_cnn_pso_p64b512.bit"); Deploy=@("vgg16_buf512") },
    @{ Name="vgg16_t32_w4_timed";  Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4.bit");   Deploy=@("vgg16_t32", "--prog", $VGG32W4_FW); Md5=$VGG32W4_MD5 },
    @{ Name="vgg16_t32_timed";     Prog=@("boot", "$PSD/zcu102_cnn_pso_p32.bit");     Deploy=@("vgg16_t32_int8", "--prog", $VGG32_FW); Md5=$VGG32_MD5 },
    @{ Name="vgg16_t32_buf512";    Prog=@("boot", "$PSD/zcu102_cnn_pso_p32b512.bit"); Deploy=@("vgg16_t32_buf512") },
    @{ Name="resnet50_t32_256k";   Prog=@("boot", "$PSD/zcu102_cnn_pso_p32.bit");     Deploy=@("resnet50_t32_int8") },
    @{ Name="resnet50_t32_buf512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p32b512.bit"); Deploy=@("resnet50_t32_buf512") },
    @{ Name="resnet20_buf256";     Prog=@("boot", "$PSD/zcu102_cnn_pso_p32f.bit");    Deploy=@("resnet20_buf256") },
    @{ Name="resnet20_rd256";      Prog=@("boot", "$PSD/zcu102_cnn_pso_p32fb64.bit"); Deploy=@("resnet20_rd256") },
    #   ---- DSE 硬件排序实验(-Ranking;步骤名 = models/dse_validation_prereg.json 的 ranking 段)----
    @{ Name="E2_vgg16_w4_b512emu"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4rd512.bit"); Deploy=@("vgg16", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b512.bin"); Md5="6efcc3daec045c5439cf71acf1bbe171" },
    @{ Name="R_vgg16_w4_rd512_b256"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4rd512.bit"); Deploy=@("vgg16", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b256.bin"); Md5="607443ab6ccf291aef51bb353d65d2ee" },
    @{ Name="R_vgg16_w4_rd512_b128"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4rd512.bit"); Deploy=@("vgg16", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b128.bin"); Md5="665d8c09e7fcea2476de3888f41af9ca" },
    @{ Name="R_vgg16_w4_rd256_b512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4.bit"); Deploy=@("vgg16_w4_rd256", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b512.bin"); Md5="6efcc3daec045c5439cf71acf1bbe171" },
    @{ Name="R_vgg16_w4_rd256_1m"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4.bit"); Deploy=@("vgg16_w4_rd256", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt.bin"); Md5="da9830d32803419b342abaa14afef7b6" },
    @{ Name="R_vgg16_w4_rd256_b256"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4.bit"); Deploy=@("vgg16_w4_rd256", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b256.bin"); Md5="607443ab6ccf291aef51bb353d65d2ee" },
    @{ Name="R_vgg16_i8_rd512_b512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64rd512.bit"); Deploy=@("vgg16_rd512", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt_b512.bin"); Md5="6549d3870b71b5f416f87ab894cd2c61" },
    @{ Name="R_vgg16_i8_rd512_b256"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64rd512.bit"); Deploy=@("vgg16_rd512", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt_b256.bin"); Md5="b80ca853741cd21fbfa1366b635837a2" },
    @{ Name="E2c_vgg16_int8_b512emu"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64.bit"); Deploy=@("vgg16_int8", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_hwcnt_b512.bin"); Md5="6549d3870b71b5f416f87ab894cd2c61" },
    @{ Name="R_deit_mx256"; Prog=@("sd", "deitmx2"); Deploy=@("deit_small_mx256", "--skip-weights") },
    @{ Name="R_deit_mx_c4"; Prog=@("sd", "deitmx"); Deploy=@("deit_small_mx", "--prog", "sdk/baremetal/build/acc_deit_mx_c4.bin", "--skip-weights"); Md5="e74fc478e03c7089cca5fa331256402c" },
    @{ Name="R_deit_mx256_c4"; Prog=@("sd", "deitmx2"); Deploy=@("deit_small_mx256", "--prog", "sdk/baremetal/build/acc_deit_mx256_c4.bin", "--skip-weights"); Md5="b8e15595b5c495ad9f61c765e974b24b" },
    @{ Name="R_deit_mx_c2"; Prog=@("sd", "deitmx"); Deploy=@("deit_small_mx", "--prog", "sdk/baremetal/build/acc_deit_mx_c2.bin", "--skip-weights"); Md5="6f915554720e2409868d907f220367f9" },
    @{ Name="R_deit_mx256_c2"; Prog=@("sd", "deitmx2"); Deploy=@("deit_small_mx256", "--prog", "sdk/baremetal/build/acc_deit_mx256_c2.bin", "--skip-weights"); Md5="f553847bb5e215252a30d733d95f2956" },
    @{ Name="R_deit_mx_c1"; Prog=@("sd", "deitmx"); Deploy=@("deit_small_mx", "--prog", "sdk/baremetal/build/acc_deit_mx_c1.bin", "--skip-weights"); Md5="e38c5dcd1603ee112dc11af61570b8f9" },
    @{ Name="R_deit_fp16_t8"; Prog=@("boot", "$PSD/zcu102_deit_t8_pso.bit"); Deploy=@("deit_small_t8") },
    @{ Name="R_deit_mx256_c1"; Prog=@("sd", "deitmx2"); Deploy=@("deit_small_mx256", "--prog", "sdk/baremetal/build/acc_deit_mx256_c1.bin", "--skip-weights"); Md5="caf6beb3ddbd8be47e064d64c27254f6" },
    @{ Name="R_gpt2_mx_p64"; Prog=@("sd", "gpt2mx"); Deploy=@("gpt2_small_mx_p64", "--skip-weights") },
    @{ Name="R_gpt2_mx256_p64"; Prog=@("sd", "gpt2mx2"); Deploy=@("gpt2_small_mx256_p64", "--skip-weights") },
    @{ Name="R_gpt2_mx_p64_c4"; Prog=@("sd", "gpt2mx"); Deploy=@("gpt2_small_mx_p64", "--prog", "sdk/baremetal/build/acc_gpt2_mx_p64_c4.bin", "--skip-weights"); Md5="e7283108418e04d32cfe2923a69b2823" },
    @{ Name="R_gpt2_rd512_p64"; Prog=@("sd", "gpt2"); Deploy=@("gpt2_small_rd512_p64", "--skip-weights"); Bit="$PSD/zcu102_gpt2_rd512_pso.bit" },
    @{ Name="R_gpt2_fp16_p64"; Prog=@("sd", "gpt2"); Deploy=@("gpt2_small_p64", "--skip-weights") },
    @{ Name="R_gpt2_mx256_p64_c4"; Prog=@("sd", "gpt2mx2"); Deploy=@("gpt2_small_mx256_p64", "--prog", "sdk/baremetal/build/acc_gpt2_mx256_p64_c4.bin", "--skip-weights"); Md5="72ea5691773b3c7f03be2fddb6223aee" },
    @{ Name="R_gpt2_mx_p64_c2"; Prog=@("sd", "gpt2mx"); Deploy=@("gpt2_small_mx_p64", "--prog", "sdk/baremetal/build/acc_gpt2_mx_p64_c2.bin", "--skip-weights"); Md5="15528dce90b42226d3058811c62da1e9" },
    @{ Name="R_gpt2_mx256_p64_c2"; Prog=@("sd", "gpt2mx2"); Deploy=@("gpt2_small_mx256_p64", "--prog", "sdk/baremetal/build/acc_gpt2_mx256_p64_c2.bin", "--skip-weights"); Md5="af0dbf673ee55959d55afad7a11ffad3" },
    @{ Name="R_gpt2_mx_p64_c1"; Prog=@("sd", "gpt2mx"); Deploy=@("gpt2_small_mx_p64", "--prog", "sdk/baremetal/build/acc_gpt2_mx_p64_c1.bin", "--skip-weights"); Md5="87f9ec8811314a5db7a9f55d2872e90c" },
    @{ Name="R_gpt2_mx256_p64_c1"; Prog=@("sd", "gpt2mx2"); Deploy=@("gpt2_small_mx256_p64", "--prog", "sdk/baremetal/build/acc_gpt2_mx256_p64_c1.bin", "--skip-weights"); Md5="cebc0bccb99631af9c695f96a728e88d" },
    @{ Name="R_gpt2_mx256"; Prog=@("sd", "gpt2mx2"); Deploy=@("gpt2_small_mx256", "--skip-weights") },
    #   ---- 预算切换实验(-Budget;步骤名 = models/dse_budget_prereg.json 的 step)----
    @{ Name="B_vgg16_p32w4b512rd512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4b512rd512.bit"); Deploy=@("vgg16_t32_n130", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t32_w4_hwcnt_n130_b512.bin"); Md5="b8a8424fc1ee32b095b978e6ac6a9d19" },
    @{ Name="B_resnet50_p32w4b512rd512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4b512rd512.bit"); Deploy=@("resnet50_t32", "--prog", "sdk/baremetal/build/acc_gen_resnet50_t32_w4_b512_fix.bin"); Md5="eae0990cf1e43c575c7f0aa44af6b95f" },
    @{ Name="B_vgg16_p32w4b128"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4b128.bit"); Deploy=@("vgg16_t32_n130", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t32_w4_hwcnt_n130_b128.bin"); Md5="ef21377abaa5c8eb1de550ed369f6d2d" },
    @{ Name="B_resnet50_p32w4b128"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p32w4b128.bit"); Deploy=@("resnet50_t32", "--prog", "sdk/baremetal/build/acc_gen_resnet50_t32_w4_b128_fix.bin"); Md5="7fec0d9bbd48b1caede1d65f7ed095cb" },
    @{ Name="B_vgg16_p64w4b256rd512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4b256rd512.bit"); Deploy=@("vgg16", "--prog", "sdk/baremetal/build/acc_vgg16_pc_t64_w4_hwcnt_b256.bin"); Md5="607443ab6ccf291aef51bb353d65d2ee" },
    @{ Name="B_resnet50_p64w4b256rd512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64w4b256rd512.bit"); Deploy=@("resnet50", "--prog", "sdk/baremetal/build/acc_gen_resnet50_w4_b256_fix.bin"); Md5="948697c022ef133954d464e510192eb7" },
    @{ Name="B_resnet20_p64fb64rd512"; Prog=@("boot", "$PSD/zcu102_cnn_pso_p64fb64rd512.bit"); Deploy=@("resnet20_t64", "--prog", "sdk/baremetal/build/acc_r20pack_t64.bin"); Md5="9cbe75838559a1394a1fdc4f4e6cca5a" },
    @{ Name="B_qwen_mx256"; Prog=@("sd", "qwenmx2"); Deploy=@("qwen05b_mx", "--prog", "sdk/baremetal/build/acc_qwen_mx256_tokcyc.bin", "--skip-weights"); Md5="0169f902054a3ba7f513e540e93e272f"; Bit="$PSD/zcu102_llm_mx256_pso.bit" },
    @{ Name="B_qwen_mx4r256"; Prog=@("sd", "qwenmx2"); Deploy=@("qwen05b_mx", "--prog", "sdk/baremetal/build/acc_qwen_mx256_tokcyc.bin", "--skip-weights"); Md5="0169f902054a3ba7f513e540e93e272f"; Bit="$PSD/zcu102_llm_mx4r256_pso.bit" },
    #   ---- 12-17 补测(-Supp)----
    @{ Name="S_gpt2_fp16_tokcyc"; Prog=@("sd", "gpt2"); Deploy=@("gpt2_small", "--prog", "sdk/baremetal/build/acc_gpt2_tokcyc.bin", "--skip-weights"); Md5="b8cbcbdd9a507d3ee847049447234edb" },
    @{ Name="S_gpt2_rd512_tokcyc"; Prog=@("sd", "gpt2"); Deploy=@("gpt2_small_rd512", "--prog", "sdk/baremetal/build/acc_gpt2_tokcyc.bin", "--skip-weights"); Md5="b8cbcbdd9a507d3ee847049447234edb"; Bit="$PSD/zcu102_gpt2_rd512_pso.bit" },
    @{ Name="S_gpt2_mx_tokcyc"; Prog=@("sd", "gpt2mx"); Deploy=@("gpt2_small_mx", "--prog", "sdk/baremetal/build/acc_gpt2_mx_tokcyc.bin", "--skip-weights"); Md5="1dc5d538bbc4ba7caa1320f172fd3287" },
    @{ Name="S_qwen_fp16_tokcyc"; Prog=@("sd", "qwen"); Deploy=@("qwen05b", "--prog", "sdk/baremetal/build/acc_qwen_tokcyc.bin", "--skip-weights"); Md5="1b8b2858a05561d9ade8d0937afe8ec5" },
    @{ Name="S_qwen_rd512_tokcyc"; Prog=@("sd", "qwen"); Deploy=@("qwen05b_rd512", "--prog", "sdk/baremetal/build/acc_qwen_tokcyc.bin", "--skip-weights"); Md5="1b8b2858a05561d9ade8d0937afe8ec5"; Bit="$PSD/zcu102_llm_rd512_pso.bit" },
    @{ Name="S_qwen_mx_tokcyc"; Prog=@("sd", "qwenmx"); Deploy=@("qwen05b_mx", "--prog", "sdk/baremetal/build/acc_qwen_mx_tokcyc.bin", "--skip-weights"); Md5="9443ffbf9ec13ecb766d5c993422a111" },
    #   混合精度(改进清单第 28 条):权重包要先拷上 SD 卡(deit_m5 / vits_m5 / gpt2_m5 / qwen_b5 / gemma_5.bin);
    #     bit 是 deit_mx_pso / gpt2_mx_pso / llm_mx_pso。两个 Gemma 放在最后(见文件头「Gemma 放最后」)。
    @{ Name="deit_small_mx";   Prog=@("sd", "deitmx");   Deploy=@("deit_small_mx", "--skip-weights") },
    @{ Name="vit_small_mx";    Prog=@("sd", "vitmx");    Deploy=@("vit_small_mx", "--skip-weights") },
    @{ Name="gpt2_small_mx";   Prog=@("sd", "gpt2mx");   Deploy=@("gpt2_small_mx", "--skip-weights") },
    @{ Name="qwen05b_base_mx"; Prog=@("sd", "qwenbasemx"); Deploy=@("qwen05b_base_mx", "--skip-weights") },
    @{ Name="gemma3_270m_mx";  Prog=@("sd", "gemmamx");  Deploy=@("gemma3_270m_mx", "--skip-weights") },
    @{ Name="gemma3_270m";     Prog=@("sd", "gemma");    Deploy=@("gemma3_270m", "--skip-weights") }
)

#---------------- 选步骤 ----------------
$sel = @($STEPS)
if ($NoFuse) { $sel = @($sel | Where-Object { $_.Name -ne "mobilenetv2_fuse" }) }
if ($NoVggBuf) { $sel = @($sel | Where-Object { @("vgg16_1mb_timed", "vgg16_buf512") -notcontains $_.Name }) }
if ($NoBuf32) { $sel = @($sel | Where-Object { $BUF32 -notcontains $_.Name }) }
if ($NoW4Cmp) { $sel = @($sel | Where-Object { $W4CMP -notcontains $_.Name }) }
if ($NoRd512) { $sel = @($sel | Where-Object { $RD512 -notcontains $_.Name }) }
if ($Ranking) {
    $sel = @($RANK | ForEach-Object { $n = $_; $sel | Where-Object { $_.Name -eq $n } })     # 按登记的次序
} elseif ($Budget) {
    $sel = @($BSTEPS | ForEach-Object { $n = $_; $sel | Where-Object { $_.Name -eq $n } })   # 按登记的次序
} elseif ($Supp) {
    $sel = @($SSTEPS | ForEach-Object { $n = $_; $STEPS | Where-Object { $_.Name -eq $n } })
} elseif ($Only.Count -eq 0) {
    $sel = @($sel | Where-Object { $RANKNEW -notcontains $_.Name -and $BSTEPS -notcontains $_.Name -and $_.Name -notlike "S_*" })
}
if ($Only.Count -gt 0) {
    $want = @($Only | ForEach-Object { $_ -split "," } | Where-Object { $_ -ne "" })
    foreach ($w in $want) { if (-not ($STEPS | Where-Object { $_.Name -eq $w })) { Write-Host "unknown step '$w'. Steps: $(($STEPS | ForEach-Object { $_.Name }) -join ' ')"; exit 2 } }
    $sel = @($sel | Where-Object { $want -contains $_.Name })
}
if ($From -ne "") {
    $i = -1; for ($k = 0; $k -lt $sel.Count; $k++) { if ($sel[$k].Name -eq $From) { $i = $k; break } }
    if ($i -lt 0) { Write-Host "-From '$From' is not among the selected steps"; exit 2 }
    $sel = @($sel[$i..($sel.Count - 1)])
}
for ($k = 1; $k -lt $sel.Count; $k++) {
    $a = $sel[$k - 1].Prog; $b = $sel[$k].Prog
    if ($a[0] -eq "sd" -and @("gemma", "gemmamx") -contains $a[1] -and $b[0] -eq "sd" -and @("deit", "vit", "deitmx", "vitmx") -contains $b[1]) {
        Write-Host "refusing: '$($sel[$k].Name)' would load right after Gemma -- that order hung the PS debug port twice (ledger 2026-12-01 / 12-06)."
        exit 2
    }
}

#---------------- 工具 ----------------
$xsct = (Get-Command xsct.bat, xsct -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $xsct) { $xsct = (Get-ChildItem C:\AMDDesignTools\*\Vitis\bin\xsct.bat -ErrorAction SilentlyContinue | Sort-Object FullName | Select-Object -Last 1).FullName }
$py = (Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $DryRun) {
    if (-not $xsct) { Write-Host "xsct not found (PATH, C:\AMDDesignTools\*\Vitis\bin) -- run: python aivado.py doctor"; exit 2 }
    if (-not $py)   { Write-Host "python not found on PATH"; exit 2 }
}
$OUT = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $ROOT $OutDir }
if (-not $DryRun) { New-Item -ItemType Directory -Force $OUT | Out-Null }
$SUM = Join-Path $OUT "run_summary.txt"

# 汇总文件被别的进程(比如有人用 tail -f 盯着)占住时 Add-Content 会抛错;重试几次,还写不进就只打控制台,不让整轮停下。
function Write-Summary([string]$s) {
    Write-Host $s
    if ($DryRun) { return }
    for ($try = 1; $try -le 10; $try++) {
        try { Add-Content -Path $SUM -Value $s -Encoding UTF8 -ErrorAction Stop; return }
        catch { Start-Sleep -Milliseconds 500 }
    }
    Write-Host "  (could not append to $SUM -- the line above is only on the console)"
}

# 起一个进程,stdout / stderr 进文件,边跑边把 stdout 的新行打到控制台;超时就结束它(只结束自己起的这个)。
function Invoke-Logged([string]$exe, [string[]]$argv, [string]$log, [int]$timeoutSec) {
    $err = "$log.stderr"
    $q = @($argv | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } })
    $p = Start-Process -FilePath $exe -ArgumentList $q -WorkingDirectory $ROOT -NoNewWindow -PassThru `
          -RedirectStandardOutput $log -RedirectStandardError $err
    $null = $p.Handle                       # 不先取句柄,退出后 ExitCode 可能读不到
    $shown = 0; $t0 = Get-Date; $timedOut = $false
    while (-not $p.HasExited) {
        Start-Sleep -Milliseconds 1000
        if (Test-Path $log) {
            $lines = @(Get-Content -Path $log -Encoding UTF8 -ErrorAction SilentlyContinue)
            for ($j = $shown; $j -lt $lines.Count; $j++) { Write-Host ($lines[$j] -replace '[^\x20-\x7E]', '?') }
            $shown = $lines.Count
        }
        if (((Get-Date) - $t0).TotalSeconds -gt $timeoutSec) { $timedOut = $true; try { $p.Kill() } catch {}; break }
    }
    $p.WaitForExit()
    if (Test-Path $log) {
        $lines = @(Get-Content -Path $log -Encoding UTF8 -ErrorAction SilentlyContinue)
        for ($j = $shown; $j -lt $lines.Count; $j++) { Write-Host ($lines[$j] -replace '[^\x20-\x7E]', '?') }
    }
    if ((Test-Path $err) -and (Get-Item $err).Length -gt 0) {
        Add-Content -Path $log -Value "`r`n---- stderr ----" -Encoding UTF8
        Add-Content -Path $log -Value (Get-Content -Path $err -Encoding UTF8) -Encoding UTF8
    }
    Remove-Item $err -ErrorAction SilentlyContinue
    if ($timedOut) { Add-Content -Path $log -Value "`r`n[run_all] TIMEOUT after $timeoutSec s -- process killed" -Encoding UTF8; return -1 }
    return $p.ExitCode
}

#---------------- 开跑前:每份清单的 bit / 固件 / 权重都在、md5 对(不碰板子) ----------------
Write-Summary ("==== run_all_manifests {0}  repo={1}  head={2} ====" -f (Get-Date -Format s), $ROOT, ((& git -C $ROOT rev-parse --short HEAD) 2>$null))
if (-not $DryRun) {
    $bad = @()
    foreach ($s in $sel) {
        $m = $s.Deploy[0]
        $chk = & $py aivado.py deploy $m --check | Out-String
        if ($LASTEXITCODE -ne 0) { $bad += $m; Add-Content -Path (Join-Path $OUT "precheck_$m.txt") -Value $chk -Encoding UTF8 }
    }
    foreach ($s in @($sel | Where-Object { $_.Md5 })) {
        $f = Join-Path $ROOT $s.Deploy[2]
        $got = if (Test-Path $f) { (Get-FileHash -Algorithm MD5 $f).Hash.ToLower() } else { "missing" }
        if ($got -ne $s.Md5) { $bad += "$($s.Name)(firmware $($s.Deploy[2]) md5 $got, want $($s.Md5))" }
    }
    if ($bad.Count -gt 0) {
        Write-Summary ("precheck FAILED for: {0}  (details: {1}\precheck_*.txt; fix with python aivado.py prepare <model>)" -f ($bad -join ", "), $OutDir)
        exit 2
    }
    Write-Summary ("precheck OK for {0} step(s)" -f $sel.Count)
}

#---------------- 逐步跑 ----------------
$results = @()
foreach ($s in $sel) {
    $name = $s.Name
    $xlog = Join-Path $OUT "xsct_$name.txt"
    $blog = Join-Path $OUT "board_$name.txt"
    if ($s.Prog[0] -eq "boot") { $xargs = @("$PSD/board/boot_ps_program.tcl", $s.Prog[1]); $xto = 600 }
    else                       { $xargs = @("$PSD/board/load_sd_any.tcl", $s.Prog[1]);     $xto = 1500 }
    $cap = 0
    try { $cap = [int]((Get-Content (Join-Path $ROOT "models/deploy/$($s.Deploy[0]).json") -Raw -Encoding UTF8 | ConvertFrom-Json).cap_sec) } catch {}
    $dto = [Math]::Max(1800, $cap + 1500)     # 灌权重(CNN 的经串口,最大约 5 分钟)+ 抓串口 + 余量
    Write-Host ""
    Write-Host ("==== [{0}] {1}: xsct {2}{3} ====" -f (Get-Date -Format s), $name, ($xargs -join " "), $(if ($s.Bit) { "  (AIVADO_BIT_OVERRIDE=$($s.Bit))" } else { "" }))
    if ($DryRun) {
        Write-Host ("     then: python aivado.py deploy {0}" -f ($s.Deploy -join " "))
        continue
    }
    $t0 = Get-Date
    #   Bit 字段:load_sd_any.tcl 灌这一族的权重,但烧这颗(探测模式,xsct 日志里有 PROBE MODE 横幅);跑完就清掉
    if ($s.Bit) { $env:AIVADO_BIT_OVERRIDE = (Join-Path $ROOT $s.Bit) }
    try { $rc = Invoke-Logged $xsct $xargs $xlog $xto }
    finally { Remove-Item Env:AIVADO_BIT_OVERRIDE -ErrorAction SilentlyContinue }
    $xt = Get-Content -Path $xlog -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if ($null -eq $xt) { $xt = "" }
    $dap   = $xt -match "AXI AP transaction error|no targets found|Invalid target|Cannot find"
    $ready = $xt -match "(?m)^STEP: ready"   # xsct.bat 总是返回 0,成功与否看这一行(见文件头)
    if ($rc -ne 0 -or $dap -or -not $ready -or $xt -match "(?m)^ERROR") {
        $why = if ($rc -eq -1) { "xsct timed out after $xto s" } elseif ($dap) { "debug port error (DAP / AP transaction / no A53)" } else { "xsct failed (no STEP: ready line)" }
        Write-Summary ("{0,-17} STOP   {1}; see {2}. Power-cycle the board, then resume with -From {0}" -f $name, $why, (Split-Path $xlog -Leaf))
        exit 1
    }
    Write-Host ("==== [{0}] {1}: python aivado.py deploy {2} ====" -f (Get-Date -Format s), $name, ($s.Deploy -join " "))
    $rc = Invoke-Logged $py (@("aivado.py", "deploy") + $s.Deploy) $blog $dto
    $bt = Get-Content -Path $blog -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if ($null -eq $bt) { $bt = "" }
    #   go 之后固件有没有出过声:去掉 runcap / deploy 自己打的行(END、[stall]、[verdict]、missing:、[deploy]、[DECODE])再看
    $gi = $bt.IndexOf("=== go ")
    $fw = @()
    if ($gi -ge 0) {
        $fw = @(($bt.Substring($gi) -split "`r?`n") | Select-Object -Skip 1 | Where-Object {
            $_.Trim() -ne "" -and $_ -notmatch "^\s*(=+ END =+|\[stall\]|\[verdict\]|missing:|\[deploy\]|\[DECODE\]|\[TTFT\])" })
    }
    $silent = ($gi -ge 0) -and ($fw.Count -eq 0)
    $dec = ([regex]::Match($bt, "\[DECODE\][^\r\n]*|\[TCLKRAW[^\r\n]*")).Value
    $ttft = ([regex]::Match($bt, "\[TTFT\] chip [^(\r\n]*")).Value      # on-chip first-token time (runcap.ps1), if the firmware prints it
    if ($ttft) { $dec = ($dec + " " + $ttft.Trim()).Trim() }
    $mins = "{0:N1} min" -f ((Get-Date) - $t0).TotalMinutes
    switch ($rc) {
        0 { $res = "PASS" }
        5 { $res = "FAIL   result differs from the golden (expect lines missing, or a teacher-forced step over delta)" }
        6 { $res = if ($silent) { "STOP   UART silent after go" } else { "FAIL   did not finish (stalled or cap reached)" } }
        7 { $res = "NOT JUDGED   finished; the teacher-forced check needs the MX reference (torch + transformers + HF dir)" }
        -1 { $res = "STOP   deploy timed out after $dto s" }
        3 { $res = "STOP   loader did not ack a load (UART)" }
        4 { $res = "STOP   loader dead (no answer to the DDR self-test)" }
        default { $res = "STOP   deploy rc=$rc (serial port / missing file / manifest)" }
    }
    Write-Summary ("{0,-17} {1}  ({2}{3})" -f $name, $res, $mins, $(if ($dec) { "; $dec" } else { "" }))
    if ($res.StartsWith("STOP")) {
        Write-Summary ("    board looks hung or unreachable -- stopping. Power-cycle, then resume with -From {0}" -f $name)
        exit 1
    }
    $results += $res
}
if (-not $DryRun) {
    $np = @($results | Where-Object { $_ -eq "PASS" }).Count
    Write-Summary ("==== done {0}: {1} / {2} PASS ====" -f (Get-Date -Format s), $np, $results.Count)
    exit $(if ($np -eq $results.Count) { 0 } else { 5 })
}
