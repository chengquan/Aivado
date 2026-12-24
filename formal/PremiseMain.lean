import AivadoFormal.PremiseSound

/-! `lake exe premises`:把定理前提登记表(AivadoFormal/Premises.lean 的 `registry` + PremiseCover.lean 的 `registryExtra`)
    印成 JSON(models/premises.json 就是它的输出)。
    `lake exe premises --cover`:印假设完备性的报告(models/premise_cover.json;检查本身在 `lake build` 时做,
    PremiseCover.lean 的 `#check_premise_cover`,不过就编不过,所以能印出来的就是检查过的)。
    `lake exe premises --sound`:印每条被保护定理生成的 `Admissible.*` 定理(陈述、作用域、剩余假设;
    PremiseSound.lean 的 `#gen_premise_admissible`,内核检查过的才印得出来)= models/premise_sound.json。
    自检不过(id 重复、某项没有定理或保证人)时印到 stderr、退出码 1。 -/
def main (args : List String) : IO UInt32 := do
  match Aivado.Premise.validateAll with
  | [] =>
    if args == ["--cover"] then
      IO.println Aivado.Premise.coverJson
    else if args == ["--sound"] then
      IO.println Aivado.Premise.soundJson
    else
      IO.println Aivado.Premise.registryJsonAll
    return 0
  | errs =>
    for e in errs do IO.eprintln e
    return 1
