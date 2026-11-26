#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/filter.h>
#include <linux/if_packet.h>
#include <net/ethernet.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/ip6.h>
#include <netinet/udp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#define DHCPV6_CLIENT_PORT 546

static int (*real_bind)(int, const struct sockaddr *, socklen_t) = NULL;
static int (*real_socket)(int, int, int) = NULL;
static int (*real_setsockopt)(int, int, int, const void *, socklen_t) = NULL;
static ssize_t (*real_sendto)(int, const void *, size_t, int,
                              const struct sockaddr *, socklen_t) = NULL;
static ssize_t (*real_sendmsg)(int, const struct msghdr *, int) = NULL;
static ssize_t (*real_recvmsg)(int, struct msghdr *, int) = NULL;
static int (*real_close)(int) = NULL;

static int g_shim_fd = -1;
static int g_raw_fd = -1;
static unsigned int g_ifidx = 0;

static void init_syms(void) {
    if (!real_bind) real_bind = dlsym(RTLD_NEXT, "bind");
    if (!real_socket) real_socket = dlsym(RTLD_NEXT, "socket");
    if (!real_setsockopt) real_setsockopt = dlsym(RTLD_NEXT, "setsockopt");
    if (!real_sendto) real_sendto = dlsym(RTLD_NEXT, "sendto");
    if (!real_sendmsg) real_sendmsg = dlsym(RTLD_NEXT, "sendmsg");
    if (!real_recvmsg) real_recvmsg = dlsym(RTLD_NEXT, "recvmsg");
    if (!real_close) real_close = dlsym(RTLD_NEXT, "close");
}

static int setup_packet_filter(int pfd) {
    /* Accept only incoming (non-outgoing) IPv6 UDP packets to port 546. */
    struct sock_filter code[] = {
        BPF_STMT(BPF_LD | BPF_B | BPF_ABS, (uint32_t)(SKF_AD_OFF + SKF_AD_PKTTYPE)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, PACKET_OUTGOING, 8, 0),
        BPF_STMT(BPF_LD | BPF_B | BPF_ABS, 0),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xf0),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0x60, 0, 5),
        BPF_STMT(BPF_LD | BPF_B | BPF_ABS, 6),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, IPPROTO_UDP, 0, 3),
        BPF_STMT(BPF_LD | BPF_H | BPF_ABS, 42),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, DHCPV6_CLIENT_PORT, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, 0xffffffff),
        BPF_STMT(BPF_RET | BPF_K, 0),
    };
    struct sock_fprog bpf = {
        .len = sizeof(code) / sizeof(code[0]),
        .filter = code,
    };
    return real_setsockopt(pfd, SOL_SOCKET, SO_ATTACH_FILTER, &bpf, sizeof(bpf));
}

static int activate_shim(int sockfd) {
    const char *iface = getenv("DHCP6_IFACE");
    unsigned int ifidx = (iface && iface[0]) ? if_nametoindex(iface) : 0;
    int orig_fl = fcntl(sockfd, F_GETFL, 0);
    int orig_fd = fcntl(sockfd, F_GETFD, 0);

    int rfd = real_socket(AF_INET6, SOCK_RAW | SOCK_CLOEXEC, IPPROTO_UDP);
    if (rfd < 0) {
        return -1;
    }

    int csum_off = 6;
    if (real_setsockopt(rfd, IPPROTO_IPV6, IPV6_CHECKSUM, &csum_off, sizeof(csum_off)) < 0) {
        real_close(rfd);
        return -1;
    }

    if (iface && iface[0]) {
        real_setsockopt(rfd, SOL_SOCKET, SO_BINDTODEVICE, iface, (socklen_t)strlen(iface));
    }
    if (ifidx > 0) {
        real_setsockopt(rfd, IPPROTO_IPV6, IPV6_MULTICAST_IF, &ifidx, sizeof(ifidx));
    }
    int hops = 1;
    real_setsockopt(rfd, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, sizeof(hops));
    int loop = 0;
    real_setsockopt(rfd, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, &loop, sizeof(loop));

    int pfd = real_socket(AF_PACKET, SOCK_DGRAM, htons(ETH_P_IPV6));
    if (pfd < 0) {
        real_close(rfd);
        return -1;
    }
    if (orig_fl >= 0 && (orig_fl & O_NONBLOCK)) {
        fcntl(pfd, F_SETFL, fcntl(pfd, F_GETFL, 0) | O_NONBLOCK);
    }
    setup_packet_filter(pfd);

    struct sockaddr_ll sll;
    memset(&sll, 0, sizeof(sll));
    sll.sll_family = AF_PACKET;
    sll.sll_protocol = htons(ETH_P_IPV6);
    sll.sll_ifindex = (int)ifidx;
    if (real_bind(pfd, (struct sockaddr *)&sll, sizeof(sll)) < 0) {
        real_close(pfd);
        real_close(rfd);
        return -1;
    }

    if (dup2(pfd, sockfd) < 0) {
        real_close(pfd);
        real_close(rfd);
        return -1;
    }
    if (orig_fd >= 0 && (orig_fd & FD_CLOEXEC)) {
        fcntl(sockfd, F_SETFD, orig_fd);
    }
    real_close(pfd);

    if (g_raw_fd >= 0 && g_raw_fd != rfd) {
        real_close(g_raw_fd);
    }
    g_shim_fd = sockfd;
    g_raw_fd = rfd;
    g_ifidx = ifidx;
    return 0;
}

