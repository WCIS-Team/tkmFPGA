/* plnet_ctl.c -- portable PS-side control for the plnet_tx PL IP core.
 *
 * See plnet_ctl.h for the register map and the layering rationale. Build with
 *   -DPLNET_USE_UIO  to map /dev/uioN instead of /dev/mem.
 */
#define _GNU_SOURCE
#include "plnet_ctl.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <io.h>
#else
#include <unistd.h>
#include <sys/mman.h>
#endif

#ifdef PLNET_USE_UIO
#include <dirent.h>
#endif

/* Register access hooks. In a normal build these are the direct MMIO
 * accesses. In a PLNET_FAKE_REGS build the harness can replace them with a
 * register model (see plnet_ctl_selftest.c) so the PS-side logic can be
 * exercised on a host with no board. */
#ifdef PLNET_FAKE_REGS
extern uint32_t plnet_fake_reg_read(void *ctx, uint32_t off);
extern void     plnet_fake_reg_write(void *ctx, uint32_t off, uint32_t val);
#endif

static inline uint32_t reg_read(plnet_ctl *c, uint32_t off)
{
#ifdef PLNET_FAKE_REGS
    return plnet_fake_reg_read(c, off);
#else
    return c->regs[off >> 2];
#endif
}

static inline void reg_write(plnet_ctl *c, uint32_t off, uint32_t val)
{
#ifdef PLNET_FAKE_REGS
    plnet_fake_reg_write(c, off, val);
#else
    c->regs[off >> 2] = val;
#endif
}

static uint64_t now_ms(void)
{
#ifdef _WIN32
    /* MinGW has no POSIX clock_gettime by default; GetTickCount64 is monotonic
     * with millisecond resolution, which is all the MDIO timeout needs. */
    extern unsigned long long GetTickCount64(void);
    return (uint64_t)GetTickCount64();
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
#endif
}

#ifdef PLNET_USE_UIO
static int find_uio(char *path, size_t len)
{
    DIR *d = opendir("/sys/class/uio");
    struct dirent *e;
    if (!d) return -1;
    while ((e = readdir(d)) != NULL) {
        if (strncmp(e->d_name, "uio", 3) != 0) continue;
        snprintf(path, len, "/dev/%s", e->d_name);
        closedir(d);
        return 0;
    }
    closedir(d);
    return -1;
}
#endif

int plnet_ctl_open(plnet_ctl *c, uintptr_t base)
{
    memset(c, 0, sizeof(*c));
#ifdef PLNET_FAKE_REGS
    /* Host-side build against a plain memory array: the software-in-the-loop
     * harness (plnet_ctl_selftest.c) injects the ID/version and the MDIO
     * behaviour, so no board and no /dev/mem access is needed. */
    (void)base;
    c->map = malloc(PLNET_FAKE_MAP_BYTES);
    if (!c->map) return -ENOMEM;
    c->map_len = PLNET_FAKE_MAP_BYTES;
    c->fd = -1;
    c->regs = (volatile uint32_t *)c->map;
    return 0;
#else
#ifdef PLNET_USE_UIO
    char path[128];
    if (find_uio(path, sizeof(path)) != 0) {
        fprintf(stderr, "plnet_ctl: no /dev/uioN found\n");
        return -ENODEV;
    }
    c->fd = open(path, O_RDWR | O_SYNC);
#else
    c->fd = open("/dev/mem", O_RDWR | O_SYNC);
#endif
    if (c->fd < 0) {
        perror("plnet_ctl: open");
        return -errno;
    }
    c->map_len = 0x1000;
    c->map = mmap(NULL, c->map_len, PROT_READ | PROT_WRITE, MAP_SHARED,
                  c->fd, (off_t)base);
    if (c->map == MAP_FAILED) {
        perror("plnet_ctl: mmap");
        close(c->fd);
        return -errno;
    }
    c->regs = (volatile uint32_t *)c->map;
    return 0;
#endif
}

void plnet_ctl_close(plnet_ctl *c)
{
#ifdef PLNET_FAKE_REGS
    free(c->map);
#else
    if (c->map && c->map != MAP_FAILED) munmap(c->map, c->map_len);
    if (c->fd >= 0) close(c->fd);
#endif
    memset(c, 0, sizeof(*c));
    c->fd = -1;
}

int plnet_ctl_probe(plnet_ctl *c, uint32_t *version, uint32_t *capability)
{
    uint32_t id = reg_read(c, PLNET_REG_ID);
    if (id != PLNET_ID_MAGIC) {
        fprintf(stderr, "plnet_ctl: bad ID 0x%08x (expected 0x%08x)\n",
                id, PLNET_ID_MAGIC);
        return -EIO;
    }
    if (version)    *version = reg_read(c, PLNET_REG_VERSION);
    if (capability) *capability = reg_read(c, PLNET_REG_CAPABILITY);
    return 0;
}

