// Harness for the Aivado second-generator case study: elaborate FlexiGen's VersaCore (the generator top) over a grid of
// parameters and record which ones FlexiGen's own elaboration checks (Chisel require) accept.
package sg

import chisel3._
import circt.stage.ChiselStage
import fp_unit._
import org.scalatest.flatspec.AnyFlatSpec
import snax_acc.versacore._

class SgElabTest extends AnyFlatSpec {
  behavior of "FlexiGen VersaCore elaboration"

  it should "record accept / reject over the grid" in {
    for {
      mu <- Seq(1, 2, 4); ku <- Seq(1, 2, 3, 4); nu <- Seq(1, 2, 4); p <- Seq(8, 12, 16)
      (cw, dw) <- Seq((32, 32), (16, 32), (32, 16))
    } {
      val aw = 8; val bw = 8
      val wc = mu * nu * math.max(cw, dw)
      val params = SpatialArrayParam(
        multiplierNum = Seq(p), inputTypeA = Seq(new IntType(aw)), inputTypeB = Seq(new IntType(bw)),
        inputTypeC = Seq(new IntType(cw)), outputTypeD = Seq(new IntType(dw)),
        arrayInputAWidth = mu * ku * aw, arrayInputBWidth = ku * nu * bw, arrayInputCWidth = wc, arrayOutputDWidth = wc,
        serialInputADataWidth = mu * ku * aw, serialInputBDataWidth = ku * nu * bw, serialInputCDataWidth = wc,
        serialOutputDDataWidth = wc, arrayDim = Seq(Seq(Seq(mu, ku, nu))))
      val res = try { ChiselStage.emitCHIRRTL(new VersaCore(params)); "ACCEPT -" }
      catch { case e: Throwable =>
        val c = Iterator.iterate(e: Throwable)(_.getCause).takeWhile(_ != null).toSeq.last
        "REJECT " + Option(c.getMessage).getOrElse(c.toString).replace("\n", " ").take(120) }
      println(s"SGELAB $mu $ku $nu $p $aw $bw $cw $dw $res")
    }
  }

  it should "accept a hjson with C 16 bits and D 32 bits through SpatialArrayParamParser" in {
    val hjson = """{"snax_num_rw_csr": 7, "snax_versacore_mac_num": [8],
      "snax_versacore_input_a_element_width": [8], "snax_versacore_input_a_data_type": ["SInt"],
      "snax_versacore_input_b_element_width": [8], "snax_versacore_input_b_data_type": ["SInt"],
      "snax_versacore_input_c_element_width": [16], "snax_versacore_input_c_data_type": ["SInt"],
      "snax_versacore_output_d_element_width": [32], "snax_versacore_output_d_data_type": ["SInt"],
      "snax_versacore_array_input_a_width": 32, "snax_versacore_array_input_b_width": 32,
      "snax_versacore_array_input_c_width": 128, "snax_versacore_array_output_d_width": 128,
      "snax_versacore_serial_a_width": 32, "snax_versacore_serial_b_width": 32, "snax_versacore_serial_c_d_width": 128,
      "snax_versacore_adder_tree_delay": 0, "snax_versacore_spatial_unrolling": [[[2, 2, 2]]],
      "snax_versacore_temporal_unrolling": ["output_stationary"]}"""
    val params = SpatialArrayParamParser.parseFromHjsonString(hjson)
    val sv = ChiselStage.emitSystemVerilog(new VersaCore(params))
    println(s"SGHJSON cw16_dw32 parsed+elaborated+firtool OK, SystemVerilog ${sv.length} chars")
  }
}
