/* zero_copy_sender.c -- see zero_copy_sender.h.
 *
 * Platform: Linux on the Zynq PS (aarch64). Not built on the Windows host.
 * The /dev/mem path is one candidate for mapping the PL-DMA buffer; a dma_buf
 * fd (via VIDIOC_EXPBUF, if the vendor driver exposes it) is the other.
 *
 * IMPORTANT: this is a framework. The board-specific parts (physical address,
 * page alignment, DMA-done wait, and whether /dev/mem mmap is permitted by the
 * board kernel) MUST be confirmed on hardware. Do not treat this as verified.
 */
#define _GNU_SOURCE
#include "zero_copy_sender.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <arpa/inet.h>

int zc_map(zc_buffer *b, void **va)
{
    if (!b || !va || !b->length || !b->phys_addr) {
        errno = EINVAL;
        return -1;
    }
    /* /dev/mem mmap requires a page-aligned physical offset. The caller must
     * supply an aligned base; enforce it here so the failure is explicit. */
    long ps = sysconf(_SC_PAGESIZE);
    if (ps > 0 && (b->phys_addr & (uint64_t)(ps - 1)) != 0) {
        errno = EINVAL;
        return -1;
    }
    if (b->dma_fd >= 0) {
        /* dma_buf path: mmap the exported fd, no /dev/mem involved. */
        void *p = mmap(NULL, b->length, PROT_READ, MAP_SHARED, b->dma_fd, 0);
        if (p == MAP_FAILED) return -1;
        *va = p;
        return 0;
    }
    /* /dev/mem path. The caller must ensure phys_addr is page aligned; if in
     * doubt, round down here and add the offset on access (not done here to
     * keep the API simple -- the caller passes an already-aligned base). */
    int fd = open("/dev/mem", O_RDONLY | O_SYNC);
    if (fd < 0) return -1;
    void *p = mmap(NULL, b->length, PROT_READ, MAP_SHARED, fd,
                   (off_t)b->phys_addr);
    int saved = errno;
    close(fd);
    if (p == MAP_FAILED) {
        errno = saved;
        return -1;
    }
    *va = p;
    return 0;
}

void zc_unmap(zc_buffer *b, void *va, size_t length)
{
    (void)b;
    if (va && length) munmap(va, length);
}

ssize_t zc_send_frame(int fd, const void *prefix, size_t prefix_len,
                      const void *pixels, size_t pixel_len)
{
    if (!prefix || !pixels || !prefix_len || !pixel_len) {
        errno = EINVAL;
        return -1;
    }
    struct iovec iov[2];
    iov[0].iov_base = (void *)prefix;
    iov[0].iov_len  = prefix_len;
    iov[1].iov_base = (void *)pixels;
    iov[1].iov_len  = pixel_len;
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = iov;
    msg.msg_iovlen = 2;

    /* sendmsg may return a short write on a TCP socket; the caller must
     * either treat a short return as an error frame or retry the remainder.
     * We return the raw count so the caller decides. */
    return sendmsg(fd, &msg, MSG_NOSIGNAL);
}

int zc_connect(const char *ipv4, uint16_t port, int timeout_ms)
{
    if (!ipv4 || !port) {
        errno = EINVAL;
        return -1;
    }
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, ipv4, &addr.sin_addr) != 1) {
        errno = EINVAL;
        return -1;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    /* Non-blocking connect with a bounded wait. */
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc < 0 && errno != EINPROGRESS) {
        int saved = errno; close(fd); errno = saved; return -1;
    }
    if (rc < 0) {
        struct pollfd p = { fd, POLLOUT, 0 };
        int n = poll(&p, 1, timeout_ms);
        if (n <= 0) {
            close(fd);
            errno = (n == 0) ? ETIMEDOUT : errno;
            return -1;
        }
        int err = 0;
        socklen_t elen = sizeof(err);
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen);
        if (err) { close(fd); errno = err; return -1; }
    }
    fcntl(fd, F_SETFL, flags);
    return fd;
}
