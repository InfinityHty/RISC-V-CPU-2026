# 内部接口契约

本文档与 `verilog/ooo/cpu_pkg.sv` 一一对应，是 A/B 两人协作（OoO 阶段）的唯一接口事实来源。
**任何接口改动：先改本文档和 `cpu_pkg.sv` → 通知对方 → 再改各自模块。禁止单方面改接口。**

## 通用约定

1. **时钟/复位**：内部统一 `clk` / `rst`，复位高电平有效（顶层 `clock`/`reset` 直接透传）。
2. **握手**：请求通道在 `valid && ready` 的上升沿接收。多路派发使用可接收数量，广播在 valid 的周期生效。
3. **防组合环**：发送方 `valid` 的组合逻辑不得依赖接收方 `ready`；数据通路同理。
4. **结构体负载**：`cdb_t` / `commit_t` / `flush_t` 自带 `valid`，无独立 ready（广播型，接收方当拍消费）；`dispatch_t` / `issue_t` 是纯负载，配独立 valid/ready。
5. **命名**：`ooo/student_top_ooo.sv` 中的跨模块线网名 = `前模块_信号含义`（如 `rn_disp_pkt`）。
6. **参数**：公共宽度、ROB、RS、PRF 和缓存容量参数定义在 `cpu_pkg.sv`；各模块内部的请求队列另有局部深度。

## 当前参数

```systemverilog
FETCH_WIDTH = 4;
ISSUE_WIDTH = 4;
DISPATCH_WIDTH = 4;
COMMIT_WIDTH = 4;
CDB_WIDTH = 4;
ALU_COUNT = 4;
DIV_BITS_PER_CYCLE = 4;
ROB_DEPTH = 64;
RS_DEPTH = 20;
PRF_SIZE = 48;         // tag 0 固定给 x0
CHECKPOINT_DEPTH = 4;
PRF_READ_PORTS = 12;   // 4 ALU x2 + MUL x2 + LSU x2
ICACHE_SETS = 64;      // 每行 16 word => 4 KiB
ICACHE_LINE_WORDS = 16;
DCACHE_SETS = 128;     // 每行 32 word => 16 KiB
DCACHE_LINE_WORDS = 32;
BPRED_ENTRIES = 32;    // BTB/BHT 项数
```

## 分工

- **A（前端 + 提交端）**：`ifu`、`decode`、`rename`、`rob`、`prf`、`icache`、`bpred`。
- **B（执行 + 访存）**：`rs`、`alu`、`muldiv`、`lsu`、`dcache`、`cdb`、`axi_master`。

A 的模块全部按程序序工作，B 的模块全部按数据就绪工作。交汇面只有三个：**发射入口、CDB 回写、提交/冲刷**。

## ① A→B：发射入口

`rename → rs`：

```systemverilog
disp_valid / disp_ready_count / disp_pkt
```

`rename → rob`：

```systemverilog
rob_alloc_valid / rob_alloc_ready_count / rob_alloc_pkt / rob_alloc_idx
rob_alloc_old_tag   // rd_arch 原来的物理 tag，提交时归还 free list
```

`dispatch_t` 关键字段：

| 字段 | 含义 |
|---|---|
| `pc/op/imm` | decode 填 |
| `rs1_arch/rs2_arch/rd_arch` | 架构寄存器号 |
| `use_rs1/use_rs2` | 是否真的读该源（x0/未使用源可忽略） |
| `has_dest` | `rd != x0` 时写回 |
| `is_branch` | 任何可能重定向的控制流：条件分支/JAL/JALR |
| `is_store` | store 指令 |
| `rs1_tag/rs2_tag/rs1_ready/rs2_ready` | rename 填 |
| `rd_tag` | rename 分配的目的物理 tag；无目的时为 0 |
| `rob_idx` | ROB 返回，rename 回填 |
| `pred_taken/pred_target` | 预测信息；IFU 从 bpred 取得、经 FIFO 传给 decode，decode 原样填入 |

**tag 约定**：物理 tag 0 固定给 x0；`PRF[0]` 读恒 0；无目的指令的 `rd_tag=0`。

