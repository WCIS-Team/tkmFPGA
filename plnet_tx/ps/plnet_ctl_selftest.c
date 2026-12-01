/* plnet_ctl_selftest.c -- software-in-the-loop self test for plnet_ctl.
 *
 * Builds against the PLNET_FAKE_REGS back-end, so the register window is a
 * plain heap array: no board, no /dev/mem, no hardware of any kind. The fake
 * side emulates the parts of rtl/plnet_reg_bank.v that the PS helper depends
 * on:
 *
 *   - the ID register only reports the magic once the core is "present";
 *   - configuration registers latch on the EN rising edge and are read-only
 *     afterwards (the reg bank locks them while CONTROL.EN is set);
 *   - MDIO_STATUS reports busy/done/error the way the MDIO master does.
 *
 * What this proves: the PS-side logic (ID check, configuration ordering, the
 * "disable before reconfiguring" rule, the EN/watchdog encoding, MDIO timeout
 * and error handling) is correct before it ever runs on a board.
 *
 * It does NOT prove anything about the RTL -- that is covered by the xsim
 * self-checking testbench and the Python reference model.
 *
 * Build & run (host):
 *   cc -DPLNET_FAKE_REGS -Wall -Wextra -o plnet_ctl_selftest \
 *      plnet_ctl.c plnet_ctl_selftest.c
 *   ./plnet_ctl_selftest
 * Exit code 0 = all checks passed.
 */
#include <stdio.h>
#include <string.h>
#include <errno.h>

#include "plnet_ctl.h"

static int failures;
static int checks;

#define CHECK(cond, fmt, ...)                                                  \
    do {                                                                       \
        checks++;                                                              \
        if (!(cond)) {                                                         \
            failures++;                                                        \
            printf("  FAIL %s:%d " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__);\
        }                                                                      \
    } while (0)

/* ---- fake register window ------------------------------------------------ */
#define FAKE_WORDS (PLNET_FAKE_MAP_BYTES / 4)

/* emulated core state */
static struct {
    int      present;        /* core answers the ID register */
    int      locked;         /* config registers latched (EN set) */
    uint32_t latched[FAKE_WORDS];
    int      mdio_busy;      /* MDIO_STATUS bit0 */
    int      mdio_stuck_busy;/* master never finishes -> timeout path */
    int      mdio_error;     /* MDIO_STATUS bit2 */
    uint32_t mdio_read_value;/* what an MDIO read returns */
    int      mdio_calls;     /* how many MDIO commands were issued */
} fake;

static uint32_t *fake_regs(plnet_ctl *c)
{
    return (uint32_t *)c->map;
}

static uint32_t fake_read(plnet_ctl *c, uint32_t off)
{
    uint32_t *r = fake_regs(c);
    uint32_t idx = off >> 2;

    if (off == PLNET_REG_ID) {
        return fake.present ? PLNET_ID_MAGIC : 0xDEADBEEFu;
    }
    if (off == PLNET_REG_MDIO_STATUS) {
        return (fake.mdio_busy ? 0x1u : 0u) | (fake.mdio_error ? 0x4u : 0u);
    }
    if (off == PLNET_REG_MDIO_DATA) {
        return fake.mdio_read_value;
    }
    /* configuration registers read back what was latched, not what was written
     * after EN -- this is the reg bank's behaviour that the PS side must
     * respect. */
    if (fake.locked) {
        uint32_t lo = off & ~3u;
        uint32_t hi = lo + 4u;
        if (off >= PLNET_REG_GEOMETRY_W && hi <= PLNET_REG_CHUNK + 4u)
            return fake.latched[idx];
    }
    return r[idx];
}

static void fake_write(plnet_ctl *c, uint32_t off, uint32_t val)
{
    uint32_t *r = fake_regs(c);
    uint32_t idx = off >> 2;

    if (off == PLNET_REG_CONTROL) {
        int en = (val & PLNET_CTRL_EN) != 0;
        if (en && !fake.locked) {
            /* rising edge of EN: latch the configuration */
            uint32_t lo = PLNET_REG_GEOMETRY_W >> 2;
            uint32_t hi = (PLNET_REG_CHUNK + 4u) >> 2;
            for (uint32_t i = lo; i <= hi; i++) fake.latched[i] = r[i];
            fake.locked = 1;
        } else if (!en) {
            fake.locked = 0;
        }
        r[idx] = val;
        return;
    }
    if (off == PLNET_REG_MDIO_CMD) {
        fake.mdio_calls++;
        /* the MDIO master clears busy when it finishes; emulate an immediate
         * completion unless the test asked for a stuck-busy master */
        fake.mdio_busy = fake.mdio_stuck_busy;
        return;
    }
    if (off == PLNET_REG_MDIO_DATA) {
        r[idx] = val;
        return;
    }
    if (fake.locked && off >= PLNET_REG_GEOMETRY_W && off <= PLNET_REG_CHUNK)
        return;                      /* write ignored while locked */
    r[idx] = val;
}

