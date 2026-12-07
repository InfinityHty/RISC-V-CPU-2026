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


  logic [31:0] data [PRF_SIZE]; // 64寄存器，每个32位
  logic [ROB_IDX_W-1:0] owner [PRF_SIZE]; // 相当于RST 记录这个物理寄存器当前合法值由哪一条ROB写进来

  logic [CDB_WIDTH-1:0] write_valid;
  always_comb begin
    for (int c = 0; c < CDB_WIDTH; c++)
      write_valid[c] = cdb_valid[c] && cdb_tag[c] != X0_TAG
                    && owner[cdb_tag[c]] == cdb_rob_idx[c];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < PRF_SIZE; i++) begin
        data[i] <= '0;
        owner[i] <= '0;
      end
    end else begin
      for (int i = 0; i < DISPATCH_WIDTH; i++)
        if (alloc_valid[i] && alloc_tag[i] != X0_TAG)
          owner[alloc_tag[i]] <= alloc_rob_idx[i]; // 登记到RST里 rename
      for (int c = 0; c < CDB_WIDTH; c++) // ALU/MUL/DIV/LSU 算完结果通过CDB广播回来，写回物理寄存器
        if (write_valid[c])
          data[cdb_tag[c]] <= cdb_value[c];
    end
  end

  // 读出逻辑+旁路转发
  // raddr数组里存的是要读的物理寄存器编号
  always_comb begin
    for (int p = 0; p < PRF_READ_PORTS; p++) begin
      if (raddr[p] == X0_TAG)
        rdata[p] = 32'd0;
      else
        rdata[p] = data[raddr[p]];
      for (int c = 0; c < CDB_WIDTH; c++)
        if (write_valid[c] && cdb_tag[c] == raddr[p])
          rdata[p] = cdb_value[c];
    end
  end

endmodule
