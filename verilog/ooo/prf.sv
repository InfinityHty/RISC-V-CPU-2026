import cpu_pkg::*;

module prf
(
  input  logic clk,
  input  logic rst,
  input  logic [DISPATCH_WIDTH-1:0] alloc_valid,
  input  logic [DISPATCH_WIDTH-1:0][TAG_W-1:0] alloc_tag,
  input  logic [DISPATCH_WIDTH-1:0][ROB_IDX_W-1:0] alloc_rob_idx,
  input  logic [CDB_WIDTH-1:0][CDB_BITS-1:0] cdb,
  input  logic [PRF_READ_PORTS-1:0][TAG_W-1:0] raddr,
  output logic [PRF_READ_PORTS-1:0][31:0] rdata
);

  wire [CDB_WIDTH-1:0] cdb_valid;
  wire [CDB_WIDTH-1:0][TAG_W-1:0] cdb_tag;
  wire [CDB_WIDTH-1:0][ROB_IDX_W-1:0] cdb_rob_idx;
  wire [CDB_WIDTH-1:0][32-1:0] cdb_value;
  for (genvar lane = 0; lane < CDB_WIDTH; lane++) begin : g_cdb_fields
    cpu_pkg::cdb_t packet;
    assign packet = cdb[lane];
    assign cdb_valid[lane] = packet.valid;
    assign cdb_tag[lane] = packet.tag;
    assign cdb_rob_idx[lane] = packet.rob_idx;
    assign cdb_value[lane] = packet.value;
  end


  logic [31:0] data [PRF_SIZE]; // 物理寄存器，每个32位
  logic [ROB_IDX_W-1:0] owner [PRF_SIZE]; // 相当于RST 记录这个物理寄存器当前合法值由哪一条ROB写进来

  logic [CDB_WIDTH-1:0] write_valid;
  always_comb begin
    for (int c = 0; c < CDB_WIDTH; c++)
      write_valid[c] = cdb_valid[c] && cdb_tag[c] != X0_TAG
                    && owner[cdb_tag[c]] == cdb_rob_idx[c];
  end

  // Decode each write address once per word. Higher lanes retain priority.
  for (genvar t = 0; t < PRF_SIZE; t++) begin : g_word
    always_ff @(posedge clk) begin
      if (rst) begin
        data[t] <= '0;
        owner[t] <= '0;
      end else begin
        for (int i = 0; i < DISPATCH_WIDTH; i++)
          if (alloc_valid[i] && alloc_tag[i] != X0_TAG && alloc_tag[i] == TAG_W'(t))
            owner[t] <= alloc_rob_idx[i];
        for (int c = 0; c < CDB_WIDTH; c++)
          if (write_valid[c] && cdb_tag[c] == TAG_W'(t))
            data[t] <= cdb_value[c];
      end
    end
  end

  // Decode the word once and combine data through a balanced read tree.
  localparam int READ_LEAVES = 1 << TAG_W;
  for (genvar p = 0; p < PRF_READ_PORTS; p++) begin : g_read
    wire [31:0] read_tree [1:2*READ_LEAVES-1];
    for (genvar t = 0; t < READ_LEAVES; t++) begin : g_leaf
      if (t > 0 && t < PRF_SIZE) begin : g_word
        assign read_tree[READ_LEAVES+t] = data[t] & {32{raddr[p] == TAG_W'(t)}};
      end else begin : g_zero
        assign read_tree[READ_LEAVES+t] = 32'd0;
      end
    end
    for (genvar n = 1; n < READ_LEAVES; n++) begin : g_node
      assign read_tree[n] = read_tree[2*n] | read_tree[2*n+1];
    end
    always_comb begin
      rdata[p] = read_tree[1];
      for (int c = 0; c < CDB_WIDTH; c++)
        if (write_valid[c] && cdb_tag[c] == raddr[p])
          rdata[p] = cdb_value[c];
    end
  end

endmodule
