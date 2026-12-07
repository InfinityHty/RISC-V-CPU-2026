// alu.sv — 整数 ALU [B]
// 单周期运算，结果寄存器支持 CDB 反压和背靠背接收。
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

  always_comb begin
    computed     = '0;
    actual_taken = 1'b0;
    actual_pc    = issue_pkt.d.pc + 32'd4;

    computed.valid   = 1'b1;
    computed.tag     = issue_pkt.d.rd_tag; // 写给哪个物理寄存器
    computed.rob_idx = issue_pkt.d.rob_idx; // 在ROB哪一项
    computed.pc      = issue_pkt.d.pc; // 真实跳转pc
    computed.is_branch = issue_pkt.d.is_branch;

    // 按照指令规则进行算术运算
    case (issue_pkt.d.op)
      cpu_pkg::OP_MUL: computed.value = HAS_MUL ? issue_pkt.rs1_val * issue_pkt.rs2_val : 0;
      cpu_pkg::OP_LUI:   computed.value = issue_pkt.d.imm;
      cpu_pkg::OP_AUIPC: computed.value = issue_pkt.d.pc + issue_pkt.d.imm;
      cpu_pkg::OP_ADDI:  computed.value = issue_pkt.rs1_val + issue_pkt.d.imm;
      cpu_pkg::OP_SLTI:  computed.value = {31'd0, $signed(issue_pkt.rs1_val) < $signed(issue_pkt.d.imm)};
      cpu_pkg::OP_SLTIU: computed.value = {31'd0, issue_pkt.rs1_val < issue_pkt.d.imm};
      cpu_pkg::OP_XORI:  computed.value = issue_pkt.rs1_val ^ issue_pkt.d.imm;
      cpu_pkg::OP_ORI:   computed.value = issue_pkt.rs1_val | issue_pkt.d.imm;
      cpu_pkg::OP_ANDI:  computed.value = issue_pkt.rs1_val & issue_pkt.d.imm;
      cpu_pkg::OP_SLLI:  computed.value = issue_pkt.rs1_val << issue_pkt.d.imm[4:0];
      cpu_pkg::OP_SRLI:  computed.value = issue_pkt.rs1_val >> issue_pkt.d.imm[4:0];
      cpu_pkg::OP_SRAI:  computed.value = $signed(issue_pkt.rs1_val) >>> issue_pkt.d.imm[4:0];
      cpu_pkg::OP_ADD:   computed.value = issue_pkt.rs1_val + issue_pkt.rs2_val;
      cpu_pkg::OP_SUB:   computed.value = issue_pkt.rs1_val - issue_pkt.rs2_val;
      cpu_pkg::OP_SLL:   computed.value = issue_pkt.rs1_val << issue_pkt.rs2_val[4:0];
      cpu_pkg::OP_SLT:   computed.value = {31'd0, $signed(issue_pkt.rs1_val) < $signed(issue_pkt.rs2_val)};
      cpu_pkg::OP_SLTU:  computed.value = {31'd0, issue_pkt.rs1_val < issue_pkt.rs2_val};
      cpu_pkg::OP_XOR:   computed.value = issue_pkt.rs1_val ^ issue_pkt.rs2_val;
      cpu_pkg::OP_SRL:   computed.value = issue_pkt.rs1_val >> issue_pkt.rs2_val[4:0];
      cpu_pkg::OP_SRA:   computed.value = $signed(issue_pkt.rs1_val) >>> issue_pkt.rs2_val[4:0];
      cpu_pkg::OP_OR:    computed.value = issue_pkt.rs1_val | issue_pkt.rs2_val;
      cpu_pkg::OP_AND:   computed.value = issue_pkt.rs1_val & issue_pkt.rs2_val;
      default:           computed.value = 32'd0;
    endcase

    // 分支
    case (issue_pkt.d.op)
      cpu_pkg::OP_BEQ:  actual_taken = (issue_pkt.rs1_val == issue_pkt.rs2_val);
      cpu_pkg::OP_BNE:  actual_taken = (issue_pkt.rs1_val != issue_pkt.rs2_val);
      cpu_pkg::OP_BLT:  actual_taken = ($signed(issue_pkt.rs1_val) < $signed(issue_pkt.rs2_val));
      cpu_pkg::OP_BGE:  actual_taken = ($signed(issue_pkt.rs1_val) >= $signed(issue_pkt.rs2_val));
      cpu_pkg::OP_BLTU: actual_taken = (issue_pkt.rs1_val < issue_pkt.rs2_val);
      cpu_pkg::OP_BGEU: actual_taken = (issue_pkt.rs1_val >= issue_pkt.rs2_val);
      cpu_pkg::OP_JAL, cpu_pkg::OP_JALR: actual_taken = 1'b1;
      default: actual_taken = 1'b0;
    endcase

    // 计算跳转目标
    if (issue_pkt.d.op == cpu_pkg::OP_JALR)
      actual_pc = (issue_pkt.rs1_val + issue_pkt.d.imm) & 32'hffff_fffe;
    else if (actual_taken)
      actual_pc = issue_pkt.d.pc + issue_pkt.d.imm;

    // jal和jalr指令要把pc+4写进rd
    if (issue_pkt.d.op == cpu_pkg::OP_JAL || issue_pkt.d.op == cpu_pkg::OP_JALR)
      computed.value = issue_pkt.d.pc + 32'd4;

    computed.correct_pc = actual_pc;
    // 预测是否正确
    computed.mispredict = issue_pkt.d.is_branch &&
                          (actual_taken ? (!issue_pkt.d.pred_taken ||
                                           issue_pkt.d.pred_target != actual_pc)
                                        : issue_pkt.d.pred_taken);
  end

  assign issue_ready = !result_pkt.valid || result_ready; // 寄存器是空的或者这个周期的结果会发送到CDB上
  wire issue_fire = issue_valid && issue_ready;

  always_ff @(posedge clk) begin
    if (rst) begin
      result_pkt <= '0;
    end else begin
      if (result_pkt.valid && result_ready)
        result_pkt.valid <= 1'b0;
      if (flush.valid && result_pkt.valid && flush.squash_mask[result_pkt.rob_idx])
        result_pkt.valid <= 1'b0;
      if (issue_fire)
        result_pkt <= computed;
    end
  end

endmodule
