import cpu_pkg::*;

module rename
(
  input  logic clk,
  input  logic rst,

  input  logic [DISPATCH_WIDTH-1:0] dec_valid,
  output logic [WIDTH_CNT_W-1:0] dec_ready_count,
  input  logic [DISPATCH_WIDTH-1:0][DISPATCH_BITS-1:0] dec_pkt,

  output logic [DISPATCH_WIDTH-1:0] rob_alloc_valid,
  input  logic [WIDTH_CNT_W-1:0] rob_alloc_ready_count,
  output logic [DISPATCH_WIDTH-1:0][DISPATCH_BITS-1:0] rob_alloc_pkt,
  input  logic [DISPATCH_WIDTH-1:0][ROB_IDX_W-1:0] rob_alloc_idx,
  output logic [DISPATCH_WIDTH-1:0][TAG_W-1:0] rob_alloc_old_tag,

  output logic [DISPATCH_WIDTH-1:0] disp_valid,
  input  logic [WIDTH_CNT_W-1:0] disp_ready_count,
  output logic [DISPATCH_WIDTH-1:0][DISPATCH_BITS-1:0] disp_pkt,

  input  logic [CDB_WIDTH-1:0][CDB_BITS-1:0] cdb,
  input  logic [COMMIT_WIDTH-1:0] commit_valid,
  input  logic [COMMIT_WIDTH-1:0][TAG_W-1:0] commit_old_tag,
  input  cpu_pkg::flush_t flush,
  input  logic [CDB_WIDTH-1:0] ckpt_release_valid,
  input  logic [CDB_WIDTH-1:0][ROB_IDX_W-1:0] ckpt_release_rob_idx,

  output logic [DISPATCH_WIDTH-1:0] prf_alloc_valid,
  output logic [DISPATCH_WIDTH-1:0][TAG_W-1:0] prf_alloc_tag,
  output logic [DISPATCH_WIDTH-1:0][ROB_IDX_W-1:0] prf_alloc_rob_idx
);

  wire [CDB_WIDTH-1:0] cdb_valid;
  wire [CDB_WIDTH-1:0][TAG_W-1:0] cdb_tag;
  wire [CDB_WIDTH-1:0][ROB_IDX_W-1:0] cdb_rob_idx;
  for (genvar lane = 0; lane < CDB_WIDTH; lane++) begin : g_cdb_fields
    cpu_pkg::cdb_t packet;
    assign packet = cdb[lane];
    assign cdb_valid[lane] = packet.valid;
    assign cdb_tag[lane] = packet.tag;
    assign cdb_rob_idx[lane] = packet.rob_idx;
  end


  wire [DISPATCH_WIDTH-1:0] dec_pkt_has_dest;
  wire [DISPATCH_WIDTH-1:0] dec_pkt_is_branch;
  wire [DISPATCH_WIDTH-1:0] dec_pkt_use_rs1;
  wire [DISPATCH_WIDTH-1:0][5-1:0] dec_pkt_rs1_arch;
  wire [DISPATCH_WIDTH-1:0] dec_pkt_use_rs2;
  wire [DISPATCH_WIDTH-1:0][5-1:0] dec_pkt_rs2_arch;
  wire [DISPATCH_WIDTH-1:0][5-1:0] dec_pkt_rd_arch;
  wire [DISPATCH_WIDTH-1:0][32-1:0] dec_pkt_pc;
  cpu_pkg::opcode_e dec_pkt_op [DISPATCH_WIDTH];
  wire [DISPATCH_WIDTH-1:0][32-1:0] dec_pkt_imm;
  wire [DISPATCH_WIDTH-1:0] dec_pkt_pred_taken;
  wire [DISPATCH_WIDTH-1:0][32-1:0] dec_pkt_pred_target;
  wire [DISPATCH_WIDTH-1:0] dec_pkt_is_store;
  for (genvar lane = 0; lane < DISPATCH_WIDTH; lane++) begin : g_dec_pkt_fields
    cpu_pkg::dispatch_t packet;
    assign packet = dec_pkt[lane];
    assign dec_pkt_has_dest[lane] = packet.has_dest;
    assign dec_pkt_is_branch[lane] = packet.is_branch;
    assign dec_pkt_use_rs1[lane] = packet.use_rs1;
    assign dec_pkt_rs1_arch[lane] = packet.rs1_arch;
    assign dec_pkt_use_rs2[lane] = packet.use_rs2;
    assign dec_pkt_rs2_arch[lane] = packet.rs2_arch;
    assign dec_pkt_rd_arch[lane] = packet.rd_arch;
    assign dec_pkt_pc[lane] = packet.pc;
    assign dec_pkt_op[lane] = packet.op;
    assign dec_pkt_imm[lane] = packet.imm;
    assign dec_pkt_pred_taken[lane] = packet.pred_taken;
    assign dec_pkt_pred_target[lane] = packet.pred_target;
    assign dec_pkt_is_store[lane] = packet.is_store;
  end


  logic [TAG_W-1:0] rrat [32];
  logic [PRF_SIZE-1:0] free_bits, ready_bits;
  logic [ROB_IDX_W-1:0] tag_owner [PRF_SIZE];

  logic [CHECKPOINT_DEPTH-1:0] ckpt_valid;
  logic [ROB_IDX_W-1:0] ckpt_rob [CHECKPOINT_DEPTH];
  logic [TAG_W-1:0] ckpt_rrat [CHECKPOINT_DEPTH][32];
  logic [TAG_W-1:0] ckpt_map [DISPATCH_WIDTH][32];

  logic [DISPATCH_WIDTH-1:0][TAG_W-1:0] alloc_tag;
  logic [DISPATCH_WIDTH-1:0][CKPT_IDX_W-1:0] alloc_ckpt;
  logic accept_stop;

  function automatic logic cdb_has_tag(input logic [TAG_W-1:0] tag);
    begin
      cdb_has_tag = 1'b0;
      for (int c = 0; c < CDB_WIDTH; c++)
        if (cdb_valid[c] && cdb_tag[c] == tag)
          cdb_has_tag = 1'b1;
    end
  endfunction

  // Compute the pool choices without waiting for the lane acceptance chain.
  logic [DISPATCH_WIDTH-1:0][TAG_W-1:0] free_tag;
  logic [DISPATCH_WIDTH-1:0][CKPT_IDX_W-1:0] free_ckpt;
  logic [DISPATCH_WIDTH-1:0] has_free_tag, has_free_ckpt;
  always_comb begin
    logic [PRF_SIZE-1:0] tag_mask, tag_onehot;
    logic [CHECKPOINT_DEPTH-1:0] ckpt_mask, ckpt_onehot;
    tag_mask = free_bits;
    ckpt_mask = ~ckpt_valid;
    free_tag = '0;
    free_ckpt = '0;
    for (int i = 0; i < DISPATCH_WIDTH; i++) begin
      for (int t = 0; t < PRF_SIZE; t++)
        tag_onehot[t] = tag_mask[t] &&
                        !(|(tag_mask & ((PRF_SIZE'(1) << t) - 1'b1)));
      for (int c = 0; c < CHECKPOINT_DEPTH; c++)
        ckpt_onehot[c] = ckpt_mask[c] &&
                         !(|(ckpt_mask & ((CHECKPOINT_DEPTH'(1) << c) - 1'b1)));

      has_free_tag[i] = |tag_onehot;
      has_free_ckpt[i] = |ckpt_onehot;
      for (int t = 0; t < PRF_SIZE; t++)
        free_tag[i] |= TAG_W'(t) & {TAG_W{tag_onehot[t]}};
      for (int c = 0; c < CHECKPOINT_DEPTH; c++)
        free_ckpt[i] |= CKPT_IDX_W'(c) & {CKPT_IDX_W{ckpt_onehot[c]}};

      if (dec_pkt_has_dest[i]) tag_mask &= ~tag_onehot;
      if (dec_pkt_is_branch[i]) ckpt_mask &= ~ckpt_onehot;
    end
  end

  always_comb begin
    dec_ready_count = '0;
    rob_alloc_valid = '0;
    disp_valid = '0;
    rob_alloc_old_tag = '0;
    prf_alloc_valid = '0;
    prf_alloc_tag = '0;
    prf_alloc_rob_idx = '0;
    alloc_tag = '0;
    alloc_ckpt = '0;
    accept_stop = flush.valid;
    for (int i = 0; i < DISPATCH_WIDTH; i++) begin
      rob_alloc_pkt[i] = '0;
      for (int a = 0; a < 32; a++)
        ckpt_map[i][a] = rrat[a];
    end

    for (int i = 0; i < DISPATCH_WIDTH; i++) begin
      logic [TAG_W-1:0] src1_tag, src2_tag, old_tag;
      logic can_accept, src1_pending, src2_pending, src1_is_ready, src2_is_ready;

      can_accept = !accept_stop && dec_valid[i]
                && i < rob_alloc_ready_count && i < disp_ready_count
                && (!dec_pkt_has_dest[i] || has_free_tag[i])
                && (!dec_pkt_is_branch[i] || has_free_ckpt[i]);

      src1_tag = dec_pkt_use_rs1[i] ? rrat[dec_pkt_rs1_arch[i]] : X0_TAG;
      src2_tag = dec_pkt_use_rs2[i] ? rrat[dec_pkt_rs2_arch[i]] : X0_TAG;
      old_tag = dec_pkt_has_dest[i] ? rrat[dec_pkt_rd_arch[i]] : X0_TAG;
      src1_pending = 1'b0;
      src2_pending = 1'b0;
      for (int prev = 0; prev < i; prev++) begin
        if (dec_pkt_has_dest[prev]) begin
          if (dec_pkt_use_rs1[i] && dec_pkt_rd_arch[prev] == dec_pkt_rs1_arch[i]) begin
            src1_tag = free_tag[prev];
            src1_pending = 1'b1;
          end
          if (dec_pkt_use_rs2[i] && dec_pkt_rd_arch[prev] == dec_pkt_rs2_arch[i]) begin
            src2_tag = free_tag[prev];
            src2_pending = 1'b1;
          end
          if (dec_pkt_has_dest[i] && dec_pkt_rd_arch[prev] == dec_pkt_rd_arch[i])
            old_tag = free_tag[prev];
        end
      end

      src1_is_ready = src1_tag == X0_TAG ||
                      (!src1_pending && (ready_bits[src1_tag] || cdb_has_tag(src1_tag)));
      src2_is_ready = src2_tag == X0_TAG ||
                      (!src2_pending && (ready_bits[src2_tag] || cdb_has_tag(src2_tag)));
      if (can_accept) begin
        rob_alloc_valid[i] = 1'b1;
        disp_valid[i] = 1'b1;
        rob_alloc_pkt[i] = {
          dec_pkt_pc[i], dec_pkt_op[i], dec_pkt_imm[i],
          dec_pkt_rs1_arch[i], dec_pkt_rs2_arch[i], dec_pkt_rd_arch[i],
          src1_tag, src2_tag, src1_is_ready, src2_is_ready,
          (dec_pkt_has_dest[i] ? free_tag[i] : X0_TAG), rob_alloc_idx[i],
          dec_pkt_pred_taken[i], dec_pkt_pred_target[i],
          dec_pkt_use_rs1[i], dec_pkt_use_rs2[i], dec_pkt_has_dest[i],
          dec_pkt_is_branch[i], dec_pkt_is_store[i]
        };
        rob_alloc_old_tag[i] = old_tag;
        dec_ready_count = dec_ready_count + 1'b1;

        if (dec_pkt_has_dest[i]) begin
          prf_alloc_valid[i] = 1'b1;
          prf_alloc_tag[i] = free_tag[i];
          prf_alloc_rob_idx[i] = rob_alloc_idx[i];
          alloc_tag[i] = free_tag[i];
        end
        if (dec_pkt_is_branch[i]) begin
          alloc_ckpt[i] = free_ckpt[i];
          for (int a = 1; a < 32; a++)
            for (int prev = 0; prev <= i; prev++)
              if (dec_pkt_has_dest[prev] && dec_pkt_rd_arch[prev] == 5'(a))
                ckpt_map[i][a] = free_tag[prev];
        end
      end else begin
        accept_stop = 1'b1;
      end
    end
  end

  always_comb begin
    disp_pkt = rob_alloc_pkt;
  end

  int flush_ckpt_hit;
  always_comb begin
    flush_ckpt_hit = -1;
    for (int c = 0; c < CHECKPOINT_DEPTH; c++)
      if (ckpt_valid[c] && ckpt_rob[c] == flush.rob_idx)
        flush_ckpt_hit = c;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int a = 0; a < 32; a++)
        rrat[a] <= a == 0 ? X0_TAG : TAG_W'(a);
      for (int t = 0; t < PRF_SIZE; t++) begin
        free_bits[t] <= t >= 32;
        ready_bits[t] <= 1'b1;
        tag_owner[t] <= '0;
      end
      for (int c = 0; c < CHECKPOINT_DEPTH; c++) begin
        ckpt_valid[c] <= 1'b0;
        ckpt_rob[c] <= '0;
      end
    end else begin
      for (int c = 0; c < CDB_WIDTH; c++) begin
        if (cdb_valid[c] && cdb_tag[c] != X0_TAG
            && tag_owner[cdb_tag[c]] == cdb_rob_idx[c])
          ready_bits[cdb_tag[c]] <= 1'b1;
        if (ckpt_release_valid[c]) begin
          for (int k = 0; k < CHECKPOINT_DEPTH; k++)
            if (ckpt_valid[k] && ckpt_rob[k] == ckpt_release_rob_idx[c])
              ckpt_valid[k] <= 1'b0;
        end
      end

      for (int i = 0; i < COMMIT_WIDTH; i++)
        if (commit_valid[i] && commit_old_tag[i] != X0_TAG)
          free_bits[commit_old_tag[i]] <= 1'b1;

      for (int i = 0; i < DISPATCH_WIDTH; i++) begin
        if (rob_alloc_valid[i]) begin
          if (dec_pkt_has_dest[i]) begin
            rrat[dec_pkt_rd_arch[i]] <= alloc_tag[i];
            free_bits[alloc_tag[i]] <= 1'b0;
            ready_bits[alloc_tag[i]] <= 1'b0;
            tag_owner[alloc_tag[i]] <= rob_alloc_idx[i];
          end
          if (dec_pkt_is_branch[i]) begin
            ckpt_valid[alloc_ckpt[i]] <= 1'b1;
            ckpt_rob[alloc_ckpt[i]] <= rob_alloc_idx[i];
            for (int a = 0; a < 32; a++)
              ckpt_rrat[alloc_ckpt[i]][a] <= ckpt_map[i][a];
          end
        end
      end

      if (flush.valid) begin
        if (flush_ckpt_hit >= 0) begin
          for (int a = 0; a < 32; a++)
            rrat[a] <= ckpt_rrat[flush_ckpt_hit][a];
          ckpt_valid[flush_ckpt_hit] <= 1'b0;
        end
        for (int c = 0; c < CHECKPOINT_DEPTH; c++) begin
          for (int r = 0; r < ROB_DEPTH; r++)
            if (ckpt_valid[c] && ckpt_rob[c] == ROB_IDX_W'(r) && flush.squash_mask[r])
              ckpt_valid[c] <= 1'b0;
        end
        free_bits <= free_bits | flush.free_mask;
        free_bits[0] <= 1'b0;
      end
    end
  end

endmodule