static ssize_t send_via_raw(int flags, const struct sockaddr *dest_addr, socklen_t addrlen,
                            const struct iovec *iov, size_t iovlen) {
    if (!dest_addr || dest_addr->sa_family != AF_INET6 ||
        addrlen < sizeof(struct sockaddr_in6)) {
        errno = EINVAL;
        return -1;
    }

    size_t len = 0;
    for (size_t i = 0; i < iovlen; i++) {
        if (iov[i].iov_len > 65500 - len) {
            errno = EINVAL;
            return -1;
        }
        len += iov[i].iov_len;
    }

    struct sockaddr_in6 dst6;
    memcpy(&dst6, dest_addr, sizeof(dst6));
    uint16_t dport = dst6.sin6_port;
    /* Linux AF_INET6 SOCK_RAW requires sin6_port == 0 or IPPROTO_UDP. */
    dst6.sin6_port = 0;
    if (dst6.sin6_scope_id == 0 && g_ifidx > 0 &&
        (IN6_IS_ADDR_LINKLOCAL(&dst6.sin6_addr) || IN6_IS_ADDR_MC_LINKLOCAL(&dst6.sin6_addr))) {
        dst6.sin6_scope_id = g_ifidx;
    }

    size_t total = sizeof(struct udphdr) + len;
    uint8_t *pkt = malloc(total);
    if (!pkt) {
        errno = ENOMEM;
        return -1;
    }

    struct udphdr *uh = (struct udphdr *)pkt;
    uh->uh_sport = htons(DHCPV6_CLIENT_PORT);
    uh->uh_dport = dport;
    uh->uh_ulen = htons((uint16_t)total);
    uh->uh_sum = 0;

    size_t off = sizeof(struct udphdr);
    for (size_t i = 0; i < iovlen; i++) {
        if (iov[i].iov_len > 0 && iov[i].iov_base) {
            memcpy(pkt + off, iov[i].iov_base, iov[i].iov_len);
            off += iov[i].iov_len;
        }
    }

    ssize_t sent = real_sendto(g_raw_fd, pkt, total, flags,
                               (const struct sockaddr *)&dst6, sizeof(dst6));
    int saved_errno = errno;
    free(pkt);
    errno = saved_errno;
    if (sent < 0) {
        return -1;
    }
    return (sent >= (ssize_t)sizeof(struct udphdr)) ? (sent - (ssize_t)sizeof(struct udphdr)) : 0;
}

int bind(int sockfd, const struct sockaddr *addr, socklen_t addrlen) {
    init_syms();
    int rc = real_bind(sockfd, addr, addrlen);
    if (rc == 0) {
        return 0;
    }

    int saved_errno = errno;
    if (saved_errno == EADDRINUSE && addr && addr->sa_family == AF_INET6 &&
        addrlen >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)addr;
        if (sin6->sin6_port == htons(DHCPV6_CLIENT_PORT) && activate_shim(sockfd) == 0) {
            return 0;
        }
    }
    errno = saved_errno;
    return -1;
}

int setsockopt(int sockfd, int level, int optname, const void *optval, socklen_t optlen) {
    init_syms();
    if (sockfd == g_shim_fd && g_raw_fd >= 0 && level == IPPROTO_IPV6) {
        return real_setsockopt(g_raw_fd, level, optname, optval, optlen);
    }
    return real_setsockopt(sockfd, level, optname, optval, optlen);
}

ssize_t sendto(int sockfd, const void *buf, size_t len, int flags,
               const struct sockaddr *dest_addr, socklen_t addrlen) {
    init_syms();
    if (sockfd != g_shim_fd || g_raw_fd < 0) {
        return real_sendto(sockfd, buf, len, flags, dest_addr, addrlen);
    }
    struct iovec iov = { .iov_base = (void *)buf, .iov_len = len };
    return send_via_raw(flags, dest_addr, addrlen, &iov, 1);
}

