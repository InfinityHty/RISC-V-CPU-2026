import cpu_pkg::*;

module cdb
(
  input  logic clk,
  input  logic rst,
  input  logic [ALU_COUNT-1:0][CDB_BITS-1:0] alu_result,
  output logic [ALU_COUNT-1:0] alu_ready,
  input  cpu_pkg::cdb_t mul_result,
  output logic mul_ready,
  input  cpu_pkg::cdb_t lsu_result,
  output logic lsu_ready,
  output logic [CDB_WIDTH-1:0][CDB_BITS-1:0] out
);

  localparam int SOURCES = ALU_COUNT + 2;
  logic [SOURCES-1:0][CDB_BITS-1:0] source;

  wire [SOURCES-1:0] source_valid;
  for (genvar lane = 0; lane < SOURCES; lane++) begin : g_source_fields
    cpu_pkg::cdb_t packet;
    assign packet = source[lane];
    assign source_valid[lane] = packet.valid;
  end

  logic [SOURCES-1:0] source_ready;

  assign source = {alu_result, mul_result, lsu_result};

  localparam int RANK_W = $clog2(SOURCES + 1);
  wire [RANK_W-1:0] rank [SOURCES+1];
  wire [CDB_WIDTH-1:0][SOURCES-1:0] selected;
  assign rank[0] = '0;
  for (genvar i = 0; i < SOURCES; i++) begin : g_rank
    assign rank[i+1] = rank[i] + RANK_W'(source_valid[i]);
    assign source_ready[i] = source_valid[i] && rank[i] < RANK_W'(CDB_WIDTH);
    for (genvar slot = 0; slot < CDB_WIDTH; slot++) begin : g_select
      assign selected[slot][i] = source_valid[i] && rank[i] == RANK_W'(slot);
    end
  end
  assign lsu_ready = source_ready[0];
  assign mul_ready = source_ready[1];
  for (genvar i = 0; i < ALU_COUNT; i++) begin : g_ready
    assign alu_ready[i] = source_ready[i+2];
  end
  always_comb begin
    out = '0;
    for (int slot = 0; slot < CDB_WIDTH; slot++)
      for (int i = 0; i < SOURCES; i++)
        out[slot] |= source[i] & {CDB_BITS{selected[slot][i]}};
  end

  wire unused_ok = &{1'b0, clk, rst};

endmodule
