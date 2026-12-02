# plnet_ps — 路线 1：数据丢给 PS，PS 做协议 + 零拷贝

这是"不在 PL 打包网络协议"那条路的实现目录。和
[`../plnet_tx/`](../plnet_tx/README.md) 的关系：**两条都留、互不覆盖**。

| | `plnet_tx/` | `plnet_ps/`（本目录） |
|---|---|---|
| 谁打包协议 | PL（分片/CRC/MAC/FCS，8 个 RTL） | **PS**（Linux TCP 栈 + HTTP raw 协议） |
| MAC | PL 软 MAC（自写） | **PS 硬核 GEM1**（现成） |
| 数据路径 | PL → PHY → 网线 | PL → PS DDR → PS socket → GEM1 → PHY → 网线 |
| 状态 | 四项离线验证 PASS | **框架**；零拷贝那一跳待板实测 |

决策正本：wiki `D-1796132629`。

## 目录

| 路径 | 内容 | 状态 |
|---|---|---|
| `实现说明.md` | **详细实现文档**：完整数据流、现成件盘点、零拷贝两条路、框架 API、待验清单 | 本目录正本 |
| `ps/zero_copy_sender.h/.c` | PS 侧零拷贝发送框架：`mmap` PL-DMA 缓冲、`sendmsg` 多 iovec 提交（像素不复制） | 框架，未在板编译 |
| `board/README.md` | PL 侧契约：直接指向现成的 `../pl_eth_psgem1_emio/`，不重做 A2 | 索引 |

## PL 侧在哪

**不在这里**，在 [`../pl_eth_psgem1_emio/`](../pl_eth_psgem1_emio/README.md)——
A2 路线（PS GEM1 EMIO + GMII_to_RGMII + 顶层透传）已经做完，顶层综合 0 Errors，
只差位流和上板。本目录不复制它。

## PS 侧现成件

- 协议正本：`../fmql30tai-sdi-npu-face-recognition/FMQL30TAI-Install/source/lan_stream/PROTOCOL.md`
  （HTTP POST `/api/frame`，body = 4B JSON 长度 + JSON + 像素）
- 现役发送器：同目录 `include/wcis_raw_publisher.hpp`（TCP `send_all` 四次发）
- 本目录框架把它改成 `sendmsg` 一次提交，像素指向 PL-DMA 映射区，不在用户态复制

## 诚实边界

- **零拷贝的那一跳没在板上验过**：PL 写 PS DDR 的物理地址、`/dev/mem` mmap 是否被
  这块板内核允许、DMA 完成怎么通知 PS——全是板相关，wiki `我方在板外设.md` 记过
  "厂商 V4L2 未暴露 EXPBUF"，所以 dma_buf 那条路大概率走不通。
- **现役 VPU 链**（`VPU串流直播SOP.md`）是 CPU JPEG、非零拷贝，不是本目录的成品。
- 本框架**未在 aarch64 交叉编译过**（本机有交叉工具链在 `D:\yzd\tools\cross\`，
  但那是校机；本轮没做）。要用的话先按 `实现说明.md` §4 的清单逐项上板验。
