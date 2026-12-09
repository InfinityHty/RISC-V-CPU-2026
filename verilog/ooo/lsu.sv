import cpu_pkg::*;

module lsu
(
  input  logic clk,
  input  logic rst,
  input  logic issue_valid,
  output logic issue_ready,
  input  cpu_pkg::issue_t issue_pkt,
  input  logic [CDB_WIDTH-1:0][CDB_BITS-1:0] cdb,
  input  logic [COMMIT_WIDTH-1:0][COMMIT_BITS-1:0] commit,
  input  cpu_pkg::flush_t flush,
  output cpu_pkg::cdb_t result_pkt,
  input  logic result_ready,
  output logic mem_req_valid,
  input  logic mem_req_ready,
  output logic [31:0] mem_req_addr,
  output logic [31:0] mem_req_wdata,
  output logic [3:0] mem_req_wstrb,
  output logic mem_req_write,
  input  logic mem_resp_valid,
  input  logic [31:0] mem_resp_data,
  output logic store_req_valid,
  input  logic store_req_ready,
  output logic [31:0] store_req_addr,
  output logic [31:0] store_req_wdata,
  output logic [3:0] store_req_wstrb
);

  cpu_pkg::issue_t queued_pkt, execute_pkt;
  logic execute_valid, execute_ready;
  wire execute_killed = flush.valid && flush.squash_mask[execute_pkt.d.rob_idx];
  assign issue_ready = !execute_valid || execute_ready || execute_killed;

  // Store data may arrive after its address instruction enters this stage.
  // Bypass the current broadcast into execution and retain it when blocked.
  always_comb begin
    execute_pkt = queued_pkt;
    for (int c = 0; c < CDB_WIDTH; c++)
      if (execute_valid && queued_pkt.d.is_store && !queued_pkt.d.rs2_ready
          && cdb_valid[c] && cdb_tag[c] == queued_pkt.d.rs2_tag) begin
        execute_pkt.d.rs2_ready = 1'b1;
        execute_pkt.rs2_val = cdb_value[c];
      end
  end
  always_ff @(posedge clk) begin
    if (rst) begin
      execute_valid <= 1'b0;
      queued_pkt <= '0;
    end else begin
      if (execute_valid) begin
        queued_pkt.d.rs2_ready <= execute_pkt.d.rs2_ready;
        queued_pkt.rs2_val <= execute_pkt.rs2_val;
      end
      if (execute_ready || execute_killed)
        execute_valid <= 1'b0;
      if (issue_valid && issue_ready) begin
        execute_valid <= !(flush.valid && flush.squash_mask[issue_pkt.d.rob_idx]);
        queued_pkt <= issue_pkt;
      end
    end
  end

  wire [COMMIT_WIDTH-1:0] commit_valid;
  wire [COMMIT_WIDTH-1:0] commit_is_store;
  wire [COMMIT_WIDTH-1:0][ROB_IDX_W-1:0] commit_rob_idx;
  for (genvar lane = 0; lane < COMMIT_WIDTH; lane++) begin : g_commit_fields
    cpu_pkg::commit_t packet;
    assign packet = commit[lane];
    assign commit_valid[lane] = packet.valid;
    assign commit_is_store[lane] = packet.is_store;
    assign commit_rob_idx[lane] = packet.rob_idx;
  end


  wire [CDB_WIDTH-1:0] cdb_valid;
  wire [CDB_WIDTH-1:0][TAG_W-1:0] cdb_tag;
  wire [CDB_WIDTH-1:0][31:0] cdb_value;
  for (genvar lane = 0; lane < CDB_WIDTH; lane++) begin : g_cdb_fields
    cpu_pkg::cdb_t packet;
    assign packet = cdb[lane];
    assign cdb_tag[lane] = packet.tag;
    assign cdb_value[lane] = packet.value;
    assign cdb_valid[lane] = packet.valid;
  end


  localparam int STORE_DEPTH = 16;
  localparam int LOAD_DEPTH = 8;
  localparam int STORE_PTR_W = $clog2(STORE_DEPTH);
  localparam int STORE_CNT_W = $clog2(STORE_DEPTH + 1);
  localparam int LOAD_PTR_W = $clog2(LOAD_DEPTH);
  localparam int LOAD_CNT_W = $clog2(LOAD_DEPTH + 1);

  logic [31:0] sq_addr [STORE_DEPTH];
  logic [STORE_DEPTH-1:0][31:0] sq_wdata;
  logic [3:0] sq_wstrb [STORE_DEPTH];
  logic [ROB_IDX_W-1:0] sq_rob [STORE_DEPTH];
  logic [TAG_W-1:0] sq_data_tag [STORE_DEPTH];
  logic [STORE_DEPTH-1:0] sq_data_ready;
  logic [STORE_DEPTH-1:0] sq_committed;
  logic [STORE_DEPTH-1:0] sq_killed;
  logic [STORE_DEPTH-1:0] sq_valid;
  logic [STORE_PTR_W-1:0] sq_head, sq_tail;
  logic [STORE_CNT_W-1:0] sq_count;

  cpu_pkg::opcode_e load_op [LOAD_DEPTH];
  logic [1:0] load_offset [LOAD_DEPTH];
  logic [TAG_W-1:0] load_tag [LOAD_DEPTH];
  logic [ROB_IDX_W-1:0] load_rob [LOAD_DEPTH];
  logic [31:0] load_pc [LOAD_DEPTH];
  logic [31:0] load_addr [LOAD_DEPTH];
  logic load_requested [LOAD_DEPTH];
  logic load_killed [LOAD_DEPTH];
  logic [LOAD_PTR_W-1:0] load_head, load_req_ptr, load_tail;
  logic [LOAD_CNT_W-1:0] load_count;

  wire [31:0] issue_ea = execute_pkt.rs1_val + execute_pkt.d.imm;
  logic [31:0] issue_store_data;
  logic [3:0] issue_store_strb;
  always_comb begin
    issue_store_data = execute_pkt.rs2_val;
    issue_store_strb = 4'b1111;
    case (execute_pkt.d.op)
      cpu_pkg::OP_SB: begin
        issue_store_data = execute_pkt.rs2_val << {issue_ea[1:0], 3'b000};
        issue_store_strb = 4'b0001 << issue_ea[1:0];
      end
      cpu_pkg::OP_SH: begin
        issue_store_data = execute_pkt.rs2_val << {issue_ea[1], 4'b0000};
        issue_store_strb = issue_ea[1] ? 4'b1100 : 4'b0011;
      end
      default: begin end
    endcase
  end

  wire issue_squashed = flush.valid && flush.squash_mask[execute_pkt.d.rob_idx];
  wire store_result_blocked = mem_resp_valid || (result_pkt.valid && !result_ready);
  logic [3:0] load_byte_mask, forwarded_mask;
  logic [31:0] forwarded_word, forwarded_value;
  logic same_word_store;
  logic [STORE_DEPTH-1:0] same_word;
  for (genvar i = 0; i < STORE_DEPTH; i++) begin : g_sq_match
    assign same_word[i] = sq_valid[i] && !sq_killed[i] &&
                          sq_addr[i][31:2] == issue_ea[31:2];
  end
  always_comb begin
    case (execute_pkt.d.op)
      cpu_pkg::OP_LB, cpu_pkg::OP_LBU:
        load_byte_mask = 4'b0001 << issue_ea[1:0];
      cpu_pkg::OP_LH, cpu_pkg::OP_LHU:
        load_byte_mask = 4'b0011 << issue_ea[1:0];
      default: load_byte_mask = 4'b1111;
    endcase
    forwarded_mask = '0;
    forwarded_word = '0;
    // Compare fixed queue entries in parallel. Elements below head are
    // younger than those at/above head, since the queue wraps at its end.
    same_word_store = |same_word;
    for (int b = 0; b < 4; b++) begin
      logic [STORE_DEPTH-1:0] matching, wrapped, candidates;
      for (int i = 0; i < STORE_DEPTH; i++)
        matching[i] = same_word[i] && sq_wstrb[i][b];
      wrapped = matching & ((STORE_DEPTH'(1) << sq_head) - 1'b1);
      candidates = (|wrapped) ? wrapped : matching;
      for (int i = 0; i < STORE_DEPTH; i++) begin
        logic youngest;
        youngest = candidates[i] && !(|(candidates >> (i + 1)));
        forwarded_mask[b] |= youngest && sq_data_ready[i];
        forwarded_word[b*8 +: 8] |= sq_wdata[i][b*8 +: 8] & {8{youngest}};
      end
    end
    forwarded_value = forwarded_word >> {issue_ea[1:0], 3'b000};
    case (execute_pkt.d.op)
      cpu_pkg::OP_LB: forwarded_value = {{24{forwarded_value[7]}}, forwarded_value[7:0]};
      cpu_pkg::OP_LBU: forwarded_value = {24'd0, forwarded_value[7:0]};
      cpu_pkg::OP_LH: forwarded_value = {{16{forwarded_value[15]}}, forwarded_value[15:0]};
      cpu_pkg::OP_LHU: forwarded_value = {16'd0, forwarded_value[15:0]};
      default: begin end
    endcase
  end
  wire can_forward = same_word_store && ((forwarded_mask & load_byte_mask) == load_byte_mask);
  wire load_dependency_ok = !same_word_store || can_forward;
  assign execute_ready = !flush.valid && (execute_pkt.d.is_store
                     ? (sq_count < STORE_DEPTH && !store_result_blocked)
                     : (load_dependency_ok && (!result_pkt.valid || result_ready)
                        && (can_forward ? !mem_resp_valid : load_count < LOAD_DEPTH)));
  wire issue_fire = execute_valid && execute_ready && !issue_squashed;
  wire store_fire = issue_fire && execute_pkt.d.is_store;
  wire forward_fire = issue_fire && !execute_pkt.d.is_store && can_forward;
  wire load_fire = issue_fire && !execute_pkt.d.is_store && !can_forward;

  assign store_req_valid = sq_count != 0 && sq_committed[sq_head] && sq_data_ready[sq_head] && !sq_killed[sq_head];
  assign store_req_addr = sq_addr[sq_head];
  assign store_req_wdata = sq_wdata[sq_head];
  assign store_req_wstrb = sq_wstrb[sq_head];
  wire sq_drop = sq_count != 0 && sq_killed[sq_head];
  wire sq_drain = store_req_valid && store_req_ready;
  wire sq_pop = sq_drop || sq_drain;

  // load_req_ptr == load_tail 在队列满（count==LOAD_DEPTH）时也可能成立；
  // 此时仍有尚未发出的请求，必须用 count 区分“满”和“空”。
  wire load_req_pending = (load_req_ptr != load_tail)
                       || (load_count == LOAD_CNT_W'(LOAD_DEPTH));
  assign mem_req_valid = load_count != 0 && load_req_pending
                      && !load_requested[load_req_ptr]
                      && (!result_pkt.valid || result_ready);
  assign mem_req_addr = {load_addr[load_req_ptr][31:2], 2'b00};
  assign mem_req_wdata = 32'd0;
  assign mem_req_wstrb = 4'b0000;
  assign mem_req_write = 1'b0;
  wire load_req_fire = mem_req_valid && mem_req_ready;
  wire load_resp_fire = mem_resp_valid && load_count != 0;

  logic [31:0] shifted_load_data, extended_load_data;
  always_comb begin
    shifted_load_data = mem_resp_data >> {load_offset[load_head], 3'b000};
    extended_load_data = shifted_load_data;
    case (load_op[load_head])
      cpu_pkg::OP_LB: extended_load_data = {{24{shifted_load_data[7]}}, shifted_load_data[7:0]};
      cpu_pkg::OP_LBU: extended_load_data = {24'd0, shifted_load_data[7:0]};
      cpu_pkg::OP_LH: extended_load_data = {{16{shifted_load_data[15]}}, shifted_load_data[15:0]};
      cpu_pkg::OP_LHU: extended_load_data = {16'd0, shifted_load_data[15:0]};
      default: begin end
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      sq_valid <= '0;
      sq_head <= '0;
      sq_tail <= '0;
      sq_count <= '0;
      load_head <= '0;
      load_req_ptr <= '0;
      load_tail <= '0;
      load_count <= '0;
      result_pkt <= '0;
    end else begin
      if (result_pkt.valid && result_ready)
        result_pkt.valid <= 1'b0;
      if (flush.valid && result_pkt.valid && flush.squash_mask[result_pkt.rob_idx])
        result_pkt.valid <= 1'b0;

      // Store addresses issue in order. A late source value is captured on
      // the CDB before the store may drain or forward its bytes to a load.
      for (int i = 0; i < STORE_DEPTH; i++) begin
        for (int c = 0; c < CDB_WIDTH; c++) begin
          if (!sq_data_ready[i] && cdb_valid[c] && cdb_tag[c] == sq_data_tag[i]) begin
            sq_data_ready[i] <= 1'b1;
            case (sq_wstrb[i])
              4'b0001, 4'b0010, 4'b0100, 4'b1000: sq_wdata[i] <= {4{cdb_value[c][7:0]}};
              4'b0011, 4'b1100: sq_wdata[i] <= {2{cdb_value[c][15:0]}};
              default: sq_wdata[i] <= cdb_value[c];
            endcase
          end
        end
      end

      if (store_fire) begin
        sq_valid[sq_tail] <= 1'b1;
        sq_data_ready[sq_tail] <= execute_pkt.d.rs2_ready;
        sq_data_tag[sq_tail] <= execute_pkt.d.rs2_tag;
        sq_addr[sq_tail] <= {issue_ea[31:2], 2'b00};
        sq_wdata[sq_tail] <= issue_store_data;
        sq_wstrb[sq_tail] <= issue_store_strb;
        sq_rob[sq_tail] <= execute_pkt.d.rob_idx;
        sq_committed[sq_tail] <= 1'b0;
        sq_killed[sq_tail] <= 1'b0;
        sq_tail <= sq_tail + 1'b1;
        result_pkt <= '0;
        result_pkt.valid <= 1'b1;
        result_pkt.tag <= X0_TAG;
        result_pkt.rob_idx <= execute_pkt.d.rob_idx;
        result_pkt.pc <= execute_pkt.d.pc;
        result_pkt.correct_pc <= execute_pkt.d.pc + 32'd4;
      end
      if (sq_pop) begin
        sq_valid[sq_head] <= 1'b0;
        sq_head <= sq_head + 1'b1;
      end
      sq_count <= sq_count + (store_fire ? 1 : 0) - (sq_pop ? 1 : 0);

      for (int c = 0; c < COMMIT_WIDTH; c++) begin
        if (commit_valid[c] && commit_is_store[c]) begin
          for (int i = 0; i < STORE_DEPTH; i++)
            if (sq_valid[i] && sq_rob[i] == commit_rob_idx[c])
              sq_committed[i] <= 1'b1;
        end
      end

      if (load_fire) begin
        load_op[load_tail] <= execute_pkt.d.op;
        load_offset[load_tail] <= issue_ea[1:0];
        load_tag[load_tail] <= execute_pkt.d.rd_tag;
        load_rob[load_tail] <= execute_pkt.d.rob_idx;
        load_pc[load_tail] <= execute_pkt.d.pc;
        load_addr[load_tail] <= issue_ea;
        load_requested[load_tail] <= 1'b0;
        load_killed[load_tail] <= 1'b0;
        load_tail <= load_tail + 1'b1;
      end
      if (load_req_fire) begin
        load_requested[load_req_ptr] <= 1'b1;
        load_req_ptr <= load_req_ptr + 1'b1;
      end
      if (load_resp_fire)
        load_head <= load_head + 1'b1;
      load_count <= load_count + (load_fire ? 1 : 0) - (load_resp_fire ? 1 : 0);

      if (mem_resp_valid) begin
        if (!load_killed[load_head]
            && !(flush.valid && flush.squash_mask[load_rob[load_head]])) begin
          result_pkt <= '0;
          result_pkt.valid <= 1'b1;
          result_pkt.tag <= load_tag[load_head];
          result_pkt.value <= extended_load_data;
          result_pkt.rob_idx <= load_rob[load_head];
          result_pkt.pc <= load_pc[load_head];
          result_pkt.correct_pc <= load_pc[load_head] + 32'd4;
        end
      end

      if (forward_fire) begin
        result_pkt <= '0;
        result_pkt.valid <= 1'b1;
        result_pkt.tag <= execute_pkt.d.rd_tag;
        result_pkt.value <= forwarded_value;
        result_pkt.rob_idx <= execute_pkt.d.rob_idx;
        result_pkt.pc <= execute_pkt.d.pc;
        result_pkt.correct_pc <= execute_pkt.d.pc + 32'd4;
      end

      if (flush.valid) begin
        // 已提交 store 不可被后续 flush 清除；否则 rob_idx 复用后可能
        // 把一条已经提交、尚未落盘的 store 误杀。
        for (int i = 0; i < STORE_DEPTH; i++)
          if (sq_valid[i] && !sq_committed[i] && flush.squash_mask[sq_rob[i]])
            sq_killed[i] <= 1'b1;
        for (int i = 0; i < LOAD_DEPTH; i++)
          if (i < load_count && flush.squash_mask[load_rob[LOAD_PTR_W'(load_head + i)]])
            load_killed[LOAD_PTR_W'(load_head + i)] <= 1'b1;
      end
    end
  end


endmodule