static uint32_t mac_lo(const uint8_t m[6])
{
    return ((uint32_t)m[0] << 24) | ((uint32_t)m[1] << 16) |
           ((uint32_t)m[2] << 8) | m[3];
}

static uint32_t mac_hi(const uint8_t m[6])
{
    return ((uint32_t)m[4] << 8) | m[5];
}

int plnet_ctl_configure(plnet_ctl *c, uint16_t width, uint16_t height,
                        uint32_t session, const uint8_t src_mac[6],
                        const uint8_t dst_mac[6], uint16_t eth_type,
                        uint16_t chunk)
{
    /* Reject configuration while enabled: the core latches config on EN. */
    if (reg_read(c, PLNET_REG_CONTROL) & PLNET_CTRL_EN) {
        fprintf(stderr, "plnet_ctl: disable the core before reconfiguring\n");
        return -EBUSY;
    }
    if (session == 0) {
        fprintf(stderr, "plnet_ctl: session must be nonzero\n");
        return -EINVAL;
    }
    reg_write(c, PLNET_REG_GEOMETRY_W, width);
    reg_write(c, PLNET_REG_GEOMETRY_H, height);
    reg_write(c, PLNET_REG_SESSION, session);
    reg_write(c, PLNET_REG_SRC_MAC0, mac_lo(src_mac));
    reg_write(c, PLNET_REG_SRC_MAC1, mac_hi(src_mac));
    reg_write(c, PLNET_REG_DST_MAC0, mac_lo(dst_mac));
    reg_write(c, PLNET_REG_DST_MAC1, mac_hi(dst_mac));
    reg_write(c, PLNET_REG_ETH_TYPE, eth_type);
    reg_write(c, PLNET_REG_CHUNK, chunk);
    c->width = width; c->height = height; c->session = session;
    c->eth_type = eth_type; c->chunk = chunk;
    return 0;
}

int plnet_ctl_set_enable(plnet_ctl *c, int on, uint32_t wdog_period)
{
    reg_write(c, PLNET_REG_WDOG_PERIOD, wdog_period);
    reg_write(c, PLNET_REG_CONTROL,
              (on ? PLNET_CTRL_EN : 0) | (wdog_period ? PLNET_CTRL_WDOG_EN : 0));
    return 0;
}

uint32_t plnet_ctl_status(plnet_ctl *c)
{
    return reg_read(c, PLNET_REG_STATUS);
}

int plnet_ctl_mdio_write(plnet_ctl *c, uint8_t phy, uint8_t reg, uint16_t val)
{
    reg_write(c, PLNET_REG_MDIO_DATA, val);
    reg_write(c, PLNET_REG_MDIO_CMD,
              PLNET_MDIO_GO | ((uint32_t)(phy & 0x1F) << PLNET_MDIO_PHY_SHIFT) |
              ((uint32_t)(reg & 0x1F) << PLNET_MDIO_REG_SHIFT));
    uint64_t t0 = now_ms();
    while (reg_read(c, PLNET_REG_MDIO_STATUS) & 0x1) {      /* busy */
        if (now_ms() - t0 > 100) {
            fprintf(stderr, "plnet_ctl: MDIO write timeout\n");
            return -ETIMEDOUT;
        }
    }
    if (reg_read(c, PLNET_REG_MDIO_STATUS) & 0x4) {         /* error */
        fprintf(stderr, "plnet_ctl: MDIO write error (phy %u reg %u)\n", phy, reg);
        return -EIO;
    }
    return 0;
}

int plnet_ctl_mdio_read(plnet_ctl *c, uint8_t phy, uint8_t reg, uint16_t *val)
{
    reg_write(c, PLNET_REG_MDIO_CMD,
              PLNET_MDIO_GO | PLNET_MDIO_READ |
              ((uint32_t)(phy & 0x1F) << PLNET_MDIO_PHY_SHIFT) |
              ((uint32_t)(reg & 0x1F) << PLNET_MDIO_REG_SHIFT));
    uint64_t t0 = now_ms();
    while (reg_read(c, PLNET_REG_MDIO_STATUS) & 0x1) {
        if (now_ms() - t0 > 100) {
            fprintf(stderr, "plnet_ctl: MDIO read timeout\n");
            return -ETIMEDOUT;
        }
    }
    if (reg_read(c, PLNET_REG_MDIO_STATUS) & 0x4) {
        fprintf(stderr, "plnet_ctl: MDIO read error (phy %u reg %u)\n", phy, reg);
        return -EIO;
    }
    if (val) *val = reg_read(c, PLNET_REG_MDIO_DATA) & 0xFFFF;
    return 0;
}

