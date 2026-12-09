import cpu_pkg::*;

module muldiv
(
  input  logic clk,
  input  logic rst,
  input  cpu_pkg::flush_t flush,
  input  logic issue_valid,
  output logic issue_ready,
  input  cpu_pkg::issue_t issue_pkt,
  output cpu_pkg::cdb_t result_pkt,
  input  logic result_ready
);

  cpu_pkg::issue_t execute_pkt;
  logic execute_valid, execute_ready;
  logic [31:0] lhs_magnitude, rhs_magnitude;
  wire input_signed = issue_pkt.d.op == cpu_pkg::OP_DIV || issue_pkt.d.op == cpu_pkg::OP_REM;
  wire execute_killed = flush.valid && flush.squash_mask[execute_pkt.d.rob_idx];
  assign issue_ready = !execute_valid || execute_ready || execute_killed;
  always_ff @(posedge clk) begin
    if (rst) begin
      execute_valid <= 1'b0;
      execute_pkt <= '0;
      lhs_magnitude <= '0;
      rhs_magnitude <= '0;
    end else begin
      if (execute_ready || execute_killed)
        execute_valid <= 1'b0;
      if (issue_valid && issue_ready) begin
        execute_valid <= !(flush.valid && flush.squash_mask[issue_pkt.d.rob_idx]);
        execute_pkt <= issue_pkt;
        lhs_magnitude <= input_signed && issue_pkt.rs1_val[31] ? -issue_pkt.rs1_val : issue_pkt.rs1_val;
        rhs_magnitude <= input_signed && issue_pkt.rs2_val[31] ? -issue_pkt.rs2_val : issue_pkt.rs2_val;
      end
    end
  end

  localparam int DIGITS = DIV_BITS_PER_CYCLE / 2;
  localparam int DIV_STEPS = 32 / DIV_BITS_PER_CYCLE;
  typedef enum logic [1:0] {ST_IDLE, ST_DIV, ST_NARROW} state_t;
  state_t state;

  cpu_pkg::issue_t op_reg;
  logic [31:0] dividend, divisor;
  logic [31:0] remainder;
  logic [5:0] div_count;
  logic div_neg_quotient, div_neg_remainder;

  // 除法缓存必须区分 signed/unsigned；否则 DIV 与 DIVU 相同操作数会串用结果。
  logic cache_valid, cache_signed;
  logic [31:0] cache_lhs, cache_rhs, cache_quotient, cache_remainder;

  logic signed [32:0] mul_lhs, mul_rhs;
  logic signed [65:0] mul_product;
  logic [31:0] mul_value;

  always_comb begin
    mul_lhs = $signed({1'b0, execute_pkt.rs1_val});
    mul_rhs = $signed({1'b0, execute_pkt.rs2_val});
    case (execute_pkt.d.op)
      cpu_pkg::OP_MUL, cpu_pkg::OP_MULH: begin
        mul_lhs = $signed({execute_pkt.rs1_val[31], execute_pkt.rs1_val});
        mul_rhs = $signed({execute_pkt.rs2_val[31], execute_pkt.rs2_val});
      end
      cpu_pkg::OP_MULHSU:
        mul_lhs = $signed({execute_pkt.rs1_val[31], execute_pkt.rs1_val});
      default: begin end
    endcase
    mul_product = mul_lhs * mul_rhs;
    mul_value = execute_pkt.d.op == cpu_pkg::OP_MUL ? mul_product[31:0] : mul_product[63:32];
  end

  wire issue_squashed = flush.valid && flush.squash_mask[execute_pkt.d.rob_idx];
  assign execute_ready = state == ST_IDLE && (!result_pkt.valid || result_ready);
  wire issue_fire = execute_valid && execute_ready && !issue_squashed;
  wire issue_div_signed = execute_pkt.d.op == cpu_pkg::OP_DIV || execute_pkt.d.op == cpu_pkg::OP_REM;
  wire issue_div_zero = execute_pkt.rs2_val == 0;
  wire cache_hit = cache_valid && cache_signed == issue_div_signed
                && cache_lhs == execute_pkt.rs1_val && cache_rhs == execute_pkt.rs2_val;

  // Skip complete leading groups whose partial dividend is below the divisor.
  // This keeps short quotients fast when fewer quotient bits are computed per cycle.
  logic [5:0] initial_steps;
  logic [31:0] initial_dividend, initial_remainder;
  always_comb begin
    initial_steps = 6'(DIV_STEPS);
    initial_dividend = lhs_magnitude;
    initial_remainder = '0;
    for (int steps = DIV_STEPS - 1; steps > 0; steps--) begin
      if ((lhs_magnitude >> (steps * DIV_BITS_PER_CYCLE)) < rhs_magnitude) begin
        initial_steps = 6'(steps);
        initial_dividend = lhs_magnitude << (32 - steps * DIV_BITS_PER_CYCLE);
        initial_remainder = lhs_magnitude >> (steps * DIV_BITS_PER_CYCLE);
      end
    end
  end
  wire short_division = initial_steps == 1;

  // A 16-bit divisor and quotient need only a 16-bit partial remainder.
  // Compute eight quotient bits per cycle, reusing the division registers.
  // Splitting the former sixteen-bit chain bounds the combinational delay.
  wire narrow_division = rhs_magnitude[31:16] == 0
                      && lhs_magnitude[31:16] < rhs_magnitude;
  wire narrow_running = state == ST_NARROW;
  wire [7:0] narrow_input = narrow_running ? dividend[7:0] : lhs_magnitude[15:8];
  wire [15:0] narrow_remainder [5];
  wire [7:0] narrow_quotient;
  wire [17:0] narrow_one = {2'b0, narrow_running ? divisor[15:0] : rhs_magnitude[15:0]};
  wire [17:0] narrow_two = narrow_one << 1;
  wire [17:0] narrow_three = narrow_one + narrow_two;
  assign narrow_remainder[0] = narrow_running ? remainder[15:0] : lhs_magnitude[31:16];
  for (genvar j = 0; j < 4; j++) begin : g_narrow_digit
    wire [17:0] trial = {narrow_remainder[j], narrow_input[7-j*2 -: 2]};
    wire [18:0] diff1 = {1'b0, trial} - {1'b0, narrow_one};
    wire [18:0] diff2 = {1'b0, trial} - {1'b0, narrow_two};
    wire [18:0] diff3 = {1'b0, trial} - {1'b0, narrow_three};
    wire pick3 = !diff3[18];
    wire pick2 = diff3[18] && !diff2[18];
    wire pick1 = diff2[18] && !diff1[18];
    wire pick0 = diff1[18];
    assign narrow_quotient[7-j*2 -: 2] = {pick3 || pick2, pick3 || pick1};
    assign narrow_remainder[j+1] = (diff3[15:0] & {16{pick3}})
                                 | (diff2[15:0] & {16{pick2}})
                                 | (diff1[15:0] & {16{pick1}})
                                 | (trial[15:0] & {16{pick0}});
  end

  wire running = state != ST_IDLE;
  wire [31:0] shift_input = running ? dividend : initial_dividend;
  wire [31:0] digit_divisor = running ? divisor : rhs_magnitude;
  wire [33:0] one_d = {2'b0, digit_divisor};
  wire [33:0] two_d = one_d << 1;
  wire [33:0] three_d = one_d + two_d;
  // Each radix-four digit selects the largest multiple of the divisor
  // that fits. One pass is sufficient for short quotients.
  wire [31:0] rem_stage [DIGITS+1];
  wire [DIV_BITS_PER_CYCLE-1:0] digit_result;
  assign rem_stage[0] = running ? remainder : initial_remainder;
  for (genvar j = 0; j < DIGITS; j++) begin : g_digit
    wire [33:0] trial = {rem_stage[j], shift_input[31-j*2 -: 2]};
    wire [34:0] diff1 = {1'b0,trial} - {1'b0,one_d};
    wire [34:0] diff2 = {1'b0,trial} - {1'b0,two_d};
    wire [34:0] diff3 = {1'b0,trial} - {1'b0,three_d};
    wire pick3 = !diff3[34];
    wire pick2 = diff3[34] && !diff2[34];
    wire pick1 = diff2[34] && !diff1[34];
    wire pick0 = diff1[34];
    assign digit_result[DIV_BITS_PER_CYCLE-1-j*2 -: 2] = {pick3 || pick2, pick3 || pick1};
    assign rem_stage[j+1] = (diff3[31:0] & {32{pick3}})
                          | (diff2[31:0] & {32{pick2}})
                          | (diff1[31:0] & {32{pick1}})
                          | (trial[31:0] & {32{pick0}});
  end
  wire [31:0] div_work_quotient = (shift_input << DIV_BITS_PER_CYCLE) | 32'(digit_result);
  wire [31:0] div_work_remainder = rem_stage[DIGITS];
  wire q_neg = running ? div_neg_quotient : issue_div_signed && (execute_pkt.rs1_val[31] ^ execute_pkt.rs2_val[31]);
  wire r_neg = running ? div_neg_remainder : issue_div_signed && execute_pkt.rs1_val[31];
  wire [31:0] quotient_magnitude = narrow_running
                                  ? {16'b0, dividend[15:8], narrow_quotient} : div_work_quotient;
  wire [31:0] remainder_magnitude = narrow_running
                                   ? {16'b0, narrow_remainder[4]} : div_work_remainder;
  wire [31:0] div_signed_quotient = q_neg ? -quotient_magnitude : quotient_magnitude;
  wire [31:0] div_signed_remainder = r_neg ? -remainder_magnitude : remainder_magnitude;
  function automatic cpu_pkg::cdb_t make_result(
    input cpu_pkg::issue_t pkt,
    input logic [31:0] value
  );
    cpu_pkg::cdb_t result;
    begin
      result = '0;
      result.valid = 1'b1;
      result.tag = pkt.d.rd_tag;
      result.value = value;
      result.rob_idx = pkt.d.rob_idx;
      result.pc = pkt.d.pc;
      result.correct_pc = pkt.d.pc + 32'd4;
      make_result = result;
    end
  endfunction

  always_ff @(posedge clk) begin
    if (rst) begin
      state <= ST_IDLE;
      op_reg <= '0;
      dividend <= '0;
      divisor <= '0;
      remainder <= '0;
      div_count <= '0;
      div_neg_quotient <= 1'b0;
      div_neg_remainder <= 1'b0;
      cache_valid <= 1'b0;
      cache_signed <= 1'b0;
      cache_lhs <= '0;
      cache_rhs <= '0;
      cache_quotient <= '0;
      cache_remainder <= '0;
      result_pkt <= '0;
    end else begin
      if (result_pkt.valid && result_ready)
        result_pkt.valid <= 1'b0;
      if (flush.valid && result_pkt.valid && flush.squash_mask[result_pkt.rob_idx])
        result_pkt.valid <= 1'b0;

      case (state)
        ST_IDLE: begin
          if (issue_fire) begin
            if (execute_pkt.d.op >= cpu_pkg::OP_MUL && execute_pkt.d.op <= cpu_pkg::OP_MULHU) begin
              result_pkt <= make_result(execute_pkt, mul_value);
            end else if (issue_div_zero) begin
              if (execute_pkt.d.op == cpu_pkg::OP_DIV || execute_pkt.d.op == cpu_pkg::OP_DIVU)
                result_pkt <= make_result(execute_pkt, 32'hffff_ffff);
              else
                result_pkt <= make_result(execute_pkt, execute_pkt.rs1_val);
            end else if (cache_hit) begin
              if (execute_pkt.d.op == cpu_pkg::OP_DIV || execute_pkt.d.op == cpu_pkg::OP_DIVU)
                result_pkt <= make_result(execute_pkt, cache_quotient);
              else
                result_pkt <= make_result(execute_pkt, cache_remainder);
            end else if (short_division) begin
              result_pkt <= make_result(execute_pkt,
                  (execute_pkt.d.op == cpu_pkg::OP_DIV || execute_pkt.d.op == cpu_pkg::OP_DIVU)
                    ? div_signed_quotient : div_signed_remainder);
              cache_valid <= 1'b1;
              cache_signed <= issue_div_signed;
              cache_lhs <= execute_pkt.rs1_val;
              cache_rhs <= execute_pkt.rs2_val;
              cache_quotient <= div_signed_quotient;
              cache_remainder <= div_signed_remainder;
            end else if (narrow_division) begin
              op_reg <= execute_pkt;
              dividend <= {16'b0, narrow_quotient, lhs_magnitude[7:0]};
              divisor <= rhs_magnitude;
              remainder <= {16'b0, narrow_remainder[4]};
              div_neg_quotient <= issue_div_signed
                                && (execute_pkt.rs1_val[31] ^ execute_pkt.rs2_val[31]);
              div_neg_remainder <= issue_div_signed && execute_pkt.rs1_val[31];
              state <= ST_NARROW;
            end else begin
              op_reg <= execute_pkt;
              dividend <= div_work_quotient;
              divisor <= rhs_magnitude;
              remainder <= div_work_remainder;
              div_count <= initial_steps - 1'b1;
              div_neg_quotient <= issue_div_signed
                                && (execute_pkt.rs1_val[31] ^ execute_pkt.rs2_val[31]);
              div_neg_remainder <= issue_div_signed && execute_pkt.rs1_val[31];
              state <= ST_DIV;
            end
          end
        end

        ST_DIV: begin
          if (flush.valid && flush.squash_mask[op_reg.d.rob_idx]) begin
            state <= ST_IDLE;
          end else begin
            dividend <= div_work_quotient;
            remainder <= div_work_remainder;
            div_count <= div_count - 1'b1;
            if (div_count == 1) begin
              if (op_reg.d.op == cpu_pkg::OP_DIV || op_reg.d.op == cpu_pkg::OP_DIVU)
                result_pkt <= make_result(op_reg, div_signed_quotient);
              else
                result_pkt <= make_result(op_reg, div_signed_remainder);
              cache_valid <= 1'b1;
              cache_signed <= op_reg.d.op == cpu_pkg::OP_DIV || op_reg.d.op == cpu_pkg::OP_REM;
              cache_lhs <= op_reg.rs1_val;
              cache_rhs <= op_reg.rs2_val;
              cache_quotient <= div_signed_quotient;
              cache_remainder <= div_signed_remainder;
              state <= ST_IDLE;
            end
          end
        end

        ST_NARROW: begin
          if (!(flush.valid && flush.squash_mask[op_reg.d.rob_idx])) begin
            result_pkt <= make_result(op_reg,
                (op_reg.d.op == cpu_pkg::OP_DIV || op_reg.d.op == cpu_pkg::OP_DIVU)
                  ? div_signed_quotient : div_signed_remainder);
            cache_valid <= 1'b1;
            cache_signed <= op_reg.d.op == cpu_pkg::OP_DIV || op_reg.d.op == cpu_pkg::OP_REM;
            cache_lhs <= op_reg.rs1_val;
            cache_rhs <= op_reg.rs2_val;
            cache_quotient <= div_signed_quotient;
            cache_remainder <= div_signed_remainder;
          end
          state <= ST_IDLE;
        end

        default: state <= ST_IDLE;
      endcase
    end
  end

endmodule
