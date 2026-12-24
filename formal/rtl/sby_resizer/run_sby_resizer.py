#!/usr/bin/env python3
"""
run_sby_resizer.py -- SymbiYosys + Bitwuzla k-induction proofs of the AXI width converter,
src/operator/common/axi/axi_width_resizer.v, unmodified, on all 45 parameter instances:
  (S_DW, M_DW) in {32, 64, 128, 256, 512}^2 x {RD_PIPE in {0,1} if down, UP_RD_PIPE in {0,1} if up}
  = 5 pass-through + 20 narrowing + 20 widening.

The properties are injected as `ifdef FORMAL blocks into a temporary copy (the tracked RTL file is only read);
they are asserted, with assumptions on the module inputs only.  Besides the 45 proofs the full mode runs
5 cover checks and 2 negative controls (a copy with the burst split broken, one with the write response
dropped), which must produce counterexamples.

    SBY=<...>/sby python3 run_sby_resizer.py full [out.json]      (Linux / WSL; about 2-6 minutes)
    python3 run_sby_resizer.py smoke                              (a few instances only)

Work files go to $SBY_RESIZER_WORK (default: a directory in the system temp folder).  The committed
result of the last full run is sby_resizer_results.json next to this script.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
SBY = os.environ.get("SBY", "sby")
SRC_DIR = os.path.join(REPO, "src", "operator", "common")
DUT_V = os.path.join(SRC_DIR, "axi", "axi_width_resizer.v")
DUT_REL = "src/operator/common/axi/axi_width_resizer.v"
WORK = os.path.abspath(os.environ.get("SBY_RESIZER_WORK", os.path.join(tempfile.gettempdir(), "aivado_sby_resizer")))
OUT_JSON = sys.argv[2] if len(sys.argv) > 2 else os.path.join(WORK, "sby_resizer_results.json")

ENV = os.environ.copy()
if os.path.dirname(SBY):
    ENV["PATH"] = os.path.dirname(SBY) + os.pathsep + ENV.get("PATH", "")

COMMON_AXI_PROPS = r"""
`ifdef FORMAL
    reg f_past_valid;
    initial f_past_valid = 1'b0;
    always @(posedge clk_i) begin
        f_past_valid <= 1'b1;
        if (!f_past_valid) assume(rst_i == 1'b1);
        else               assume(rst_i == 1'b0);
    end

    // Standard AXI4 input stability assumptions (inputs only, never DUT internals)
    always @(posedge clk_i) begin
        if (f_past_valid && !$past(rst_i) && !rst_i) begin
            if ($past(s_awvalid_i && !s_awready_o)) begin
                assume(s_awvalid_i);
                assume(s_awid_i == $past(s_awid_i));
                assume(s_awaddr_i == $past(s_awaddr_i));
                assume(s_awlen_i == $past(s_awlen_i));
                assume(s_awsize_i == $past(s_awsize_i));
                assume(s_awburst_i == $past(s_awburst_i));
            end
            if ($past(s_wvalid_i && !s_wready_o)) begin
                assume(s_wvalid_i);
                assume(s_wdata_i == $past(s_wdata_i));
                assume(s_wstrb_i == $past(s_wstrb_i));
                assume(s_wlast_i == $past(s_wlast_i));
            end
            if ($past(s_arvalid_i && !s_arready_o)) begin
                assume(s_arvalid_i);
                assume(s_arid_i == $past(s_arid_i));
                assume(s_araddr_i == $past(s_araddr_i));
                assume(s_arlen_i == $past(s_arlen_i));
                assume(s_arsize_i == $past(s_arsize_i));
                assume(s_arburst_i == $past(s_arburst_i));
            end
            if ($past(m_bvalid_i && !m_bready_o)) begin
                assume(m_bvalid_i);
                assume(m_bid_i == $past(m_bid_i));
                assume(m_bresp_i == $past(m_bresp_i));
            end
            if ($past(m_rvalid_i && !m_rready_o)) begin
                assume(m_rvalid_i);
                assume(m_rid_i == $past(m_rid_i));
                assume(m_rdata_i == $past(m_rdata_i));
                assume(m_rresp_i == $past(m_rresp_i));
                assume(m_rlast_i == $past(m_rlast_i));
            end
        end
    end

    // (P1) PROVED AXI4 output stability assertions (all 5 channels)
    always @(posedge clk_i) begin
        if (f_past_valid && !$past(rst_i) && !rst_i) begin
            if ($past(m_awvalid_o && !m_awready_i)) begin
                assert(m_awvalid_o);
                assert(m_awid_o == $past(m_awid_o));
                assert(m_awaddr_o == $past(m_awaddr_o));
                assert(m_awlen_o == $past(m_awlen_o));
                assert(m_awsize_o == $past(m_awsize_o));
                assert(m_awburst_o == $past(m_awburst_o));
            end
            if ($past(m_wvalid_o && !m_wready_i)) begin
                assert(m_wvalid_o);
                assert(m_wdata_o == $past(m_wdata_o));
                assert(m_wstrb_o == $past(m_wstrb_o));
                assert(m_wlast_o == $past(m_wlast_o));
            end
            if ($past(m_arvalid_o && !m_arready_i)) begin
                assert(m_arvalid_o);
                assert(m_arid_o == $past(m_arid_o));
                assert(m_araddr_o == $past(m_araddr_o));
                assert(m_arlen_o == $past(m_arlen_o));
                assert(m_arsize_o == $past(m_arsize_o));
                assert(m_arburst_o == $past(m_arburst_o));
            end
            if ($past(s_bvalid_o && !s_bready_i)) begin
                assert(s_bvalid_o);
                assert(s_bid_o == $past(s_bid_o));
                assert(s_bresp_o == $past(s_bresp_o));
            end
            if ($past(s_rvalid_o && !s_rready_i)) begin
                assert(s_rvalid_o);
                assert(s_rid_o == $past(s_rid_o));
                assert(s_rdata_o == $past(s_rdata_o));
                assert(s_rresp_o == $past(s_rresp_o));
                assert(s_rlast_o == $past(s_rlast_o));
            end
        end
    end
`endif
"""

PASS_PROPS = r"""
`ifdef FORMAL
    always @(posedge clk_i) begin
        if (f_past_valid && !rst_i) begin
            assert(m_awvalid_o == s_awvalid_i && s_awready_o == m_awready_i);
            assert(m_wvalid_o  == s_wvalid_i  && m_wdata_o == s_wdata_i && m_wstrb_o == s_wstrb_i && m_wlast_o == s_wlast_i);
            assert(s_bvalid_o  == m_bvalid_i  && s_bid_o == m_bid_i && m_bready_o == s_bready_i);
            assert(m_arvalid_o == s_arvalid_i && s_arready_o == m_arready_i);
            assert(s_rvalid_o  == m_rvalid_i  && s_rdata_o == m_rdata_i && s_rlast_o == m_rlast_i);
            cover(s_wvalid_i && s_wready_o && s_wlast_i);
            cover(s_rvalid_o && s_rready_i && s_rlast_o);
        end
    end
`endif
"""

DOWN_WR_PROPS = r"""
`ifdef FORMAL
    // (P2) Downsize write burst-split, beat conservation, lane data slicing, and Bug #14 B-response proof
    reg                sb_w_active;
    reg [16:0]         sb_mw_rem;
    reg [16:0]         sb_maw_beats_rem;
    reg [8:0]          sb_seg_w_rem;
    reg [8:0]          sb_sw_rem;
    reg [ID_WIDTH-1:0] sb_awid;
    reg [S_DW-1:0]     sb_wdata_lat;
    reg [S_DW/8-1:0]   sb_wstrb_lat;
    reg                sb_m_b_pending;
    reg [1:0]          sb_bresp_max;

    always @(*) begin
        if (s_wvalid_i && s_wready_o) begin
            assume(sb_w_active && sb_sw_rem > 9'd0);
            assume(s_wlast_i == (sb_sw_rem == 9'd1));
        end
        if (m_bvalid_i) assume(sb_m_b_pending);
    end

    always @(posedge clk_i) begin
        if (rst_i) begin
            sb_w_active <= 1'b0; sb_mw_rem <= 17'd0; sb_maw_beats_rem <= 17'd0;
            sb_seg_w_rem <= 9'd0; sb_sw_rem <= 9'd0; sb_awid <= {ID_WIDTH{1'b0}};
            sb_wdata_lat <= {S_DW{1'b0}}; sb_wstrb_lat <= {(S_DW/8){1'b0}};
            sb_m_b_pending <= 1'b0; sb_bresp_max <= 2'b00;
        end else begin
            if (s_awvalid_i && s_awready_o) begin
                assert(!sb_w_active);
                sb_w_active      <= 1'b1;
                sb_mw_rem        <= w_tot;
                sb_maw_beats_rem <= w_tot;
                sb_seg_w_rem     <= (w_tot > 17'd256) ? 9'd256 : w_tot[8:0];
                sb_sw_rem        <= {1'b0, s_awlen_i} + 9'd1;
                sb_awid          <= s_awid_i;
                sb_bresp_max     <= 2'b00;
            end
            if (s_wvalid_i && s_wready_o) begin
                sb_sw_rem    <= sb_sw_rem - 9'd1;
                sb_wdata_lat <= s_wdata_i;
                sb_wstrb_lat <= s_wstrb_i;
            end
            if (m_awvalid_o && m_awready_i) begin
                assert(sb_w_active);
                assert(m_awsize_o == M_AXSIZE[2:0] && m_awburst_o == 2'b01);
                assert(m_awaddr_o[ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
                assert({1'b0, m_awlen_o} + 9'd1 == ((sb_maw_beats_rem > 17'd256) ? 9'd256 : sb_maw_beats_rem[8:0]));
                assert(m_awid_o == sb_awid);
                sb_maw_beats_rem <= sb_maw_beats_rem - ({9'd0, m_awlen_o} + 17'd1);
            end
            if (m_wvalid_o && m_wready_i) begin
                assert(sb_w_active && sb_mw_rem > 17'd0 && sb_seg_w_rem > 9'd0);
                assert(m_wlast_o == (sb_seg_w_rem == 9'd1));
                assert(m_wdata_o == sb_wdata_lat[w_sub * M_DW +: M_DW]);
                assert(m_wstrb_o == sb_wstrb_lat[w_sub * M_BYTES +: M_BYTES]);
                sb_mw_rem    <= sb_mw_rem - 17'd1;
                sb_seg_w_rem <= sb_seg_w_rem - 9'd1;
                if (m_wlast_o) sb_m_b_pending <= 1'b1;
            end
            if (m_bvalid_i && m_bready_o) begin
                sb_m_b_pending <= 1'b0;
                if (sb_mw_rem == 17'd0) begin
                    assert(s_bvalid_o && s_bready_i);
                    assert(s_bid_o == sb_awid);
                    assert(s_bresp_o == ((m_bresp_i > sb_bresp_max) ? m_bresp_i : sb_bresp_max));
                    assert(sb_maw_beats_rem == 17'd0 && sb_sw_rem == 9'd0);
                    sb_w_active <= 1'b0;
                end else begin
                    assert(!s_bvalid_o);
                    if (m_bresp_i > sb_bresp_max) sb_bresp_max <= m_bresp_i;
                    sb_seg_w_rem <= (sb_mw_rem > 17'd256) ? 9'd256 : sb_mw_rem[8:0];
                end
            end
            if (s_bvalid_o) begin
                assert(sb_w_active && sb_mw_rem == 17'd0 && sb_m_b_pending && m_bvalid_i);
                assert(s_bid_o == sb_awid);
            end
            cover(s_bvalid_o && s_bready_i);
        end
    end

    // Inductive write invariants (PROVED by k-induction, never assumed!)
    always @(posedge clk_i) begin
        if (f_past_valid && !rst_i) begin
            assert(sb_w_active == (wr_state != WA));
            if (!sb_w_active) begin
                assert(!sb_m_b_pending && sb_mw_rem == 17'd0 && sb_maw_beats_rem == 17'd0 && sb_sw_rem == 9'd0);
            end else begin
                assert(w_id == sb_awid && w_bresp_acc == sb_bresp_max);
                assert(w_rem > 17'd0 && w_rem <= 17'd256 * RATIO);
                assert(w_rem[SUB_W-1:0] == {SUB_W{1'b0}});
                assert(w_addr_base_q[ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
                if (wr_state == WLATCH) begin
                    assert(!sb_m_b_pending && w_cnt < w_cur && w_cnt[SUB_W-1:0] == {SUB_W{1'b0}});
                    assert(sb_mw_rem == w_rem - {8'd0, w_cnt});
                    assert(sb_seg_w_rem == w_cur - w_cnt);
                    assert(sb_sw_rem == (sb_mw_rem >> SUB_W));
                    assert(sb_maw_beats_rem == (w_aw_done ? (w_rem - {8'd0, w_cur}) : w_rem));
                end else if (wr_state == WEMIT) begin
                    assert(!sb_m_b_pending && w_cnt < w_cur && w_cnt[SUB_W-1:0] == w_sub);
                    assert(w_data == sb_wdata_lat && w_strb == sb_wstrb_lat);
                    assert(sb_mw_rem == w_rem - {8'd0, w_cnt});
                    assert(sb_seg_w_rem == w_cur - w_cnt);
                    assert(sb_sw_rem == ((sb_mw_rem - (RATIO - {{(17-SUB_W){1'b0}}, w_sub})) >> SUB_W));
                    assert(sb_maw_beats_rem == (w_aw_done ? (w_rem - {8'd0, w_cur}) : w_rem));
                end else if (wr_state == WB) begin
                    assert(sb_m_b_pending && w_aw_done && w_cnt == 9'd0 && sb_seg_w_rem == 9'd0);
                    assert(sb_mw_rem == w_rem - {8'd0, w_cur});
                    assert(sb_maw_beats_rem == w_rem - {8'd0, w_cur});
                    assert(sb_sw_rem == (sb_mw_rem >> SUB_W));
                end
            end
        end
    end
`endif
"""

DOWN_RD1_PROPS = r"""
`ifdef FORMAL
    reg                sb_r_active;
    reg [16:0]         sb_mr_rem;
    reg [16:0]         sb_mar_beats_rem;
    reg [8:0]          sb_mseg_r_rem;
    reg                sb_mseg_issued;
    reg [8:0]          sb_sr_rem;
    reg [ID_WIDTH-1:0] sb_arid;
    reg [S_DW-M_DW-1:0] sb_rlo_chk;
    reg [S_DW-1:0]      sb_rout_chk;

    always @(*) begin
        if (m_rvalid_i) begin
            assume(sb_mseg_issued && sb_mseg_r_rem > 9'd0);
            assume(m_rlast_i == (sb_mseg_r_rem == 9'd1));
        end
    end

    always @(posedge clk_i) begin
        if (rst_i) begin
            sb_r_active <= 1'b0; sb_mr_rem <= 17'd0; sb_mar_beats_rem <= 17'd0;
            sb_mseg_r_rem <= 9'd0; sb_mseg_issued <= 1'b0; sb_sr_rem <= 9'd0;
            sb_arid <= {ID_WIDTH{1'b0}}; sb_rlo_chk <= {(S_DW-M_DW){1'b0}}; sb_rout_chk <= {S_DW{1'b0}};
        end else begin
            if (s_arvalid_i && s_arready_o) begin
                assert(!sb_r_active && sb_sr_rem == 9'd0);
                sb_r_active <= 1'b1; sb_mr_rem <= r_tot; sb_mar_beats_rem <= r_tot;
                sb_sr_rem <= {1'b0, s_arlen_i} + 9'd1; sb_arid <= s_arid_i;
            end
            if (m_arvalid_o && m_arready_i) begin
                assert(sb_r_active && !sb_mseg_issued);
                assert(m_arsize_o == M_AXSIZE[2:0] && m_arburst_o == 2'b01);
                assert(m_araddr_o[ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
                assert({1'b0, m_arlen_o} + 9'd1 == ((sb_mar_beats_rem > 17'd256) ? 9'd256 : sb_mar_beats_rem[8:0]));
                assert(m_arid_o == sb_arid);
                sb_mar_beats_rem <= sb_mar_beats_rem - ({9'd0, m_arlen_o} + 17'd1);
                sb_mseg_r_rem    <= {1'b0, m_arlen_o} + 9'd1;
                sb_mseg_issued   <= 1'b1;
            end
            if (m_rvalid_i && m_rready_o) begin
                assert(sb_r_active && sb_mr_rem > 17'd0);
                sb_mr_rem     <= sb_mr_rem - 17'd1;
                sb_mseg_r_rem <= sb_mseg_r_rem - 9'd1;
                if (r_sub != RATIO - 1) sb_rlo_chk[r_sub * M_DW +: M_DW] <= m_rdata_i;
                else                    sb_rout_chk <= {m_rdata_i, sb_rlo_chk};
                if (m_rlast_i) begin
                    sb_mseg_issued <= 1'b0;
                    if (sb_mr_rem == 17'd1) sb_r_active <= 1'b0;
                end
            end
            if (s_rvalid_o && s_rready_i) begin
                assert(sb_sr_rem > 9'd0);
                assert(s_rid_o == sb_arid && s_rdata_o == sb_rout_chk);
                assert(s_rlast_o == (sb_sr_rem == 9'd1));
                sb_sr_rem <= sb_sr_rem - 9'd1;
            end
            cover(s_rvalid_o && s_rready_i && s_rlast_o);
        end
    end

    always @(posedge clk_i) begin
        if (f_past_valid && !rst_i) begin
            assert(sb_r_active == (rd_state == RD));
            if (!sb_r_active) begin
                assert(!sb_mseg_issued && sb_mr_rem == 17'd0 && sb_mar_beats_rem == 17'd0 && sb_mseg_r_rem == 9'd0);
                assert(sb_sr_rem == (rout_vld ? 9'd1 : 9'd0));
                if (rout_vld) assert(rout_last == 1'b1 && rout_id == sb_arid && rout_data == sb_rout_chk);
            end else begin
                assert(r_id == sb_arid && r_rem > 17'd0 && r_rem <= 17'd256 * RATIO);
                assert(r_rem[SUB_W-1:0] == {SUB_W{1'b0}} && r_araddr_q[ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
                assert(sb_mseg_issued == r_ar_done);
                if (r_sub > 0) begin
                    assert(((r_lo ^ sb_rlo_chk) & (({(S_DW-M_DW){1'b1}}) >> ((RATIO - 1 - r_sub) * M_DW))) == {(S_DW-M_DW){1'b0}});
                end
                if (rout_vld) assert(rout_last == 1'b0 && rout_id == sb_arid && rout_data == sb_rout_chk);
                if (!r_ar_done) begin
                    assert(r_sub == 0 && sb_mseg_r_rem == 9'd0 && sb_mr_rem == r_rem && sb_mar_beats_rem == r_rem);
                end else begin
                    assert(sb_mseg_r_rem > 9'd0 && sb_mseg_r_rem <= r_cur);
                    assert(sb_mar_beats_rem == r_rem - {8'd0, r_cur});
                    assert(sb_mr_rem == sb_mar_beats_rem + {8'd0, sb_mseg_r_rem});
                    assert(((r_cur - sb_mseg_r_rem) & (RATIO - 1)) == r_sub);
                end
                assert(sb_sr_rem == ((sb_mr_rem + {{(17-SUB_W){1'b0}}, r_sub}) >> SUB_W) + (rout_vld ? 9'd1 : 9'd0));
            end
        end
    end
`endif
"""

DOWN_RD2_PROPS = r"""
`ifdef FORMAL
    wire [2:0] f_occ  = arp_wr - arp_rd;
    wire [2:0] f_iocc = arp_issue - arp_rd;
    wire [1:0] f_ri   = arp_rd[1:0];
    wire [1:0] f_ii   = arp_issue[1:0];

    // Compliant AXI4 downstream slave: only returns beats requested via m_ar_hs
    reg [18:0] sb_r2_mar_out;
    always @(*) begin
        if (m_rvalid_i) assume(sb_r2_mar_out > 19'd0);
    end
    always @(posedge clk_i) begin
        if (rst_i) sb_r2_mar_out <= 19'd0;
        else sb_r2_mar_out <= sb_r2_mar_out
            + ((m_arvalid_o && m_arready_i) ? ({11'd0, m_arlen_o} + 19'd1) : 19'd0)
            - ((m_rvalid_i  && m_rready_o)  ? 19'd1 : 19'd0);
    end

    wire [18:0] f_issued_tot =
        (f_iocc == 3'd0 ? 19'd0 : {2'd0, arp_tot[f_ri]}) +
        (f_iocc <= 3'd1 ? 19'd0 : {2'd0, arp_tot[f_ri + 2'd1]}) +
        (f_iocc <= 3'd2 ? 19'd0 : {2'd0, arp_tot[f_ri + 2'd2]}) +
        (f_iocc <= 3'd3 ? 19'd0 : {2'd0, arp_tot[f_ri + 2'd3]}) +
        {2'd0, iss_off};

    always @(posedge clk_i) begin
        if (f_past_valid && !rst_i) begin
            assert(f_occ <= 3'd4 && f_iocc <= f_occ);
            assert(sb_r2_mar_out <= f_issued_tot && sb_r2_mar_out + {2'd0, rd_cnt} == f_issued_tot);
            if (m_arvalid_o) begin
                assert(m_arsize_o == M_AXSIZE[2:0] && m_arburst_o == 2'b01);
                assert(m_araddr_o[ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
                assert(m_arid_o == {ID_WIDTH{1'b0}});
            end
            if (arp_unissued) begin
                assert(arp_tot[f_ii] > 17'd0 && arp_tot[f_ii] <= 17'd256 * RATIO);
                assert(arp_tot[f_ii][SUB_W-1:0] == {SUB_W{1'b0}});
                assert(iss_off < arp_tot[f_ii] && iss_off[7:0] == 8'd0);
                assert(arp_addr[f_ii][ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
                assert(iss_cur > 9'd0 && iss_cur <= 9'd256);
            end else begin
                assert(iss_off == 17'd0);
            end
            if (arp_inflight) begin
                assert(f_occ > 3'd0);
                assert(arp_tot[f_ri] > 17'd0 && arp_tot[f_ri] <= 17'd256 * RATIO);
                assert(arp_tot[f_ri][SUB_W-1:0] == {SUB_W{1'b0}});
                assert(rd_cnt < arp_tot[f_ri] && rd_cnt[SUB_W-1:0] == r_sub);
            end else begin
                assert(rd_cnt == 17'd0 && r_sub == 0);
            end
            if (f_occ >= 3'd1) begin
                assert(arp_tot[f_ri] > 17'd0 && arp_tot[f_ri] <= 17'd256 * RATIO && arp_tot[f_ri][SUB_W-1:0] == {SUB_W{1'b0}});
                assert(arp_addr[f_ri][ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
            end
            if (f_occ >= 3'd2) begin
                assert(arp_tot[f_ri + 2'd1] > 17'd0 && arp_tot[f_ri + 2'd1] <= 17'd256 * RATIO && arp_tot[f_ri + 2'd1][SUB_W-1:0] == {SUB_W{1'b0}});
                assert(arp_addr[f_ri + 2'd1][ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
            end
            if (f_occ >= 3'd3) begin
                assert(arp_tot[f_ri + 2'd2] > 17'd0 && arp_tot[f_ri + 2'd2] <= 17'd256 * RATIO && arp_tot[f_ri + 2'd2][SUB_W-1:0] == {SUB_W{1'b0}});
                assert(arp_addr[f_ri + 2'd2][ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
            end
            if (f_occ >= 3'd4) begin
                assert(arp_tot[f_ri + 2'd3] > 17'd0 && arp_tot[f_ri + 2'd3] <= 17'd256 * RATIO && arp_tot[f_ri + 2'd3][SUB_W-1:0] == {SUB_W{1'b0}});
                assert(arp_addr[f_ri + 2'd3][ALIGN_BITS-1:0] == {ALIGN_BITS{1'b0}});
            end
            cover(s_rvalid_o && s_rready_i && s_rlast_o);
        end
    end
`endif
"""

UP_PROPS = r"""
`ifdef FORMAL
    // Upsize Write scoreboard + inductive proof
    reg                sb_w_active;
    reg [8:0]          sb_sw_rem;
    reg [8:0]          sb_mw_rem;
    reg [ID_WIDTH-1:0] sb_awid;
    reg                sb_m_b_pending;

    // Compliant AXI4 downstream slave for Upsize Read: only sends wide beats actually requested via m_ar
    reg [11:0] sb_up_mr_out;
    always @(*) begin
        if (s_wvalid_i && s_wready_o) begin
            assume(sb_w_active && sb_sw_rem > 9'd0);
            assume(s_wlast_i == (sb_sw_rem == 9'd1));
        end
        if (m_bvalid_i) assume(sb_m_b_pending);
        if (m_rvalid_i) assume(sb_up_mr_out > 12'd0);
    end

    always @(posedge clk_i) begin
        if (rst_i) sb_up_mr_out <= 12'd0;
        else sb_up_mr_out <= sb_up_mr_out
            + (m_ar_hs ? ({4'd0, m_arlen_o} + 12'd1) : 12'd0)
            - ((m_rvalid_i && m_rready_o) ? 12'd1 : 12'd0);
    end

    always @(posedge clk_i) begin
        if (rst_i) begin
            sb_w_active <= 1'b0; sb_sw_rem <= 9'd0; sb_mw_rem <= 9'd0;
            sb_awid <= {ID_WIDTH{1'b0}}; sb_m_b_pending <= 1'b0;
        end else begin
            if (s_awvalid_i && s_awready_o) begin
                assert(!sb_w_active);
                assert(w_wide_beats >= 16'd1 && w_wide_beats <= 16'd256);
                sb_w_active <= 1'b1;
                sb_sw_rem   <= {1'b0, s_awlen_i} + 9'd1;
                sb_mw_rem   <= w_wide_beats[8:0];
                sb_awid     <= s_awid_i;
            end
            if (s_wvalid_i && s_wready_o) sb_sw_rem <= sb_sw_rem - 9'd1;
            if (m_awvalid_o && m_awready_i) begin
                assert(sb_w_active && m_awid_o == sb_awid);
                assert(m_awsize_o == M_AXSIZE[2:0] && m_awburst_o == 2'b01);
                assert(m_awaddr_o[ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
                assert({1'b0, m_awlen_o} + 9'd1 == sb_mw_rem);
            end
            if (m_wvalid_o && m_wready_i) begin
                assert(sb_w_active && sb_mw_rem > 9'd0);
                assert(m_wlast_o == (sb_mw_rem == 9'd1));
                sb_mw_rem <= sb_mw_rem - 9'd1;
                if (m_wlast_o) sb_m_b_pending <= 1'b1;
            end
            if (m_bvalid_i && m_bready_o) begin
                assert(s_bvalid_o && s_bready_i && s_bid_o == sb_awid);
                assert(sb_mw_rem == 9'd0 && sb_sw_rem == 9'd0);
                sb_m_b_pending <= 1'b0; sb_w_active <= 1'b0;
            end
            if (s_bvalid_o) begin
                assert(sb_w_active && sb_mw_rem == 9'd0 && sb_m_b_pending && m_bvalid_i && s_bid_o == sb_awid);
            end
            cover(s_bvalid_o && s_bready_i);
        end
    end

    always @(posedge clk_i) begin
        if (f_past_valid && !rst_i) begin
            assert(sb_w_active == (wr_state != WA));
            if (!sb_w_active) begin
                assert(!sb_m_b_pending && sb_sw_rem == 9'd0 && sb_mw_rem == 9'd0);
            end else begin
                assert(w_id == sb_awid && w_awaddr_q[ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
                assert(sb_sw_rem <= 9'd256 && sb_mw_rem <= 9'd256);
                if (wr_state == WACC) begin
                    assert(!sb_m_b_pending && sb_sw_rem > 9'd0 && sb_mw_rem > 9'd0);
                    assert(w_aw_done || ({1'b0, w_awlen_wide_q} + 9'd1 == sb_mw_rem));
                    assert(sb_mw_rem == (({1'b0, sb_sw_rem} + {{(10-SUB_W){1'b0}}, w_sub} + RATIO[9:0] - 10'd1) >> SUB_W));
                end else if (wr_state == WEMIT) begin
                    assert(!sb_m_b_pending && sb_mw_rem > 9'd0);
                    assert(w_aw_done || ({1'b0, w_awlen_wide_q} + 9'd1 == sb_mw_rem));
                    assert(w_last_narrow == (sb_sw_rem == 9'd0) && w_last_narrow == (sb_mw_rem == 9'd1));
                    if (!w_last_narrow) assert(sb_mw_rem == 9'd1 + (({1'b0, sb_sw_rem} + RATIO[9:0] - 10'd1) >> SUB_W));
                end else if (wr_state == WB) begin
                    assert(sb_m_b_pending && w_aw_done && sb_sw_rem == 9'd0 && sb_mw_rem == 9'd0);
                end
            end
            // Upsize Read queue invariants + exact wide-beat conservation
            assert(uq_cnt <= UQ_MAX[2:0] && uq_icnt <= uq_cnt);
            if (r_data_vld) assert(uq_icnt > 3'd0);
            assert(uq_wp == uq_rp + uq_cnt[UQ_PW-1:0]);
            assert(uq_ip == uq_rp + uq_icnt[UQ_PW-1:0]);
            if (m_arvalid_o) begin
                assert(m_arsize_o == M_AXSIZE[2:0] && m_arburst_o == 2'b01);
                assert(m_araddr_o[ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
            end
            // Head-of-queue remaining wide beats + remaining queued issued bursts == sb_up_mr_out + r_data_vld
            if (uq_cnt > 3'd0 && uq_icnt == 3'd0) begin
                assert(r_sub == uq_sub0[uq_rp] && r_narrow_cnt == 8'd0);
            end
            if (uq_icnt == 3'd0) begin
                assert(sb_up_mr_out == 12'd0 && !r_data_vld);
            end else begin
                assert(r_narrow_cnt <= uq_nlen[uq_rp]);
                assert(sb_up_mr_out <= 12'd1024);
                assert(sb_up_mr_out + (r_data_vld ? 12'd1 : 12'd0) ==
                    (({4'd0, uq_nlen[uq_rp] - r_narrow_cnt} + 12'd1 + {{(12-SUB_W){1'b0}}, r_sub} + RATIO[11:0] - 12'd1) >> SUB_W)
                    + (uq_icnt <= 3'd1 ? 12'd0 : ({4'd0, uq_wlen[uq_rp + {{(UQ_PW-1){1'b0}}, 1'b1}]} + 12'd1))
                    + (UP_RD_PIPE == 0 || uq_icnt <= 3'd2 ? 12'd0 : ({4'd0, uq_wlen[uq_rp + 2'd2]} + 12'd1))
                    + (UP_RD_PIPE == 0 || uq_icnt <= 3'd3 ? 12'd0 : ({4'd0, uq_wlen[uq_rp + 2'd3]} + 12'd1)));
            end
            if (uq_cnt == 3'd0) assert(!r_data_vld);
            else begin
                assert(r_narrow_cnt <= uq_nlen[uq_rp]);
                assert(uq_addr[uq_rp][ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
                assert(({4'd0, uq_wlen[uq_rp]} + 12'd1) == (({4'd0, uq_nlen[uq_rp]} + 12'd1 + {{(12-SUB_W){1'b0}}, uq_sub0[uq_rp]} + RATIO[11:0] - 12'd1) >> SUB_W));
            end
            if (uq_cnt >= 3'd2) begin
                assert(uq_addr[uq_rp + {{(UQ_PW-1){1'b0}}, 1'b1}][ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
                assert(({4'd0, uq_wlen[uq_rp + {{(UQ_PW-1){1'b0}}, 1'b1}]} + 12'd1) == (({4'd0, uq_nlen[uq_rp + {{(UQ_PW-1){1'b0}}, 1'b1}]} + 12'd1 + {{(12-SUB_W){1'b0}}, uq_sub0[uq_rp + {{(UQ_PW-1){1'b0}}, 1'b1}]} + RATIO[11:0] - 12'd1) >> SUB_W));
            end
            if (UP_RD_PIPE != 0) begin
                if (uq_cnt >= 3'd3) begin
                    assert(uq_addr[uq_rp + 2'd2][ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
                    assert(({4'd0, uq_wlen[uq_rp + 2'd2]} + 12'd1) == (({4'd0, uq_nlen[uq_rp + 2'd2]} + 12'd1 + {{(12-SUB_W){1'b0}}, uq_sub0[uq_rp + 2'd2]} + RATIO[11:0] - 12'd1) >> SUB_W));
                end
                if (uq_cnt >= 3'd4) begin
                    assert(uq_addr[uq_rp + 2'd3][ALIGN_BITS_M-1:0] == {ALIGN_BITS_M{1'b0}});
                    assert(({4'd0, uq_wlen[uq_rp + 2'd3]} + 12'd1) == (({4'd0, uq_nlen[uq_rp + 2'd3]} + 12'd1 + {{(12-SUB_W){1'b0}}, uq_sub0[uq_rp + 2'd3]} + RATIO[11:0] - 12'd1) >> SUB_W));
                end
            end
            cover(s_rvalid_o && s_rready_i && s_rlast_o);
        end
    end
`endif
"""


def instrument_source(orig_src, bug=None):
    src = orig_src
    if bug == "split":
        old = "wire [8:0]  w_cur   = (w_rem > SEG_BEATS) ? 9'd256 : w_rem[8:0];"
        new = "wire [8:0]  w_cur   = {1'b0, w_rem[7:0]};"
        assert old in src
        src = src.replace(old, new, 1)
    elif bug == "bresp":
        old = "assign m_wlast_o = w_seg_last; assign m_bready_o = (wr_state == WB) && (!w_final || s_bready_i);"
        new = "assign m_wlast_o = w_seg_last; assign m_bready_o = (wr_state == WB);"
        assert old in src
        src = src.replace(old, new, 1)

    # Inject strictly `ifdef FORMAL blocks inside each generate branch (zero RTL edits!)
    a_pass = "    assign s_rlast_o = m_rlast_i; assign s_rvalid_o = m_rvalid_i; assign m_rready_o = s_rready_i;\n"
    a_dwr  = "    assign m_wlast_o = w_seg_last; assign m_bready_o = (wr_state == WB)"
    # find exact line ending for a_dwr
    idx_dwr = src.index(a_dwr)
    eol_dwr = src.index("\n", idx_dwr) + 1
    src = src[:eol_dwr] + DOWN_WR_PROPS + src[eol_dwr:]

    a_rd1 = "    assign s_rlast_o = rout_last; assign s_rvalid_o = rout_vld;\n"
    idx_rd1 = src.index(a_rd1) + len(a_rd1)
    src = src[:idx_rd1] + DOWN_RD1_PROPS + src[idx_rd1:]

    # second occurrence is in g_rd2!
    idx_rd2 = src.index(a_rd1, idx_rd1 + len(DOWN_RD1_PROPS)) + len(a_rd1)
    src = src[:idx_rd2] + DOWN_RD2_PROPS + src[idx_rd2:]

    idx_pass = src.index(a_pass) + len(a_pass)
    src = src[:idx_pass] + PASS_PROPS + src[idx_pass:]

    a_up = "    assign s_rresp_o = r_data_resp; assign s_rlast_o = r_narrow_last;\n    assign s_rvalid_o = r_data_vld;\n"
    idx_up = src.index(a_up) + len(a_up)
    src = src[:idx_up] + UP_PROPS + src[idx_up:]

    idx_end = src.rindex("endmodule")
    src = src[:idx_end] + COMMON_AXI_PROPS + "\n" + src[idx_end:]
    return src


def run_sby(tag, vfile, s_dw, m_dw, rd_pipe, up_rd_pipe, mode="prove", depth=4):
    tdir = os.path.join(WORK, f"{tag}_{mode}")
    if os.path.exists(tdir):
        shutil.rmtree(tdir)
    os.makedirs(tdir, exist_ok=True)
    sby_file = os.path.join(tdir, f"{tag}.sby")
    expect = "fail" if tag.startswith("bug_") else "pass"
    sby_txt = f"""[options]