static void fake_reset(void)
{
    memset(&fake, 0, sizeof(fake));
}

/* Clear the register window of an already-opened context (malloc'd memory is
 * not zero-initialised). Call right after plnet_ctl_open() in every test. */
static void fake_clear_window(plnet_ctl *c)
{
    if (c->map) memset(c->map, 0, c->map_len);
}

/* ---- the actual checks ---------------------------------------------------- */

static void test_bad_id_rejected(void)
{
    plnet_ctl c;
    uint32_t ver = 0, cap = 0;
    printf("test: a core that does not answer the ID register is rejected\n");
    fake_reset();
    fake.present = 0;
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);
    CHECK(plnet_ctl_probe(&c, &ver, &cap) != 0,
          "probe accepted a bad ID (0x%08x)", fake_read(&c, PLNET_REG_ID));
    plnet_ctl_close(&c);
}

static void test_good_id_accepted(void)
{
    plnet_ctl c;
    uint32_t ver = 0, cap = 0;
    printf("test: a core that answers the ID register is accepted\n");
    fake_reset();
    fake.present = 1;
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);
    CHECK(plnet_ctl_probe(&c, &ver, &cap) == 0, "probe rejected a good ID");
    plnet_ctl_close(&c);
}

static void test_configure_requires_disabled(void)
{
    plnet_ctl c;
    const uint8_t mac[6] = { 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };
    printf("test: configuring while enabled is refused; session 0 is refused\n");
    fake_reset();
    fake.present = 1;
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);

    CHECK(plnet_ctl_set_enable(&c, 1, 0) == 0, "enable failed");
    CHECK(plnet_ctl_configure(&c, 1920, 1080, 0x12345678, mac, mac,
                              0x88B5, 1400) == -EBUSY,
          "configure was allowed while the core was enabled");

    CHECK(plnet_ctl_set_enable(&c, 0, 0) == 0, "disable failed");
    CHECK(plnet_ctl_configure(&c, 1920, 1080, 0, mac, mac, 0x88B5, 1400)
          == -EINVAL,
          "configure accepted session 0");
    plnet_ctl_close(&c);
}

static void test_configure_writes_registers(void)
{
    plnet_ctl c;
    const uint8_t src[6] = { 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };
    const uint8_t dst[6] = { 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 };
    printf("test: configure writes the expected register values\n");
    fake_reset();
    fake.present = 1;
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);
    CHECK(plnet_ctl_configure(&c, 1920, 1080, 0x12345678, src, dst,
                              0x88B5, 1400) == 0, "configure failed");
    CHECK(fake_read(&c, PLNET_REG_GEOMETRY_W) == 1920, "width reg = %u",
          fake_read(&c, PLNET_REG_GEOMETRY_W));
    CHECK(fake_read(&c, PLNET_REG_GEOMETRY_H) == 1080, "height reg = %u",
          fake_read(&c, PLNET_REG_GEOMETRY_H));
    CHECK(fake_read(&c, PLNET_REG_SESSION) == 0x12345678u, "session reg = 0x%08x",
          fake_read(&c, PLNET_REG_SESSION));
    /* MACs are sent MSB-first: mac_lo packs the first four octets */
    CHECK(fake_read(&c, PLNET_REG_SRC_MAC0) == 0xaabbccddu, "src_mac0 = 0x%08x",
          fake_read(&c, PLNET_REG_SRC_MAC0));
    CHECK(fake_read(&c, PLNET_REG_SRC_MAC1) == 0x0000eeffu, "src_mac1 = 0x%08x",
          fake_read(&c, PLNET_REG_SRC_MAC1));
    CHECK(fake_read(&c, PLNET_REG_DST_MAC0) == 0x11223344u, "dst_mac0 = 0x%08x",
          fake_read(&c, PLNET_REG_DST_MAC0));
    CHECK(fake_read(&c, PLNET_REG_DST_MAC1) == 0x00005566u, "dst_mac1 = 0x%08x",
          fake_read(&c, PLNET_REG_DST_MAC1));
    CHECK(fake_read(&c, PLNET_REG_ETH_TYPE) == 0x88B5u, "eth_type reg = 0x%x",
          fake_read(&c, PLNET_REG_ETH_TYPE));
    CHECK(fake_read(&c, PLNET_REG_CHUNK) == 1400, "chunk reg = %u",
          fake_read(&c, PLNET_REG_CHUNK));
    plnet_ctl_close(&c);
}

