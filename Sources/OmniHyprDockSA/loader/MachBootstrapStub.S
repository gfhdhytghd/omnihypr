// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition architecture adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.
//
// Position-independent ARM64/ARM64e remote bootstrap stub copied into an RX
// page inside Dock.app.
//
// Entry convention:
//   x0 = OmniHyprDockBootstrap *ctx (in remote RW page)
//
// Field offsets verified by _Static_assert in DockLoader.c:
//   0    : pthread_create_from_mach_thread_addr
//   8    : dlopen_addr
//   16   : dlerror_addr
//   24   : mach_thread_self_addr
//   32   : thread_suspend_addr
//   40   : pthread_handle
//   48   : dlopen_handle
//   56   : mach_done
//   60   : pthread_done
//   64   : pthread_rc
//   72   : payload_path[1024]
//   1096 : error_buf[512]

.section __TEXT,__text,regular,pure_instructions
.p2align 4
.globl _omni_hypr_mach_entry
.globl _omni_hypr_pthread_entry
.globl _omni_hypr_stub_end

_omni_hypr_mach_entry:
    stp     x29, x30, [sp, #-32]!
    mov     x29, sp
    str     x19, [sp, #16]
    mov     x19, x0

    // pthread_create_from_mach_thread(&ctx->pthread_handle, NULL, pthread_entry, ctx)
    add     x0, x19, #40
    mov     x1, #0
    adr     x2, _omni_hypr_pthread_entry
#if defined(__arm64e__)
    paciza  x2
#endif
    mov     x3, x19
    ldr     x8, [x19, #0]
    blr     x8

    // Record return code and signal mach_done = 1
    str     w0, [x19, #64]
    mov     w9, #1
    add     x10, x19, #56
    stlr    w9, [x10]

    // Park this bare Mach thread without calling MIG RPCs (bare Mach threads
    // have no pthread TSD for mig_get_reply_port). The loader terminates this
    // thread as soon as the spawned pthread finishes dlopen().
L_omni_hypr_idle_loop:
    yield
    b       L_omni_hypr_idle_loop

.p2align 4
_omni_hypr_pthread_entry:
#if defined(__arm64e__)
    pacibsp
#endif
    stp     x29, x30, [sp, #-32]!
    mov     x29, sp
    str     x19, [sp, #16]
    mov     x19, x0

    // handle = dlopen(ctx->payload_path, RTLD_NOW | RTLD_LOCAL) (0x2 | 0x4 = 6)
    add     x0, x19, #72
    mov     w1, #6
    ldr     x8, [x19, #8]
    blr     x8
    str     x0, [x19, #48]
    cbnz    x0, L_omni_hypr_pthread_finish

    // On failure, capture dlerror() into ctx->error_buf (max 511 bytes + NUL).
    ldr     x8, [x19, #16]
    cbz     x8, L_omni_hypr_pthread_finish
    blr     x8
    cbz     x0, L_omni_hypr_pthread_finish
    add     x1, x19, #1096
    mov     w2, #511
L_omni_hypr_copy_err:
    cbz     w2, L_omni_hypr_copy_nul
    ldrb    w3, [x0], #1
    strb    w3, [x1], #1
    cbz     w3, L_omni_hypr_pthread_finish
    sub     w2, w2, #1
    b       L_omni_hypr_copy_err
L_omni_hypr_copy_nul:
    strb    wzr, [x1]

L_omni_hypr_pthread_finish:
    mov     w9, #1
    add     x10, x19, #60
    stlr    w9, [x10]

    mov     x0, #0
    ldr     x19, [sp, #16]
    ldp     x29, x30, [sp], #32
#if defined(__arm64e__)
    retab
#else
    ret
#endif

_omni_hypr_stub_end:
