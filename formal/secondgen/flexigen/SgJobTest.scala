// Tracker row 73 (external review v1222 M4): FlexiGen's VersaCore top (FSM + serial converters + SpatialArray) driven
// job by job through its CSR interface, the way FlexiGen's own drivers program it (set_versacore_csr: take_in_new_c,
// temporal_accumulation_times K, output_times T, subtraction_constant_i). Sessions come from
// formal/secondgen/flexigen_job.py (one session per line; the DUT keeps its state between the jobs of a session, as the
// hardware does); the Python side compares every D with the Lean-equivalent model and with FlexiGen's own golden
// semantics (util/sim/snax_utils.py block_gemm_golden_model).
//   SESSION <id> <mu> <ku> <nu> <P> <job> <job> ...      job = K:T:tnc:sub:A:B:C, A/B/C = comma lists of hex beats or '-'
//   ELAB <id> <mu> <nu> <dw> <S> <dArr>                  elaborate a VersaCore with that D serialisation; accept / reject
//   output: SGJOB <backend> <id> <job> status=<ok|hang|assert:..> d=<hex beats> cycles=<n>
//           SGJOBELAB <id> ACCEPT|REJECT <message>
package sg

import scala.collection.mutable.ArrayBuffer

import chisel3._
import chiseltest._
import circt.stage.ChiselStage
import fp_unit._
import org.scalatest.flatspec.AnyFlatSpec
import snax_acc.versacore._

class SgJobTest extends AnyFlatSpec with ChiselScalatestTester {

  case class Job(k: Int, t: Int, tnc: Int, sub: BigInt, a: Seq[BigInt], b: Seq[BigInt], c: Seq[BigInt])

  def beats(s: String): Seq[BigInt] = if (s == "-") Seq() else s.split(",").map(BigInt(_, 16)).toSeq

  def parseJob(s: String): Job = {
    val f = s.split(":", -1)
    Job(f(0).toInt, f(1).toInt, f(2).toInt, BigInt(f(3)), beats(f(4)), beats(f(5)), beats(f(6)))
  }

  def params(mu: Int, ku: Int, nu: Int, p: Int, dw: Int, s: Int, dArr: Int): SpatialArrayParam = SpatialArrayParam(
    multiplierNum          = Seq(p),
    inputTypeA             = Seq(Int8),
    inputTypeB             = Seq(Int8),
    inputTypeC             = Seq(new IntType(dw)),
    outputTypeD            = Seq(new IntType(dw)),
    arrayInputAWidth       = mu * ku * 8,
    arrayInputBWidth       = ku * nu * 8,
    arrayInputCWidth       = dArr,
    arrayOutputDWidth      = dArr,
    serialInputADataWidth  = mu * ku * 8,
    serialInputBDataWidth  = ku * nu * 8,
    serialInputCDataWidth  = s,
    serialOutputDDataWidth = s,
    arrayDim               = Seq(Seq(Seq(mu, ku, nu))),
    dataflow               = Seq("output_stationary")
  )

