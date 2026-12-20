// SPDX-License-Identifier: GPL-2.0-only
#include "../include/OmniHyprDockProtocol.h"
#include "../payload/DockPayloadServer.h"

#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int32_t g_levels[256];
static int32_t g_fail_wid = -1;

static int32_t mock_main_cid(void) { return 42; }

static int32_t mock_get_sublevel(int32_t cid, uint32_t wid) {
    assert(cid == 42);
    if (wid >= 256) return 0;
    return g_levels[wid];
}

static int32_t mock_set_sublevel(int32_t cid, uint32_t wid, int32_t level) {
    assert(cid == 42);
    if ((int32_t)wid == g_fail_wid) return 1000;
    if (wid >= 256) return 1001;
    g_levels[wid] = level;
    return 0;
}

static int connect_sock(const char *path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(fd >= 0);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    assert(rc == 0);
    return fd;
}

static void send_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        assert(n > 0);
        p += (size_t)n;
        len -= (size_t)n;
    }
}

static void recv_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = recv(fd, p, len, 0);
        assert(n > 0);
        p += (size_t)n;
        len -= (size_t)n;
    }
}

int main(void) {
    memset(g_levels, 0, sizeof(g_levels));
    char path[96];
    snprintf(path, sizeof(path), "/tmp/omnihypr-dock-test-%d.socket", (int)getpid());

    OmniHyprSkyLightOps ops = {
        .main_connection_id = mock_main_cid,
        .get_sublevel = mock_get_sublevel,
        .set_sublevel = mock_set_sublevel,
    };

    OmniHyprDockServer *server = omni_hypr_dock_server_start(path, getuid(), 7777, &ops);
    assert(server != NULL);

    /* 1. PING */
    int fd = connect_sock(path);
    OmniHyprDockRequestHeader req = {
        .magic = OMNIHYPR_DOCK_MAGIC,
        .version = OMNIHYPR_DOCK_PROTOCOL_VERSION,
        .opcode = OMNIHYPR_DOCK_OP_PING,
        .flags = 0,
        .count = 0,
        .reserved = 0,
    };
    send_all(fd, &req, sizeof(req));
    OmniHyprDockReplyHeader reply;
    recv_all(fd, &reply, sizeof(reply));
    assert(reply.magic == OMNIHYPR_DOCK_MAGIC);
    assert(reply.version == OMNIHYPR_DOCK_PROTOCOL_VERSION);
    assert(reply.status == OMNIHYPR_DOCK_STATUS_OK);
    assert(reply.dock_pid == 7777);
    assert(reply.count == 0);

    /* 2. SET_SUBLEVEL_BATCH (session-owned) + partial SLS error */
    g_fail_wid = 12;
    req.opcode = OMNIHYPR_DOCK_OP_SET_SUBLEVEL_BATCH;
    req.flags = 0;
    req.count = 3;
    OmniHyprDockWindowOp batch[3] = {
        {.window_id = 10, .sublevel = -20},
        {.window_id = 11, .sublevel = -20},
        {.window_id = 12, .sublevel = -20},
    };
    send_all(fd, &req, sizeof(req));
    send_all(fd, batch, sizeof(batch));

    OmniHyprDockWindowResult results[3];
    recv_all(fd, &reply, sizeof(reply));
    assert(reply.status == OMNIHYPR_DOCK_STATUS_SLS_ERROR);
    assert(reply.count == 3);
    recv_all(fd, results, sizeof(results));
    assert(results[0].window_id == 10 && results[0].sublevel == -20 && results[0].sls_error == 0);
    assert(results[1].window_id == 11 && results[1].sublevel == -20 && results[1].sls_error == 0);
    assert(results[2].window_id == 12 && results[2].sublevel == 0 && results[2].sls_error == 1000);
    assert(g_levels[10] == -20 && g_levels[11] == -20 && g_levels[12] == 0);

    /* 3. SET_SUBLEVEL with FLAG_PERSIST stays after disconnect */
    req.opcode = OMNIHYPR_DOCK_OP_SET_SUBLEVEL;
    req.flags = OMNIHYPR_DOCK_FLAG_PERSIST;
    req.count = 1;
    OmniHyprDockWindowOp persist_op = {.window_id = 13, .sublevel = -20};
    send_all(fd, &req, sizeof(req));
    send_all(fd, &persist_op, sizeof(persist_op));
    OmniHyprDockWindowResult single_res;
    recv_all(fd, &reply, sizeof(reply));
    assert(reply.status == OMNIHYPR_DOCK_STATUS_OK && reply.count == 1);
    recv_all(fd, &single_res, sizeof(single_res));
    assert(single_res.sublevel == -20 && single_res.sls_error == 0);
    assert(g_levels[13] == -20);

    /* 4. Abrupt client disconnect auto-restores session-owned windows (10, 11) but not persisted (13) */
    close(fd);
    for (int i = 0; i < 100 && (g_levels[10] != 0 || g_levels[11] != 0); i++) {
        usleep(5000);
    }
    assert(g_levels[10] == 0);
    assert(g_levels[11] == 0);
    assert(g_levels[13] == -20);

    /* 5. Explicit RESTORE_SESSION + GET_SUBLEVEL */
    fd = connect_sock(path);
    req.opcode = OMNIHYPR_DOCK_OP_SET_SUBLEVEL;
    req.flags = 0;
    req.count = 1;
    OmniHyprDockWindowOp op20 = {.window_id = 20, .sublevel = -20};
    send_all(fd, &req, sizeof(req));
    send_all(fd, &op20, sizeof(op20));
    recv_all(fd, &reply, sizeof(reply));
    recv_all(fd, &single_res, sizeof(single_res));
    assert(g_levels[20] == -20);

    req.opcode = OMNIHYPR_DOCK_OP_RESTORE_SESSION;
    req.flags = 0;
    req.count = 0;
    send_all(fd, &req, sizeof(req));
    recv_all(fd, &reply, sizeof(reply));
    assert(reply.status == OMNIHYPR_DOCK_STATUS_OK);
    assert(g_levels[20] == 0);

    req.opcode = OMNIHYPR_DOCK_OP_GET_SUBLEVEL;
    req.count = 1;
    OmniHyprDockWindowOp get13 = {.window_id = 13, .sublevel = 0};
    send_all(fd, &req, sizeof(req));
    send_all(fd, &get13, sizeof(get13));
    recv_all(fd, &reply, sizeof(reply));
    recv_all(fd, &single_res, sizeof(single_res));
    assert(reply.status == OMNIHYPR_DOCK_STATUS_OK);
    assert(single_res.sublevel == -20);
    close(fd);

    /* 6. Bad magic is rejected cleanly without killing server */
    fd = connect_sock(path);
    OmniHyprDockRequestHeader bad = req;
    bad.magic = 0xDEADBEEFu;
    send_all(fd, &bad, sizeof(bad));
    recv_all(fd, &reply, sizeof(reply));
    assert(reply.status == OMNIHYPR_DOCK_STATUS_BAD_REQUEST);
    close(fd);

    omni_hypr_dock_server_stop(server);
    puts("test_dock_server: PASS");
    return 0;
}
