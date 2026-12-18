package cpu_pkg;

  // 架构参数
  localparam int FETCH_WIDTH    = 4;  // 四发射
  localparam int ISSUE_WIDTH    = 4;
  localparam int DISPATCH_WIDTH = 4;
  localparam int COMMIT_WIDTH   = 4;
  localparam int CDB_WIDTH      = 4;
  localparam int ALU_COUNT      = 4;
  localparam int WIDTH_CNT_W    = $clog2(FETCH_WIDTH + 1);
  localparam int PRF_READ_PORTS = 2 * (ISSUE_WIDTH + 2);  // 物理寄存器的读端口数量
  localparam int DIV_BITS_PER_CYCLE = 4;  // 通用除法通路每个执行拍生成4位商
  localparam int ROB_DEPTH      = 64;   // ROB容量
  localparam int ROB_IDX_W      = $clog2(ROB_DEPTH);
  localparam int ROB_CNT_W      = $clog2(ROB_DEPTH + 1);
  localparam int RS_DEPTH       = 20;   // 保留站深度
  localparam int PRF_SIZE       = 48;   // 物理寄存器数量（tag0保留x0）
  localparam int TAG_W          = $clog2(PRF_SIZE);
  localparam int CHECKPOINT_DEPTH = 4;
  localparam int CKPT_IDX_W     = $clog2(CHECKPOINT_DEPTH);
  localparam int ICACHE_SETS       = 64;  // 64行I-Cache
  localparam int ICACHE_LINE_WORDS = 16;
  localparam int ICACHE_OFF_W      = $clog2(ICACHE_LINE_WORDS);
  localparam int ICACHE_IDX_W      = $clog2(ICACHE_SETS);
  localparam int ICACHE_DEPTH      = ICACHE_SETS * ICACHE_LINE_WORDS;
  localparam int ICACHE_ADDR_W     = $clog2(ICACHE_DEPTH);
  localparam int ICACHE_TAG_W      = 32 - ICACHE_IDX_W - ICACHE_OFF_W - 2;
  // 16 KiB data cache with 128-byte lines for streaming workloads
  localparam int DCACHE_SETS       = 128;
  localparam int DCACHE_LINE_WORDS = 32;
  localparam int DCACHE_OFF_W      = $clog2(DCACHE_LINE_WORDS);
  localparam int DCACHE_IDX_W      = $clog2(DCACHE_SETS);
  localparam int DCACHE_DEPTH      = DCACHE_SETS * DCACHE_LINE_WORDS;
  localparam int DCACHE_ADDR_W     = $clog2(DCACHE_DEPTH);
  localparam int DCACHE_TAG_W      = 32 - DCACHE_IDX_W - DCACHE_OFF_W - 2;
  // BTB + 2-bit BHT，BTB用完整PC匹配，避免非分支误预测
  localparam int BPRED_ENTRIES = 32;  // 	BTB目标表和BHT方向表各有32项
  localparam int BPRED_IDX_W   = $clog2(BPRED_ENTRIES);
  localparam int BPRED_TAG_W   = 32 - BPRED_IDX_W - 2;
  // x0固定映射到物理tag0
  localparam logic [TAG_W-1:0] X0_TAG = '0;

  // 内部操作码
  typedef enum logic [5:0] {
    OP_NOP,
    OP_LUI, OP_AUIPC,
    OP_JAL, OP_JALR,
    OP_BEQ, OP_BNE, OP_BLT, OP_BGE, OP_BLTU, OP_BGEU,
    OP_LB, OP_LH, OP_LW, OP_LBU, OP_LHU,
    OP_SB, OP_SH, OP_SW,
    OP_ADDI, OP_SLTI, OP_SLTIU, OP_XORI, OP_ORI, OP_ANDI,
    OP_SLLI, OP_SRLI, OP_SRAI,
    OP_ADD, OP_SUB, OP_SLL, OP_SLT, OP_SLTU,
    OP_XOR, OP_SRL, OP_SRA, OP_OR, OP_AND,
    OP_MUL, OP_MULH, OP_MULHSU, OP_MULHU,
    OP_DIV, OP_DIVU, OP_REM, OP_REMU
  } opcode_e;

  // rename → rob / rs
  typedef struct packed {
    logic [31:0]          pc;          // 指令地址
    opcode_e              op;          // 内部操作码
    logic [31:0]          imm;         // 拼接后的立即数
    logic [4:0]           rs1_arch;    // 架构寄存器号（来自decode）
    logic [4:0]           rs2_arch;
    logic [4:0]           rd_arch;     // 目的程序寄存器
    logic [TAG_W-1:0]     rs1_tag;     // 物理寄存器号（来自rename）
    logic [TAG_W-1:0]     rs2_tag;
    logic                 rs1_ready;   // 操作数是否已就绪
    logic                 rs2_ready;
    logic [TAG_W-1:0]     rd_tag;      // 目的物理寄存器
    logic [ROB_IDX_W-1:0] rob_idx;     // ROB项编号
    logic                 pred_taken;  // 分支预测信息
    logic [31:0]          pred_target; // 预测的下一地址 
    // 显式控制
    logic                 use_rs1;     // 是否使用寄存器
    logic                 use_rs2;
    logic                 has_dest;    // rd != x0时写回
    logic                 is_branch;   // 是否为控制流
    logic                 is_store;
  } dispatch_t;

  // rs → alu/muldiv/lsu
  typedef struct packed {
    dispatch_t d;
    logic [31:0] rs1_val;  // 第一个操作数的数值
    logic [31:0] rs2_val;  // 第二个操作数的数值
  } issue_t;

  // CDB广播 fu/lsu → cdb → rs/rob/prf
  typedef struct packed {
    logic                 valid;
    logic [TAG_W-1:0]     tag;         // 目的物理寄存器（无目的时为0）
    logic [31:0]          value;
    logic [ROB_IDX_W-1:0] rob_idx;
    logic [31:0]          pc;          // 产生结果的指令PC
    logic                 is_branch;
    logic                 mispredict;  // 是否预测错误 
    logic [31:0]          correct_pc;  // 误预测时的正确地址
  } cdb_t;

  // 提交信号 rob -> lsu
  typedef struct packed {
    logic                 valid;
    logic [ROB_IDX_W-1:0] rob_idx;
    logic                 is_store;
  } commit_t;

  // 执行时误预测恢复
  typedef struct packed {
    logic                 valid;
    logic [31:0]          redirect_pc;  // 正确PC
    logic [ROB_IDX_W-1:0] rob_idx;      // 触发flush的分支在ROB中的位置
    logic [ROB_DEPTH-1:0] squash_mask;  // 每位对应一个ROB位置，1表示该指令比分支晚需撤销
    logic [PRF_SIZE-1:0]  free_mask;    // 被清除项的目的物理寄存器
  } flush_t;

  localparam dispatch_t EMPTY_DISPATCH = '0;
  localparam int DISPATCH_BITS = $bits(EMPTY_DISPATCH);
  localparam issue_t EMPTY_ISSUE = '0;
  localparam int ISSUE_BITS = $bits(EMPTY_ISSUE);
  localparam commit_t EMPTY_COMMIT = '0;
  localparam int COMMIT_BITS = $bits(EMPTY_COMMIT);
  localparam cdb_t EMPTY_CDB = '0;
  localparam int CDB_BITS = $bits(EMPTY_CDB);

endpackage