  def runJob(dut: VersaCore, j: Job): (String, Seq[BigInt], Int) = {
    val io = dut.io
    io.versacore_data.out_d.ready.poke(true.B)
    io.versacore_data.in_a.valid.poke(false.B)
    io.versacore_data.in_b.valid.poke(false.B)
    io.versacore_data.in_c.valid.poke(false.B)
    io.ctrl.bits.fsmCfg.take_in_new_c.poke(j.tnc.U)
    io.ctrl.bits.fsmCfg.temporal_accumulation_times.poke(j.k.U)
    io.ctrl.bits.fsmCfg.output_times.poke(j.t.U)
    io.ctrl.bits.fsmCfg.subtraction_constant_i.poke(j.sub.U)
    io.ctrl.bits.arrayCfg.arrayShapeCfg.poke(0.U)
    io.ctrl.bits.arrayCfg.dataTypeCfg.poke(0.U)
    io.ctrl.valid.poke(true.B)
    var n = 0
    while (!io.ctrl.ready.peekBoolean() && n < 100) { dut.clock.step(1); n += 1 }
    dut.clock.step(1)
    io.ctrl.valid.poke(false.B)
    var ia   = 0
    var ic   = 0
    var cyc  = 0
    var done = false
    val outs  = ArrayBuffer[BigInt]()
    val limit = 64 + 8 * (j.a.size + j.c.size + j.t)
    while (!done && cyc < limit) {
      val av = ia < j.a.size
      io.versacore_data.in_a.valid.poke(av.B)
      io.versacore_data.in_b.valid.poke(av.B)
      if (av) {
        io.versacore_data.in_a.bits.poke(j.a(ia).U)
        io.versacore_data.in_b.bits.poke(j.b(ia).U)
      }
      val cv = ic < j.c.size
      io.versacore_data.in_c.valid.poke(cv.B)
      if (cv) io.versacore_data.in_c.bits.poke(j.c(ic).U)
      val fa = av && io.versacore_data.in_a.ready.peekBoolean()
      val fc = cv && io.versacore_data.in_c.ready.peekBoolean()
      if (io.versacore_data.out_d.valid.peekBoolean()) outs += io.versacore_data.out_d.bits.peek().litValue
      dut.clock.step(1)
      cyc += 1
      if (fa) ia += 1
      if (fc) ic += 1
      if (!io.busy_o.peekBoolean()) done = true
    }
    io.versacore_data.in_a.valid.poke(false.B)
    io.versacore_data.in_b.valid.poke(false.B)
    io.versacore_data.in_c.valid.poke(false.B)
    (if (done) "ok" else "hang", outs.toSeq, cyc)
  }

  def oneLine(e: Throwable): String = {
    val c = Iterator.iterate(e)(_.getCause).takeWhile(_ != null).toSeq.last
    (c.getClass.getSimpleName + ":" + Option(c.getMessage).getOrElse("")).replace("\n", " ").replace(" ", "_").take(100)
  }

  behavior of "FlexiGen VersaCore jobs"

  it should "run the session file" in {
    val path    = sys.env.getOrElse("SG_JOBS", "sg_jobs.txt")
    val backend = if (sys.env.contains("SG_VERILATOR")) "verilator" else "treadle"
    val annos   = if (backend == "verilator") Seq(VerilatorBackendAnnotation) else Seq()
    val src     = scala.io.Source.fromFile(path)
    val lines   = try src.getLines().toList finally src.close()
    for (line <- lines if line.trim.nonEmpty && !line.startsWith("#")) {
      val f = line.trim.split("\\s+")
      f(0) match {
        case "ELAB" =>
          val Array(mu, nu, dw, s, dArr) = f.slice(2, 7).map(_.toInt)
          var p = 1
          while (p < mu * nu) p *= 2
          val res =
            try { ChiselStage.emitCHIRRTL(new VersaCore(params(mu, 1, nu, p, dw, s, dArr))); "ACCEPT -" }
            catch { case e: Throwable => "REJECT " + oneLine(e) }
          println(s"SGJOBELAB ${f(1)} $res")
        case "SESSION" =>
          val id                   = f(1)
          val Array(mu, ku, nu, p) = f.slice(2, 6).map(_.toInt)
          val jobs                 = f.drop(6).map(parseJob).toSeq
          var printed              = 0
          try {
            test(new VersaCore(params(mu, ku, nu, p, 32, p * 32, p * 32))).withAnnotations(annos) { dut =>
              dut.clock.setTimeout(0)
              var dead = false
              for ((job, ji) <- jobs.zipWithIndex if !dead) {
                val t0 = System.nanoTime()
                val (st, outs, cyc) =
                  try runJob(dut, job)
                  catch { case e: Throwable => dead = true; ("assert:" + oneLine(e), Seq(), 0) }
                if (st == "hang") dead = true
                val ms = (System.nanoTime() - t0) / 1000000
                println(s"SGJOB $backend $id $ji status=$st d=${if (outs.isEmpty) "-" else outs.map(_.toString(16)).mkString(",")} cycles=$cyc ms=$ms")
                printed = ji + 1
              }
            }
          } catch {
            case e: Throwable =>
              if (printed < jobs.size) println(s"SGJOB $backend $id $printed status=assert:${oneLine(e)} d=- cycles=0 ms=0")
          }
      }
    }
  }
}
