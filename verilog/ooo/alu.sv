// alu.sv — 整数 ALU [B]
// 普通整数运算单周期；分支和低位乘法经操作数暂存级执行，结果支持 CDB 反压。
import cpu_pkg::*;

module alu #(parameter bit HAS_MUL = 0)
(
  input  logic   clk, // 时钟
  input  logic   rst, // 复位
  input  cpu_pkg::flush_t flush, // 分支预测错误时清空信号

  // RS发来发射请求
  // valid由发送方驱动，含义为我有有效数据要发给你
  // ready由接收方驱动，含义是我准备好了，可以接收数据
  input  logic   issue_valid, // 有指令要执行
  output logic   issue_ready,
  input  cpu_pkg::issue_t issue_pkt, // 指令的全部内容

  // 把结果发到CDB
  output cpu_pkg::cdb_t   result_pkt, // 结果寄存器
  input  logic   result_ready
);

  cpu_pkg::cdb_t computed;
  logic actual_taken; // 0/1 分支条件是否成立
  logic [31:0] actual_pc;
  logic [31:0] shift_source, shift_result;
  logic [4:0] shift_amount;
  logic shift_left, shift_arithmetic;
  logic signed [32:0] shift_extended;
  logic staged_valid;
  cpu_pkg::issue_t staged_pkt;
  cpu_pkg::cdb_t staged_result;
  wire input_staged = issue_pkt.d.is_branch || (HAS_MUL && issue_pkt.d.op == cpu_pkg::OP_MUL);
  wire staged_killed = flush.valid && flush.squash_mask[staged_pkt.d.rob_idx];
  wire result_available = !result_pkt.valid || result_ready;

  always_comb begin
    shift_left = issue_pkt.d.op == cpu_pkg::OP_SLL || issue_pkt.d.op == cpu_pkg::OP_SLLI;
    shift_arithmetic = issue_pkt.d.op == cpu_pkg::OP_SRA || issue_pkt.d.op == cpu_pkg::OP_SRAI;
    shift_amount = (issue_pkt.d.op == cpu_pkg::OP_SLLI || issue_pkt.d.op == cpu_pkg::OP_SRLI ||
                    issue_pkt.d.op == cpu_pkg::OP_SRAI) ? issue_pkt.d.imm[4:0] : issue_pkt.rs2_val[4:0];
    for (int i = 0; i < 32; i++)
      shift_source[i] = shift_left ? issue_pkt.rs1_val[31-i] : issue_pkt.rs1_val[i];
    shift_extended = $signed({shift_arithmetic && issue_pkt.rs1_val[31], shift_source}) >>> shift_amount;
    for (int i = 0; i < 32; i++)
      shift_result[i] = shift_left ? shift_extended[31-i] : shift_extended[i];
  end

  always_comb begin
    computed     = '0;

    computed.valid   = 1'b1;
    computed.tag     = issue_pkt.d.rd_tag; // 写给哪个物理寄存器
    computed.rob_idx = issue_pkt.d.rob_idx; // 在ROB哪一项
    computed.pc      = issue_pkt.d.pc; // 真实跳转pc
    computed.correct_pc = issue_pkt.d.pc + 32'd4;

    // 按照指令规则进行算术运算
    case (issue_pkt.d.op)
      cpu_pkg::OP_MUL: computed.value = 0; // HAS_MUL 的乘法由暂存的操作数单独计算。
      cpu_pkg::OP_LUI:   computed.value = issue_pkt.d.imm;
      cpu_pkg::OP_AUIPC: computed.value = issue_pkt.d.pc + issue_pkt.d.imm;
      cpu_pkg::OP_ADDI:  computed.value = issue_pkt.rs1_val + issue_pkt.d.imm;
      cpu_pkg::OP_SLTI:  computed.value = {31'd0, $signed(issue_pkt.rs1_val) < $signed(issue_pkt.d.imm)};
      cpu_pkg::OP_SLTIU: computed.value = {31'd0, issue_pkt.rs1_val < issue_pkt.d.imm};
      cpu_pkg::OP_XORI:  computed.value = issue_pkt.rs1_val ^ issue_pkt.d.imm;
      cpu_pkg::OP_ORI:   computed.value = issue_pkt.rs1_val | issue_pkt.d.imm;
      cpu_pkg::OP_ANDI:  computed.value = issue_pkt.rs1_val & issue_pkt.d.imm;
      cpu_pkg::OP_SLLI:  computed.value = shift_result;
      cpu_pkg::OP_SRLI:  computed.value = shift_result;
      cpu_pkg::OP_SRAI:  computed.value = shift_result;
      cpu_pkg::OP_ADD:   computed.value = issue_pkt.rs1_val + issue_pkt.rs2_val;
      cpu_pkg::OP_SUB:   computed.value = issue_pkt.rs1_val - issue_pkt.rs2_val;
      cpu_pkg::OP_SLL:   computed.value = shift_result;
      cpu_pkg::OP_SLT:   computed.value = {31'd0, $signed(issue_pkt.rs1_val) < $signed(issue_pkt.rs2_val)};
      cpu_pkg::OP_SLTU:  computed.value = {31'd0, issue_pkt.rs1_val < issue_pkt.rs2_val};
      cpu_pkg::OP_XOR:   computed.value = issue_pkt.rs1_val ^ issue_pkt.rs2_val;
      cpu_pkg::OP_SRL:   computed.value = shift_result;
      cpu_pkg::OP_SRA:   computed.value = shift_result;
      cpu_pkg::OP_OR:    computed.value = issue_pkt.rs1_val | issue_pkt.rs2_val;
      cpu_pkg::OP_AND:   computed.value = issue_pkt.rs1_val & issue_pkt.rs2_val;
      default:           computed.value = 32'd0;
    endcase

  end

  // Resolve staged control-flow instructions independently of RS/PRF selection.
  always_comb begin
    staged_result = '0;
    staged_result.valid = 1'b1;
    staged_result.tag = staged_pkt.d.rd_tag;
    staged_result.rob_idx = staged_pkt.d.rob_idx;
    staged_result.pc = staged_pkt.d.pc;
    staged_result.is_branch = staged_pkt.d.is_branch;
    staged_result.value = HAS_MUL && staged_pkt.d.op == cpu_pkg::OP_MUL
                          ? staged_pkt.rs1_val * staged_pkt.rs2_val : 32'd0;
    actual_taken = 1'b0;
    actual_pc = staged_pkt.d.pc + 32'd4;

    // 分支
    case (staged_pkt.d.op)
      cpu_pkg::OP_BEQ:  actual_taken = (staged_pkt.rs1_val == staged_pkt.rs2_val);
      cpu_pkg::OP_BNE:  actual_taken = (staged_pkt.rs1_val != staged_pkt.rs2_val);
      cpu_pkg::OP_BLT:  actual_taken = ($signed(staged_pkt.rs1_val) < $signed(staged_pkt.rs2_val));
      cpu_pkg::OP_BGE:  actual_taken = ($signed(staged_pkt.rs1_val) >= $signed(staged_pkt.rs2_val));
      cpu_pkg::OP_BLTU: actual_taken = (staged_pkt.rs1_val < staged_pkt.rs2_val);
      cpu_pkg::OP_BGEU: actual_taken = (staged_pkt.rs1_val >= staged_pkt.rs2_val);
      cpu_pkg::OP_JAL, cpu_pkg::OP_JALR: actual_taken = 1'b1;
      default: actual_taken = 1'b0;
    endcase

    // 计算跳转目标
    if (staged_pkt.d.op == cpu_pkg::OP_JALR)
      actual_pc = (staged_pkt.rs1_val + staged_pkt.d.imm) & 32'hffff_fffe;
    else if (actual_taken)
      actual_pc = staged_pkt.d.pc + staged_pkt.d.imm;

    // jal和jalr指令要把pc+4写进rd
    if (staged_pkt.d.op == cpu_pkg::OP_JAL || staged_pkt.d.op == cpu_pkg::OP_JALR)
      staged_result.value = staged_pkt.d.pc + 32'd4;

    staged_result.correct_pc = actual_pc;
    // 预测是否正确
    staged_result.mispredict = staged_pkt.d.is_branch &&
                          (actual_taken ? (!staged_pkt.d.pred_taken ||
                                           staged_pkt.d.pred_target != actual_pc)
                                        : staged_pkt.d.pred_taken);
  end

  assign issue_ready = input_staged ? (!staged_valid || result_available || staged_killed)
                                    : (result_available && (!staged_valid || staged_killed));
  wire issue_fire = issue_valid && issue_ready;

  always_ff @(posedge clk) begin
    if (rst) begin
      result_pkt <= '0;
      staged_valid <= 1'b0;
      staged_pkt <= '0;
    end else begin
      if (result_pkt.valid && result_ready)
        result_pkt.valid <= 1'b0;
      if (flush.valid && result_pkt.valid && flush.squash_mask[result_pkt.rob_idx])
        result_pkt.valid <= 1'b0;
      if (staged_killed || (staged_valid && result_available))
        staged_valid <= 1'b0;
      if (staged_valid && result_available && !staged_killed)
        result_pkt <= staged_result;
      if (issue_fire && input_staged) begin
        staged_valid <= !(flush.valid && flush.squash_mask[issue_pkt.d.rob_idx]);
        staged_pkt <= issue_pkt;
      end
      if (issue_fire && !input_staged)
        result_pkt <= computed;
    end
  end

endmodule
