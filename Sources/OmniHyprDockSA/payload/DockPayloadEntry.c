// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition architecture adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

#include "DockPayloadServer.h"
#include "../include/OmniHyprDockProtocol.h"

#include <dlfcn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>

static atomic_int g_payload_initialized = 0;
static OmniHyprDockServer *g_server = NULL;

static void *resolve_skylight_symbol(void *handle, const char *name) {
    void *sym = dlsym(RTLD_DEFAULT, name);
    if (!sym && handle) {
        sym = dlsym(handle, name);
    }
    return sym;
}

__attribute__((constructor))
static void omni_hypr_dock_payload_init(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_payload_initialized, &expected, 1)) {
        return;
    }

    void *skylight = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        RTLD_LAZY | RTLD_NOLOAD
    );
    if (!skylight) {
        skylight = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        );
    }

    OmniHyprSkyLightOps ops;
    ops.main_connection_id = (OmniHyprMainConnectionFn)resolve_skylight_symbol(skylight, "SLSMainConnectionID");
    ops.get_sublevel = (OmniHyprGetWindowSubLevelFn)resolve_skylight_symbol(skylight, "SLSGetWindowSubLevel");
    ops.set_sublevel = (OmniHyprSetWindowSubLevelFn)resolve_skylight_symbol(skylight, "SLSSetWindowSubLevel");

    if (!ops.main_connection_id || !ops.get_sublevel || !ops.set_sublevel) {
        return;
    }

    uid_t uid = getuid();
    char socket_path[104];
    int written = snprintf(socket_path, sizeof(socket_path), OMNIHYPR_DOCK_SOCKET_FORMAT, (unsigned)uid);
    if (written <= 0 || (size_t)written >= sizeof(socket_path)) {
        return;
    }

    g_server = omni_hypr_dock_server_start(socket_path, uid, (int32_t)getpid(), &ops);
}