void plnet_ctl_stats(plnet_ctl *c, uint32_t *frames, uint32_t *packets,
                     uint32_t *aborts)
{
    if (frames)  *frames  = reg_read(c, PLNET_REG_FRAME_CNT);
    if (packets) *packets = reg_read(c, PLNET_REG_PKT_CNT);
    if (aborts)  *aborts  = reg_read(c, PLNET_REG_ABORT_CNT);
}

#ifdef PLNET_CTL_MAIN
static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s --base 0xADDR [--src aa:bb:cc:dd:ee:ff] [--dst ...]\n"
        "          [--width N --height N --session HEX] [--chunk N]\n"
        "          [--enable [--wdog N]] [--mdio-init PHY]\n", prog);
}

int main(int argc, char **argv)
{
    uintptr_t base = 0;
    uint8_t src[6] = {0x02,0,0,0,0,0x01}, dst[6] = {0xFF,0xFF,0xFF,0xFF,0xFF,0xFF};
    uint16_t width = 192, height = 108, chunk = 1400, eth = 0x88B5;
    uint32_t session = 0;
    long wdog = 0;
    int do_enable = 0, do_mdio = 0;
    long mdio_phy = -1;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--base") && i+1 < argc) base = strtoul(argv[++i], 0, 0);
        else if (!strcmp(argv[i], "--src") && i+1 < argc) sscanf(argv[++i], "%hhx:%hhx:%hhx:%hhx:%hhx:%hhx", &src[0],&src[1],&src[2],&src[3],&src[4],&src[5]);
        else if (!strcmp(argv[i], "--dst") && i+1 < argc) sscanf(argv[++i], "%hhx:%hhx:%hhx:%hhx:%hhx:%hhx", &dst[0],&dst[1],&dst[2],&dst[3],&dst[4],&dst[5]);
        else if (!strcmp(argv[i], "--width") && i+1 < argc) width = (uint16_t)strtoul(argv[++i], 0, 0);
        else if (!strcmp(argv[i], "--height") && i+1 < argc) height = (uint16_t)strtoul(argv[++i], 0, 0);
        else if (!strcmp(argv[i], "--session") && i+1 < argc) session = (uint32_t)strtoul(argv[++i], 0, 0);
        else if (!strcmp(argv[i], "--chunk") && i+1 < argc) chunk = (uint16_t)strtoul(argv[++i], 0, 0);
        else if (!strcmp(argv[i], "--enable")) do_enable = 1;
        else if (!strcmp(argv[i], "--wdog") && i+1 < argc) wdog = strtol(argv[++i], 0, 0);
        else if (!strcmp(argv[i], "--mdio-init") && i+1 < argc) { do_mdio = 1; mdio_phy = strtol(argv[++i], 0, 0); }
        else { usage(argv[0]); return 2; }
    }
    if (!base) { usage(argv[0]); return 2; }

    plnet_ctl c;
    if (plnet_ctl_open(&c, base) != 0) return 1;
    uint32_t ver, cap;
    if (plnet_ctl_probe(&c, &ver, &cap) != 0) { plnet_ctl_close(&c); return 1; }
    printf("plnet_tx: version %u.%u, capability 0x%x\n",
           (ver >> 16) & 0xFFFF, ver & 0xFFFF, cap);

    if (do_mdio && mdio_phy >= 0) {
        uint16_t id1 = 0, id2 = 0;
        if (plnet_ctl_mdio_read(&c, (uint8_t)mdio_phy, 2, &id1) == 0 &&
            plnet_ctl_mdio_read(&c, (uint8_t)mdio_phy, 3, &id2) == 0)
            printf("PHY %ld: id 0x%04x%04x\n", mdio_phy, id1, id2);
    }

    if (session == 0) session = (uint32_t)time(NULL);
    if (plnet_ctl_configure(&c, width, height, session, src, dst, eth, chunk) != 0) {
        plnet_ctl_close(&c); return 1;
    }
    printf("configured %ux%u session 0x%08x chunk %u\n", width, height, session, chunk);

    if (do_enable) {
        plnet_ctl_set_enable(&c, 1, (uint32_t)wdog);
        printf("enabled (wdog %ld)\n", wdog);
    }

    uint32_t fr, pk, ab;
    plnet_ctl_stats(&c, &fr, &pk, &ab);
    printf("frames %u packets %u aborts %u status 0x%08x\n",
           fr, pk, ab, plnet_ctl_status(&c));

    plnet_ctl_close(&c);
    return 0;
}
#endif /* PLNET_CTL_MAIN */
