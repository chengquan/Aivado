# run_cnn_ps.ps1 -Cfg <p32|p32f|p64|p64b512|p64rd512|p32b512|p32fb64|p32fb64rd512|p32fb64t|p32fb64w4|p32w4|p64w4|p64w4b512|p64w4rd512|p64w4b512rd512|p8w64|pdw|fuse|deit|deit_t8|deit_t8p128|llm_t8mx4r256|llm_t8mx8r256|deit_mx|llm|gpt2|gpt2_mx|llm_mx|llm_mx_nv|llm_mx_f6|llm_mx_f8|llm_mx_m8|llm_mx_m5|llm_t8|llm_d4|llm_hp3|llm_rd512|gpt2_rd512|gpt2_mx256|deit_mx256|linux> [-Plat only]
#   (llm_t8 / deit_t8 是 GPT-2 / DeiT 的 Tout 8 研究档(论文 Tout 8 实验、DSE 锚点;清单 deit_small_t8,不交付);linux 是板上起 Linux 的那颗(build_linux_pso.tcl);p64b512 是 VGG-16 64×32 的 512 KB 对照;p64rd512 是 64×32 卷积权重 512 位经 HP2 / HP3 的研究档(给 vgg16_rd512 / resnet50_rd512,不交付);p32b512 是 VGG-16 / ResNet-50 32×32 的 512 KB 对照、
#    p32fb64 是 ResNet-20 的 64 KB 档(p32f 是 256 KB 对照;p32fb64t 是它只编进整层缩放 TENSOR 的研究档,B6-5;p32fb64w4 是它换 INT4 权重的研究档,B6-6;p32fb64rd512 是它加卷积权重 512 位装载,2026-12-09 DSE 定稿起交付给 resnet20);p32w4 / p64w4 是 p32 / p64 换 INT4 权重的档,INT8 的 p32 / p64 留作对照;p64w4rd512 是 p64w4 加卷积权重 512 位装载,2026-12-09 DSE 定稿起交付给 vgg16 / resnet50;p64w4b512 / p64w4b512rd512 是换 512 KB 缓存的对照(DSE 给 VGG-16 选的那一档,不在必建清单里);交付哪颗以 docs/重建清单-2026-12-09.md 和各清单的 bit_build 为准;p64b512 / p32b512 不交付;p8w64 是 8×8 + 64 位读通路的研究档(tracker 27);gpt2_mx / deit_mx 是 GPT-2 / DeiT 那颗 + MX 算子(8 行、读口 512),2026-12-09 prec-impl 加的混合精度档;gpt2_mx256 / deit_mx256 是同两颗把 MX 读口换回 256 位,DSE 排序实验的研究档,docs/rtl-cleanup/2026-12-10-dse-validation.md §8)
#   CNN 档(p32 .. fuse)跑 build_cnn_pso_<cfg>.tcl,transformer 档(deit / deit_t8 / deit_mx / llm / gpt2 / gpt2_mx / llm_mx / llm_mx_nv / llm_mx_f6 / llm_mx_f8 / llm_mx_m8 / llm_mx_m5 / llm_t8 / linux)跑 build_<cfg>_pso.tcl,
#   输出目录 cnn_pso_<cfg>/ 或 <cfg>_pso/。
#   平台只有纯 PS 一种(PL DDR4 / 混合平台 2026-12-09 删了);-Plat 只认 only,留着是因为清单的 bit_build 还写着 `-Plat only`。
#   在 fpga/zcu102_psddr/cnn_pso_<cfg>/ 或 <cfg>_pso/ 里建,
#   私有 TEMP(几颗并行时 IP 的中间目录不撞)。日志 build_<tag>.log 是 UTF-8。
param([Parameter(Mandatory=$true)][string]$Cfg, [ValidateSet('only')][string]$Plat = 'only')
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$llm = @('deit','deit_t8','linux','llm','gpt2','llm_mx','llm_mx_nv','llm_mx_f6','llm_mx_f8','llm_mx_m8','llm_mx_m5','llm_t8','llm_d4','llm_hp3','llm_rd512','gpt2_rd512','gpt2_mx','deit_mx','gpt2_mx256','deit_mx256','llm_mx256','llm_mx4r256','deit_t8p128','llm_t8mx4r256','llm_t8mx8r256') -contains $Cfg
$tag = if ($llm) { "${Cfg}_pso" } else { "cnn_pso_$Cfg" }
$out = Join-Path $here $tag
$entry = if ($llm) { "build_${Cfg}_pso.tcl" } else { "build_cnn_pso_$Cfg.tcl" }
New-Item -ItemType Directory -Force $out | Out-Null
$tmp = Join-Path $out "tmp"; New-Item -ItemType Directory -Force $tmp | Out-Null
$env:TEMP = $tmp; $env:TMP = $tmp; $env:CNN_PS_CFG = $Cfg; $env:CNN_PS_PLAT = $Plat
Set-Location $out
"[$(Get-Date -Format s)] build $Cfg ($Plat) start" | Out-File -Encoding utf8 -Append stage.txt
#   Vivado:先找 PATH,再按安装目录搜(和 scripts/doctor.py 的 probe_vivado 同一套顺序)
$viv = (Get-Command vivado.bat, vivado -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $viv) { $viv = (Get-ChildItem C:\AMDDesignTools\*\Vivado\bin\vivado.bat, C:\Xilinx\Vivado\*\bin\vivado.bat -ErrorAction SilentlyContinue | Sort-Object FullName | Select-Object -Last 1).FullName }
if (-not $viv) { Write-Error "没找到 Vivado(PATH 里没有,C:\AMDDesignTools\*\Vivado 和 C:\Xilinx\Vivado\* 下也没有);先跑 python aivado.py doctor"; exit 1 }
& $viv -mode batch -nojournal -log "build_$tag.log" -source (Join-Path $here $entry) *> "build_${tag}_run.txt"
"[$(Get-Date -Format s)] build $Cfg ($Plat) exit=$LASTEXITCODE" | Out-File -Encoding utf8 -Append stage.txt
Select-String -Path "build_$tag.log" -Pattern "post-route WNS|BUILD DONE|^ERROR|SYNTH OK" | Select-Object -Last 4 | ForEach-Object { $_.Line }
