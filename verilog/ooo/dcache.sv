import cpu_pkg::*;

// dcache.sv — 直接映射、写穿、no-write-allocate 数据缓存 [B]
//
// 写路径：
// - committed store 进入写队列，store 命中的行同时更新数据阵列；
// - 写队列连续发送请求，写响应按顺序回收条目；
// - 没有脏行/回写，因此不会出现旧脏行回写覆盖新 store 的问题。
//
// 读路径：
// - load 与待写 store 不在同一行时可以继续；
// - 命中直接返回；缺失连续请求整行。
//
// 同一行命中可直接读取已更新的数据；缺失需等写响应，避免 refill 覆盖 store。

module dcache
(
  input  logic        clk,
  input  logic        rst,

  // load 侧
  input  logic        req_valid,
  output logic        req_ready,
  input  logic [31:0] req_addr,
  input  logic [31:0] req_wdata,
  input  logic [3:0]  req_wstrb,
  input  logic        req_write,
  output logic        resp_valid,
  output logic [31:0] resp_data,

  // committed store 侧
  input  logic        store_valid,
  output logic        store_ready,
  input  logic [31:0] store_addr,
  input  logic [31:0] store_wdata,
  input  logic [3:0]  store_wstrb,

  // AXI
  output logic        mem_req_valid,
  input  logic        mem_req_ready,
  output logic [31:0] mem_req_addr,
  output logic [31:0] mem_req_wdata,
  output logic [3:0]  mem_req_wstrb,
  output logic        mem_req_write,
  input  logic        mem_resp_valid,
  input  logic        mem_resp_write,
  input  logic [31:0] mem_resp_data
);

  localparam int WQ_DEPTH = 16;
  localparam int WQ_PTR_W = $clog2(WQ_DEPTH);
  localparam int WQ_CNT_W = $clog2(WQ_DEPTH + 1);

  typedef enum logic [1:0] {
    ST_IDLE,
    ST_LOOKUP,
    ST_READ_REQ,
    ST_READ_WAIT
  } load_state_t;
  load_state_t load_state;

  logic [DCACHE_SETS*DCACHE_TAG_W-1:0] tags;
  logic [DCACHE_SETS-1:0] valid;

  logic [31:0] saved_addr;
  logic [31:0] saved_wdata;
  logic [3:0]  saved_wstrb;
  logic        lookup_hit;
  logic        refill_cacheable;
  logic [DCACHE_OFF_W:0] refill_sent, refill_received;

  logic [31:0] wq_addr [WQ_DEPTH];
  logic [31:0] wq_wdata [WQ_DEPTH];
  logic [3:0]  wq_wstrb [WQ_DEPTH];
  logic [WQ_PTR_W-1:0] wq_head, wq_tail, wq_send;
  logic [WQ_CNT_W-1:0] wq_count, wq_unsent;

  // ---------------- load 地址译码 ----------------
  wire [DCACHE_OFF_W-1:0] req_off = req_addr[2 +: DCACHE_OFF_W];
  wire [DCACHE_IDX_W-1:0] req_idx = req_addr[2+DCACHE_OFF_W +: DCACHE_IDX_W];
  wire [DCACHE_TAG_W-1:0] req_tag = req_addr[31 -: DCACHE_TAG_W];
  wire [DCACHE_TAG_W-1:0] stored_tag = tags[req_idx*DCACHE_TAG_W +: DCACHE_TAG_W];
  wire req_hit = valid[req_idx] && stored_tag == req_tag;
  wire req_cacheable = (req_addr[31:28] == 4'h0);
  wire [DCACHE_ADDR_W-1:0] req_ram_addr = {req_idx, req_off};

  // ---------------- store 地址译码 ----------------
  wire [DCACHE_OFF_W-1:0] store_off = store_addr[2 +: DCACHE_OFF_W];
  wire [DCACHE_IDX_W-1:0] store_idx = store_addr[2+DCACHE_OFF_W +: DCACHE_IDX_W];
  wire [DCACHE_TAG_W-1:0] store_tag = store_addr[31 -: DCACHE_TAG_W];
  wire [DCACHE_TAG_W-1:0] store_stored_tag = tags[store_idx*DCACHE_TAG_W +: DCACHE_TAG_W];
  wire store_hit = valid[store_idx] && store_stored_tag == store_tag;
  wire store_cacheable = (store_addr[31:28] == 4'h0);
  wire [DCACHE_ADDR_W-1:0] store_ram_addr = {store_idx, store_off};

  wire [DCACHE_OFF_W-1:0] saved_off = saved_addr[2 +: DCACHE_OFF_W];
  wire [DCACHE_IDX_W-1:0] saved_idx = saved_addr[2+DCACHE_OFF_W +: DCACHE_IDX_W];
  wire [DCACHE_TAG_W-1:0] saved_tag = saved_addr[31 -: DCACHE_TAG_W];
  wire [DCACHE_OFF_W-1:0] refill_send_word =
      saved_off + refill_sent[DCACHE_OFF_W-1:0];
  wire [DCACHE_OFF_W-1:0] refill_receive_word =
      saved_off + refill_received[DCACHE_OFF_W-1:0];
  wire [DCACHE_ADDR_W-1:0] refill_ram_addr = {saved_idx, refill_receive_word};

  // ---------------- 握手 ----------------
  wire load_accept = req_valid && req_ready;
  wire store_accept = store_valid && store_ready;
  assign store_ready = (load_state == ST_IDLE || (load_state == ST_LOOKUP && lookup_hit))
                    && (wq_count < WQ_CNT_W'(WQ_DEPTH));
  logic pending_line_conflict;
  always_comb begin
    pending_line_conflict = 1'b0;
    for (int i = 0; i < WQ_DEPTH; i++)
      if (i < wq_count && wq_addr[WQ_PTR_W'(wq_head + i)][31:2+DCACHE_OFF_W]
          == req_addr[31:2+DCACHE_OFF_W])
        pending_line_conflict = 1'b1;
  end
  assign req_ready = (load_state == ST_IDLE || (load_state == ST_LOOKUP && lookup_hit))
                  && !store_valid
                  && (!pending_line_conflict || req_hit)
                  && (req_cacheable || wq_count == 0);

  // ---------------- SRAM ----------------
  logic sram_en, sram_we;
  logic [DCACHE_ADDR_W-1:0] sram_addr;
  logic [31:0] sram_wdata;
  logic [3:0] sram_wmask;
  logic [31:0] sram_rdata;

  wire read_lookup = load_accept && !req_write && req_cacheable;
  wire store_cache_write = store_accept && store_cacheable && store_hit;
  wire read_response = mem_resp_valid && !mem_resp_write;
  wire write_response = mem_resp_valid && mem_resp_write;
  wire refill_write = (load_state == ST_READ_REQ || load_state == ST_READ_WAIT)
                   && read_response && refill_cacheable;

  always_comb begin
    sram_en = read_lookup || store_cache_write || refill_write;
    sram_we = store_cache_write || refill_write;
    sram_addr = read_lookup ? req_ram_addr : store_ram_addr;
    sram_wdata = store_wdata;
    sram_wmask = store_wstrb;
    if (refill_write) begin
      sram_addr = refill_ram_addr;
      sram_wdata = mem_resp_data;
      sram_wmask = 4'b1111;
    end
  end

  sram_fakeram #(
    .DEPTH(DCACHE_DEPTH),
    .WIDTH(32),
    .WRITE_GRANULARITY(8)
  ) data_ram (
    .clk(clk), .en(sram_en), .we(sram_we), .wmask(sram_wmask),
    .addr(sram_addr), .wdata(sram_wdata), .rdata(sram_rdata)
  );

  // ---------------- 响应 ----------------
  wire critical_response = (load_state == ST_READ_REQ || load_state == ST_READ_WAIT)
                         && read_response && refill_received == 0;
  assign resp_valid = (load_state == ST_LOOKUP && lookup_hit) || critical_response;
  assign resp_data = (load_state == ST_LOOKUP) ? sram_rdata : mem_resp_data;

  // ---------------- AXI ----------------
  wire write_bus_req = (wq_unsent != 0);
  wire read_bus_req  = (load_state == ST_READ_REQ);
  logic last_bus_write;
  wire choose_write = write_bus_req && (!read_bus_req || !last_bus_write);
  assign mem_req_valid = write_bus_req || read_bus_req;
  assign mem_req_write = choose_write;
  assign mem_req_addr = choose_write ? wq_addr[wq_send]
                      : (refill_cacheable
                         ? {saved_addr[31:2+DCACHE_OFF_W], refill_send_word, 2'b00}
                         : saved_addr);
  assign mem_req_wdata = choose_write ? wq_wdata[wq_send] : saved_wdata;
  assign mem_req_wstrb = choose_write ? wq_wstrb[wq_send] : 4'b0000;

  wire bus_fire = mem_req_valid && mem_req_ready;
  wire wq_send_fire = bus_fire && choose_write;
  wire read_send_fire = bus_fire && !choose_write;
  wire wq_pop = write_response;
  wire refill_send_last = !refill_cacheable || refill_sent == DCACHE_LINE_WORDS-1;
  wire refill_receive_last = !refill_cacheable || refill_received == DCACHE_LINE_WORDS-1;

  always_ff @(posedge clk) begin
    if (rst) begin
      load_state <= ST_IDLE;
      valid <= '0;
      saved_addr <= '0;
      saved_wdata <= '0;
      saved_wstrb <= '0;
      lookup_hit <= 1'b0;
      refill_cacheable <= 1'b0;
      refill_sent <= '0;
      refill_received <= '0;
      wq_head <= '0;
      wq_tail <= '0;
      wq_send <= '0;
      wq_count <= '0;
      wq_unsent <= '0;
      last_bus_write <= 1'b0;
    end else begin
      // ---------------- store 入队 ----------------
      if (store_accept) begin
        wq_addr[wq_tail] <= {store_addr[31:2], 2'b00};
        wq_wdata[wq_tail] <= store_wdata;
        wq_wstrb[wq_tail] <= store_wstrb;
        wq_tail <= wq_tail + 1'b1;
      end

      if (wq_send_fire)
        wq_send <= wq_send + 1'b1;
      if (wq_pop)
        wq_head <= wq_head + 1'b1;
      if (bus_fire)
        last_bus_write <= choose_write;
      wq_count <= wq_count + (store_accept ? WQ_CNT_W'(1) : WQ_CNT_W'(0))
                           - (wq_pop ? WQ_CNT_W'(1) : WQ_CNT_W'(0));
      wq_unsent <= wq_unsent + WQ_CNT_W'(store_accept) - WQ_CNT_W'(wq_send_fire);

      // ---------------- load 状态机 ----------------
      case (load_state)
        ST_IDLE: begin
          if (load_accept) begin
            saved_addr <= {req_addr[31:2], 2'b00};
            saved_wdata <= req_wdata;
            saved_wstrb <= req_wstrb;
            refill_sent <= '0;
            refill_received <= '0;
            refill_cacheable <= req_cacheable;
            if (!req_write && req_cacheable) begin
              lookup_hit <= req_hit;
              load_state <= ST_LOOKUP;
            end else begin
              load_state <= ST_READ_REQ;
            end
          end
        end
        ST_LOOKUP: begin
          if (lookup_hit) begin
            if (load_accept) begin
              saved_addr <= {req_addr[31:2], 2'b00};
              saved_wdata <= req_wdata;
              saved_wstrb <= req_wstrb;
              refill_sent <= '0;
              refill_received <= '0;
              refill_cacheable <= req_cacheable;
              if (!req_write && req_cacheable) begin
                lookup_hit <= req_hit;
                load_state <= ST_LOOKUP;
              end else begin
                load_state <= ST_READ_REQ;
              end
            end else begin
              load_state <= ST_IDLE;
            end
          end else begin
            load_state <= ST_READ_REQ;
          end
        end
        ST_READ_REQ: begin
          if (read_send_fire) begin
            refill_sent <= refill_sent + 1'b1;
            if (refill_send_last)
              load_state <= ST_READ_WAIT;
          end
        end
        ST_READ_WAIT: begin end
        default: begin end
      endcase

      if ((load_state == ST_READ_REQ || load_state == ST_READ_WAIT) && read_response) begin
            refill_received <= refill_received + 1'b1;
            if (refill_receive_last) begin
              if (refill_cacheable) begin
                valid[saved_idx] <= 1'b1;
                tags[saved_idx*DCACHE_TAG_W +: DCACHE_TAG_W] <= saved_tag;
              end
              load_state <= ST_IDLE;
            end
      end
    end
  end

  wire unused_ok = &{1'b0, req_off, req_wstrb, store_off};

endmodule