ssize_t sendmsg(int sockfd, const struct msghdr *msg, int flags) {
    init_syms();
    if (sockfd != g_shim_fd || g_raw_fd < 0) {
        return real_sendmsg(sockfd, msg, flags);
    }
    if (!msg) {
        errno = EINVAL;
        return -1;
    }
    return send_via_raw(flags, (const struct sockaddr *)msg->msg_name, msg->msg_namelen,
                        msg->msg_iov, (size_t)msg->msg_iovlen);
}

ssize_t recvmsg(int sockfd, struct msghdr *msg, int flags) {
    init_syms();
    if (sockfd != g_shim_fd) {
        return real_recvmsg(sockfd, msg, flags);
    }

    uint8_t buf[4096];
    for (;;) {
        struct sockaddr_ll sll;
        struct iovec iov = { .iov_base = buf, .iov_len = sizeof(buf) };
        struct msghdr pm;
        memset(&pm, 0, sizeof(pm));
        pm.msg_name = &sll;
        pm.msg_namelen = sizeof(sll);
        pm.msg_iov = &iov;
        pm.msg_iovlen = 1;

        ssize_t n = real_recvmsg(sockfd, &pm, flags);
        if (n < 0) {
            return n;
        }

        if (sll.sll_pkttype == PACKET_OUTGOING ||
            n < (ssize_t)(sizeof(struct ip6_hdr) + sizeof(struct udphdr))) {
            continue;
        }

        const struct ip6_hdr *ip6 = (const struct ip6_hdr *)buf;
        if ((ip6->ip6_vfc >> 4) != 6 || ip6->ip6_nxt != IPPROTO_UDP) {
            continue;
        }
        const struct udphdr *uh = (const struct udphdr *)(buf + sizeof(struct ip6_hdr));
        if (uh->uh_dport != htons(DHCPV6_CLIENT_PORT)) {
            continue;
        }

        size_t uh_len = ntohs(uh->uh_ulen);
        size_t avail = (size_t)n - sizeof(struct ip6_hdr);
        if (uh_len < sizeof(struct udphdr) || uh_len > avail) {
            uh_len = avail;
        }
        size_t payload_len = uh_len - sizeof(struct udphdr);
        const uint8_t *payload = buf + sizeof(struct ip6_hdr) + sizeof(struct udphdr);

        size_t copied = 0;
        for (size_t i = 0; i < (size_t)msg->msg_iovlen && copied < payload_len; i++) {
            size_t chunk = payload_len - copied;
            if (chunk > msg->msg_iov[i].iov_len) {
                chunk = msg->msg_iov[i].iov_len;
            }
            memcpy(msg->msg_iov[i].iov_base, payload + copied, chunk);
            copied += chunk;
        }

        if (msg->msg_name && msg->msg_namelen >= sizeof(struct sockaddr_in6)) {
            struct sockaddr_in6 *src6 = (struct sockaddr_in6 *)msg->msg_name;
            memset(src6, 0, sizeof(*src6));
            src6->sin6_family = AF_INET6;
            src6->sin6_port = uh->uh_sport;
            src6->sin6_addr = ip6->ip6_src;
            if (IN6_IS_ADDR_LINKLOCAL(&ip6->ip6_src)) {
                src6->sin6_scope_id = (uint32_t)sll.sll_ifindex;
            }
            msg->msg_namelen = sizeof(struct sockaddr_in6);
        }

        if (msg->msg_control && msg->msg_controllen >= CMSG_SPACE(sizeof(struct in6_pktinfo))) {
            struct cmsghdr *cmsg = CMSG_FIRSTHDR(msg);
            if (cmsg) {
                cmsg->cmsg_level = IPPROTO_IPV6;
                cmsg->cmsg_type = IPV6_PKTINFO;
                cmsg->cmsg_len = CMSG_LEN(sizeof(struct in6_pktinfo));
                struct in6_pktinfo *pi = (struct in6_pktinfo *)CMSG_DATA(cmsg);
                pi->ipi6_addr = ip6->ip6_dst;
                pi->ipi6_ifindex = (unsigned int)sll.sll_ifindex;
                msg->msg_controllen = CMSG_SPACE(sizeof(struct in6_pktinfo));
            }
        } else {
            msg->msg_controllen = 0;
        }

        msg->msg_flags = (copied < payload_len) ? MSG_TRUNC : 0;
        return (ssize_t)copied;
    }
}

int close(int fd) {
    init_syms();
    if (fd == g_shim_fd) {
        if (g_raw_fd >= 0) {
            real_close(g_raw_fd);
            g_raw_fd = -1;
        }
        g_shim_fd = -1;
        g_ifidx = 0;
    }
    return real_close(fd);
}
