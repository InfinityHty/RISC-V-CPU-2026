`timescale 1ns/1ps
module tb_lsu;
  import cpu_pkg::*;
  logic clk = 0, rst = 1;
  always #5 clk = ~clk;

  logic issue_valid, issue_ready;
  issue_t issue_pkt;
  cdb_t [CDB_WIDTH-1:0] cdb;
  commit_t [COMMIT_WIDTH-1:0] commit;
  flush_t flush;
  cdb_t result_pkt;
  logic result_ready;
  logic mem_req_valid, mem_req_ready;
  logic [31:0] mem_req_addr, mem_req_wdata;
  logic [3:0] mem_req_wstrb;
  logic mem_req_write, mem_resp_valid;
  logic [31:0] mem_resp_data;

  logic store_req_valid, store_req_ready;
  logic [31:0] store_req_addr, store_req_wdata;
  logic [3:0] store_req_wstrb;

  lsu dut (.*);
  initial begin
    #20000;
    $fatal(1, "LSU test timed out");
  end

  task automatic send_issue(input opcode_e op, input logic [31:0] base,
                            input logic [31:0] imm, input logic [31:0] data,
                            input logic [ROB_IDX_W-1:0] rob,
                            input logic data_ready = 1,
                            input logic [TAG_W-1:0] data_tag = 0);
    begin
      @(negedge clk);
      issue_pkt = '0;
      issue_pkt.d.op = op;
      issue_pkt.d.pc = 32'h200;
      issue_pkt.d.imm = imm;
      issue_pkt.d.rd_tag = 18;
      issue_pkt.d.rob_idx = rob;
      issue_pkt.d.is_store = (op >= OP_SB && op <= OP_SW);
      issue_pkt.rs1_val = base;
      issue_pkt.rs2_val = data;
      issue_pkt.d.rs1_ready = 1;
      issue_pkt.d.rs2_ready = data_ready;
      issue_pkt.d.rs2_tag = data_tag;
      issue_valid = 1;
      #1;
      while (!issue_ready) @(negedge clk);
      @(posedge clk); @(negedge clk);
      issue_valid = 0;
    end
  endtask

  task automatic consume_result(input logic [31:0] expected);
    cdb_t held;
    begin
      if (!result_pkt.valid || result_pkt.value !== expected)
        $fatal(1, "bad LSU result valid=%b got=%h expected=%h",
               result_pkt.valid, result_pkt.value, expected);
      held = result_pkt;
      repeat (2) begin
        @(posedge clk); @(negedge clk);
        if (result_pkt !== held) $fatal(1, "LSU result changed under backpressure");
      end
      result_ready = 1;
      @(posedge clk); @(negedge clk);
      result_ready = 0;
    end
  endtask

  task automatic check_load(input opcode_e op, input logic [31:0] addr,
                            input logic [31:0] mem_word,
                            input logic [31:0] expected);
    int timeout;
    begin
      send_issue(op, addr, 0, 0, 7);
      timeout = 0;
      while (!mem_req_valid && timeout < 10) begin
        @(negedge clk); timeout++;
      end
      if (!mem_req_valid || mem_req_write || mem_req_addr !== {addr[31:2], 2'b00})
        $fatal(1, "bad load request");
      @(posedge clk); @(negedge clk);
      repeat (2) @(negedge clk);
      mem_resp_data = mem_word;
      mem_resp_valid = 1;
      @(posedge clk); @(negedge clk);
      mem_resp_valid = 0;
      consume_result(expected);
    end
  endtask

  task automatic check_store(input opcode_e op, input logic [31:0] addr,
                             input logic [31:0] data,
                             input logic [31:0] expected_data,
                             input logic [3:0] expected_strb);
    int timeout;
    begin
      store_req_ready = 0;
      send_issue(op, addr, 0, data, 8);
      consume_result(0);
      repeat (2) begin
        @(posedge clk); @(negedge clk);
        if (store_req_valid) $fatal(1, "store wrote before commit");
      end
      commit[COMMIT_WIDTH-1] = {1'b1, ROB_IDX_W'(8), 1'b1};
      @(posedge clk); @(negedge clk);
      commit = '0;
      flush.valid = 1;
      flush.squash_mask[8] = 1;
      @(posedge clk); @(negedge clk);
      flush = '0;
      timeout = 0;
      while (!store_req_valid && timeout < 10) begin
        @(negedge clk); timeout++;
      end
      if (!store_req_valid ||
          store_req_addr !== {addr[31:2], 2'b00} ||
          store_req_wdata !== expected_data || store_req_wstrb !== expected_strb)
        $fatal(1, "bad store request addr=%h data=%h/%h strb=%b/%b",
               store_req_addr, store_req_wdata, expected_data,
               store_req_wstrb, expected_strb);
      store_req_ready = 1;
      @(negedge clk);
      store_req_ready = 0;
      if (store_req_valid) $fatal(1, "store sent twice");
      if (result_pkt.valid) $fatal(1, "store produced a second CDB result");
    end
  endtask

  task automatic broadcast(input logic [TAG_W-1:0] tag, input logic [31:0] value);
    cdb_t producer;
    producer = '0;
    producer.valid = 1;
    producer.tag = tag;
    producer.value = value;
    cdb[CDB_WIDTH-1] = producer;
    @(negedge clk);
    cdb = '0;
  endtask

  task automatic check_late_store(input opcode_e store_op, input logic [31:0] addr,
                                  input logic [31:0] value, expected_word,
                                  input logic [3:0] expected_strb);
    // The older word store covers all bytes. The younger subword store must
    // shadow its byte lanes as soon as its address is known.
    send_issue(OP_SW, 32'h400, 0, 32'h1234_5678, 11);
    consume_result(0);
    send_issue(store_op, addr, 0, 32'hdead_beef, 12, 0, TAG_W'(17));
    consume_result(0);

    check_load(OP_LW, 32'h404, 32'hfeed_abcd, 32'hfeed_abcd);
    issue_pkt = '0;
    issue_pkt.d.op = OP_LW;
    issue_pkt.d.rob_idx = 13;
    issue_pkt.rs1_val = 32'h400;
    issue_valid = 1;
    #1;
    if (issue_ready) $fatal(1, "load forwarded stale bytes before CDB");
    broadcast(TAG_W'(19), 32'h0);
    #1;
    if (issue_ready || mem_req_valid) $fatal(1, "different tag woke store");
    broadcast(TAG_W'(17), value);
    #1;
    if (!issue_ready || mem_req_valid) $fatal(1, "load did not forward");
    @(negedge clk);
    issue_valid = 0;
    consume_result(expected_word);
    if (store_req_valid) $fatal(1, "late store drained before commit");

    commit[0] = {1'b1, ROB_IDX_W'(11), 1'b1};
    commit[1] = {1'b1, ROB_IDX_W'(12), 1'b1};
    @(negedge clk);
    commit = '0;
    if (!store_req_valid || store_req_addr !== 32'h400 || store_req_wstrb !== 4'hf ||
        store_req_wdata !== 32'h1234_5678) $fatal(1, "store order changed");
    store_req_ready = 1;
    @(negedge clk);
    if (!store_req_valid || store_req_addr !== 32'h400 ||
        store_req_wstrb !== expected_strb) $fatal(1, "bad late store strobe");
    for (int b = 0; b < 4; b++) begin
      if (expected_strb[b] && store_req_wdata[b*8 +: 8] !== expected_word[b*8 +: 8])
        $fatal(1, "late store wrote wrong byte %0d", b);
    end
    @(negedge clk);
    store_req_ready = 0;
    if (store_req_valid) $fatal(1, "late store wrote twice");
  endtask

  initial begin
    issue_valid = 0; issue_pkt = '0; cdb = '0; commit = '0; flush = '0;
    store_req_ready = 0; result_ready = 0; mem_req_ready = 1; mem_resp_valid = 0; mem_resp_data = 0;
    repeat (3) @(posedge clk);
    @(negedge clk); rst = 0;

    check_load(OP_LB,  32'h0000_0101, 32'h0000_8000, 32'hffff_ff80);
    check_load(OP_LBU, 32'h0000_0101, 32'h0000_8000, 32'h0000_0080);
    check_load(OP_LH,  32'h0000_0102, 32'h8001_0001, 32'hffff_8001);
    check_load(OP_LHU, 32'h0000_0102, 32'h8001_0001, 32'h0000_8001);
    check_load(OP_LW,  32'h0000_0100, 32'h89ab_cdef, 32'h89ab_cdef);

    check_store(OP_SB, 32'h0000_0101, 32'h0000_00aa, 32'h0000_aa00, 4'b0010);
    check_store(OP_SH, 32'h0000_0102, 32'h0000_beef, 32'hbeef_0000, 4'b1100);
    check_store(OP_SW, 32'h0000_0100, 32'h1234_5678, 32'h1234_5678, 4'hf);

    check_late_store(OP_SB, 32'h401, 32'h81,   32'h1234_8178, 4'b0010);
    check_late_store(OP_SH, 32'h402, 32'h81ac, 32'h81ac_5678, 4'b1100);

    // Retirement alone must not release a store whose producer is pending.
    send_issue(OP_SW, 32'h500, 0, 32'hdead_beef, 14, 0, TAG_W'(23));
    consume_result(0);
    commit[0] = {1'b1, ROB_IDX_W'(14), 1'b1};
    @(negedge clk);
    commit = '0;
    if (store_req_valid) $fatal(1, "commit exposed unresolved data");
    broadcast(TAG_W'(23), 32'h7654_3210);
    if (!store_req_valid || store_req_addr !== 32'h500 || store_req_wstrb !== 4'hf ||
        store_req_wdata !== 32'h7654_3210) $fatal(1, "pending retired store lost data");
    store_req_ready = 1;
    @(negedge clk);
    store_req_ready = 0;

    send_issue(OP_SW, 32'h0000_0200, 0, 32'h55, 9, 0, TAG_W'(22));
    consume_result(0);
    flush.valid = 1;
    flush.squash_mask[9] = 1;
    @(posedge clk); @(negedge clk);
    flush = '0;
    broadcast(TAG_W'(22), 32'hf00d);
    check_load(OP_LW, 32'h200, 32'h9876, 32'h9876);
    repeat (4) begin
      @(posedge clk); @(negedge clk);
      if (store_req_valid) $fatal(1, "squashed store reached memory");
    end

    send_issue(OP_LW, 32'h0000_0300, 0, 0, 10);
    while (!mem_req_valid) @(negedge clk);
    @(posedge clk); @(negedge clk);
    flush.valid = 1;
    flush.squash_mask[10] = 1;
    @(posedge clk); @(negedge clk);
    flush = '0;
    mem_resp_data = 32'h1234;
    mem_resp_valid = 1;
    @(posedge clk); @(negedge clk);
    mem_resp_valid = 0;
    repeat (3) begin
      @(posedge clk); @(negedge clk);
      if (result_pkt.valid) $fatal(1, "squashed load produced a result");
    end

    $display("TB_LSU_PASS");
    $finish;
  end
endmodule
