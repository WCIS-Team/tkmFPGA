# plnet_tx —— 通用 PL 网口出数 IP 核

把 PL 侧的字节流（典型是 JPEG 帧）直接封成以太网帧打出去，**不经过 PS**。换板只改一层薄适配，核本身不动。默认裸 L2 `0x88B5`，保留 UDP 开关。

- 设计正本（为什么这么做、和方案 A/B/C 的关系）：`wiki/20_项目/WCIS/FPGA工程/PL网口裸L2综合方案.md`
- 可行性与时序实测：`wiki/90_归档/WCIS/PL网口方案C可行性研究.md`
- 每板适配契约：`board/README.md`

## 目录

| 路径 | 是什么 |
|---|---|
| `实现说明.md` | **详细实现文档**：数据流、逐模块内部、WJP1 字节级契约、寄存器表、验证链、限制 |
| `rtl/plnet_tx_core.v` | 顶层：单 125 MHz 时钟，串起寄存器组、分片器、载荷 FIFO、MAC、MDIO |
| `rtl/plnet_frame_frag.v` | WJP1 分片器：字节流 → 40 B 头 ＋ ≤1400 B 载荷；CRC32；START/END/ABORT |
| `rtl/plnet_mac_tx.v` | GMII 以太网发送：MAC 头、可选 IPv4/UDP、自算 FCS、IFG |
| `rtl/plnet_reg_bank.v` | AXI4-Lite 控制/状态寄存器（见下表） |
| `rtl/plnet_sync_fifo.v` | 单时钟**真 FWFT** FIFO（无排空气泡，GMII 连续发送的前提） |
| `rtl/plnet_crc32.v` | 反射 CRC-32（poly 0xEDB88320，1 字节/拍，不做终反相） |
| `rtl/plnet_mdio_master.v` | Clause-22 MDIO 主机（自 `wcis_mdio_clause22` 搬来） |
| `rtl/plnet_rgmii_tx_serdes.v` | 可选 RGMII 适配（5×OSERDESE2 4:1 DDR）；**候选，未板级认证** |
| `sim/gen_test_jpeg.py` | 生成 192×108 测试帧 + 配置 |
| `sim/tb_plnet_tx.v` | 自检 testbench：AXI 配置 → 灌流 → 抓 GMII |
| `sim/plnet_ref_check.py` | 用**真实** `pl_jpeg_protocol.Reassembler` 逐包重建比对 |
| `sim/run_sim.sh` | 一条命令跑完 生成→仿真→自检（iverilog） |
| `sim/run_sim_xsim.ps1` | 同上，Windows + Vivado xsim 入口 |
| `sim/run_sim_udp.ps1` | **USE_UDP=1** IPv4/UDP 路径自检（xsim，`-d TB_USE_UDP`） |
| `ps/plnet_ctl.c/.h` | PS 侧：mmap / UIO / **假寄存器**三后端；配置 + MDIO PHY 初始化 + 状态轮询 |
| `ps/plnet_ctl_selftest.c` | **软件在环自测**（35 项）：ID 校验/配置顺序/EN 锁存/MDIO 超时，主机可跑 |
| `ps/Makefile` | `make`（host）/ `make CROSS=aarch64-...`（板端）/ `make selftest`（自测） |
| `scripts/synth_plnet.tcl` | xc7z030ffg676-2 OOC 综合布线，WNS/WHS 硬门禁 |
| `scripts/package_ip.tcl` | 打包成 `.xcix` IP |
| `board/README.md` | Layer 2：wrapper/PLL/XDC/PHY 表怎么写 |
| `board/example_adapter.v/.xdc`、`phy_table_yt8521.c` | **可复制的板级适配层样例**（wrapper 已编译通过；XDC/PHY 表填 SPOT 即可） |

## 数据流

```
s_axis_*（8-bit 字节流，tsof=帧首，tlast=帧尾）
   │
   ▼
plnet_frame_frag ──WJP1 包──► payload FIFO（9-bit = {last,byte}）
   │                              │
   │                              ▼
   │                         plnet_mac_tx ──► gmii_txd/tx_en/tx_er
   │
   └─ 每个包：40 B WJP1 头 + ≤chunk 字节载荷
```

一帧 JPEG 被切成若干包：中间包 `CHUNK_BYTES` 字节（默认 1400），首包带 START，末包带 END 且 `total`＝整帧长度。`abort_frame` 会发一个 `count=0` 的 ABORT 包再丢弃后续。

## 端口（`plnet_tx_core`）

