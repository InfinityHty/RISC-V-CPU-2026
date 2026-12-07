// AXI4-Lite master. Read responses are ordered and routed by a source FIFO.
// AW, W and B progress independently so a slow response does not stop requests.
module axi_master (
  input  logic        clk,
  input  logic        rst,

  input  logic        if_req_valid,
  output logic        if_req_ready,
  input  logic [31:0] if_req_addr,
  output logic        if_resp_valid,
  output logic [31:0] if_resp_data,

  input  logic        dm_req_valid,
  output logic        dm_req_ready,
  input  logic [31:0] dm_req_addr,
  input  logic [31:0] dm_req_wdata,
  input  logic [3:0]  dm_req_wstrb,
  input  logic        dm_req_write,
  output logic        dm_resp_valid,
  output logic        dm_resp_write,
  output logic [31:0] dm_resp_data,

  output logic [31:0] araddr,
  output logic        arvalid,
  input  logic        arready,
  input  logic [31:0] rdata,
  input  logic [1:0]  rresp,
  input  logic        rvalid,
  output logic        rready,
  output logic [31:0] awaddr,
  output logic        awvalid,
  input  logic        awready,
  output logic [31:0] wdata,
  output logic [3:0]  wstrb,
  output logic        wvalid,
  input  logic        wready,
  input  logic [1:0]  bresp,
  input  logic        bvalid,
  output logic        bready
);
  localparam int DEPTH = 16;
  localparam int PTR_W = $clog2(DEPTH);
  localparam int CNT_W = $clog2(DEPTH+1);

  logic read_source_dm [DEPTH];
  logic [PTR_W-1:0] read_head, read_tail;
  logic [CNT_W-1:0] read_count;
  logic last_read_dm;
  wire dm_read_req = dm_req_valid && !dm_req_write;
  wire choose_dm = dm_read_req && (!if_req_valid || !last_read_dm);
  // Capture the selected address and owner together. The D-cache can offer a
  // write on its shared request port as soon as its read has been accepted.
  logic ar_pending, ar_source_dm;
  assign arvalid = ar_pending && read_count < CNT_W'(DEPTH);
  wire read_fire = arvalid && arready;
  wire ar_slot_ready = !ar_pending || read_fire;
  wire read_accept = ar_slot_ready && (if_req_valid || dm_read_req);
  assign if_req_ready = ar_slot_ready && !choose_dm;
  assign rready = read_count != 0;
  wire read_resp = rvalid && rready;
  wire dm_read_resp = read_resp && read_source_dm[read_head];
  assign if_resp_valid = read_resp && !read_source_dm[read_head];
  assign if_resp_data = rdata;

  logic [31:0] write_addr [DEPTH];
  logic [31:0] write_data [DEPTH];
  logic [3:0] write_strb [DEPTH];
  logic [PTR_W-1:0] write_head, write_tail, aw_head, w_head;
  logic [CNT_W-1:0] write_count, aw_pending, w_pending;
  assign dm_req_ready = dm_req_write ? (write_count < DEPTH)
                                    : (ar_slot_ready && choose_dm);
  wire write_accept = dm_req_valid && dm_req_write && dm_req_ready;
  assign awvalid = aw_pending != 0;
  assign awaddr = write_addr[aw_head];
  assign wvalid = w_pending != 0;
  assign wdata = write_data[w_head];
  assign wstrb = write_strb[w_head];
  wire aw_fire = awvalid && awready;
  wire w_fire = wvalid && wready;
  // The D-cache uses one response port; hold B for a cycle if its R arrives.
  assign bready = write_count != 0 && !dm_read_resp;
  wire b_fire = bvalid && bready;
  assign dm_resp_valid = dm_read_resp || b_fire;
  assign dm_resp_write = b_fire;
  assign dm_resp_data = dm_read_resp ? rdata : 32'd0;

  always_ff @(posedge clk) begin
    if (rst) begin
      read_head <= '0;
      read_tail <= '0;
      read_count <= '0;
      last_read_dm <= 1'b0;
      ar_pending <= 1'b0;
      write_head <= '0;
      write_tail <= '0;
      aw_head <= '0;
      w_head <= '0;
      write_count <= '0;
      aw_pending <= '0;
      w_pending <= '0;
    end else begin
      if (ar_slot_ready)
        ar_pending <= read_accept;
      if (read_accept) begin
        araddr <= choose_dm ? {dm_req_addr[31:2], 2'b00}
                            : {if_req_addr[31:2], 2'b00};
        ar_source_dm <= choose_dm;
        last_read_dm <= choose_dm;
      end
      if (read_fire) begin
        read_source_dm[read_tail] <= ar_source_dm;
        read_tail <= read_tail + 1'b1;
      end
      if (read_resp)
        read_head <= read_head + 1'b1;
      read_count <= read_count + CNT_W'(read_fire) - CNT_W'(read_resp);

      if (write_accept) begin
        write_addr[write_tail] <= {dm_req_addr[31:2], 2'b00};
        write_data[write_tail] <= dm_req_wdata;
        write_strb[write_tail] <= dm_req_wstrb;
        write_tail <= write_tail + 1'b1;
      end
      if (aw_fire)
        aw_head <= aw_head + 1'b1;
      if (w_fire)
        w_head <= w_head + 1'b1;
      if (b_fire)
        write_head <= write_head + 1'b1;
      write_count <= write_count + CNT_W'(write_accept) - CNT_W'(b_fire);
      aw_pending <= aw_pending + CNT_W'(write_accept) - CNT_W'(aw_fire);
      w_pending <= w_pending + CNT_W'(write_accept) - CNT_W'(w_fire);
    end
  end

  wire unused_ok = &{1'b0, rresp, bresp, write_head};
endmodule
