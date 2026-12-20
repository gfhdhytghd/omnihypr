// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition architecture adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

#include "DockPayloadServer.h"
#include "../include/OmniHyprDockProtocol.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#define MAX_OWNED_WINDOWS_PER_SESSION 512
#define MAX_CONCURRENT_CLIENTS 16

typedef struct {
    uint32_t window_id;
    int32_t original_sublevel;
    int32_t applied_sublevel;
} OwnedWindowEntry;

struct OmniHyprDockServer {
    int listen_fd;
    int wakeup_pipe[2];
    uid_t allowed_uid;
    int32_t reported_pid;
    OmniHyprSkyLightOps ops;
    pthread_mutex_t ops_lock;
    pthread_mutex_t client_count_lock;
    int active_clients;
    pthread_t accept_thread;
    bool running;
    char socket_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
};

typedef struct {
    OmniHyprDockServer *server;
    int client_fd;
    uid_t peer_uid;
} ClientArgs;

static bool read_exact(int fd, void *buf, size_t len, int wakeup_fd) {
    uint8_t *p = (uint8_t *)buf;
    size_t remaining = len;
    while (remaining > 0) {
        struct pollfd fds[2];
        fds[0].fd = fd;
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        nfds_t nfds = 1;
        if (wakeup_fd >= 0) {
            fds[1].fd = wakeup_fd;
            fds[1].events = POLLIN;
            fds[1].revents = 0;
            nfds = 2;
        }
        int pr = poll(fds, nfds, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (nfds == 2 && (fds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            return false;
        }
        if (fds[0].revents & (POLLERR | POLLNVAL)) {
            return false;
        }
        ssize_t n = recv(fd, p, remaining, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) {
            return false;
        }
        p += (size_t)n;
        remaining -= (size_t)n;
    }
    return true;
}

static bool write_exact(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t n = send(fd, p, remaining, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) {
            return false;
        }
        p += (size_t)n;
        remaining -= (size_t)n;
    }
    return true;
}

static bool send_reply(
    int fd,
    uint8_t status,
    int32_t dock_pid,
    const OmniHyprDockWindowResult *results,
    uint32_t count
) {
    OmniHyprDockReplyHeader reply;
    memset(&reply, 0, sizeof(reply));
    reply.magic = OMNIHYPR_DOCK_MAGIC;
    reply.version = OMNIHYPR_DOCK_PROTOCOL_VERSION;
    reply.status = status;
    reply.count = count;
    reply.dock_pid = dock_pid;
    if (!write_exact(fd, &reply, sizeof(reply))) {
        return false;
    }
    if (count > 0 && results != NULL) {
        if (!write_exact(fd, results, (size_t)count * sizeof(OmniHyprDockWindowResult))) {
            return false;
        }
    }
    return true;
}

static void owned_track(
    OwnedWindowEntry *entries,
    size_t *entry_count,
    uint32_t wid,
    int32_t original_sublevel,
    int32_t applied_sublevel
) {
    for (size_t i = 0; i < *entry_count; i++) {
        if (entries[i].window_id == wid) {
            if (applied_sublevel == entries[i].original_sublevel) {
                entries[i] = entries[*entry_count - 1];
                (*entry_count)--;
            } else {
                entries[i].applied_sublevel = applied_sublevel;
            }
            return;
        }
    }
    if (applied_sublevel == original_sublevel) {
        return;
    }
    if (*entry_count < MAX_OWNED_WINDOWS_PER_SESSION) {
        entries[*entry_count].window_id = wid;
        entries[*entry_count].original_sublevel = original_sublevel;
        entries[*entry_count].applied_sublevel = applied_sublevel;
        (*entry_count)++;
    }
}

static void owned_restore_all(
    OmniHyprDockServer *server,
    OwnedWindowEntry *entries,
    size_t *entry_count
) {
    if (*entry_count == 0) return;
    if (!server->ops.main_connection_id || !server->ops.get_sublevel || !server->ops.set_sublevel) {
        *entry_count = 0;
        return;
    }
    pthread_mutex_lock(&server->ops_lock);
    int32_t cid = server->ops.main_connection_id();
    for (size_t i = 0; i < *entry_count; i++) {
        int32_t current = server->ops.get_sublevel(cid, entries[i].window_id);
        if (current == entries[i].applied_sublevel) {
            (void)server->ops.set_sublevel(cid, entries[i].window_id, entries[i].original_sublevel);
        }
    }
    pthread_mutex_unlock(&server->ops_lock);
    *entry_count = 0;
}

static void *client_thread_main(void *raw_arg) {
    ClientArgs *args = (ClientArgs *)raw_arg;
    OmniHyprDockServer *server = args->server;
    int fd = args->client_fd;
    uid_t peer_uid = args->peer_uid;
    free(args);

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval send_tv = {.tv_sec = 2, .tv_usec = 0};
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send_tv, sizeof(send_tv));

    OwnedWindowEntry owned[MAX_OWNED_WINDOWS_PER_SESSION];
    size_t owned_count = 0;

    for (;;) {
        OmniHyprDockRequestHeader req;
        if (!read_exact(fd, &req, sizeof(req), server->wakeup_pipe[0])) {
            break;
        }
        if (req.magic != OMNIHYPR_DOCK_MAGIC || req.version != OMNIHYPR_DOCK_PROTOCOL_VERSION) {
            (void)send_reply(fd, OMNIHYPR_DOCK_STATUS_BAD_REQUEST, server->reported_pid, NULL, 0);
            break;
        }

        /* Root is permitted to PING (used by sudo loader); all mutating/query ops require allowed_uid. */
        if (peer_uid != server->allowed_uid && req.opcode != OMNIHYPR_DOCK_OP_PING) {
            if (req.count > 0 && req.count <= OMNIHYPR_DOCK_MAX_BATCH) {
                OmniHyprDockWindowOp discard[OMNIHYPR_DOCK_MAX_BATCH];
                (void)read_exact(fd, discard, (size_t)req.count * sizeof(OmniHyprDockWindowOp), server->wakeup_pipe[0]);
            }
            if (!send_reply(fd, OMNIHYPR_DOCK_STATUS_UNAUTHORIZED, server->reported_pid, NULL, 0)) {
                break;
            }
            continue;
        }

        if (req.opcode == OMNIHYPR_DOCK_OP_PING) {
            if (req.count != 0) {
                (void)send_reply(fd, OMNIHYPR_DOCK_STATUS_BAD_REQUEST, server->reported_pid, NULL, 0);
                break;
            }
            if (!send_reply(fd, OMNIHYPR_DOCK_STATUS_OK, server->reported_pid, NULL, 0)) {
                break;
            }
            continue;
        }

        if (req.opcode == OMNIHYPR_DOCK_OP_RESTORE_SESSION) {
            if (req.count != 0) {
                (void)send_reply(fd, OMNIHYPR_DOCK_STATUS_BAD_REQUEST, server->reported_pid, NULL, 0);
                break;
            }
            owned_restore_all(server, owned, &owned_count);
            if (!send_reply(fd, OMNIHYPR_DOCK_STATUS_OK, server->reported_pid, NULL, 0)) {
                break;
            }
            continue;
        }

        if (req.opcode == OMNIHYPR_DOCK_OP_GET_SUBLEVEL ||
            req.opcode == OMNIHYPR_DOCK_OP_SET_SUBLEVEL ||
            req.opcode == OMNIHYPR_DOCK_OP_SET_SUBLEVEL_BATCH) {
            uint32_t expected_max = (req.opcode == OMNIHYPR_DOCK_OP_SET_SUBLEVEL_BATCH)
                ? OMNIHYPR_DOCK_MAX_BATCH
                : 1u;
            if (req.count == 0 || req.count > expected_max) {
                (void)send_reply(fd, OMNIHYPR_DOCK_STATUS_BAD_REQUEST, server->reported_pid, NULL, 0);
                break;
            }

            OmniHyprDockWindowOp ops_buf[OMNIHYPR_DOCK_MAX_BATCH];
            if (!read_exact(fd, ops_buf, (size_t)req.count * sizeof(OmniHyprDockWindowOp), server->wakeup_pipe[0])) {
                break;
            }

            if (!server->ops.main_connection_id || !server->ops.get_sublevel || !server->ops.set_sublevel) {
                if (!send_reply(fd, OMNIHYPR_DOCK_STATUS_NO_API, server->reported_pid, NULL, 0)) {
                    break;
                }
                continue;
            }

            OmniHyprDockWindowResult results[OMNIHYPR_DOCK_MAX_BATCH];
            uint8_t overall_status = OMNIHYPR_DOCK_STATUS_OK;
            bool persist = (req.flags & OMNIHYPR_DOCK_FLAG_PERSIST) != 0;

            pthread_mutex_lock(&server->ops_lock);
            int32_t cid = server->ops.main_connection_id();
            for (uint32_t i = 0; i < req.count; i++) {
                uint32_t wid = ops_buf[i].window_id;
                results[i].window_id = wid;
                if (wid == 0) {
                    results[i].sublevel = 0;
                    results[i].sls_error = 1001; /* kCGErrorIllegalArgument */
                    overall_status = OMNIHYPR_DOCK_STATUS_BAD_REQUEST;
                    continue;
                }
                if (req.opcode == OMNIHYPR_DOCK_OP_GET_SUBLEVEL) {
                    results[i].sublevel = server->ops.get_sublevel(cid, wid);
                    results[i].sls_error = 0;
                } else {
                    int32_t before = server->ops.get_sublevel(cid, wid);
                    int32_t target = ops_buf[i].sublevel;
                    int32_t err = server->ops.set_sublevel(cid, wid, target);
                    int32_t after = server->ops.get_sublevel(cid, wid);
                    results[i].sublevel = after;
                    results[i].sls_error = err;
                    if (err != 0) {
                        overall_status = OMNIHYPR_DOCK_STATUS_SLS_ERROR;
                    } else if (!persist && after == target) {
                        owned_track(owned, &owned_count, wid, before, after);
                    }
                }
            }
            pthread_mutex_unlock(&server->ops_lock);

            if (!send_reply(fd, overall_status, server->reported_pid, results, req.count)) {
                break;
            }
            continue;
        }

        (void)send_reply(fd, OMNIHYPR_DOCK_STATUS_UNSUPPORTED, server->reported_pid, NULL, 0);
        break;
    }

    owned_restore_all(server, owned, &owned_count);
    close(fd);

    pthread_mutex_lock(&server->client_count_lock);
    server->active_clients--;
    pthread_mutex_unlock(&server->client_count_lock);
    return NULL;
}