static void test_enable_latches_and_locks(void)
{
    plnet_ctl c;
    const uint8_t mac[6] = { 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };
    printf("test: EN latches the configuration; later writes are ignored\n");
    fake_reset();
    fake.present = 1;
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);
    CHECK(plnet_ctl_configure(&c, 1920, 1080, 0x12345678, mac, mac,
                              0x88B5, 1400) == 0, "configure failed");
    CHECK(plnet_ctl_set_enable(&c, 1, 5000) == 0, "enable failed");
    CHECK(fake_read(&c, PLNET_REG_CONTROL) & PLNET_CTRL_EN,
          "CONTROL.EN not set");
    CHECK(fake_read(&c, PLNET_REG_CONTROL) & PLNET_CTRL_WDOG_EN,
          "CONTROL.WDOG_EN not set although a watchdog period was given");
    CHECK(fake_read(&c, PLNET_REG_WDOG_PERIOD) == 5000,
          "watchdog period reg = %u", fake_read(&c, PLNET_REG_WDOG_PERIOD));
    /* now poke a configuration register: the latched value must survive */
    fake_write(&c, PLNET_REG_GEOMETRY_W, 640);
    CHECK(fake_read(&c, PLNET_REG_GEOMETRY_W) == 1920,
          "geometry changed while enabled (got %u)",
          fake_read(&c, PLNET_REG_GEOMETRY_W));
    plnet_ctl_close(&c);
}

static void test_mdio_timeout(void)
{
    plnet_ctl c;
    uint16_t v = 0;
    printf("test: a stuck MDIO master times out instead of hanging\n");
    fake_reset();
    fake.present = 1;
    fake.mdio_stuck_busy = 1;          /* master never finishes */
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);
    CHECK(plnet_ctl_mdio_write(&c, 1, 0, 0x8000) == -ETIMEDOUT,
          "mdio write did not time out");
    CHECK(plnet_ctl_mdio_read(&c, 1, 2, &v) == -ETIMEDOUT,
          "mdio read did not time out");
    plnet_ctl_close(&c);
}

static void test_mdio_error_and_success(void)
{
    plnet_ctl c;
    uint16_t v = 0;
    printf("test: MDIO error is reported; a successful read returns the value\n");
    fake_reset();
    fake.present = 1;
    fake.mdio_error = 1;
    CHECK(plnet_ctl_open(&c, 0) == 0, "open failed");
    fake_clear_window(&c);
    CHECK(plnet_ctl_mdio_read(&c, 1, 2, &v) == -EIO,
          "mdio read did not report the error");

    fake.mdio_error = 0;
    fake.mdio_read_value = 0x12345678u;
    CHECK(plnet_ctl_mdio_read(&c, 1, 2, &v) == 0, "mdio read failed");
    CHECK(v == 0x5678, "mdio read value = 0x%04x (want 0x5678)", v);
    CHECK(fake.mdio_calls == 2, "mdio command count = %d", fake.mdio_calls);
    plnet_ctl_close(&c);
}


/* hooks used by plnet_ctl.c in PLNET_FAKE_REGS builds */
uint32_t plnet_fake_reg_read(void *ctx, uint32_t off)
{
    return fake_read((plnet_ctl *)ctx, off);
}
void plnet_fake_reg_write(void *ctx, uint32_t off, uint32_t val)
{
    fake_write((plnet_ctl *)ctx, off, val);
}

int main(void)
{
    printf("plnet_ctl software-in-the-loop self test (PLNET_FAKE_REGS)\n");
    printf("--------------------------------------------------------------\n");
    test_bad_id_rejected();
    test_good_id_accepted();
    test_configure_requires_disabled();
    test_configure_writes_registers();
    test_enable_latches_and_locks();
    test_mdio_timeout();
    test_mdio_error_and_success();
    printf("--------------------------------------------------------------\n");
    printf("%d checks, %d failures\n", checks, failures);
    if (failures) {
        printf("RESULT: FAIL\n");
        return 1;
    }
    printf("RESULT: PASS\n");
    return 0;
}