每拍从 lane 0 开始，rename 按程序序接受连续指令，数量受 ROB、RS、空闲 tag 和分支快照容量共同限制。每个已接受的 lane 同时写入 ROB 和 RS；`dec_ready_count` 通知 IFU 本拍移除的条数。

## ② B→A：CDB 完成广播

`FU/LSU → cdb`：各自 `result_pkt(cdb_t)` + `result_ready`
`cdb → rs / rob / prf / lsu`：`cdb_bus(cdb_t)`，valid 在结构体内。

`cdb_t` 语义：

- `tag` 是目的物理寄存器；无目的（store、branch）时置 0。
- `value` 写入 `PRF[tag]`；PRF 只在 `tag != 0` 且 `owner[tag] == rob_idx` 时写，
  防止被 squash 的年轻指令的迟到结果覆盖已重新分配的 tag。
- `pc` 是产生该结果的指令 PC；分支预测器更新需要它。
- `is_branch` 表示这是一条控制流指令的结果；`mispredict/correct_pc` 由 ALU 计算。
- **对每条控制流结果，`correct_pc` 都必须给出实际 next PC**（taken 时是目标，
  不 taken 时是 `pc+4`），不能只在误预测时给。bpred 用
  `update_taken = (correct_pc != pc + 4)`。
- ALU 对 `issue_pkt.d.pred_taken/pred_target` 做比较：实际 taken/target 与预测不一致时
  置 `mispredict=1`；非控制流指令不置 `is_branch`。JAL/JALR 也按控制流处理。
- 4 条 CDB：ALU/MUL/LSU 每拍最多完成 4 条（优先级 LSU → MUL → 4 个 ALU）。

## ③ A→B：提交

`rob → lsu`：

```systemverilog
commit_bus(commit_t)
```

- ROB **每条退休指令都拉高** `commit.valid`；LSU 只看 `commit.valid && commit.is_store`。
- store 必须等到对应 `commit` 出现后才真正发往 D-Cache。
- 当 store 地址入队后，LSU 通过 CDB 返回一次完成（`tag=0`）。若数据未就绪，SQ 保存 `rs2_tag` 和字节掩码，监听各路 CDB。匹配 tag 后补齐写数据。
- SQ 按序写出队头 store，要求该项已退休、数据已就绪且未被冲刷。后续 flush 保留已退休项。

## ④ A→全体：执行时误预测冲刷

`rob → ifu / rename / rs / lsu`：`flush_bus(flush_t)`

```systemverilog
typedef struct packed {
  logic                 valid;
  logic [31:0]          redirect_pc;
  logic [ROB_IDX_W-1:0] rob_idx;      // 触发 flush 的分支
  logic [ROB_DEPTH-1:0] squash_mask;  // 1 = 比该分支年轻、需要清除
  logic [PRF_SIZE-1:0]  free_mask;    // 被清除项的目的物理 tag
} flush_t;
```

**这是执行时 flush（不是提交时 flush）**：

- 分支在 ALU 执行完当拍通过 CDB 返回 `mispredict`，ROB 立刻产生 `flush.valid`。
- `squash_mask[rob_idx]==1` 的项才是“比该分支年轻”的指令，必须清除；
  `squash_mask[rob_idx]==0` 的项（更老指令 + 分支本身）必须保留。
- **B 的 RS/LSU 不得无脑清空**：只能丢弃 `squash_mask[pkt.rob_idx]==1` 的项。
  更老的指令可能在分支执行时仍在 RS/LSU 中，必须继续执行。
- IFU：清空取指队列/请求 FIFO 并重定向到 `redirect_pc`，同时清掉 outstanding；
  I-Cache 必须**放弃**旧请求并抑制它的 `resp_valid`（迟到响应由 IFU 的空请求 FIFO 忽略）。
- I-Cache：若正在 refill，继续把当前行填完（方便重定向后命中），但不再返回旧请求；
  **AXI master 不能因为 flush 丢弃已经接受的 refill 请求**，否则 I-Cache 会卡死。
