// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition architecture adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

#ifndef OMNIHYPR_DOCK_PAYLOAD_SERVER_H
#define OMNIHYPR_DOCK_PAYLOAD_SERVER_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t (*OmniHyprMainConnectionFn)(void);
typedef int32_t (*OmniHyprGetWindowSubLevelFn)(int32_t cid, uint32_t wid);
typedef int32_t (*OmniHyprSetWindowSubLevelFn)(int32_t cid, uint32_t wid, int32_t sublevel);

typedef struct {
    OmniHyprMainConnectionFn main_connection_id;
    OmniHyprGetWindowSubLevelFn get_sublevel;
    OmniHyprSetWindowSubLevelFn set_sublevel;
} OmniHyprSkyLightOps;

typedef struct OmniHyprDockServer OmniHyprDockServer;

/*
 * Start the Unix domain socket server on socket_path.
 * Only peer UIDs matching allowed_uid (and root for PING) are accepted.
 * Returns NULL on failure.
 */
OmniHyprDockServer *omni_hypr_dock_server_start(
    const char *socket_path,
    uid_t allowed_uid,
    int32_t reported_pid,
    const OmniHyprSkyLightOps *ops
);

/*
 * Stop a running server, join its accept thread, and unlink socket_path.
 */
void omni_hypr_dock_server_stop(OmniHyprDockServer *server);

#ifdef __cplusplus
}
#endif

#endif /* OMNIHYPR_DOCK_PAYLOAD_SERVER_H */