static void *accept_thread_main(void *raw_arg) {
    OmniHyprDockServer *server = (OmniHyprDockServer *)raw_arg;

    for (;;) {
        struct pollfd fds[2];
        fds[0].fd = server->listen_fd;
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        fds[1].fd = server->wakeup_pipe[0];
        fds[1].events = POLLIN;
        fds[1].revents = 0;

        int pr = poll(fds, 2, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            break;
        }
        if (!(fds[0].revents & POLLIN)) {
            continue;
        }

        int client_fd = accept(server->listen_fd, NULL, NULL);
        if (client_fd < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            break;
        }

        uid_t euid = (uid_t)-1;
        gid_t egid = (gid_t)-1;
        if (getpeereid(client_fd, &euid, &egid) != 0 ||
            (euid != server->allowed_uid && euid != 0)) {
            close(client_fd);
            continue;
        }

        pthread_mutex_lock(&server->client_count_lock);
        bool can_spawn = server->active_clients < MAX_CONCURRENT_CLIENTS;
        if (can_spawn) {
            server->active_clients++;
        }
        pthread_mutex_unlock(&server->client_count_lock);

        if (!can_spawn) {
            close(client_fd);
            continue;
        }

        ClientArgs *args = (ClientArgs *)calloc(1, sizeof(ClientArgs));
        if (!args) {
            pthread_mutex_lock(&server->client_count_lock);
            server->active_clients--;
            pthread_mutex_unlock(&server->client_count_lock);
            close(client_fd);
            continue;
        }
        args->server = server;
        args->client_fd = client_fd;
        args->peer_uid = euid;

        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        pthread_t tid;
        if (pthread_create(&tid, &attr, client_thread_main, args) != 0) {
            pthread_attr_destroy(&attr);
            free(args);
            pthread_mutex_lock(&server->client_count_lock);
            server->active_clients--;
            pthread_mutex_unlock(&server->client_count_lock);
            close(client_fd);
            continue;
        }
        pthread_attr_destroy(&attr);
    }

    return NULL;
}

