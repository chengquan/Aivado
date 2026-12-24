import AivadoFormal.SecondGen.FlexiGenPremises

/-! `lake exe flexigenprem`:FlexiGen(snax_cluster)VersaCore 的前提登记表 JSON(formal/secondgen/flexigen_premises.json);
    `--cover`:假设完备性报告(检查在 `lake build` 时做,`#check_flexigen_cover`)= formal/secondgen/flexigen_premise_cover.json;
    `--sound`:生成的 `Admissible.*` 定理(内核检查过的才印得出来)= formal/secondgen/flexigen_premise_sound.json。 -/
def main (args : List String) : IO UInt32 := do
  if args == ["--cover"] then
    IO.println Aivado.SecondGen.FlexiGen.fgCoverJson
  else if args == ["--sound"] then
    IO.println Aivado.SecondGen.FlexiGen.fgSoundJson
  else
    IO.println Aivado.SecondGen.FlexiGen.fgRegistryJson
  return 0
