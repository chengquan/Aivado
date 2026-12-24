// Harness for the Aivado second-generator case study: drives FlexiGen's own SpatialArray (VersaCore datapath)
// through chiseltest and compares D with the signed reference  D = sext_Cw(C) + sum_k sext_Aw(A) * sext_Bw(B)  (mod 2^Dw).
package sg

import chisel3._
import chiseltest._
import fp_unit._
import org.scalatest.flatspec.AnyFlatSpec
import snax_acc.versacore._

class SgArrayTest extends AnyFlatSpec with ChiselScalatestTester {

  def sext(v: BigInt, w: Int): BigInt = if (v >= (BigInt(1) << (w - 1))) v - (BigInt(1) << w) else v

  // one tile: Mu x Ku x Nu, a single dot product step (K = 1), C added once
  def runOne(tag: String, aw: Int, bw: Int, cw: Int, dw: Int, mu: Int, ku: Int, nu: Int, p: Int,
             a: Seq[BigInt], b: Seq[BigInt], c: Seq[BigInt]): (Seq[BigInt], Seq[BigInt]) = {
    val params = SpatialArrayParam(
      multiplierNum          = Seq(p),
      inputTypeA             = Seq(new IntType(aw)),
      inputTypeB             = Seq(new IntType(bw)),
      inputTypeC             = Seq(new IntType(cw)),
      outputTypeD            = Seq(new IntType(dw)),
      arrayInputAWidth       = mu * ku * aw,
      arrayInputBWidth       = ku * nu * bw,
      arrayInputCWidth       = mu * nu * cw,
      arrayOutputDWidth      = p * dw,
      serialInputADataWidth  = mu * ku * aw,
      serialInputBDataWidth  = ku * nu * bw,
      serialInputCDataWidth  = mu * nu * cw,
      serialOutputDDataWidth = p * dw,
      arrayDim               = Seq(Seq(Seq(mu, ku, nu)))
    )
    var got: Seq[BigInt] = Seq()
    val annos = if (sys.env.contains("SG_VERILATOR")) Seq(VerilatorBackendAnnotation) else Seq()
    test(new SpatialArray(params)).withAnnotations(annos) { dut =>
      val pack = (xs: Seq[BigInt], w: Int) => xs.zipWithIndex.map { case (v, i) => (v & ((BigInt(1) << w) - 1)) << (i * w) }.sum
      dut.io.ctrl.arrayShapeCfg.poke(0.U)
      dut.io.ctrl.dataTypeCfg.poke(0.U)
      dut.io.ctrl.accAddExtIn.poke(true.B)
      dut.io.ctrl.cstate_is_busy.poke(true.B)
      dut.io.array_data.in_subtraction.poke(0.U)
      dut.io.array_data.in_a.bits.poke(pack(a, aw).U)
      dut.io.array_data.in_b.bits.poke(pack(b, bw).U)
      dut.io.array_data.in_c.bits.poke(pack(c, cw).U)
      dut.io.array_data.in_a.valid.poke(true.B)
      dut.io.array_data.in_b.valid.poke(true.B)
      dut.io.array_data.in_c.valid.poke(true.B)
      dut.io.array_data.out_d.ready.poke(false.B)
      var n = 0
      var aSent = false
      while (!dut.io.array_data.out_d.valid.peekBoolean() && n < 50) {
        if (dut.io.array_data.in_a.ready.peekBoolean()) aSent = true
        dut.clock.step(1)
        if (aSent) {
          dut.io.array_data.in_a.valid.poke(false.B)
          dut.io.array_data.in_b.valid.poke(false.B)
        }
        n += 1
      }
      val d = dut.io.array_data.out_d.bits.peek().litValue
      got = (0 until mu * nu).map(i => sext((d >> (i * dw)) & ((BigInt(1) << dw) - 1), dw))
    }
    val ref = for (m <- 0 until mu; nn <- 0 until nu) yield {
      val s = sext(c(m * nu + nn) & ((BigInt(1) << cw) - 1), cw) +
        (0 until ku).map(k => sext(a(m * ku + k) & ((BigInt(1) << aw) - 1), aw) * sext(b(nn * ku + k) & ((BigInt(1) << bw) - 1), bw)).sum
      sext(s & ((BigInt(1) << dw) - 1), dw)
    }
    println(s"SGRESULT ${if (sys.env.contains("SG_VERILATOR")) "verilator" else "treadle"} $tag aw=$aw bw=$bw cw=$cw dw=$dw shape=($mu,$ku,$nu) P=$p got=${got.mkString("[", ",", "]")} ref=${ref.mkString("[", ",", "]")} match=${got == ref}")
    (got, ref)
  }

  behavior of "FlexiGen SpatialArray (VersaCore datapath)"

  it should "run the width cases" in {
    val a = Seq(-3, 5, 7, -2).map(BigInt(_))          // Mu=2, Ku=2
    val b = Seq(4, -6, 1, 3).map(BigInt(_))           // Nu=2, Ku=2
    val c = Seq(10, -20, 0, -1).map(BigInt(_))        // Mu*Nu=4
    runOne("cw_eq_dw_32", 8, 8, 32, 32, 2, 2, 2, 8, a, b, c)
    runOne("cw16_dw32", 8, 8, 16, 32, 2, 2, 2, 8, a, b, c)
    runOne("cw16_dw32_nonneg", 8, 8, 16, 32, 2, 2, 2, 8, Seq(3, 5, 7, 2).map(BigInt(_)), Seq(4, 6, 1, 3).map(BigInt(_)), Seq(10, 20, 0, 1).map(BigInt(_)))
    runOne("cw8_dw8_a8b8", 8, 8, 8, 8, 2, 2, 2, 8, a, b, c)
    runOne("cw32_dw16", 8, 8, 32, 16, 2, 2, 2, 8, a, b, c)
  }
}