- RS：清除被 squash 的发射项；更老项保留。
- MULDIV：额外接收 `flush`；当前运算或待广播结果被 squash 时取消，禁止迟到 CDB 唤醒已复用 tag。
- LSU：清除未提交的年轻 store；已提交 store 保留。被 squash 的在途 load 可继续等待响应以排空总线，但不得广播结果。
- ROB：清除 `squash_mask` 覆盖的 ROB 项；分支本身保留，之后正常提交。
- rename：见下节，恢复 RAT 快照并归还 `free_mask` 的 tag。

## ⑤ A 内部：rename / ROB / PRF

这些不是 A/B 契约，但 `student_top_ooo.sv` 已连线，接口变更时一起改：

```systemverilog
// rob → rename：提交时归还 old_tag
commit_info_valid
commit_old_tag[tag]

// rob → rename：分支预测正确，释放 checkpoint
ckpt_release_valid
ckpt_release_rob_idx

// rename → prf：记录物理寄存器 owner（防止迟到 CDB）
prf_alloc_valid / prf_alloc_tag / prf_alloc_rob_idx

// rs ↔ prf
prf_raddr[PRF_READ_PORTS], prf_rdata[PRF_READ_PORTS]
```

### rename 的 checkpoint 方案

- `rRAT[32]`：当前重命名映射；**不需要 cRAT**。
- 每条控制流指令（`is_branch`）在 rename 时拍一张 `rRAT` 快照，
  存到 4 项 checkpoint pool，用 `rob_idx` 标识。
- 快照在**该分支自己的 rd 映射更新之后**拍摄，因此 JAL/JALR 的 link rd 在 flush 后仍然保留。
- 分支预测正确：ROB 发 `ckpt_release_valid`，rename 释放对应快照。
- 分支误预测：ROB 发 `flush`；rename：
  1. 用 `flush.rob_idx` 找到快照，`rRAT <= 快照`；
  2. 用 `squash_mask` 作废更年轻的 checkpoint；
  3. `free_bits |= flush.free_mask`，把被 squash 的年轻指令 tag 归还。
- **不需要恢复 free bitmap 快照**：当前 free bitmap 已包含更老指令提交释放的 tag，
  只需把年轻指令的 `rd_tag` 并行置回即可。
- `ready_bits[tag]` 在分配时清零、CDB 完成时置 1；配 `tag_owner[tag]` 防止迟到 CDB 误唤醒。

### PRF 读口

PRF 有 12 个组合读口：4 个 ALU lane ×2 + MUL ×2 + LSU ×2。读地址译码后通过平衡 OR 树选择数据，保留 CDB 同拍旁路。
RS 对 ALU 循环选取就绪项。ALU lane 0 也能执行 MUL。独立乘除单元优先选就绪的 DIV/DIVU，再按 ROB 年龄选取，同一 MUL 只能送往一个单元。访存先选最老项，再检查操作数。store 只需地址操作数就绪即可发射，`issue_pkt.d.rs2_ready` 表示数据是否能在发射时捕获。

乘除单元使用 radix-4 长除法，通用通路当前每拍生成 4 位商，按商所需位数跳过高位步骤；4 位以内的商可在一个执行拍完成。除数和商都在 16 位以内时，另用 16 位部分余数的窄通路，每拍生成 8 位商，最多两个执行拍完成。上述执行拍数不含入口操作数暂存级。单项结果缓存按输入值及有符号模式匹配，可复用同一次除法的商和余数。

## ⑥ 访存内部链路

`ifu → icache → axi_master`（只读）与 `lsu → dcache → axi_master`：

```systemverilog
req_valid/req_ready/req_addr[/req_wdata/req_wstrb/req_write] + resp_valid/resp_data
```

