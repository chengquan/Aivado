import AivadoFormal.SecondGen.Hls4mlPremises

/-! `lake exe hls4mlprem`:第二个生成器(hls4ml Dense)的前提登记表 JSON(formal/secondgen/hls4ml_premises.json);
    `--cover`:假设完备性报告(检查在 `lake build` 时做,`#check_hls4ml_cover`)= formal/secondgen/hls4ml_premise_cover.json;
    `--sound`:生成的 `Admissible.*` 定理(内核检查过的才印得出来)= formal/secondgen/hls4ml_premise_sound.json。 -/
def main (args : List String) : IO UInt32 := do
  match Aivado.SecondGen.Hls4ml.hlsValidate with
  | [] =>
    if args == ["--cover"] then
      IO.println Aivado.SecondGen.Hls4ml.hlsCoverJson
    else if args == ["--sound"] then
      IO.println Aivado.SecondGen.Hls4ml.hlsSoundJson
    else
      IO.println Aivado.SecondGen.Hls4ml.hlsRegistryJson
    return 0
  | errs =>
    for e in errs do IO.eprintln e
    return 1
