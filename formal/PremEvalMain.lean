import Lean.Data.Json
import AivadoFormal.PremiseCover

/-! `lake exe premeval <items.json>`:用登记表**自己的** Lean 谓词(`Premise.allEntries` 的 `pred`,不是 models/premises.json
    那份 JSON 拷贝)对一批参数环境求值(`P.eval`),给 scripts/check_extract_diff.py 和 Python 的 `_run` / `eval_pred` 对拍。

    输入:`{"items": [{"id": "<登记项 id>", "env": {"<变量>": <自然数>, …}}, …]}`
    输出:每项一行,顺序同输入:`1`(谓词为真)、`0`(为假)、`?<原因>`(id 不在表里 / 那一项没有静态谓词 / 环境缺变量 /
    值不是自然数)。环境缺变量时不按 `Env` 的缺省 0 求值 —— Python 侧缺变量是 KeyError,这里也报出来,不静默。
    最后一行 `#n=<项数>`(Python 侧核对没有截断)。 -/

open Lean Aivado.Premise

/-- 谓词里用到的变量(和 Python 的 `pred_vars` 同义)。 -/
partial def eVars : E → List String
  | .lit _ => []
  | .var s => [s]
  | .add a b | .mul a b | .cdiv a b | .mod a b | .sub a b => eVars a ++ eVars b
  | .pow2 a => eVars a

partial def pVars : P → List String
  | .tt => []
  | .le a b | .lt a b | .eq a b => eVars a ++ eVars b
  | .mem a _ => eVars a
  | .and p q | .or p q | .imp p q => pVars p ++ pVars q

def evalItem (j : Json) : String :=
  match j.getObjValAs? String "id", j.getObjVal? "env" with
  | .ok id, .ok envJ =>
    match allEntries.find? (·.id == id) with
    | none => "?unknown id " ++ id
    | some e =>
      match e.pred with
      | none => "?no static predicate " ++ id
      | some p =>
        let get (s : String) : Except String Nat :=
          match envJ.getObjValAs? Nat s with
          | .ok v => .ok v
          | .error _ => .error s
        match (pVars p).eraseDups.foldl (fun acc s => match acc, get s with
            | .error x, _ => .error x
            | .ok m, .ok v => .ok ((s, v) :: m)
            | .ok _, .error x => .error x) (Except.ok []) with
        | .error s => "?missing or non-natural variable " ++ s ++ " in " ++ id
        | .ok kv =>
          let env : Env := fun s => (kv.find? (·.1 == s)).map (·.2) |>.getD 0
          if p.eval env then "1" else "0"
  | _, _ => "?bad item"

def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let txt ← IO.FS.readFile path
    match Json.parse txt with
    | .error e => IO.eprintln ("bad json: " ++ e); return 1
    | .ok j =>
      match j.getObjValAs? (Array Json) "items" with
      | .error e => IO.eprintln ("no items: " ++ e); return 1
      | .ok items =>
        let out ← IO.getStdout
        for it in items do
          out.putStrLn (evalItem it)
        out.putStrLn ("#n=" ++ toString items.size)
        return 0
  | _ => IO.eprintln "usage: premeval <items.json>"; return 2
