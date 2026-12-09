import cpu_pkg::*;

module rs
(
  input  logic clk,
  input  logic rst,
  input  logic [ROB_IDX_W-1:0] rob_head_idx,

  input  logic [DISPATCH_WIDTH-1:0] disp_valid,
  output logic [WIDTH_CNT_W-1:0] disp_ready_count,
  input  logic [DISPATCH_WIDTH-1:0][DISPATCH_BITS-1:0] disp_pkt,

  input  logic [CDB_WIDTH-1:0][CDB_BITS-1:0] cdb,
  input  cpu_pkg::flush_t flush,

  output logic [PRF_READ_PORTS-1:0][TAG_W-1:0] prf_raddr,
  input  logic [PRF_READ_PORTS-1:0][31:0] prf_rdata,

  output logic [ALU_COUNT-1:0] alu_issue_valid,
  input  logic [ALU_COUNT-1:0] alu_issue_ready,
  output logic [ALU_COUNT-1:0][ISSUE_BITS-1:0] alu_issue_pkt,
  output logic mul_issue_valid,
  input  logic mul_issue_ready,
  output cpu_pkg::issue_t mul_issue_pkt,
  output logic lsu_issue_valid,
  input  logic lsu_issue_ready,
  output cpu_pkg::issue_t lsu_issue_pkt
);

  wire [CDB_WIDTH-1:0] cdb_valid;
  wire [CDB_WIDTH-1:0][TAG_W-1:0] cdb_tag;
  for (genvar lane = 0; lane < CDB_WIDTH; lane++) begin : g_cdb_fields
    cpu_pkg::cdb_t packet;
    assign packet = cdb[lane];
    assign cdb_valid[lane] = packet.valid;
    assign cdb_tag[lane] = packet.tag;
  end


  wire [DISPATCH_WIDTH-1:0][TAG_W-1:0] disp_pkt_rs1_tag;
  wire [DISPATCH_WIDTH-1:0][TAG_W-1:0] disp_pkt_rs2_tag;
  wire [DISPATCH_WIDTH-1:0][ROB_IDX_W-1:0] disp_pkt_rob_idx;
  cpu_pkg::opcode_e disp_pkt_op [DISPATCH_WIDTH];
  wire [DISPATCH_WIDTH-1:0] disp_pkt_rs1_ready;
  wire [DISPATCH_WIDTH-1:0] disp_pkt_rs2_ready;
  for (genvar lane = 0; lane < DISPATCH_WIDTH; lane++) begin : g_disp_pkt_fields
    cpu_pkg::dispatch_t packet;
    assign packet = disp_pkt[lane];
    assign disp_pkt_rs1_tag[lane] = packet.rs1_tag;
    assign disp_pkt_rs2_tag[lane] = packet.rs2_tag;
    assign disp_pkt_rob_idx[lane] = packet.rob_idx;
    assign disp_pkt_op[lane] = packet.op;
    assign disp_pkt_rs1_ready[lane] = packet.rs1_ready;
    assign disp_pkt_rs2_ready[lane] = packet.rs2_ready;
  end


  localparam int RS_IDX_W = $clog2(RS_DEPTH);

  logic [$bits(disp_pkt)/DISPATCH_WIDTH-1:0] entries [RS_DEPTH];
  logic [TAG_W-1:0] rs1_tags [RS_DEPTH]; // 每个RS条目中rs1 rs2对应的PRF tag
  logic [TAG_W-1:0] rs2_tags [RS_DEPTH];
  logic [ROB_IDX_W-1:0] rob_indices [RS_DEPTH]; // 每个条目对应的ROB编号
  cpu_pkg::opcode_e ops [RS_DEPTH]; // 每个条目对应的op
  logic [RS_DEPTH-1:0] valid, src1_ready, src2_ready;

  function automatic logic is_mem(input cpu_pkg::opcode_e op); // 是不是内存操作相关
    is_mem = op >= cpu_pkg::OP_LB && op <= cpu_pkg::OP_SW;
  endfunction
  function automatic logic is_muldiv(input cpu_pkg::opcode_e op); // 是不是乘除法
    is_muldiv = op >= cpu_pkg::OP_MUL && op <= cpu_pkg::OP_REMU;
  endfunction
  function automatic logic cdb_has_tag(input logic [TAG_W-1:0] tag); // 广播有没有要旁路写回的
    begin
      cdb_has_tag = 1'b0;
      for (int c = 0; c < CDB_WIDTH; c++)
        if (cdb_valid[c] && cdb_tag[c] == tag)
          cdb_has_tag = 1'b1;
    end
  endfunction

  // One-hot selects keep the priority logic separate from packet muxes.
  function automatic logic [RS_DEPTH-1:0] first_slot(input logic [RS_DEPTH-1:0] mask);
    first_slot[0] = mask[0];
    for (int i = 1; i < RS_DEPTH; i++)
      first_slot[i] = mask[i] && !(|(mask & ((RS_DEPTH'(1) << i) - 1'b1)));
  endfunction

  logic [DISPATCH_WIDTH-1:0][RS_DEPTH-1:0] alloc_slot;
  always_comb begin
    logic [RS_DEPTH-1:0] free_slots;
    free_slots = ~valid;
    disp_ready_count = '0;
    for (int lane = 0; lane < DISPATCH_WIDTH; lane++) begin
      alloc_slot[lane] = first_slot(free_slots);
      free_slots = free_slots & ~alloc_slot[lane];
      disp_ready_count = disp_ready_count + WIDTH_CNT_W'(|alloc_slot[lane]);
    end
    if (flush.valid) disp_ready_count = '0;
  end

  logic [RS_DEPTH-1:0] ready_vec;
  always_comb begin
    for (int i = 0; i < RS_DEPTH; i++)
      ready_vec[i] = valid[i]
                  && (src1_ready[i] || cdb_has_tag(rs1_tags[i]))
                  && (src2_ready[i] || cdb_has_tag(rs2_tags[i])
                      || (ops[i] >= cpu_pkg::OP_SB && ops[i] <= cpu_pkg::OP_SW));
  end

  logic [RS_DEPTH-1:0] mul_candidate, lsu_candidate;
  logic [RS_DEPTH-1:0][ALU_COUNT-1:0] alu_selected;
  logic [RS_IDX_W-1:0] alu_rr;
  wire alu_any_fire = |(alu_issue_valid & alu_issue_ready);

  // A balanced tree finds the oldest eligible MUL/DIV and memory entries.
  // Select memory before checking its operands to preserve the ordering of
  // load/store addresses, including stores whose data has yet to arrive.
  localparam int AGE_LEAVES = 1 << RS_IDX_W;
  logic [ROB_IDX_W+1:0] mul_age [1:2*AGE_LEAVES-1];
  logic [ROB_IDX_W:0] mem_age [1:2*AGE_LEAVES-1];
  logic [RS_DEPTH-1:0] alu_available, alu_mul_available, rr_mask;
  logic [ALU_COUNT-1:0][RS_DEPTH-1:0] alu_slot;
  for (genvar i = 0; i < AGE_LEAVES; i++) begin : g_age_leaf
    if (i < RS_DEPTH) begin : g_entry
      wire [ROB_IDX_W-1:0] age = rob_indices[i] - rob_head_idx;
      // Prefer a quotient over a remainder so a dependent multiply can
      // start while REM reads the cached result of the same division.
      wire quotient = ops[i] == cpu_pkg::OP_DIV || ops[i] == cpu_pkg::OP_DIVU;
      assign mul_age[AGE_LEAVES+i] = ready_vec[i] && is_muldiv(ops[i]) && !alu_slot[0][i]
                                   ? {1'b0, !quotient, age} : '1;
      assign mem_age[AGE_LEAVES+i] = valid[i] && is_mem(ops[i])
                                   ? {1'b0, age} : '1;
      assign alu_available[i] = ready_vec[i] && !is_mem(ops[i]) && !is_muldiv(ops[i]);
      assign alu_mul_available[i] = ready_vec[i] && ops[i] == cpu_pkg::OP_MUL;
      assign rr_mask[i] = i >= int'(alu_rr);
      assign mul_candidate[i] = !mul_age[1][ROB_IDX_W+1] && mul_age[AGE_LEAVES+i] == mul_age[1];
      assign lsu_candidate[i] = !mem_age[1][ROB_IDX_W] && mem_age[AGE_LEAVES+i] == mem_age[1]
                             && ready_vec[i];
    end else begin : g_unused
      assign mul_age[AGE_LEAVES+i] = '1;
      assign mem_age[AGE_LEAVES+i] = '1;
    end
  end
  for (genvar i = 1; i < AGE_LEAVES; i++) begin : g_age_node
    assign mul_age[i] = mul_age[2*i] < mul_age[2*i+1] ? mul_age[2*i] : mul_age[2*i+1];
    assign mem_age[i] = mem_age[2*i] < mem_age[2*i+1] ? mem_age[2*i] : mem_age[2*i+1];
  end

  // Thermometer counts encode whether a prefix contains at least 1, 2, ...
  // ALU_COUNT normal instructions. Counts saturate because later ranks cannot
  // issue this cycle. A parallel prefix avoids chaining four priority pickers.
  function automatic logic [ALU_COUNT-1:0] merge_count(
    input logic [ALU_COUNT-1:0] a, b
  );
    for (int k = 0; k < ALU_COUNT; k++) begin
      merge_count[k] = a[k] || b[k];
      for (int left = 1; left <= k; left++)
        merge_count[k] |= a[left-1] && b[k-left];
    end
  endfunction

  wire [ALU_COUNT-1:0] normal_prefix [RS_IDX_W+1][RS_DEPTH];
  wire [ALU_COUNT-1:0] after_prefix [RS_IDX_W+1][RS_DEPTH];
  for (genvar i = 0; i < RS_DEPTH; i++) begin : g_rank_leaf
    assign normal_prefix[0][i] = {{(ALU_COUNT-1){1'b0}}, alu_available[i]};
    assign after_prefix[0][i] = {{(ALU_COUNT-1){1'b0}}, alu_available[i] && rr_mask[i]};
  end
  for (genvar level = 0; level < RS_IDX_W; level++) begin : g_rank_level
    for (genvar i = 0; i < RS_DEPTH; i++) begin : g_entry
      if (i >= (1 << level)) begin : g_merge
        assign normal_prefix[level+1][i] = merge_count(normal_prefix[level][i],
                                                       normal_prefix[level][i-(1 << level)]);
        assign after_prefix[level+1][i] = merge_count(after_prefix[level][i],
                                                      after_prefix[level][i-(1 << level)]);
      end else begin : g_copy
        assign normal_prefix[level+1][i] = normal_prefix[level][i];
        assign after_prefix[level+1][i] = after_prefix[level][i];
      end
    end
  end

  always_comb begin
    logic [RS_DEPTH-1:0] candidates, after_rr;
    candidates = alu_available | alu_mul_available;
    after_rr = candidates & rr_mask;
    alu_slot[0] = first_slot((|after_rr) ? after_rr : candidates);
  end
  wire lane_zero_normal = |(alu_slot[0] & alu_available);
  for (genvar i = 0; i < RS_DEPTH; i++) begin : g_alu_rank
    wire [ALU_COUNT-1:0] normal_before, after_before, preceding;
    if (i == 0) begin : g_first
      assign normal_before = '0;
      assign after_before = '0;
    end else begin : g_previous
      assign normal_before = normal_prefix[RS_IDX_W][i-1];
      assign after_before = after_prefix[RS_IDX_W][i-1];
    end
    assign preceding = rr_mask[i] ? after_before
                       : merge_count(after_prefix[RS_IDX_W][RS_DEPTH-1], normal_before);
    for (genvar lane = 1; lane < ALU_COUNT; lane++) begin : g_lane
      wire with_lane_zero = preceding[lane-1] && !preceding[lane];
      wire without_lane_zero;
      if (lane == 1) begin : g_next
        assign without_lane_zero = !preceding[0];
      end else begin : g_later
        assign without_lane_zero = preceding[lane-2] && !preceding[lane-1];
      end
      assign alu_slot[lane][i] = alu_available[i]
                                && (lane_zero_normal ? with_lane_zero : without_lane_zero);
    end
    for (genvar lane = 0; lane < ALU_COUNT; lane++) begin : g_selected
      assign alu_selected[i][lane] = alu_slot[lane][i];
    end
  end

  logic [ALU_COUNT-1:0][DISPATCH_BITS-1:0] alu_dispatch;
  cpu_pkg::dispatch_t lsu_dispatch;
  logic [DISPATCH_BITS-1:0] mul_dispatch, lsu_dispatch_bits;
  logic lsu_data_ready;
  always_comb begin
    prf_raddr = '0;
    alu_issue_valid = '0;
    alu_dispatch = '0;
    mul_issue_valid = 1'b0;
    lsu_issue_valid = 1'b0;
    mul_dispatch = '0;
    lsu_dispatch_bits = '0;
    lsu_data_ready = 1'b0;

    for (int i = 0; i < RS_DEPTH; i++) begin
      logic allowed;
      allowed = !(flush.valid && flush.squash_mask[rob_indices[i]]);
      for (int lane = 0; lane < ALU_COUNT; lane++) begin
        alu_issue_valid[lane] |= alu_slot[lane][i] && allowed;
        alu_dispatch[lane] |= entries[i] & {DISPATCH_BITS{alu_slot[lane][i]}};
        prf_raddr[lane*2] |= rs1_tags[i] & {TAG_W{alu_slot[lane][i]}};
        prf_raddr[lane*2+1] |= rs2_tags[i] & {TAG_W{alu_slot[lane][i]}};
      end

      mul_issue_valid |= mul_candidate[i] && allowed;
      mul_dispatch |= entries[i] & {DISPATCH_BITS{mul_candidate[i]}};
      prf_raddr[ALU_COUNT*2] |= rs1_tags[i] & {TAG_W{mul_candidate[i]}};
      prf_raddr[ALU_COUNT*2+1] |= rs2_tags[i] & {TAG_W{mul_candidate[i]}};

      lsu_issue_valid |= lsu_candidate[i] && allowed;
      lsu_dispatch_bits |= entries[i] & {DISPATCH_BITS{lsu_candidate[i]}};
      prf_raddr[ALU_COUNT*2+2] |= rs1_tags[i] & {TAG_W{lsu_candidate[i]}};
      prf_raddr[ALU_COUNT*2+3] |= rs2_tags[i] & {TAG_W{lsu_candidate[i]}};
      lsu_data_ready |= lsu_candidate[i] && (src2_ready[i] || cdb_has_tag(rs2_tags[i]));
    end
  end

  always_comb begin
    for (int lane = 0; lane < ALU_COUNT; lane++)
      alu_issue_pkt[lane] = {alu_dispatch[lane], prf_rdata[lane*2], prf_rdata[lane*2+1]};
    mul_issue_pkt = {mul_dispatch, prf_rdata[ALU_COUNT*2], prf_rdata[ALU_COUNT*2+1]};
    lsu_dispatch = lsu_dispatch_bits;
    lsu_dispatch.rs2_ready = lsu_data_ready;
    lsu_issue_pkt = {lsu_dispatch, prf_rdata[ALU_COUNT*2+2], prf_rdata[ALU_COUNT*2+3]};
  end

  logic [RS_DEPTH-1:0] remove_vec;
  always_comb begin
    remove_vec = '0;
    for (int i = 0; i < RS_DEPTH; i++) begin
      if (valid[i] && flush.valid && flush.squash_mask[rob_indices[i]])
        remove_vec[i] = 1'b1;
      for (int lane = 0; lane < ALU_COUNT; lane++)
        if (alu_selected[i][lane] && alu_issue_valid[lane] && alu_issue_ready[lane])
          remove_vec[i] = 1'b1;
      if (mul_candidate[i] && mul_issue_valid && mul_issue_ready)
        remove_vec[i] = 1'b1;
      if (lsu_candidate[i] && lsu_issue_valid && lsu_issue_ready)
        remove_vec[i] = 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst)
      alu_rr <= '0;
    else if (alu_any_fire)
      alu_rr <= alu_rr + 1'b1;
  end

  for (genvar i = 0; i < RS_DEPTH; i++) begin : g_entry_state
    always_ff @(posedge clk) begin
      if (rst) begin
        valid[i] <= 1'b0;
        src1_ready[i] <= 1'b0;
        src2_ready[i] <= 1'b0;
      end else begin
        if (remove_vec[i]) begin
          valid[i] <= 1'b0;
        end else if (valid[i]) begin
          for (int c = 0; c < CDB_WIDTH; c++) begin
            if (cdb_valid[c]) begin
              if (!src1_ready[i] && cdb_tag[c] == rs1_tags[i])
                src1_ready[i] <= 1'b1;
              if (!src2_ready[i] && cdb_tag[c] == rs2_tags[i])
                src2_ready[i] <= 1'b1;
            end
          end
        end
        // The allocation mask already selects a unique lane for this entry.
        for (int lane = 0; lane < DISPATCH_WIDTH; lane++) begin
          if (disp_valid[lane] && alloc_slot[lane][i]) begin
            valid[i] <= 1'b1;
            entries[i] <= disp_pkt[lane];
            rs1_tags[i] <= disp_pkt_rs1_tag[lane];
            rs2_tags[i] <= disp_pkt_rs2_tag[lane];
            rob_indices[i] <= disp_pkt_rob_idx[lane];
            ops[i] <= disp_pkt_op[lane];
            src1_ready[i] <= disp_pkt_rs1_ready[lane]
                          || cdb_has_tag(disp_pkt_rs1_tag[lane]);
            src2_ready[i] <= disp_pkt_rs2_ready[lane]
                          || cdb_has_tag(disp_pkt_rs2_tag[lane]);
          end
        end
      end
    end
  end

endmodule
