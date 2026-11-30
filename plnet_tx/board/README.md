# Layer 2：每板适配层（唯一板相关部分）

`rtl/` 里的核是板无关的。换一块板，**只需要动这一层**：一个薄 wrapper、一个 PLL、一份 XDC、一份 Clause-22 PHY 配置表。核本身、PS 辅助（`ps/`）、寄存器映射、WJP1 契约都不动。

**本目录的样例（换板起点，复制后填 `SPOT` 标记处）**：

| 文件 | 作用 | 验证状态 |
|---|---|---|
| `example_adapter.v` | 薄 wrapper：本地同步复位、时钟/输入 CDC 接入点、核实例化、GMII/MDIO 接口（不含厂商原语） | **xsim 2018.3 编译通过** |
| `example_adapter.xdc` | 管脚/IO 标准/时钟/输出延迟模板，关键值全部标 `SPOT` | 模板，值须按板填 |
| `phy_table_yt8521.c` | Clause-22 PHY 初始化序列样例（读 ID→软复位→自协商→等 link），含"读不到 ID 就中止"的板上教训 | 静态检查通过（本机无 gcc） |

`SPOT 1..4` 对应下面 §1 的四个板相关点。

```
        ┌─────────────────── 每板新建，只此一处 ───────────────────┐
视频/字节流 ──► wrapper.v ──► plnet_tx_core ──► GMII/RGMII ──► PHY  ──► 网口
        │   ＋ PLL（板时钟 → 125 MHz）                              │
        │   ＋ XDC（管脚/IO 标准/时序）                              │
        │   ＋ PHY 表（Clause-22 寄存器序列，MDIO 由核的 master 驱动）│
        └──────────────────────────────────────────────────────────┘
```

## 1. wrapper 要做的事

1. **时钟**：给核一个稳定的 `clk`。默认设计点 125 MHz（`CLK_PERIOD=8.000 ns`）。
   - GMII 直连：PHY 的 GTX_CLK/RX_CLK 域 125 MHz。
   - 若用 `plnet_rgmii_tx_serdes.v`：需要 250 MHz（CLK）＋ 125 MHz（CLKDIV），两路同源、板级 PLL 出。
2. **复位**：异步置位、同步释放，且**每个子块本地同步**（不要把一颗全局复位扇出到数据通路——方案C 可行性研究里 150 MHz 域 −0.140 ns 的根因就是跨模块高扇出复位/使能树；`-directive Explore` 与"加一级寄存器"两种修法实测都更差）。
3. **输入侧**：把视频/字节流整理成 `s_axis_*`（8-bit、`tsof` 标帧首、`tlast` 标帧尾、`s_frame_id` 给帧号）。若是 150 MHz 视频域，**CDC 放在 wrapper 里**（核是单时钟 125 MHz）。
4. **输出侧**：`gmii_txd/tx_en/tx_er` 接 PHY（RGMII 则先进 serdes 适配）；`mdc/mdio_out/mdio_tristate/mdio_in` 接 PHY 的 MDC/MDIO（`mdio_out`＋`mdio_tristate` 驱动一个三态 buffer）。
5. **AXI4-Lite**：把核的 `s_axi_*` 接到 PS 的 M_AXI_GP（或 AXI interconnect）。PS 侧用 `ps/plnet_ctl.c` 访问。

## 2. XDC 要写什么

- `create_clock` 给板时钟与 PLL 输出；GMII 的 TX 管脚 `set_output_delay`（参照 `plnet_rgmii_tx_serdes.v` 头注里的实测值：RGMII TX setup +0.326 / hold +0.351，是 方案C 可行性研究在 xc7z030 上的数）。
- **RGMII 必须确认 PHY 的 TX delay**：`plnet_rgmii_tx_serdes.v` 是"候选、未板级认证"，**要求 PHY 侧 TX delay 配置为 0**，delay 由 PL 的 ODDR/OSERDES 负责；若 PHY 自带 delay，会双重延迟导致采样错。
- IO 标准与 Bank VCCO 匹配。**已知坑**：FMQL30TAI 的 Bank13 VCCO 未证；若为 3.3 V，则该组只能跑 ~100 M（1G 需要 1.8/2.5 V 的 RGMII 电平与对应 VCCO）。换板时必须先确认目标 Bank 的 VCCO 与 1G 电平要求。

## 3. PHY 配置表（Clause-22）

核里已带 `plnet_mdio_master.v`（标准 Clause-22，`HALF_PERIOD=25` 时 MDC≈2 MHz）。每块板的 PHY 不同，**只需在 PS 侧或 wrapper 里按 PHY 型号写一张寄存器序列**，通过 `PLNET_REG_MDIO_CMD/DATA/STATUS` 下发（见 `ps/plnet_ctl.h` 的 `plnet_ctl_mdio_write/read`）。

典型序列（以 YT8521 为例，具体地址/值按 PHY 手册）：
1. 读 PHY ID（reg 2/3）确认型号——**读不到就别继续**（板上实测过"Expected YT8521 PHY not found"导致整条链路回滚）。
2. 软复位（reg 0 bit15），等自清。
3. 配置自协商 / 强制速率 / 双工（reg 0、reg 4、reg 9 等，按型号）。
4. 读 BMSR（reg 1）等 link up。
5. 可选：RGMII TX/RX delay 寄存器（很多 PHY 用扩展寄存器页，需先写 reg 0x1F 选页）。

**这一层的验收判据**：`plnet_ctl_mdio_read(phy, 2/3)` 能读出与丝印一致的 PHY ID，且 link 位起来。读不到 = 适配层没做对，不是核的问题。

## 4. 换板检查清单

- [ ] 目标 Bank 的 VCCO 与 PHY 接口电平一致（1G 需 1.8 V 或 2.5 V，见上）
- [ ] PLL 能出 125 MHz（RGMII 另需 250 MHz）
- [ ] 复位是"异步置位/同步释放"，且子块本地同步，无全局高扇出复位树
- [ ] 150 MHz 视频域 → 125 MHz 核的 CDC 在 wrapper 里
- [ ] RGMII 的 TX delay 只由一侧负责（PL 或 PHY，不能两边都开）
- [ ] PHY ID 读得到、link 起得来
- [ ] `python3 sim/plnet_ref_check.py` 在换板前先用仿真 PASS 过一次（核没改就不用重跑）

## 5. 不在这一层的东西

- 接收/重组/网页播放：属于板自己的应用（PS 侧 `AF_PACKET` 收 0x88B5 → 剥 14 B L2 ＋ 40 B WJP1 → `Reassembler` → `/stream.mjpg`）。本 IP 只负责"发得对"，不负责"收和播"。
- 视频编码（JPEG/H.264）：上游模块的事。
- 时序收敛策略：见 `scripts/synth_plnet.tcl` 头注（不要用 `-directive Explore`，不要靠加寄存器绕高扇出）。
