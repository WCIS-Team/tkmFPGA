/* plnet_ctl.h -- portable PS-side control for the plnet_tx PL IP core.
 *
 * Layer 3 of the generic PL net-port design: configuration + status only.
 * The receive/reassembly/web path is deliberately NOT here (that belongs to the
 * board's own application); this module just brings the transmitter up.
 *
 * Two access back-ends:
 *   - /dev/mem  (default; needs the physical AXI-Lite base address)
 *   - UIO       (set PLNET_USE_UIO at build time; maps /dev/uioN)
 *
 * A third, host-only back-end exists for the software-in-the-loop harness:
 *   - fake regs (set PLNET_FAKE_REGS at build time; the register window is a
 *     plain heap array, so plnet_ctl_selftest.c runs on a PC with no board)
 *
 * The register map mirrors rtl/plnet_reg_bank.v exactly. Everything is 32-bit
 * little-endian MMIO.
 */
#ifndef PLNET_CTL_H
#define PLNET_CTL_H

#include <stdint.h>

/* Size of the fake register window used by PLNET_FAKE_REGS builds. */
#ifdef PLNET_FAKE_REGS
#include <stddef.h>
#define PLNET_FAKE_MAP_BYTES 0x1000u
#endif

/* Register offsets (bytes) -- keep in sync with rtl/plnet_reg_bank.v */
#define PLNET_REG_ID          0x00u
#define PLNET_REG_VERSION     0x04u
#define PLNET_REG_CAPABILITY  0x08u
#define PLNET_REG_CONTROL     0x0Cu
#define PLNET_REG_STATUS      0x10u
#define PLNET_REG_GEOMETRY_W  0x14u
#define PLNET_REG_GEOMETRY_H  0x18u
#define PLNET_REG_SESSION     0x1Cu
#define PLNET_REG_SRC_MAC0    0x20u
#define PLNET_REG_SRC_MAC1    0x24u
#define PLNET_REG_DST_MAC0    0x28u
#define PLNET_REG_DST_MAC1    0x2Cu
#define PLNET_REG_ETH_TYPE    0x30u
#define PLNET_REG_CHUNK       0x34u
#define PLNET_REG_WDOG_PERIOD 0x38u
#define PLNET_REG_WDOG_CNT    0x3Cu
#define PLNET_REG_FRAME_CNT   0x40u
#define PLNET_REG_PKT_CNT     0x44u
#define PLNET_REG_ABORT_CNT   0x48u
#define PLNET_REG_ERR         0x4Cu
#define PLNET_REG_MDIO_CMD    0x50u
#define PLNET_REG_MDIO_DATA   0x54u
#define PLNET_REG_MDIO_STATUS 0x58u

#define PLNET_ID_MAGIC        0x504C4E54u   /* "PLNT" */

/* CONTROL bits */
#define PLNET_CTRL_EN         0x1u
#define PLNET_CTRL_WDOG_EN    0x2u

/* STATUS bits */
#define PLNET_ST_BUSY         0x1u
#define PLNET_ST_WDOG         0x2u
#define PLNET_ST_CONF_ERR     0x4u
#define PLNET_ST_UNDERFLOW    0x8u
#define PLNET_ST_PROTOCOL_ERR 0x10u

/* ERR bits */
#define PLNET_ERR_PROTOCOL    0x1u
#define PLNET_ERR_CONF        0x2u
#define PLNET_ERR_WDOG        0x4u
#define PLNET_ERR_UNDERFLOW   0x8u

/* CAPABILITY bits */
#define PLNET_CAP_UDP         0x1u
#define PLNET_CAP_MDIO        0x2u
#define PLNET_CAP_RGMII       0x4u
#define PLNET_CAP_WDOG        0x8u

/* MDIO_CMD bit fields */
#define PLNET_MDIO_GO         0x80000000u
#define PLNET_MDIO_READ       0x40000000u
#define PLNET_MDIO_PHY_SHIFT  25
#define PLNET_MDIO_REG_SHIFT  20

typedef struct plnet_ctl {
    volatile uint32_t *regs;   /* mapped register window */
    void              *map;    /* mmap base (for munmap) */
    size_t             map_len;
    int                fd;     /* /dev/mem or /dev/uioN */
    uint16_t           width, height;
    uint32_t           session;
    uint16_t           eth_type, chunk;
} plnet_ctl;

/* Open the register window. base is the physical AXI-Lite address (ignored for
 * UIO, which uses the uio device's own mapping). Returns 0 on success. */
int  plnet_ctl_open(plnet_ctl *c, uintptr_t base);
void plnet_ctl_close(plnet_ctl *c);

/* Read/verify the identity registers; returns 0 if ID matches. */
int  plnet_ctl_probe(plnet_ctl *c, uint32_t *version, uint32_t *capability);

/* Program the configuration (must be called while disabled). */
int  plnet_ctl_configure(plnet_ctl *c, uint16_t width, uint16_t height,
                         uint32_t session, const uint8_t src_mac[6],
                         const uint8_t dst_mac[6], uint16_t eth_type,
                         uint16_t chunk);

/* Enable/disable the transmitter; wdog_period 0 disables the watchdog. */
int  plnet_ctl_set_enable(plnet_ctl *c, int on, uint32_t wdog_period);

/* Read the status word (PLNET_ST_*). */
uint32_t plnet_ctl_status(plnet_ctl *c);

/* Clause-22 MDIO transaction through the PL master. Returns 0 on success. */
int  plnet_ctl_mdio_write(plnet_ctl *c, uint8_t phy, uint8_t reg, uint16_t val);
int  plnet_ctl_mdio_read (plnet_ctl *c, uint8_t phy, uint8_t reg, uint16_t *val);

/* Counters. */
void plnet_ctl_stats(plnet_ctl *c, uint32_t *frames, uint32_t *packets,
                     uint32_t *aborts);

#endif /* PLNET_CTL_H */
