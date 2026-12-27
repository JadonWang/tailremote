#include "tailrtc_internal.h"

#include <string.h>

#if defined(_WIN32)

tailrtc_nat_t tailrtc_gather_reflexive(tailrtc_t *rtc, const char *const *server_ips,
                                       const uint16_t *server_ports, size_t server_count,
                                       int timeout_ms)
{
    (void)rtc; (void)server_ips; (void)server_ports; (void)server_count; (void)timeout_ms;
    return TAILRTC_NAT_UNKNOWN;
}

#else

#include <poll.h>

enum {
    MAX_SERVERS = 4,
    RESEND_MS   = 250,
    AGREE_MS    = 200 /* how long to wait for a second opinion */
};

/* Reads the IPv4 (XOR-)MAPPED-ADDRESS of a binding response to tx_id. */
static int parse_mapped(const uint8_t *p, size_t n, const uint8_t tx_id[12],
                        uint8_t ip[4], uint16_t *port)
{
    static const uint8_t cookie[4] = { 0x21, 0x12, 0xA4, 0x42 };
    if (n < 20 || p[0] != 0x01 || p[1] != 0x01 || memcmp(p + 4, cookie, 4) != 0 ||
        memcmp(p + 8, tx_id, 12) != 0) {
        return -1;
    }
    size_t end = 20u + (((size_t)p[2] << 8) | p[3]);
    if (end > n) {
        end = n;
    }
    int found = -1;
    for (size_t at = 20; at + 4 <= end;) {
        const unsigned type = ((unsigned)p[at] << 8) | p[at + 1];
        const size_t len = ((size_t)p[at + 2] << 8) | p[at + 3];
        const uint8_t *v = p + at + 4;
        if (at + 4 + len > end) {
            break;
        }
        if ((type == 0x0020 || (type == 0x0001 && found != 0)) && len >= 8 && v[1] == 0x01) {
            const uint8_t x = type == 0x0020 ? 0xFF : 0x00;
            *port = (uint16_t)(((v[2] ^ (cookie[0] & x)) << 8) | (v[3] ^ (cookie[1] & x)));
            for (int i = 0; i < 4; i++) {
                ip[i] = (uint8_t)(v[4 + i] ^ (cookie[i] & x));
            }
            found = 0;
        }
        at += 4 + ((len + 3u) & ~(size_t)3u);
    }
    return found;
}

tailrtc_nat_t tailrtc_gather_reflexive(tailrtc_t *rtc, const char *const *server_ips,
                                       const uint16_t *server_ports, size_t server_count,
                                       int timeout_ms)
{
    if (!rtc || rtc->has_offer || !server_ips || !server_ports || server_count == 0) {
        return TAILRTC_NAT_UNKNOWN;
    }
    if (server_count > MAX_SERVERS) {
        server_count = MAX_SERVERS;
    }
    struct sockaddr_storage dest[MAX_SERVERS];
    socklen_t dest_len[MAX_SERVERS];
    uint8_t req[MAX_SERVERS][20];
    int done[MAX_SERVERS] = { 0 };
    for (size_t i = 0; i < server_count; i++) {
        static const uint8_t head[8] = { 0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42 };
        struct sockaddr_storage raw;
        memset(&raw, 0, sizeof(raw));
        struct sockaddr_in *v4 = (struct sockaddr_in *)&raw;
        v4->sin_family = AF_INET;
        v4->sin_port = htons(server_ports[i]);
        memcpy(req[i], head, sizeof(head));
        if (inet_pton(AF_INET, server_ips[i], &v4->sin_addr) != 1 ||
            tailrtc_normalize_peer_addr(rtc, &raw, &dest[i], &dest_len[i]) != 0 ||
            tailrtc_random_bytes(req[i] + 8, 12) != 0) {
            done[i] = 1;
        }
    }

    const uint64_t start = tailrtc_now_ms();
    uint64_t deadline = start + (uint64_t)(timeout_ms > 0 ? timeout_ms : 0);
    uint64_t next_send = start;
    int answers = 0;
    int varies = 0;
    uint8_t first_ip[4] = { 0 };
    uint16_t first_port = 0;

    for (uint64_t now = start; now < deadline; now = tailrtc_now_ms()) {
        if (now >= next_send) {
            for (size_t i = 0; i < server_count; i++) {
                if (!done[i]) {
                    (void)tailrtc_sendto(rtc->sock, req[i], sizeof(req[i]), 0,
                                         (const struct sockaddr *)&dest[i], dest_len[i]);
                }
            }
            next_send = now + RESEND_MS;
        }
        const uint64_t until = next_send < deadline ? next_send : deadline;
        struct pollfd pfd = { .fd = rtc->sock, .events = POLLIN };
        if (poll(&pfd, 1, (int)(until - now)) <= 0) {
            continue;
        }
        uint8_t buf[1024];
        ssize_t n;
        while ((n = tailrtc_recvfrom(rtc->sock, buf, sizeof(buf), 0, NULL, NULL)) > 0) {
            for (size_t i = 0; i < server_count; i++) {
                uint8_t ip[4];
                uint16_t port = 0;
                if (done[i] || parse_mapped(buf, (size_t)n, req[i] + 8, ip, &port) != 0 || port == 0) {
                    continue;
                }
                done[i] = 1;
                if (answers++ == 0) {
                    memcpy(first_ip, ip, 4);
                    first_port = port;
                    if (deadline > tailrtc_now_ms() + AGREE_MS) {
                        deadline = tailrtc_now_ms() + AGREE_MS;
                    }
                } else if (memcmp(first_ip, ip, 4) != 0 || first_port != port) {
                    varies = 1;
                }
            }
        }
        if (answers >= 2) {
            break;
        }
    }
    if (answers == 0) {
        return TAILRTC_NAT_UNKNOWN;
    }
    (void)inet_ntop(AF_INET, first_ip, rtc->srflx_ip, sizeof(rtc->srflx_ip));
    rtc->srflx_port = first_port;
    return varies ? TAILRTC_NAT_SYMMETRIC : answers >= 2 ? TAILRTC_NAT_CONE : TAILRTC_NAT_SINGLE;
}

#endif
