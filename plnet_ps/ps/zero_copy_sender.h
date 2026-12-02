/* zero_copy_sender.h -- PS-side zero-copy frame sender (route 1 / A2).
 *
 * Route 1: the PL does NOT build Ethernet frames. The PL DMA writes the
 * encoded frame into a PS DDR buffer; this module maps that buffer into user
 * space and hands it to the Linux TCP stack without copying the pixels. The
 * MAC is the PS hardcore GEM1 (via EMIO -> GMII_to_RGMII -> YT8521), NOT a
 * soft MAC in the PL.
 *
 * Status: FRAMEWORK ONLY. The protocol envelope matches the existing raw
 * publisher (../fmql30tai-sdi-npu-face-recognition/.../PROTOCOL.md), but the
 * physical address of the PL-DMA buffer, the DMA-done event and the mmap
 * permissions are BOARD-SPECIFIC and have NOT been validated on hardware.
 *
 * Build: Linux (board).  cc -Wall -c zero_copy_sender.c
 */
#ifndef ZERO_COPY_SENDER_H
#define ZERO_COPY_SENDER_H

#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t phys_addr;   /* physical address the PL DMA writes into */
    size_t   length;      /* mapped length in bytes */
    int      dma_fd;      /* optional: dma_buf fd if VIDIOC_EXPBUF is exposed */
} zc_buffer;

/* Map the PL-DMA buffer once at startup; call zc_unmap at shutdown.
 * Returns 0 on success. phys_addr must be page-aligned (round down outside). */
int  zc_map   (zc_buffer *b, void **va);
void zc_unmap (zc_buffer *b, void *va, size_t length);

/* Send a frame as one sendmsg(): `prefix` holds the HTTP header + 4-byte JSON
 * length + JSON metadata, `pixels` points into the mapped PL-DMA region.
 * The kernel references both iovecs; pixel bytes are never copied in user
 * space. Returns bytes accepted, or -1 with errno set. */
ssize_t zc_send_frame(int fd, const void *prefix, size_t prefix_len,
                      const void *pixels, size_t pixel_len);

/* Connect a TCP socket to the receiver (host must be a numeric IPv4). */
int zc_connect(const char *ipv4, uint16_t port, int timeout_ms);

#ifdef __cplusplus
}
#endif
#endif /* ZERO_COPY_SENDER_H */
