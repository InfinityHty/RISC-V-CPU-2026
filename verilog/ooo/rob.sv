import cpu_pkg::*;

module rob
(
  input  logic clk,
  input  logic rst,

  input  logic [DISPATCH_WIDTH-1:0] rob_alloc_valid,
  output logic [WIDTH_CNT_W-1:0] rob_alloc_ready_count,
  input  logic [DISPATCH_WIDTH-1:0][DISPATCH_BITS-1:0] rob_alloc_pkt,
  input  logic [DISPATCH_WIDTH-1:0][TAG_W-1:0] rob_alloc_old_tag,
  output logic [DISPATCH_WIDTH-1:0][ROB_IDX_W-1:0] rob_alloc_idx,

  input  logic [CDB_WIDTH-1:0][CDB_BITS-1:0] cdb,
  output logic [COMMIT_WIDTH-1:0][COMMIT_BITS-1:0] commit,
  output logic [ROB_IDX_W-1:0] rob_head_idx,
  output logic [COMMIT_WIDTH-1:0] commit_info_valid,
  output logic [COMMIT_WIDTH-1:0][TAG_W-1:0] commit_old_tag,
  output cpu_pkg::flush_t flush,
  output logic [CDB_WIDTH-1:0] ckpt_release_valid,
  output logic [CDB_WIDTH-1:0][ROB_IDX_W-1:0] ckpt_release_rob_idx,
  output logic [CDB_WIDTH-1:0] branch_update_valid
);

  wire [COMMIT_WIDTH-1:0] commit_valid;
  wire [COMMIT_WIDTH-1:0][ROB_IDX_W-1:0] commit_rob_idx;
  for (genvar lane = 0; lane < COMMIT_WIDTH; lane++) begin : g_commit_fields
    cpu_pkg::commit_t packet;
    assign packet = commit[lane];
    assign commit_valid[lane] = packet.valid;
    assign commit_rob_idx[lane] = packet.rob_idx;
  end


  wire [CDB_WIDTH-1:0] cdb_valid;
  wire [CDB_WIDTH-1:0] cdb_is_branch;
  wire [CDB_WIDTH-1:0] cdb_mispredict;
  wire [CDB_WIDTH-1:0][ROB_IDX_W-1:0] cdb_rob_idx;
  wire [CDB_WIDTH-1:0][32-1:0] cdb_pc;
  wire [CDB_WIDTH-1:0][32-1:0] cdb_correct_pc;
  for (genvar lane = 0; lane < CDB_WIDTH; lane++) begin : g_cdb_fields
    cpu_pkg::cdb_t packet;
    assign packet = cdb[lane];
    assign cdb_valid[lane] = packet.valid;
    assign cdb_is_branch[lane] = packet.is_branch;
    assign cdb_mispredict[lane] = packet.mispredict;
    assign cdb_rob_idx[lane] = packet.rob_idx;
    assign cdb_pc[lane] = packet.pc;
    assign cdb_correct_pc[lane] = packet.correct_pc;
  end


  wire [DISPATCH_WIDTH-1:0][TAG_W-1:0] rob_alloc_pkt_rd_tag;
  wire [DISPATCH_WIDTH-1:0] rob_alloc_pkt_is_store;
  wire [DISPATCH_WIDTH-1:0][32-1:0] rob_alloc_pkt_pc;
  for (genvar lane = 0; lane < DISPATCH_WIDTH; lane++) begin : g_rob_alloc_pkt_fields
    cpu_pkg::dispatch_t packet;
    assign packet = rob_alloc_pkt[lane];
    assign rob_alloc_pkt_rd_tag[lane] = packet.rd_tag;
    assign rob_alloc_pkt_is_store[lane] = packet.is_store;
    assign rob_alloc_pkt_pc[lane] = packet.pc;
  end


  logic valid [ROB_DEPTH];
  logic completed [ROB_DEPTH];
  logic [TAG_W-1:0] rd_tag [ROB_DEPTH];
  logic [TAG_W-1:0] old_tag [ROB_DEPTH];
  logic is_store [ROB_DEPTH];
  // PC 用作 ROB 项的 generation 校验：squash 后较早的 FU 结果可能在
  // rob_idx 已被复用时才回到 CDB，不能让它完成/冲刷新项。
  logic [31:0] pc [ROB_DEPTH];
  logic [ROB_IDX_W-1:0] head, tail;
  assign rob_head_idx = head;
  logic [ROB_CNT_W-1:0] count;

  logic [WIDTH_CNT_W-1:0] alloc_count, commit_count;
  logic commit_stop;

  always_comb begin
    rob_alloc_ready_count = flush.valid ? 0 :
        ((ROB_DEPTH - count) >= DISPATCH_WIDTH ? DISPATCH_WIDTH : ROB_DEPTH - count);
    for (int i = 0; i < DISPATCH_WIDTH; i++)
      rob_alloc_idx[i] = tail + ROB_IDX_W'(i);
    alloc_count = '0;
    for (int i = 0; i < DISPATCH_WIDTH; i++)
      alloc_count = alloc_count + rob_alloc_valid[i];
  end

  logic [ROB_DEPTH-1:0] squash_mask;
  logic [PRF_SIZE-1:0] free_mask;
  logic flush_found;
  logic [ROB_IDX_W-1:0] flush_idx;
  logic [ROB_IDX_W-1:0] flush_age;

  always_comb begin
    flush_found = 1'b0;
    flush_idx = '0;
    flush_age = '1;
    for (int c = 0; c < CDB_WIDTH; c++) begin
      if (cdb_valid[c] && cdb_is_branch[c] && cdb_mispredict[c]
          && valid[cdb_rob_idx[c]] && !completed[cdb_rob_idx[c]]
          && cdb_pc[c] == pc[cdb_rob_idx[c]]) begin
        if (!flush_found || (cdb_rob_idx[c] - head) < flush_age) begin
          flush_found = 1'b1;
          flush_idx = cdb_rob_idx[c];
          flush_age = cdb_rob_idx[c] - head;
        end
      end
    end

    flush = '0;
    flush.valid = flush_found;
    flush.redirect_pc = '0;
    flush.rob_idx = flush_idx;
    flush.squash_mask = squash_mask;
    flush.free_mask = free_mask;
    for (int c = 0; c < CDB_WIDTH; c++)
      if (cdb_valid[c] && cdb_rob_idx[c] == flush_idx)
        flush.redirect_pc = cdb_correct_pc[c];
  end

  // Each mapped tag belongs to a single live ROB entry. Use parallel
  // reductions for the recovery bitmap instead of a series of indexed writes.
  for (genvar i = 0; i < ROB_DEPTH; i++) begin : g_squash
    wire [ROB_IDX_W-1:0] age = ROB_IDX_W'(i) - head;
    assign squash_mask[i] = flush_found && valid[i] && age > flush_age
                         && {1'b0, age} < count;
  end
  assign free_mask[0] = 1'b0;
  for (genvar t = 1; t < PRF_SIZE; t++) begin : g_release
    wire [ROB_DEPTH-1:0] released;
    for (genvar i = 0; i < ROB_DEPTH; i++) begin : g_entry
      assign released[i] = squash_mask[i] && rd_tag[i] == TAG_W'(t);
    end
    assign free_mask[t] = |released;
  end

  always_comb begin
    commit_count = '0;
    commit_stop = flush.valid;
    for (int i = 0; i < COMMIT_WIDTH; i++) begin
      commit[i] = '0;
      commit_info_valid[i] = 1'b0;
      commit_old_tag[i] = '0;
      if (!commit_stop && valid[head + ROB_IDX_W'(i)]
          && completed[head + ROB_IDX_W'(i)]) begin
        commit[i] = {1'b1, head + ROB_IDX_W'(i), is_store[head + ROB_IDX_W'(i)]};
        commit_info_valid[i] = 1'b1;
        commit_old_tag[i] = old_tag[head + ROB_IDX_W'(i)];
        commit_count = commit_count + 1'b1;
      end else begin
        commit_stop = 1'b1;
      end
    end
  end

  always_comb begin
    for (int c = 0; c < CDB_WIDTH; c++) begin
      ckpt_release_valid[c] = cdb_valid[c] && cdb_is_branch[c] && !cdb_mispredict[c]
                           && valid[cdb_rob_idx[c]] && !completed[cdb_rob_idx[c]]
                           && !squash_mask[cdb_rob_idx[c]]
                           && cdb_pc[c] == pc[cdb_rob_idx[c]];
      ckpt_release_rob_idx[c] = cdb_rob_idx[c];
      branch_update_valid[c] = cdb_valid[c] && cdb_is_branch[c]
                            && valid[cdb_rob_idx[c]] && !completed[cdb_rob_idx[c]]
                            && !squash_mask[cdb_rob_idx[c]]
                            && cdb_pc[c] == pc[cdb_rob_idx[c]];
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      head <= '0;
      tail <= '0;
      count <= '0;
      for (int i = 0; i < ROB_DEPTH; i++) begin
        valid[i] <= 1'b0;
        completed[i] <= 1'b0;
        rd_tag[i] <= '0;
        old_tag[i] <= '0;
        is_store[i] <= 1'b0;
        pc[i] <= '0;
      end
    end else begin
      for (int i = 0; i < DISPATCH_WIDTH; i++) begin
        if (rob_alloc_valid[i]) begin
          valid[rob_alloc_idx[i]] <= 1'b1;
          completed[rob_alloc_idx[i]] <= 1'b0;
          rd_tag[rob_alloc_idx[i]] <= rob_alloc_pkt_rd_tag[i];
          old_tag[rob_alloc_idx[i]] <= rob_alloc_old_tag[i];
          is_store[rob_alloc_idx[i]] <= rob_alloc_pkt_is_store[i];
          pc[rob_alloc_idx[i]] <= rob_alloc_pkt_pc[i];
        end
      end

      for (int c = 0; c < CDB_WIDTH; c++)
        if (cdb_valid[c] && valid[cdb_rob_idx[c]] && !completed[cdb_rob_idx[c]]
            && !squash_mask[cdb_rob_idx[c]] && cdb_pc[c] == pc[cdb_rob_idx[c]])
          completed[cdb_rob_idx[c]] <= 1'b1;

      for (int i = 0; i < COMMIT_WIDTH; i++)
        if (commit_valid[i])
          valid[commit_rob_idx[i]] <= 1'b0;

      if (flush.valid) begin
        for (int i = 0; i < ROB_DEPTH; i++)
          if (squash_mask[i])
            valid[i] <= 1'b0;
        count <= {1'b0, flush_age} + 1'b1;
        tail <= flush_idx + 1'b1;
      end else begin
        tail <= tail + ROB_IDX_W'(alloc_count);
        head <= head + ROB_IDX_W'(commit_count);
        count <= count + alloc_count - commit_count;
      end
    end
  end

endmodule