mode {mode}
depth {depth}
expect {expect}

[engines]
smtbmc bitwuzla

[script]
read -formal -I{SRC_DIR} {vfile}
chparam -set S_DW {s_dw} -set M_DW {m_dw} -set RD_PIPE {rd_pipe} -set UP_RD_PIPE {up_rd_pipe} axi_width_resizer
prep -top axi_width_resizer
async2sync

[files]
"""
    open(sby_file, "w").write(sby_txt)
    t0 = time.perf_counter()
    p = subprocess.run([SBY, "-f", sby_file], cwd=tdir, env=ENV,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
    dt = time.perf_counter() - t0
    out = p.stdout
    status = "PASS" if "DONE (PASS" in out else ("FAIL" if "DONE (FAIL" in out else f"ERR({p.returncode})")
    cex = "Assert failed" in out or "Status: failed" in out
    return {
        "tag": tag, "mode": mode, "s_dw": s_dw, "m_dw": m_dw,
        "rd_pipe": rd_pipe, "up_rd_pipe": up_rd_pipe,
        "status": status, "rc": p.returncode, "sec": round(dt, 3),
        "cex": cex, "tail": "\n".join(re.sub(r"\[[^\]]*\]\s*", "", l) for l in out.splitlines()[-10:])   # log tail without the work directory
    }


def main():
    os.makedirs(WORK, exist_ok=True)
    orig = open(DUT_V, encoding="utf-8").read()
    sha = hashlib.sha256(orig.encode("utf-8")).hexdigest()
    nlines = orig.count("\n")
    print(f"Source: {DUT_V} ({nlines} lines, sha256={sha[:12]})", flush=True)

    v_clean = os.path.join(WORK, "axi_width_resizer_formal.v")
    v_split = os.path.join(WORK, "axi_width_resizer_bug_split.v")
    v_bresp = os.path.join(WORK, "axi_width_resizer_bug_bresp.v")
    open(v_clean, "w", encoding="utf-8").write(instrument_source(orig, bug=None))
    open(v_split, "w", encoding="utf-8").write(instrument_source(orig, bug="split"))
    open(v_bresp, "w", encoding="utf-8").write(instrument_source(orig, bug="bresp"))

    mode_arg = sys.argv[1] if len(sys.argv) > 1 else "smoke"
    widths = [32, 64, 128, 256, 512]
    if mode_arg == "smoke":
        configs = [
            ("pass_64_64",      64,  64, 0, 0),
            ("down_256_128_p0", 256, 128, 0, 0),
            ("down_256_128_p1", 256, 128, 1, 0),
            ("up_32_128_p0",    32,  128, 0, 0),
            ("up_128_256_p1",   128, 256, 0, 1),
        ]
    else:
        configs = []
        for s in widths:
            for m in widths:
                if s == m:
                    configs.append((f"pass_{s}_{m}", s, m, 0, 0))
                elif s > m:
                    configs.append((f"down_{s}_{m}_p0", s, m, 0, 0))
                    configs.append((f"down_{s}_{m}_p1", s, m, 1, 0))
                else:
                    configs.append((f"up_{s}_{m}_p0", s, m, 0, 0))
                    configs.append((f"up_{s}_{m}_p1", s, m, 0, 1))

    from concurrent.futures import ThreadPoolExecutor
    def _do_prove(cfg):
        tag, s, m, rp, urp = cfg
        r = run_sby(tag, v_clean, s, m, rp, urp, mode="prove", depth=4)
        print(f"[PROVE] {tag:18s} -> {r['status']:6s} ({r['sec']:.2f}s)", flush=True)
        if r["status"] != "PASS":
            print(r["tail"], flush=True)
        return r

    with ThreadPoolExecutor(max_workers=4) as ex:
        results = list(ex.map(_do_prove, configs))

    covers = []
    for tag, s, m, rp, urp in [
        ("cov_pass_64_64", 64, 64, 0, 0),
        ("cov_down_256_128_p0", 256, 128, 0, 0),
        ("cov_down_256_128_p1", 256, 128, 1, 0),
        ("cov_up_32_128_p0", 32, 128, 0, 0),
        ("cov_up_128_256_p1", 128, 256, 0, 1),
    ]:
        r = run_sby(tag, v_clean, s, m, rp, urp, mode="cover", depth=12)
        print(f"[COVER] {tag:20s} -> {r['status']:6s} ({r['sec']:.2f}s)", flush=True)
        if r["status"] != "PASS":
            print(r["tail"], flush=True)
        covers.append(r)

    bugs = []
    for tag, vf in [("bug_split_256_128", v_split), ("bug_bresp_256_128", v_bresp)]:
        r = run_sby(tag, vf, 256, 128, 0, 0, mode="bmc", depth=10)
        print(f"[NEG  ] {tag:20s} -> {r['status']:6s} cex={r['cex']} ({r['sec']:.2f}s)", flush=True)
        bugs.append(r)

    n_pass = sum(1 for r in results if r["status"] == "PASS")
    n_cov = sum(1 for r in covers if r["status"] == "PASS")
    n_bug = sum(1 for r in bugs if r["status"] == "FAIL" and r["cex"])
    tot_sec = round(sum(r["sec"] for r in results), 2)
    summary = {
        "source": DUT_REL, "lines": nlines, "sha256": sha,
        "mode": mode_arg, "proved": n_pass, "total": len(results),
        "covers_passed": n_cov, "covers_total": len(covers),
        "bug_controls_caught": n_bug, "bug_controls_total": len(bugs),
        "total_prove_sec": tot_sec,
        "results": results, "covers": covers, "bug_controls": bugs,
    }
    open(OUT_JSON, "w").write(json.dumps(summary, indent=2))
    print(f"\nSUMMARY: PROVED {n_pass}/{len(results)} ({tot_sec:.2f}s), COVER {n_cov}/{len(covers)}, BUG_CEX {n_bug}/{len(bugs)}", flush=True)


if __name__ == "__main__":
    main()
