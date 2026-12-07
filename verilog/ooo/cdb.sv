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

  always_comb begin
    source_ready = '0;
    for (int i = 0; i < SOURCES; i++) begin
      int rank;
      rank = 0;
      for (int j = 0; j < SOURCES; j++)
        if (j < i && source_valid[j])
          rank++;
      source_ready[i] = source_valid[i] && rank < CDB_WIDTH;
    end
    lsu_ready = source_ready[0];
    mul_ready = source_ready[1];
    for (int i = 0; i < ALU_COUNT; i++)
      alu_ready[i] = source_ready[i+2];

    for (int slot = 0; slot < CDB_WIDTH; slot++) begin
      int rank;
      rank = 0;
      out[slot] = '0;
      for (int i = 0; i < SOURCES; i++) begin
        if (source_valid[i]) begin
          if (rank == slot)
            out[slot] = source[i];
          rank++;
        end
      end
    end
  end

  wire unused_ok = &{1'b0, clk, rst};

endmodule
