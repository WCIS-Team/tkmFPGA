# PL 侧：不重做，直接用 `../pl_eth_psgem1_emio/`

路线 1（PS 做协议）的 **PL 侧已有一份完整实现**，本目录不复制、不改动它：

| 要看什么 | 去哪 |
|---|---|
| 整个 A2 路线脚本与改动快照 | [`../pl_eth_psgem1_emio/README.md`](../pl_eth_psgem1_emio/README.md) |
| PS7 开 GEM1+EMIO、装 `GMII_to_RGMII`、顶点透传 | 同目录 `tcl/stage3_apply_save.tcl`、`stage9b_mdio_ext.tcl` |
| 顶层 RTL 透传三件套 | 同目录 `rtl_a2_patched/` |
| XDC 正本 | 同目录 `xdc/pl_eth_routeA.xdc` |
| 顶层综合结果（0 Errors） | 同目录 `tcl/stage13_launch_synth.tcl` |

## 本目录在 PL 侧唯一新增的约定

只有一条：**PL 除了 A2 的以太网口，还要有一条把编码后数据写进 PS DDR 的 AXI HP 通路**。
这条通路现役视频链已经有（PLIN 工程里 ImageMake 写 PL DDR / PS DDR，见 wiki
`PS主PL从_AXI数据通路手册.md` §4.5 路 A/B），**具体用哪个 HP 口、写哪段物理地址、
DMA 完成怎么通知 PS（UIO 中断还是轮询寄存器）都要按实际工程确认**，本目录不臆测。

## 不要做的事

- 不要在 PL 里重写 MAC（`PL网口bring-up与GEM1EMIO.md` §715：工作量放大一个量级）
- 不要把 `plnet_tx/` 的软 MAC 和 A2 的 GEM1 同时接同一颗 PHY——两条路线互斥
- 不要把现役 A2 的脚本复制进本目录——直接从 `../pl_eth_psgem1_emio/` 调用