- AXI 从机握手后最早下一拍响应，默认延迟 10 拍；地址 4 字节对齐。
- 响应 `resp_valid` 必须是**单拍脉冲**，没有 ready，接收方必须当拍消费。
- LSU 负责有效地址计算、AXI 字地址对齐、store 数据移位/wstrb 和 load 提取/扩展；D-Cache 接收对齐字访问。
- AXI 主控用 16 项来源 FIFO 跟踪在途读请求，I/D 读轮流仲裁，AR 寄存器在反压时保持选中的地址和来源，握手当拍可接收下一笔读；写地址、写数据和写响应各自独立推进。
- LSU 的 16 项 SQ 对每个请求字节选择同地址最新的 store；全部请求字节可用时直接转发。若同字地址有待提交 store，且请求的字节不能全部转发，load 等待。其他字地址可进入 8 项 load 队列。
- D-Cache 为 128 set × 32 word（16 KiB）直接映射、写穿、no-write-allocate；
  16 项写队列允许多个在途写请求，store 命中同时更新数据阵列；MMIO 不缓存。读缺失按关键字优先请求并在关键字返回时响应 load，同时继续填充整行。
- I-Cache 可连续发送一行的 16 个读请求，对 IFU 支持每拍 accept 一个命中请求；
  IFU 内部用 4 项请求 FIFO 保存 PC/预测信息，响应按请求顺序返回。
- 停机约定：向 `0x80000000` 写 32 位（WSTRB=4'hf），WDATA 即返回码。

## ⑦ 分支预测与 I-Cache（A 内部）

### bpred

- BTB + 2-bit BHT，`BPRED_ENTRIES=32`。
- BTB 的 index+tag 覆盖完整 PC，因此非分支指令不会误命中某条分支的 BTB 项。
- BHT 初值 `2'b01`；MSB=1 时预测 taken。
- 查询：IFU 用当前 `fetch_pc` 组合查询 `pred_taken/pred_target`；
  `pred_taken=0` 时 `pred_target = pc+4`。
- 更新：ROB 输出 `branch_update_valid = cdb_hit && cdb.is_branch`；
  顶层用 CDB 的 `pc/correct_pc` 驱动 bpred。当前在执行时更新，通过 ROB 的有效位和 squash mask 过滤已失效分支。

### I-Cache

- `ICACHE_SETS` 和 `ICACHE_LINE_WORDS` 都必须是 2 的幂（当前 64 × 16），
  SRAM 以 index 取整行，word_offset 选择行内指令；`BPRED_ENTRIES` 也建议取 2 的幂。
- 直接映射，64 set × 16 word = 4 KiB；数据阵列用 `sram_fakeram`，
  tag/valid 用触发器。
- 命中：accept 后下一拍返回；命中响应那一拍可以继续 accept 下一个请求。
- 缺失：顺序发起整行 16 个 word 的 AXI 读，完成后返回整行。IFU 每次最多取 4 条，
  IFU 同时保留两条行数据；相邻两行均命中时可以一次跨行取指，组内遇预测跳转则截断。
- flush：放弃当前待返回请求；若正在 refill，继续填完当前行但抑制 `resp_valid`。
- 接口：`fetch_valid/fetch_addr/fetch_ready/resp_valid/resp_data` +
  `mem_req_*/mem_resp_*`，并新增 `flush_t flush` 输入。

## 综合兼容性

课程 AppImage 的 Yosys 0.63 不支持 `module m import cpu_pkg::*; (...)` 这种
模块头 import，也不支持在模块体内使用未限定的 package typedef/enum。OoO RTL 的写法是：

- 每个文件在 module 之前放 `import cpu_pkg::*;`（参数名可直接用）；
- **port 声明和局部变量里的 package 类型必须写全限定名**，如
  `cpu_pkg::dispatch_t`、`cpu_pkg::cdb_t`、`cpu_pkg::opcode_e`；
- enum 字面量写 `cpu_pkg::OP_ADDI`；
- 多路数据包在模块端口按 `logic [LANES-1:0][PACKET_BITS-1:0]` 传输。每个 lane 用常量索引单独赋给标量结构体，再读取字段。包宽由 `cpu_pkg` 的 `$bits` 推导，避免 Yosys 将结构体数组错误展开成单比特信号。

## 集成测试

默认 filelist 选择 `ooo/student_top_ooo.sv` 中的顶层 `student_top`。在仓库根目录运行：