| 组 | 端口 | 说明 |
|---|---|---|
| 时钟 | `clk`, `reset` | 单时钟 125 MHz；`reset` 高有效，建议异步置位同步释放 |
| AXI4-Lite | `s_axi_awaddr[15:0]`, `awvalid/awready`, `wdata[31:0]`, `wvalid/wready`, `bvalid/bready`, `araddr[15:0]`, `arvalid/arready`, `rdata[31:0]`, `rvalid/rready` | 32-bit，字节地址见寄存器表 |
| AXI4-Stream 入 | `s_axis_tdata[7:0]`, `tvalid`, `tready`, `tlast`, `tsof`, `s_frame_id[31:0]` | `tsof` 标帧首（首字节），`tlast` 标帧尾（末字节）；帧号透传到 WJP1 `frame_id` |
| GMII 出 | `gmii_txd[7:0]`, `gmii_tx_en`, `gmii_tx_er` | 125 MHz，直接接 PHY（RGMII 走 serdes 适配） |
| MDIO | `mdc`, `mdio_out`, `mdio_tristate`, `mdio_in` | `mdio_out`＋`mdio_tristate` 驱动一个三态 buffer 到 PHY 的 MDIO |
| 诊断 | `tx_underflow`, `wdog_stall`, `busy`, `frames_done`, `packets_sent`, `frames_aborted` | 直读或经寄存器读 |

## 参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `CHUNK_BYTES` | 1400 | 每包载荷上限；**运行时可经 0x34 改**；必须 ≤ FIFO 深度 |
| `IMAGE_WIDTH` / `IMAGE_HEIGHT` | 1920 / 1080 | 写进 WJP1 头的几何；可经 0x14/0x18 覆盖 |
| `MAX_FRAME_BYTES` | 8 MiB | 单帧上限，超了发 ABORT |
| `USE_UDP` | 0 | 0＝裸 L2 `0x88B5`；1＝IPv4/UDP |
| `ETH_TYPE` | 0x88B5 | 裸 L2 的 ethertype |
| `IFG_BYTES` | 12 | 帧间空闲字节数 |
| `HAS_MDIO` / `HAS_RGMII` / `IFG_BYTES` | 1/0/12 | 缩减可选逻辑用 |

## 寄存器映射（AXI4-Lite，字节地址）

| 地址 | 名 | 读写 | 说明 |
|---|---|---|---|
| 0x00 | ID | RO | `0x504C4E54`（"PLNT"），PS 先校验这个 |
| 0x04 | VERSION | RO | `(major<<16)|minor`，v1 = 0x00010000 |
| 0x08 | CAPABILITY | RO | bit0 UDP，bit1 MDIO，bit2 RGMII，bit3 WDOG |
| 0x0C | CONTROL | RW | bit0 EN，bit1 WDOG_EN |
| 0x10 | STATUS | RO | bit0 BUSY，bit1 WDOG，bit2 CONF_ERR，bit3 UNDERFLOW，bit4 PROTOCOL_ERR |
| 0x14 | GEOMETRY_W | RW | 宽（**EN 后只读**） |
| 0x18 | GEOMETRY_H | RW | 高（**EN 后只读**） |
| 0x1C | SESSION | RW | 会话号，非 0（**EN 后只读**） |
| 0x20/0x24 | SRC_MAC0/1 | RW | 源 MAC（**EN 后只读**） |
| 0x28/0x2C | DST_MAC0/1 | RW | 目的 MAC（**EN 后只读**） |
| 0x30 | ETH_TYPE | RW | 裸 L2 的 ethertype（**EN 后只读**） |
| 0x34 | CHUNK_BYTES | RW | 每包载荷（**EN 后只读**） |
| 0x38 | WDOG_PERIOD | RW | 看门狗周期（拍）；0 停用；运行中可改 |
| 0x3C | WDOG_CNT | RO | 看门狗计数 |
| 0x40 | FRAME_CNT | RO | 完成帧数 |
| 0x44 | PKT_CNT | RO | 发出包数 |
| 0x48 | ABORT_CNT | RO | 中止帧数 |
| 0x4C | ERR | RO | bit0 PROTOCOL，bit1 CONF，bit2 WDOG，bit3 UNDERFLOW |
| 0x50 | MDIO_CMD | RW | bit31 go，bit30 read，[29:25] phy，[24:20] reg |
| 0x54 | MDIO_DATA | RW | 写数据；读结果 |
| 0x58 | MDIO_STATUS | RO | bit0 busy，bit1 done，bit2 error |

**配置锁存**：EN 置 1 后，几何/会话/MAC/ethertype/chunk 变为只读，防止运行时被改。要改先关 EN（`plnet_ctl_configure` 会先检查并拒绝）。

## WJP1 契约（与 `pl_jpeg_protocol.py` 逐字节一致）

40 字节大端头：`"WJP1"`、version=1、flags、0、HEADER_BYTES=40、session_id、frame_id、packet_offset、packet_total、count、width、height、0,0、packet_crc、`"JPEG"`。常量 `CHUNK=1400`，`flags` 的 `START=1, END=2, ABORT=4`，`packet_crc = zlib.crc32(chunk)`。判据：`offset % CHUNK == 0`；非末包 `total==0 and count==CHUNK`；末包 `total == offset+count`；`START == (offset==0)`。

## 怎么验证（离线，无板也能做）

