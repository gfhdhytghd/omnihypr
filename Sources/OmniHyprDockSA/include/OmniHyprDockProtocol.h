// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition architecture adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

#ifndef OMNIHYPR_DOCK_PROTOCOL_H
#define OMNIHYPR_DOCK_PROTOCOL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OMNIHYPR_DOCK_MAGIC 0x4F484453u /* 'OHDS' */
#define OMNIHYPR_DOCK_PROTOCOL_VERSION 1u
#define OMNIHYPR_DOCK_SOCKET_FORMAT "/tmp/omnihypr-dock-%u.socket"
#define OMNIHYPR_DOCK_MAX_BATCH 64u

enum {
    OMNIHYPR_DOCK_OP_PING = 1,
    OMNIHYPR_DOCK_OP_GET_SUBLEVEL = 2,
    OMNIHYPR_DOCK_OP_SET_SUBLEVEL = 3,
    OMNIHYPR_DOCK_OP_SET_SUBLEVEL_BATCH = 4,
    OMNIHYPR_DOCK_OP_RESTORE_SESSION = 5,
};

enum {
    /* When set on SET_SUBLEVEL / SET_SUBLEVEL_BATCH, do not auto-restore on client disconnect. */
    OMNIHYPR_DOCK_FLAG_PERSIST = 1u << 0,
};

enum {
    OMNIHYPR_DOCK_STATUS_OK = 0,
    OMNIHYPR_DOCK_STATUS_BAD_REQUEST = 1,
    OMNIHYPR_DOCK_STATUS_UNSUPPORTED = 2,
    OMNIHYPR_DOCK_STATUS_UNAUTHORIZED = 3,
    OMNIHYPR_DOCK_STATUS_SLS_ERROR = 4,
    OMNIHYPR_DOCK_STATUS_NO_API = 5,
};

typedef struct {
    uint32_t magic;
    uint16_t version;
    uint8_t opcode;
    uint8_t flags;
    uint32_t count;
    uint32_t reserved;
} OmniHyprDockRequestHeader;

typedef struct {
    uint32_t window_id;
    int32_t sublevel;
} OmniHyprDockWindowOp;

typedef struct {
    uint32_t magic;
    uint16_t version;
    uint8_t status;
    uint8_t reserved0;
    uint32_t count;
    int32_t dock_pid;
} OmniHyprDockReplyHeader;

typedef struct {
    uint32_t window_id;
    int32_t sublevel;
    int32_t sls_error;
} OmniHyprDockWindowResult;

_Static_assert(sizeof(OmniHyprDockRequestHeader) == 16, "Request header must be 16 bytes");
_Static_assert(sizeof(OmniHyprDockWindowOp) == 8, "WindowOp must be 8 bytes");
_Static_assert(sizeof(OmniHyprDockReplyHeader) == 16, "Reply header must be 16 bytes");
_Static_assert(sizeof(OmniHyprDockWindowResult) == 12, "WindowResult must be 12 bytes");

#ifdef __cplusplus
}
#endif

#endif /* OMNIHYPR_DOCK_PROTOCOL_H */