```sh
make test MAX_CYCLES=5000000 LATENCY=10
make perf MAX_CYCLES=5000000 LATENCY=10
make synth MODE=opt
```

在无 FUSE 的系统使用课程 AppImage 时，可先设置 `export APPIMAGE_EXTRACT_AND_RUN=1`。本轮首次集成的 `correctness_pi` 运行 968,502 周期，六项性能测试的 IPC 几何平均约为 1.322。面积和最高频率须使用相同 RTL 的 opt 报告核对。模块级回归的构建方式见 [定向测试说明](../verilog/ooo/tb/README.md)。

上一轮优化配置使用 24 项 RS、8 项 checkpoint 和 16 KiB D-Cache。通用除法每拍处理 8 位商，除数和商都在 16 位以内时使用窄位宽快速通路。在 `LATENCY=10`、`MAX_CYCLES=1000000` 下，19 项正确性程序和 6 项性能程序全部通过，IPC 几何平均为 **1.2935**，`correctness_pi` 用时 **967,722 周期**。相同的默认 opt 综合约束下，总面积为 **41,443.928 µm²**，估算最高频率为 **147.57 MHz**。面积和频率仍未满足 100 分档的 36,000 µm²、300 MHz 要求。

乘除单元入口增加一项可反压的操作数暂存级，暂存时计算除法操作数的绝对值。暂存指令按 ROB squash mask 取消，执行端空闲时移入运算路径，可同拍接收下一条指令。ALU 的左右移位通过位反转共用右移网络。

窄位宽除法通路每拍计算 8 位商，16 位商分两拍完成；中间商和余数复用通用除法寄存器。商不超过 `DIV_BITS_PER_CYCLE` 位的除法仍可在一个执行拍完成。两拍运算之间按原指令的 ROB squash mask 取消；结果寄存器继续支持反压。各 radix-four 级并行判断可减去的除数倍数，并用互斥选择信号组合余数，缩短级联选择路径。外部握手与结果格式不变，运算延迟允许变化。

各 ALU 的分支指令和 ALU0 的低位乘法使用一项操作数暂存级，普通算术/逻辑运算仍为单拍。待执行的暂存指令优先使用结果寄存器，普通运算在该项腾空后接收；暂存级可背靠背接收，并按 ROB squash mask 取消。分支比较、目标地址计算和预测校验均使用暂存的操作数及预测信息。LSU 入口同样增加一项可反压、可取消的指令暂存级，将 RS 选择/读寄存器与地址计算/转发比较分开。store 的第二操作数若在暂存期间才由 CDB 广播，暂存级会旁路并保存数据，确保进入 store 队列时不漏掉唤醒。

RS 的 ALU0 仍按轮转顺序选择普通指令或低位乘法；其余 ALU 根据普通指令的轮转排位并行选择。排位由饱和的温度码前缀计数计算，保持原先的指令选择次序，避免四个优先选择器串联。

当前频率优化配置在 `LATENCY=10`、`MAX_CYCLES=5000000` 下通过全部 19 项正确性程序及 6 项性能程序，IPC 几何平均为 **1.1436**，`correctness_pi` 用时 **1,703,785 周期**。同一 RTL 使用默认约束（目标周期 2 ns、输入驱动 INVx1、输出负载 5 fF）执行 opt 综合，总面积为 **34,880.655 µm²**（含 **6,879.707 µm²** SRAM），估算最高频率为 **358.42 MHz**，最小时钟周期为 **2.7900 ns**。三项数值满足 36,000 µm²、1.0985、300 MHz 的门槛。2 ns 是综合目标，估算频率仍由实际最小时钟周期决定。

本次优化前参考配置的面积为 34,442.118 µm²、估算频率 240.32 MHz、IPC 1.2463。当前配置用较长的分支、乘法和访存延迟换取较短的时钟周期，普通算术/逻辑指令仍保持单拍执行。除整机回归外，还通过乘除法、ALU、LSU 的反压与取消专项检查，3,584 个指令/边界值检查，以及新旧 RS 选择逻辑 6,000 拍随机对照。
