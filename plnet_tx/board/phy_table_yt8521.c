/*
 * phy_table_yt8521.c -- Layer 2 board adapter PHY init TEMPLATE (Clause-22).
 *
 * This is the ONLY board-specific software: it calls the portable PS helper's
 * MDIO API (../ps/plnet_ctl.h). Copy into your board app and fill in the SPOTs
 * from the PHY datasheet. The Layer-1 core and plnet_ctl do NOT change.
 *
 * The sequence below follows the board's hard-won lesson: READ THE PHY ID
 * FIRST and fail closed. On the FMQL30TAI board an earlier flow assumed a
 * YT8521, got "Expected YT8521 PHY not found", and the whole link was rolled
 * back. Never skip the ID check.
 *
 * Build: alongside plnet_ctl.c, e.g.
 *   gcc -c phy_table_yt8521.c -I../ps
 */
#include <stdint.h>
#include <stdio.h>
#include "plnet_ctl.h"

/* SPOT 1: PHY address on the board's MDIO bus (0..31), from schematic. */
#define BOARD_PHY_ADDR      0x01
/* SPOT 2: expected ID from PHY datasheet (reg2<<16 | reg3), masked as needed. */
#define YT8521_ID_EXPECT    0x00000000u   /* TODO: fill from YT8521 datasheet */
#define YT8521_ID_MASK      0xFFFFFFFFu   /* SPOT 2: usually 0xFFFFFFF0 */

/* SPOT 3: BMSR link-up bit and aneg control/ advertise values from datasheet. */
#define BMSR_LINK           (1u << 2)
#define BMCR_RESET          (1u << 15)
#define BMCR_ANEG_EN        (1u << 12)
#define ANAR_ADV_1000_FULL  (1u << 9)
#define ANAR_ADV_100_FULL   (1u << 7)
#define ANAR_ADV_10_FULL    (1u << 5)

static int mdio_wait(plnet_ctl *c, uint8_t phy, uint8_t reg,
                     uint16_t mask, uint16_t want, int tries)
{
    uint16_t v;
    for (int i = 0; i < tries; i++) {
        if (plnet_ctl_mdio_read(c, phy, reg, &v) == 0 && ((v & mask) == want))
            return 0;
    }
    return -1;
}

/* Returns 0 on success, <0 on failure. Call AFTER plnet_ctl_open/probe and
 * BEFORE plnet_ctl_set_enable. */
int board_phy_init(plnet_ctl *c)
{
    uint8_t p = BOARD_PHY_ADDR;
    uint16_t id_hi, id_lo;
    uint32_t id;

    /* 1. Read PHY ID (regs 2/3) and fail closed if it does not match. */
    if (plnet_ctl_mdio_read(c, p, 2, &id_hi) != 0 ||
        plnet_ctl_mdio_read(c, p, 3, &id_lo) != 0) {
        fprintf(stderr, "[phy] MDIO read failed -- check MDC/MDIO wiring and VCCO\n");
        return -1;
    }
    id = ((uint32_t)id_hi << 16) | id_lo;
    if ((id & YT8521_ID_MASK) != (YT8521_ID_EXPECT & YT8521_ID_MASK)) {
        fprintf(stderr, "[phy] Expected YT8521 ID 0x%08x, got 0x%08x -- ABORT\n",
                YT8521_ID_EXPECT, id);
        return -1; /* board lesson: do NOT proceed on wrong PHY */
    }
    printf("[phy] ID 0x%08x OK\n", id);

    /* 2. Soft reset, wait for self-clear. */
    if (plnet_ctl_mdio_write(c, p, 0, BMCR_RESET) != 0) return -1;
    if (mdio_wait(c, p, 0, BMCR_RESET, 0, 100) != 0) {
        fprintf(stderr, "[phy] soft reset did not self-clear\n");
        return -1;
    }

    /* 3. SPOT 3: advertise / force speed+duplex per datasheet. Example: aneg. */
    if (plnet_ctl_mdio_write(c, p, 4,
                             ANAR_ADV_1000_FULL | ANAR_ADV_100_FULL |
                             ANAR_ADV_10_FULL) != 0) return -1;
    if (plnet_ctl_mdio_write(c, p, 0, BMCR_ANEG_EN) != 0) return -1;

    /* 4. Wait for link up (BMSR reg 1). */
    if (mdio_wait(c, p, 1, BMSR_LINK, BMSR_LINK, 200) != 0) {
        fprintf(stderr, "[phy] link never came up\n");
        return -1;
    }
    printf("[phy] link up\n");

    /* 5. SPOT 4: RGMII TX/RX delay, if the PHY needs it. Many PHYs put these
     * in extended pages: write page-select reg 0x1F first. CRITICAL: the
     * plnet_rgmii_tx_serdes.v adapter requires PHY TX delay = 0 (single-side);
     * if you enable delay here, disable it in the PL serdes instead. */
    /* plnet_ctl_mdio_write(c, p, 0x1F, 0x0000);  // select page 0 */
    /* plnet_ctl_mdio_write(c, p, 0xXX, 0xYYYY);  // SPOT 4: from datasheet */

    return 0;
}