> **当前状态（2026-12-01）**：**四项离线验证全部实跑通过**（Vivado 2018.3.1 + MinGW gcc 16.2.0）：①xsim RTL 仿真（裸 L2 ＋ `USE_UDP=1` 双路径）、②`xc7z030ffg676-2` 125 MHz 综合布线、③IP 打包、④**PS 软件在环**（35 检查/0 失败）。实测：2 WJP1 包/2449 字节逐字节一致；WNS=+3.203 ns、WHS=+0.090 ns（0 failing endpoints）；`plnet_tx_core.xcix` 生成且 integrity 通过。**全部板级项未测**（无板）。详见 wiki `D-1796055491`、`D-1796068416`。

### 1. 仿真（需要 iverilog 或 xsim）
```bash
cd repos/tkmFPGA/plnet_tx/sim
./run_sim.sh            # iverilog 路线：生成测试帧 → 跑 tb → 自检
# 或（Windows + Vivado xsim，无 iverilog 时）：
powershell -ExecutionPolicy Bypass -File run_sim_xsim.ps1 `
    -VivadoBin "S:\apps\Xilinx\Vivado\2018.3\bin" -WorkDir "S:\work\WCIS\workenv\plnet_tx_xsim"
```
判据：末尾打印 `[PASS] ... bit-exact`，退出码 0。`plnet_ref_check.py` 会把抓到的 GMII 帧按 L2 剥离、验 FCS、逐包喂给**真实**的 `pl_jpeg_protocol.Reassembler`，最后与原帧逐字节比对。

### 2. 时序（需要 Vivado）
```bash
vivado -mode batch -source scripts/synth_plnet.tcl
```
判据：`build/synth/TIMING_PASS.txt` 存在（内含 WNS/WHS/PART/CLK_PERIOD）+ `build/synth/timing_summary.rpt` 里 Setup/Hold 各 0 failing endpoints。脚本自身在 WNS 或 WHS 为负时 `exit 1`；注意 Vivado 2018.3 在本机关闭时偶发 `EXCEPTION_ACCESS_VIOLATION` 导致进程 exit 1（发生在 TCL 打印 PASS **之后**），所以判过以 `TIMING_PASS.txt` 为准，别只看退出码。

### 3. IP 打包（需要 Vivado）
```bash
vivado -mode batch -source scripts/package_ip.tcl
```
判据：`build/ip/plnet_tx_core.xcix` 生成。

### 4. PS 软件在环（主机可跑，不需要板）
```bash
cd ps && make selftest        # 或手动：gcc -DPLNET_FAKE_REGS -o st plnet_ctl.c plnet_ctl_selftest.c
```
`-DPLNET_FAKE_REGS` 把寄存器窗口换成堆内存，`plnet_ctl_selftest.c` 注入假 ID / 假 MDIO 行为，
验证 ID 校验、配置顺序（EN 后配置被拒、session=0 被拒）、EN 锁存、MDIO 超时与错误、寄存器值。
判据：末行 `RESULT: PASS`，退出码 0（35 项检查，当前 0 失败）。

## 留待有板才能验证（离线不可证，别当成已验）

- **PHY 协商与链路**：PHY ID 读得到、link 起得来、1G/100M 实际速率。
- **VCCO 与电平**：目标 Bank 的 VCCO 是否满足 1G 要求（FMQL30TAI Bank13 未证；3.3 V ⇒ 只能 ~100 M）。
- **吞吐与延迟**：1080p30 ≈ 71–73 Mbps（约 100M 全双工的 78%）；复杂帧 400–500 KB 会冲垮 100M，**必须 1G**。
- **板级管脚/时钟**：PLL 出 125 MHz（RGMII 另需 250 MHz）、XDC 管脚正确。
- **RGMII serdes**：`plnet_rgmii_tx_serdes.v` 未在板上跑过，属候选；PHY TX delay 必须为 0。
- **接收 + 网页播放**：不在本 IP 范围（属于板应用：`AF_PACKET` 收 → `Reassembler` → `/stream.mjpg`）。

## 设计约束（踩过的坑，别重犯）

1. **不要**把慢速控制位组合地扇出到高扇出 CE。方案C 可行性研究里 150 MHz 域 −0.140 ns 的根因是 `encoder/recover_reg → FIFO → packetizer count/malformed_input → crc_reg[*] CE` 一条跨模块路径（5 级 LUT、布线 92.98%）。
2. **不要**用 `-directive Explore` 救（实测更差：−0.683 ns）。
3. **不要**靠"加一级寄存器"绕（实测更差：−0.999 ns、67 个端点）。
4. FIFO 必须是**真 FWFT**（无气泡）：MAC 在 PAYLOAD 每拍 `fifo_m_ready=1`，一拍气缸就会打 ER 毁整帧。
5. `CHUNK_BYTES ≤ FIFO 深度`，否则分片器会等一个永远填不满的 chunk 而挂死。
