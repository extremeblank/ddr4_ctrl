// =============================================================================
// ddr4_ctrl — DDR4-3200 16 GiB single-rank controller (CL22, 16 banks).
//
// Cycle convention (goals/ACCEPTANCE_PROTOCOL.md + tb/tb_ddr4_ctrl.sv:7-12):
//   a value the controller registers at posedge N is *visible* at cycle N, and
//   an input driven by the testbench at cycle N is sampled at posedge N+1.
//
// Access schedule, measured from the cycle A where the ACTIVATE is visible:
//   A            ACTIVATE
//   A+RCD        READ / WRITE (CAS)                      -> tRCD = 22
//   A+RCD+CL     first data beat (beat 0)                -> WR data CL after CAS
//   ...          BL beats, dq_oe high for exactly BL cycles
//   A+RAS_MIN-1  rsp_valid for a READ  (= CAS+CL+BL)     -> latency CL+BL
//   A+RAS_MIN    PRECHARGE                               -> tRAS = 53
//   A+RC         state returns to idle, next ACT >= A+RC -> tRP = 22, tRC = 75
// =============================================================================
module ddr4_ctrl #(
    parameter int unsigned DENSITY_GIB     = 16,
    parameter int unsigned ADDR_BITS       = 34,
    parameter int unsigned ROW_BITS        = 14,
    parameter int unsigned COL_BITS        = 10,
    parameter int unsigned BANK_BITS       = 2,
    parameter int unsigned BANK_GROUP_BITS = 2,
    parameter int unsigned DQ_BITS         = 64,
    parameter int unsigned USER_DATA_BITS  = 512,
    parameter int unsigned BL              = 8,
    parameter int unsigned CL              = 22,
    parameter int unsigned RCD             = 22,
    parameter int unsigned RP              = 22,
    parameter int unsigned RAS_MIN         = 53,
    parameter int unsigned RC              = 75,
    parameter int unsigned RFC             = 368,
    parameter int unsigned TREFI           = 6240
) (
    input  logic                      clk,
    input  logic                      rst_n,

    input  logic                      req_valid,
    input  logic                      req_write,
    input  logic [ADDR_BITS-1:0]      req_addr,
    input  logic [USER_DATA_BITS-1:0] req_wdata,
    output logic                      req_ready,
    output logic                      rsp_valid,
    output logic [USER_DATA_BITS-1:0] rsp_rdata,

    output logic                      cs_n,
    output logic                      act_n,
    output logic                      ras_n,
    output logic                      cas_n,
    output logic                      we_n,
    output logic [BANK_BITS-1:0]      bank,
    output logic [BANK_GROUP_BITS-1:0] bank_group,
    output logic [ROW_BITS-1:0]       row,
    output logic [COL_BITS-1:0]       col,

    output logic [DQ_BITS-1:0]        dq_o,
    output logic                      dq_oe,
    input  logic [DQ_BITS-1:0]        dq_i
);

  localparam int unsigned BANKS = (1 << BANK_GROUP_BITS) * (1 << BANK_BITS);

  localparam int unsigned BURST_BYTES  = (DQ_BITS / 8) * BL;
  localparam int unsigned ROW_BYTES    = BURST_BYTES * (1 << COL_BITS);
  localparam int unsigned BANK_BYTES   = ROW_BYTES * (1 << ROW_BITS);
  localparam int unsigned GEOMETRY_GIB = (BANK_BYTES / (1024 * 1024 * 1024)) * BANKS;

  // req_addr = { bank_group, bank, row, col, 6'b0 }  (tb/tb_ddr4_ctrl.sv:147-150)
  localparam int unsigned BURST_BITS = ADDR_BITS - 6;

  // req_addr layout (tb/tb_ddr4_ctrl.sv:147-150, addr_key over req_addr[33:6]):
  //   [33:32]=bank_group [31:30]=bank [29:16]=row [15:6]=col [5:0]=byte in burst
  localparam int unsigned BURST_SHIFT = 6;                       // intra-burst byte select

  // Field offsets inside the full BYTE address req_addr (ADDR_BITS wide).
  localparam int unsigned A_COL  = BURST_SHIFT;                                   // 6
  localparam int unsigned A_ROW  = BURST_SHIFT + COL_BITS;                        // 16
  localparam int unsigned A_BANK = BURST_SHIFT + COL_BITS + ROW_BITS;             // 30
  localparam int unsigned A_BG   = BURST_SHIFT + COL_BITS + ROW_BITS + BANK_BITS; // 32

  // Field offsets inside the BURST INDEX req_addr[ADDR_BITS-1:BURST_SHIFT]
  // (BURST_BITS = 28 bits: BG+BANK+ROW+COL). These are the byte-address offsets
  // with the BURST_SHIFT byte-select bits removed.
  localparam int unsigned C_COL  = COL_BITS;                       // 10
  localparam int unsigned C_BANK = COL_BITS + ROW_BITS;            // 24
  localparam int unsigned C_BG   = COL_BITS + ROW_BITS + BANK_BITS;// 26

  // ---- schedule offsets, all relative to the cycle the ACTIVATE is visible ----
  localparam int unsigned CAS_AT   = RCD;                        // 22
  localparam int unsigned BEAT0_AT = CAS_AT + CL;                // 44
  localparam int unsigned LAST_AT  = BEAT0_AT + BL - 1;          // 51
  localparam int unsigned RSP_AT   = CAS_AT + CL + BL;           // 52 == RAS_MIN-1
  localparam int unsigned PRE_AT   = RAS_MIN;                    // 53
  localparam int unsigned TAIL_CNT = PRE_AT - LAST_AT - 1;       // 1

  // After PRECHARGE at A+PRE_AT the state machine idles for PRP_CNT+2 cycles
  // before the next ACTIVATE, so the next ACT lands at A+PRE_AT+PRP_CNT+2.
  // That gap must cover both tRP (from PRECHARGE) and tRC (from ACTIVATE).
  localparam int unsigned PRP_CNT_RP = RP - 1;                                  // 21
  localparam int unsigned PRP_CNT_RC = (RC > (PRE_AT + 1)) ? (RC - PRE_AT - 1) : 0; // 21
  localparam int unsigned PRP_CNT    = (PRP_CNT_RC > PRP_CNT_RP) ? PRP_CNT_RC : PRP_CNT_RP;

  localparam int unsigned REF_CNT  = RFC - 1;                    // 367

  typedef enum logic [2:0] {
      S_IDLE,
      S_ACT,
      S_DATA,
      S_TAIL,
      S_PRP,
      S_REF
  } state_e;

  state_e                     state;
  int unsigned                cnt;
  int unsigned                beat;
  logic                       cur_wr;
  logic [BURST_BITS-1:0]      burst;
  logic [USER_DATA_BITS-1:0]  cur_wdata;
  logic [USER_DATA_BITS-1:0]  rd_data;
  int unsigned                ref_timer;

  wire aligned     = (req_addr[BURST_SHIFT-1:0] == '0);
  wire refresh_now = (ref_timer == 0);

  // Decode of the latched burst index; used for CAS and PRECHARGE address pins.
  // `burst` is req_addr with the BURST_SHIFT intra-burst byte bits removed, so the
  // C_* offsets apply here and the A_* offsets apply to req_addr directly.
  wire [BANK_GROUP_BITS-1:0] burst_bg   = burst[C_BG   +: BANK_GROUP_BITS];
  wire [BANK_BITS-1:0]       burst_bank = burst[C_BANK +: BANK_BITS];
  wire [ROW_BITS-1:0]        burst_row  = burst[C_COL  +: ROW_BITS];
  wire [COL_BITS-1:0]        burst_col  = burst[C_COL-1:0];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state      <= S_IDLE;
      cnt        <= 0;
      beat       <= 0;
      cur_wr     <= 1'b0;
      burst      <= '0;
      cur_wdata  <= '0;
      rd_data    <= '0;
      ref_timer  <= TREFI;
      req_ready  <= 1'b0;
      rsp_valid  <= 1'b0;
      rsp_rdata  <= '0;
      cs_n       <= 1'b1;
      act_n      <= 1'b1;
      ras_n      <= 1'b1;
      cas_n      <= 1'b1;
      we_n       <= 1'b1;
      bank       <= '0;
      bank_group <= '0;
      row        <= '0;
      col        <= '0;
      dq_o       <= '0;
      dq_oe      <= 1'b0;
    end else begin
      // DES default: every command line deasserted unless a state drives it.
      cs_n  <= 1'b1; act_n <= 1'b1; ras_n <= 1'b1; cas_n <= 1'b1; we_n <= 1'b1;
      dq_oe     <= 1'b0;
      req_ready <= 1'b0;
      rsp_valid <= 1'b0;

      case (state)
        // -------- accept one request and issue ACTIVATE at this cycle --------
        S_IDLE: begin
          if (refresh_now) begin
            cs_n  <= 1'b0; act_n <= 1'b1; ras_n <= 1'b0; cas_n <= 1'b0; we_n <= 1'b1;
            state     <= S_REF;
            cnt       <= REF_CNT;
            ref_timer <= TREFI;
          end else if (req_valid && aligned) begin
            cur_wr    <= req_write;
            burst     <= req_addr[ADDR_BITS-1:BURST_SHIFT];
            cur_wdata <= req_wdata;
            req_ready <= 1'b1;
            cs_n  <= 1'b0; act_n <= 1'b0; ras_n <= 1'b0; cas_n <= 1'b1; we_n <= 1'b1;
            // ACTIVATE carries the request's bg/bank/row/col: decode req_addr with
            // the A_* (byte-address) offsets, not the C_* (burst-index) offsets.
            bank       <= req_addr[A_BANK +: BANK_BITS];
            bank_group <= req_addr[A_BG   +: BANK_GROUP_BITS];
            row        <= req_addr[A_ROW  +: ROW_BITS];
            col        <= req_addr[A_COL  +: COL_BITS];
            state  <= S_ACT;
            cnt    <= CAS_AT - 1;
            beat   <= 0;
          end
        end

        // -------- wait tRCD, then issue READ / WRITE --------
        S_ACT: begin
          if (cnt > 0) begin
            cnt <= cnt - 1;
          end else begin
            cs_n  <= 1'b0; act_n <= 1'b1; cas_n <= 1'b0;
            ras_n <= 1'b1; we_n <= cur_wr ? 1'b0 : 1'b1;
            bank       <= burst_bank;
            bank_group <= burst_bg;
            row        <= burst_row;
            col        <= burst_col;
            state  <= S_DATA;
            cnt    <= CL - 1;
            beat   <= 0;
          end
        end

        // -------- CL cycles after CAS: BL data beats --------
        S_DATA: begin
          if (cnt > 0) begin
            cnt <= cnt - 1;
          end else begin
            if (cur_wr) begin
              dq_o  <= cur_wdata[beat*DQ_BITS +: DQ_BITS];
              dq_oe <= 1'b1;
            end else begin
              rd_data[beat*DQ_BITS +: DQ_BITS] <= dq_i;
            end
            if (beat == (BL - 1)) begin
              beat  <= 0;
              cnt   <= TAIL_CNT;
              state <= S_TAIL;
            end else begin
              beat <= beat + 1;
            end
          end
        end

        // -------- read response, then PRECHARGE at A+tRAS --------
        S_TAIL: begin
          if (cnt > 0) begin
            cnt <= cnt - 1;
            if (!cur_wr) begin
              rsp_valid <= 1'b1;
              rsp_rdata <= rd_data;
            end
          end else begin
            cs_n  <= 1'b0; act_n <= 1'b1; ras_n <= 1'b0; cas_n <= 1'b1; we_n <= 1'b0;
            bank       <= burst_bank;
            bank_group <= burst_bg;
            row        <= burst_row;
            state  <= S_PRP;
            cnt    <= PRP_CNT;
          end
        end

        // -------- tRP / tRC before the next ACTIVATE --------
        S_PRP: begin
          if (cnt > 0) cnt <= cnt - 1;
          else         state <= S_IDLE;
        end

        // -------- tRFC: no command while the DRAM is refreshing --------
        S_REF: begin
          if (cnt > 0) cnt <= cnt - 1;
          else         state <= S_IDLE;
        end

        default: begin
          state <= S_IDLE;
        end
      endcase

      if ((ref_timer > 0) && (state != S_REF)) ref_timer <= ref_timer - 1;
    end
  end

  // ---- elaboration-time parameter sanity checks -------------------------------
  // Written as generate-if + $error: `assert (expr) else $error(...)` is a
  // syntax error for the yosys Verilog frontend (rtl/ddr4_ctrl.sv:270 was
  // "syntax error, unexpected TOK_ELSE"), while a plain generate-if is read by
  // both yosys and verilator and only instantiates (and so reports) when the
  // parameter set is actually inconsistent.
  generate
    if (GEOMETRY_GIB != DENSITY_GIB) begin : g_chk_geometry
      $error("ddr4_ctrl geometry %0d GiB does not cover DENSITY_GIB %0d", GEOMETRY_GIB, DENSITY_GIB);
    end
    if (USER_DATA_BITS != (DQ_BITS * BL)) begin : g_chk_udata
      $error("ddr4_ctrl USER_DATA_BITS %0d must equal DQ_BITS*BL %0d", USER_DATA_BITS, DQ_BITS * BL);
    end
    if (RSP_AT <= LAST_AT) begin : g_chk_rsp_after_beats
      $error("ddr4_ctrl read response at %0d would precede last beat %0d", RSP_AT, LAST_AT);
    end
    if (PRE_AT < RSP_AT) begin : g_chk_pre_after_rsp
      $error("ddr4_ctrl PRECHARGE at %0d would cut the read response at %0d short", PRE_AT, RSP_AT);
    end
    if ((PRE_AT + PRP_CNT + 2) < (RAS_MIN + RP)) begin : g_chk_trp
      $error("ddr4_ctrl re-ACTIVATE gap %0d violates tRP=%0d", PRE_AT + PRP_CNT + 2, RP);
    end
    if ((PRE_AT + PRP_CNT + 2) < RC) begin : g_chk_trc
      $error("ddr4_ctrl re-ACTIVATE gap %0d violates tRC=%0d", PRE_AT + PRP_CNT + 2, RC);
    end
  endgenerate

endmodule : ddr4_ctrl
