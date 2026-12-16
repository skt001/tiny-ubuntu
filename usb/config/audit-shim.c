/*
 * SPDX-License-Identifier: MIT
 * fakeaudit-shim.so — audit-netlink stub for unprivileged builds.
 *
 * Built and used only by build.sh's unprivileged (fakechroot) path.
 * Problem: shadow-utils tools (groupadd/useradd/usermod, called from
 * many maintainer scripts) abort with "Cannot open audit interface"
 * when they cannot create an AF_NETLINK/NETLINK_AUDIT socket. In
 * restricted sandboxes/containers that socket creation fails with
 * EPERM (and AF_UNIX socketpair is often blocked too), which would
 * otherwise make package configuration fail.
 *
 * This shim interposes socket(2): audit-protocol requests get a
 * /dev/null descriptor marked as fake, and bind/connect/setsockopt/
 * sendmsg/sendto/close on fake descriptors succeed silently.
 * Audit logging during the build is simply discarded; the resulting
 * image is unaffected (audit works normally on the booted system).
 *
 * Loaded via LD_PRELOAD=<host path to this file> alongside
 * libfakeroot/libfakechroot. The file is never installed into the
 * rootfs. Remove this whole mechanism if your build host allows
 * NETLINK_AUDIT sockets — it is not needed then.
 */
#define _GNU_SOURCE
#include <sys/socket.h>
#include <sys/types.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <unistd.h>
#include <string.h>

static int (*real_socket)(int, int, int);
static unsigned char fakefd[4096];

static int isfake(int fd)
{
    return fd >= 0 && fd < 4096 && fakefd[fd];
}

int socket(int domain, int type, int protocol)
{
    if (!real_socket)
        real_socket = (int (*)(int, int, int))dlsym(RTLD_NEXT, "socket");
    if (domain == AF_NETLINK && protocol == 9) { /* NETLINK_AUDIT */
        int fd = open("/dev/null", O_RDWR);
        if (fd >= 0) {
            if (fd < 4096)
                fakefd[fd] = 1;
            return fd;
        }
    }
    return real_socket(domain, type, protocol);
}

int bind(int fd, const struct sockaddr *a, socklen_t l)
{
    static int (*real_bind)(int, const struct sockaddr *, socklen_t);
    if (isfake(fd))
        return 0;
    if (!real_bind)
        real_bind = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "bind");
    return real_bind(fd, a, l);
}

int connect(int fd, const struct sockaddr *a, socklen_t l)
{
    static int (*real_connect)(int, const struct sockaddr *, socklen_t);
    if (isfake(fd))
        return 0;
    if (!real_connect)
        real_connect = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "connect");
    return real_connect(fd, a, l);
}

int setsockopt(int fd, int level, int optname, const void *optval, socklen_t optlen)
{
    static int (*real_setsockopt)(int, int, int, const void *, socklen_t);
    if (isfake(fd))
        return 0;
    if (!real_setsockopt)
        real_setsockopt = (int (*)(int, int, int, const void *, socklen_t))dlsym(RTLD_NEXT, "setsockopt");
    return real_setsockopt(fd, level, optname, optval, optlen);
}

ssize_t sendmsg(int fd, const struct msghdr *m, int flags)
{
    static ssize_t (*real_sendmsg)(int, const struct msghdr *, int);
    if (isfake(fd)) {
        ssize_t total = 0;
        if (m)
            for (int i = 0; i < m->msg_iovlen; i++)
                total += (ssize_t)m->msg_iov[i].iov_len;
        return total;
    }
    if (!real_sendmsg)
        real_sendmsg = (ssize_t (*)(int, const struct msghdr *, int))dlsym(RTLD_NEXT, "sendmsg");
    return real_sendmsg(fd, m, flags);
}

ssize_t sendto(int fd, const void *b, size_t len, int flags,
               const struct sockaddr *a, socklen_t al)
{
    static ssize_t (*real_sendto)(int, const void *, size_t, int,
                                   const struct sockaddr *, socklen_t);
    if (isfake(fd))
        return (ssize_t)len;
    if (!real_sendto)
        real_sendto = (ssize_t (*)(int, const void *, size_t, int,
                                    const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "sendto");
    return real_sendto(fd, b, len, flags, a, al);
}

int close(int fd)
{
    static int (*real_close)(int);
    if (fd >= 0 && fd < 4096)
        fakefd[fd] = 0;
    if (!real_close)
        real_close = (int (*)(int))dlsym(RTLD_NEXT, "close");
    return real_close(fd);
}
