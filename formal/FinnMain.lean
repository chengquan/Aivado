import AivadoFormal.SecondGen.FinnPremises
import AivadoFormal.SecondGen.FinnOracle

/-! `lake exe finnprem`:P7 FINN 的前提登记表 JSON(formal/secondgen/finn/finn_premises.json);
    `--cover`:假设完备性报告(finn_premise_cover.json);`--sound`:生成的 `Admissible.*`(finn_premise_sound.json);
    `--spec`:判据(预注册 §6.1),标准输入一行一个 case,输出一行一个 {"id", "spec": [...]}(null = 规格没有定义);
    `--model`:转写模型,输入一行一个 {"case", "derived"},输出 {"id", "model": [...]}(移植验证用)。 -/
open Aivado.SecondGen.Finn in
def main (args : List String) : IO UInt32 := do
  match finnValidate with
  | [] =>
    if args == ["--cover"] then
      IO.println finnCoverJson
    else if args == ["--sound"] then
      IO.println finnSoundJson
    else if args == ["--spec"] || args == ["--model"] then
      let stdin ← IO.getStdin
      let stdout ← IO.getStdout
      let f := if args == ["--spec"] then Oracle.specLine else Oracle.modelLine
      repeat
        let line ← stdin.getLine
        if line.isEmpty then break
        let l := String.mk (line.toList.reverse.dropWhile Char.isWhitespace).reverse
        unless l.isEmpty do
          stdout.putStrLn (f l)
          stdout.flush
    else
      IO.println finnRegistryJson
    return 0
  | errs =>
    for e in errs do IO.eprintln e
    return 1