OmniHyprDockServer *omni_hypr_dock_server_start(
    const char *socket_path,
    uid_t allowed_uid,
    int32_t reported_pid,
    const OmniHyprSkyLightOps *ops
) {
    if (!socket_path || !ops || strlen(socket_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return NULL;
    }

    OmniHyprDockServer *server = (OmniHyprDockServer *)calloc(1, sizeof(OmniHyprDockServer));
    if (!server) return NULL;

    server->listen_fd = -1;
    server->wakeup_pipe[0] = -1;
    server->wakeup_pipe[1] = -1;
    server->allowed_uid = allowed_uid;
    server->reported_pid = reported_pid;
    server->ops = *ops;
    strncpy(server->socket_path, socket_path, sizeof(server->socket_path) - 1);

    if (pipe(server->wakeup_pipe) != 0) {
        free(server);
        return NULL;
    }
    (void)fcntl(server->wakeup_pipe[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(server->wakeup_pipe[1], F_SETFD, FD_CLOEXEC);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        close(server->wakeup_pipe[0]);
        close(server->wakeup_pipe[1]);
        free(server);
        return NULL;
    }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, socket_path, sizeof(addr.sun_path) - 1);

    (void)unlink(socket_path);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        close(server->wakeup_pipe[0]);
        close(server->wakeup_pipe[1]);
        free(server);
        return NULL;
    }

    /* Restrict socket permissions before calling listen(). */
    (void)chmod(socket_path, 0600);

    if (listen(fd, 8) != 0) {
        close(fd);
        (void)unlink(socket_path);
        close(server->wakeup_pipe[0]);
        close(server->wakeup_pipe[1]);
        free(server);
        return NULL;
    }

    server->listen_fd = fd;
    pthread_mutex_init(&server->ops_lock, NULL);
    pthread_mutex_init(&server->client_count_lock, NULL);

    if (pthread_create(&server->accept_thread, NULL, accept_thread_main, server) != 0) {
        pthread_mutex_destroy(&server->ops_lock);
        pthread_mutex_destroy(&server->client_count_lock);
        close(fd);
        (void)unlink(socket_path);
        close(server->wakeup_pipe[0]);
        close(server->wakeup_pipe[1]);
        free(server);
        return NULL;
    }

    server->running = true;
    return server;
}

void omni_hypr_dock_server_stop(OmniHyprDockServer *server) {
    if (!server) return;
    if (server->running) {
        uint8_t byte = 1;
        (void)write(server->wakeup_pipe[1], &byte, 1);
        (void)pthread_join(server->accept_thread, NULL);
        server->running = false;
    }

    /* Wait briefly for detached client threads to exit cleanly after wakeup_pipe closes. */
    for (int i = 0; i < 100; i++) {
        pthread_mutex_lock(&server->client_count_lock);
        int remaining = server->active_clients;
        pthread_mutex_unlock(&server->client_count_lock);
        if (remaining == 0) break;
        usleep(5000);
    }

    if (server->listen_fd >= 0) close(server->listen_fd);
    if (server->wakeup_pipe[0] >= 0) close(server->wakeup_pipe[0]);
    if (server->wakeup_pipe[1] >= 0) close(server->wakeup_pipe[1]);
    if (server->socket_path[0] != '\0') (void)unlink(server->socket_path);
    pthread_mutex_destroy(&server->ops_lock);
    pthread_mutex_destroy(&server->client_count_lock);
    free(server);
}
