// user/emerald/porygon/lock.asm — Porygon Fail-Closed Lock/Greeter Screen & Tickless Idle Auto-Lock
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.

import "l0/types.asm" as typ
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/runtime.asm" as rt
import "user/emerald/porygon/state.asm" as pstate
import "user/emerald/porygon/anim.asm" as anim
import "user/emerald/porygon/keymap.asm" as keymap

// ============================================================================
// Constants
// ============================================================================

LOCK_FLAG_PASSWORDLESS = 1
LOCK_FLAG_SUBMITTING   = 2
LOCK_FLAG_ERROR        = 4

LOCK_CARD_W_PT         = 320
LOCK_CARD_H_PT         = 270
LOCK_MAX_BULLETS       = 22

HID_KEY_U              = 0x18
HID_KEY_ENTER          = 0x28
HID_KEY_ESC            = 0x29
HID_KEY_BACKSPACE      = 0x2A
HID_KEY_SPACE          = 0x2C
HID_KEY_KP_ENTER       = 0x58

IDLE_REARM_THROTTLE_NS = 1000000000
DPMS_IDLE_SEC          = 30
DPMS_ALL_OFF           = (0xFF << 16) | 0
DPMS_ALL_ON            = (0xFF << 16) | 1

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract disarm_idle_timer
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract arm_idle_timer
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract disarm_dpms_timer
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract arm_dpms_timer
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract wake_from_dpms
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract note_hardware_input
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract set_lock_error
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract send_simple_pointer
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 352
    stack_net 0
end

contract enter_lock_mode
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract exit_lock_mode
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract draw_lock_text
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2560
    stack_net 0
end

contract composite_lock_screen
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 10240
    stack_net 0
end

contract submit_unlock
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract lock_handle_key
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract lock_handle_pointer
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

// ============================================================================
// Read-Only Strings
// ============================================================================

region rodata, align=8
    str_default_user:     byte "Ruby User", 0
    str_hint_enter:       byte "Enter password", 0
    str_hint_nopass:      byte "Press Enter or click Unlock", 0
    str_btn_unlock:       byte "Unlock", 0
    str_btn_signing_in:   byte "Unlocking…", 0
    str_btn_logout:       byte "Log Out", 0
    str_btn_shutdown:     byte "Shut Down", 0
    str_err_incorrect:    byte "Incorrect password", 0
    str_err_cooldown:     byte "Please wait and try again", 0
    str_err_no_auth:      byte "Unable to unlock right now", 0
    str_log_locked:       byte "[porygon] session locked\n", 0
    str_log_unlocked:     byte "[porygon] session unlocked\n", 0
end

// ============================================================================
// Executable Implementation
// ============================================================================

region text, align=16

    // disarm_idle_timer() — cancels any pending KEY_IDLE_LOCK_TIMER via SYS_PORT_CANCEL
    align 4
    disarm_idle_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            a2 = mem64[t0 + pstate.CompositorState.lock_idle_timer_id]
            if a2 == 0 then
                ret
            end
            t1 = 0
            mem64[t0 + pstate.CompositorState.lock_idle_timer_id] = t1
            a1 = mem64[t0 + pstate.CompositorState.port_h]
            if a1 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_PORT_CANCEL
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // arm_idle_timer() — arms one-shot KEY_IDLE_LOCK_TIMER for now + lock_idle_sec * 1e9
    align 4
    arm_idle_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke disarm_idle_timer
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    goto .done
                end
                t1:32 = mem32[t0 + pstate.CompositorState.lock_idle_sec]
                if t1:32 == 0 then
                    goto .done
                end
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                if a1 == 0 then
                    goto .done
                end

                invoke usys.u_clock_monotonic
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.lock_last_input_ns] = r0
                a2:32 = mem32[t0 + pstate.CompositorState.lock_idle_sec]
                movi @t1, pstate.NS_PER_SEC
                a2 *= t1
                a2 += r0

                a0 = sc.SYS_PORT_TIMER
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                a3 = pstate.KEY_IDLE_LOCK_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, pstate.comp
                    mem64[t0 + pstate.CompositorState.lock_idle_timer_id] = r0
                end
            .done:
            end
            ret
        end

    // disarm_dpms_timer() — cancels any pending KEY_DPMS_TIMER via SYS_PORT_CANCEL
    align 4
    disarm_dpms_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            a2 = mem64[t0 + pstate.CompositorState.dpms_timer_h]
            if a2 == 0 then
                ret
            end
            t1 = 0
            mem64[t0 + pstate.CompositorState.dpms_timer_h] = t1
            a1 = mem64[t0 + pstate.CompositorState.port_h]
            if a1 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_PORT_CANCEL
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // arm_dpms_timer() — arms one-shot KEY_DPMS_TIMER for now + 30s while locked (0% idle CPU)
    align 4
    arm_dpms_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke disarm_dpms_timer
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 == 0 then
                    goto .done
                end
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                if a1 == 0 then
                    goto .done
                end

                invoke usys.u_clock_monotonic
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.lock_last_input_ns] = r0
                movi @a2, DPMS_IDLE_SEC
                movi @t1, pstate.NS_PER_SEC
                a2 *= t1
                a2 += r0

                addr @t0, pstate.comp
                a0 = sc.SYS_PORT_TIMER
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                a3 = pstate.KEY_DPMS_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, pstate.comp
                    mem64[t0 + pstate.CompositorState.dpms_timer_h] = r0
                end
            .done:
            end
            ret
        end

    // wake_from_dpms() — instantly unblanks all outputs on IRQ hardware input, re-arms DPMS timer if locked, and repaints
    align 4
    wake_from_dpms:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.dpms_blanked]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_DISPLAY_DPMS
                movi @a3, DPMS_ALL_ON
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.dpms_blanked] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                if t1:32 ~= 0 then
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a2 = 1
                    invoke pstate.hw_cursor_move
                    addr @t0, pstate.comp
                end
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    invoke arm_dpms_timer
                end
                invoke pstate.mark_full_repaint
            end
            ret
        end

    // note_hardware_input() — throttled (1s) re-arm of tickless idle auto-lock (when unlocked)
    // or 30s DPMS blank timer (when locked && !dpms_blanked) — 0 syscalls on fast typing/motion!
    align 4
    note_hardware_input:
        do
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, a1 @ abi.arg1
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.locked]
            if t1:32 ~= 0 then
                t1:32 = mem32[t0 + pstate.CompositorState.dpms_blanked]
                if t1:32 ~= 0 then
                    ret
                end
                frame save abi.lr, align 16
                    invoke usys.u_clock_monotonic
                    addr @t0, pstate.comp
                    t1 = mem64[t0 + pstate.CompositorState.dpms_timer_h]
                    if t1 ~= 0 then
                        a1 = mem64[t0 + pstate.CompositorState.lock_last_input_ns]
                        if r0 >=u a1 then
                            r0 -= a1
                            movi @t1, IDLE_REARM_THROTTLE_NS
                            if r0 <u t1 then
                                goto .done_dpms
                            end
                        end
                    end
                    invoke arm_dpms_timer
                .done_dpms:
                end
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.lock_idle_sec]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, align 16
                invoke usys.u_clock_monotonic
                addr @t0, pstate.comp
                t1 = mem64[t0 + pstate.CompositorState.lock_idle_timer_id]
                if t1 ~= 0 then
                    a1 = mem64[t0 + pstate.CompositorState.lock_last_input_ns]
                    if r0 >=u a1 then
                        r0 -= a1
                        movi @t1, IDLE_REARM_THROTTLE_NS
                        if r0 <u t1 then
                            goto .done
                        end
                    end
                end
                invoke arm_idle_timer
            .done:
            end
            ret
        end

    // set_lock_error(msg_ptr, msg_len) — stores error caption & clears submitting bit
    align 4
    set_lock_error:
        do
            let mptr @ abi.s0, mlen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                mptr := a0
                mlen := a1
                if mlen >u 63 then
                    mlen = 63
                end
                addr @a0, pstate.lock_error_msg
                a1 = 64
                invoke mem.zero
                if mptr ~= 0 then
                    if mlen >u 0 then
                        addr @a0, pstate.lock_error_msg
                        a1 := mptr
                        a2 := mlen
                        invoke mem.copy
                    end
                end
                addr @t0, pstate.lock_error_len
                mem32[t0] = mlen:32
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                a0 = LOCK_FLAG_SUBMITTING
                a0 = ~a0
                t1 &= a0
                if mlen >u 0 then
                    t1 |= LOCK_FLAG_ERROR
                else
                    a0 = LOCK_FLAG_ERROR
                    a0 = ~a0
                    t1 &= a0
                end
                mem32[t0 + pstate.CompositorState.lock_flags] = t1:32
                invoke pstate.mark_full_repaint
            end
            ret
        end

    // send_simple_pointer(slot_ptr, kind) — sends POINTER_CANCEL / POINTER_LEAVE cleanly
    align 4
    send_simple_pointer:
        do
            let slotp @ abi.s0, kind @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, locals(ev: u8[proto.PointerEvent.SIZE]), align 16
                slotp := a0
                kind := a1
                t0 = mem64[slotp + pstate.SurfaceSlot.channel]
                if t0 == 0 then
                    goto .done
                end
                addr_stack @a0, frame.ev
                a1 = proto.PointerEvent.SIZE
                invoke mem.zero
                addr_stack @t0, frame.ev
                t1 = proto.EVENT_POINTER
                mem16[t0 + proto.Header.kind] = t1
                t1 = proto.PointerEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.PointerEvent.kind] = kind:32
                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.PointerEvent.SIZE
                invoke pstate.send_channel_bytes
            .done:
            end
            ret
        end

    // enter_lock_mode() — atomic fail-closed lock transition & full compositor grab/focus/offer scrub
    align 4
    enter_lock_mode:
        do
            let i @ abi.s0, slotp @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                // 1. Set locked state & scrub password + error buffers immediately
                addr @t0, pstate.comp
                t1 = 1
                mem32[t0 + pstate.CompositorState.locked] = t1:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.lock_pass_len] = t1:32
                mem32[t0 + pstate.CompositorState.lock_pass_chars] = t1:32
                mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32
                mem32[t0 + pstate.CompositorState.lock_hover_btn] = t1:32
                mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                mem32[t0 + pstate.CompositorState.halo_cursor] = t1:32
                mem32[t0 + pstate.CompositorState.remote_btn_mask] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                t1 &= LOCK_FLAG_PASSWORDLESS
                mem32[t0 + pstate.CompositorState.lock_flags] = t1:32

                addr @a0, pstate.lock_password
                a1 = 72
                invoke mem.secure_zero

                addr @t0, pstate.lock_error_len
                t1 = 0
                mem32[t0] = t1:32
                addr @t0, pstate.lock_pressed_btn
                mem32[t0] = t1:32

                // 2. Disarm idle auto-lock timer while locked & arm one-shot 30s DPMS blank timer (0% idle CPU)
                invoke disarm_idle_timer
                invoke arm_dpms_timer

                // 3. Clear held button mask & cancel active WM grab (clear STATE_RESIZING on grab_slot if resizing)
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.btn_mask] = t1:32
                a0:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                if a0:32 ~= pstate.GRAB_NONE then
                    if a0:32 == pstate.GRAB_RESIZE then
                        a0 = smem32[t0 + pstate.CompositorState.grab_slot]
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                slotp := r0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                if t0:32 >=u 2 then
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                    if t0:32 == 0 then
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                        t1 = proto.STATE_RESIZING
                                        t1 = ~t1
                                        t0 &= t1
                                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                                        t1 = 0
                                        mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                                        a0 := slotp
                                        invoke pstate.send_configure
                                    end
                                end
                            end
                        end
                    end
                    addr @t0, pstate.comp
                    t1 = pstate.GRAB_NONE
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.grab_slot] = t1:32
                    t1 = pstate.SNAP_NONE
                    mem32[t0 + pstate.CompositorState.snap_preview_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.snap_last_zone] = t1:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.snap_anim_q16] = t1:32
                    mem32[t0 + pstate.CompositorState.drag_kind] = t1:32
                    mem32[t0 + pstate.CompositorState.drag_payload_len] = t1:32
                    a0 = anim.PROP_SNAP_PREVIEW
                    invoke anim.cancel_prop
                    invoke pstate.close_drag_handle
                end

                // 4. Send POINTER_CANCEL to capture_slot & clear capture_slot
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.capture_slot]
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                if a0 >=s 0 then
                    if a0 <s pstate.MAX_SURFACES then
                        invoke pstate.slot_ptr
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                t1 = 0
                                mem32[r0 + pstate.SurfaceSlot.press_serial] = t1:32
                                a0 := r0
                                a1 = proto.POINTER_CANCEL
                                invoke send_simple_pointer
                            end
                        end
                    end
                end

                // 5. Send POINTER_LEAVE to hover_slot & clear hover_slot
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
                if a0 >=s 0 then
                    if a0 <s pstate.MAX_SURFACES then
                        invoke pstate.slot_ptr
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                a0 := r0
                                a1 = proto.POINTER_LEAVE
                                invoke send_simple_pointer
                            end
                        end
                    end
                end

                // 6. Cancel Multitasking View & Alt+Tab overlays (keeping overview_blur_va for lock screen)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                if t1:32 ~= 0 then
                    a0 = anim.PROP_OVERVIEW
                    invoke anim.cancel_prop
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                    mem32[t0 + pstate.CompositorState.overview_exiting] = t1:32
                    mem32[t0 + pstate.CompositorState.overview_dragging] = t1:32
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.overview_drag_slot] = t1:32
                    mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32
                    movi @t1, math.SCALE_ONE
                    mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32
                end
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                if t1:32 ~= 0 then
                    a0 = anim.PROP_ALTTAB
                    invoke anim.cancel_prop
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.alttab_active] = t1:32
                    mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                    mem32[t0 + pstate.CompositorState.alttab_anim_q16] = t1:32
                end

                // 7. Clear active_drag_offer, delivered_offers, pending screenshot_req & system clipboard VmObj
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.screenshot_req] = t1:32
                invoke pstate.close_clip_sys_vmo
                addr @t0, pstate.clip_offer
                t1 = mem64[t0 + pstate.DataOfferSlot.offer_id]
                if t1 ~= 0 then
                    t1:32 = mem32[t0 + pstate.DataOfferSlot.source_slot]
                    movi @a0, pstate.CLIP_SOURCE_SYSTEM
                    if t1:32 == a0:32 then
                        t1 = 0
                        mem64[t0 + pstate.DataOfferSlot.offer_id] = t1
                    end
                end
                addr @t0, pstate.active_drag_offer
                t1 = 0
                mem64[t0 + pstate.DataOfferSlot.offer_id] = t1
                addr @t0, pstate.delivered_offers
                i = 0
                while i <u pstate.MAX_DELIVERED_OFFERS do
                    mem64[t0 + pstate.DataOfferSlot.offer_id] = t1
                    t0 += pstate.DataOfferSlot.SIZE
                    i += 1
                end

                // 8. Unfocus currently focused desktop surface & clear active_app_slot
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.focused_slot] = t1:32
                mem32[t0 + pstate.CompositorState.active_app_slot] = t1:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.active_app_surface_id] = t1:32
                if a0 >=s 0 then
                    if a0 <s pstate.MAX_SURFACES then
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                t1 = proto.STATE_FOCUSED
                                t1 = ~t1
                                t0 &= t1
                                mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                a1 = proto.EVENT_FOCUS
                                a2 = 0
                                a3 = 0
                                invoke pstate.send_header

                                a0 := slotp
                                invoke pstate.send_configure
                            end
                        end
                    end
                end

                // 9. Reset cursor to default & mark full repaint
                addr @t0, pstate.comp
                t1 = 1
                mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                invoke pstate.mark_full_repaint

                addr @a0, str_log_locked
                invoke pstate.log_cstr
            end
            ret
        end

    // exit_lock_mode() — scrubs secrets, clears locked mode, frees blur VMO, re-focuses topmost window & re-arms idle timer
    align 4
    exit_lock_mode:
        do
            let slotp @ abi.s0, top_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                // 1. Scrub password buffer & reset lock UI fields
                addr @a0, pstate.lock_password
                a1 = 72
                invoke mem.secure_zero

                addr @t0, pstate.lock_error_len
                t1 = 0
                mem32[t0] = t1:32
                addr @t0, pstate.lock_pressed_btn
                mem32[t0] = t1:32

                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.lock_pass_len] = t1:32
                mem32[t0 + pstate.CompositorState.lock_pass_chars] = t1:32
                mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32
                mem32[t0 + pstate.CompositorState.lock_hover_btn] = t1:32
                mem32[t0 + pstate.CompositorState.locked] = t1:32
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                t1 &= LOCK_FLAG_PASSWORDLESS
                mem32[t0 + pstate.CompositorState.lock_flags] = t1:32

                // 1b. Disarm DPMS timer & unblank displays if currently blanked
                invoke disarm_dpms_timer
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.dpms_blanked]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.dpms_blanked] = t1:32
                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, pstate.HANDLE_DISPLAY
                    a2 = devt.DEV_OP_DISPLAY_DPMS
                    movi @a3, DPMS_ALL_ON
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 ~= 0 then
                        a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                        a2 = 1
                        invoke pstate.hw_cursor_move
                    end
                end

                // 2. Keep cached blurred wallpaper VMO across unlock (tagged by overview_blur_valid)

                // 3. Re-focus topmost window on active workspace
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                invoke pstate.find_topmost_window
                top_s := r0
                if top_s >=s 0 then
                    if top_s <s pstate.MAX_SURFACES then
                        addr @t0, pstate.comp
                        mem32[t0 + pstate.CompositorState.focused_slot] = top_s:32
                        a0 := top_s
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                t0 |= proto.STATE_FOCUSED
                                mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                                movi @t1, math.SCALE_ONE
                                mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16] = t1:32

                                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                a1 = proto.EVENT_FOCUS
                                a2 = 0
                                a3 = 1
                                invoke pstate.send_header

                                a0 := slotp
                                invoke pstate.send_configure
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                if t0:32 ~= proto.ROLE_PANEL then
                                    addr @t0, pstate.comp
                                    mem32[t0 + pstate.CompositorState.active_app_slot] = top_s:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                                    mem32[t0 + pstate.CompositorState.active_app_surface_id] = t1:32
                                end
                            end
                        end
                    end
                end
                invoke pstate.broadcast_window_list
                a0 = 1
                invoke pstate.broadcast_active_menu

                // 4. Re-arm tickless idle lock timer if enabled
                invoke arm_idle_timer

                // 5. Refresh cursor & mark full repaint
                addr @t0, pstate.comp
                t1 = 1
                mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                invoke pstate.mark_full_repaint

                addr @a0, str_log_unlocked
                invoke pstate.log_cstr
            end
            ret
        end

    // draw_lock_text(dst_s, cen_x_px, cen_y_px, text_ptr, (pt_size << 16) | text_len, fg_argb)
    // Renders centered UTF-8 text via porygon_font_svc; graceful no-op if font not ready.
    align 4
    draw_lock_text:
        do
            let dst_s @ abi.s0, cen_x @ abi.s1, cen_y @ abi.s2, tptr @ abi.s3, tlen @ abi.s4, fsvc @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.font_ready]
            if t1:32 == 0 then
                ret
            end
            t1 = mem64[t0 + pstate.CompositorState.lock_font_svc_ptr]
            if t1 == 0 then
                ret
            end
            if a3 == 0 then
                ret
            end
            t0 := a4
            t0 &= 0xFFFF
            if t0 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(params: u8[font.DrawParams.SIZE], metrics: u8[font.LineMetrics.SIZE], ppem_q6: u64, fg_c: u64), align 16
                dst_s := a0
                cen_x = sext32(a1)
                cen_y = sext32(a2)
                tptr := a3
                tlen := a4
                tlen &= 0xFFFF
                mem64[stack + frame.fg_c] = a5
                addr @t0, pstate.comp
                fsvc = mem64[t0 + pstate.CompositorState.lock_font_svc_ptr]

                a0 := a4
                a0 >>= 16
                a0 &= 0xFFFF
                if a0 == 0 then
                    a0 = 12
                end
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.scale_q16_min1
                r0 <<= 6
                mem64[stack + frame.ppem_q6] = r0

                addr_stack @a1, frame.params
                t0 = font.FACE_SANS_SEMIBOLD
                mem32[a1 + font.DrawParams.face] = t0:32
                mem32[a1 + font.DrawParams.ppem_q6] = r0:32
                t0 = 0
                mem32[a1 + font.DrawParams.x_q6] = t0:32
                mem32[a1 + font.DrawParams.base_y] = t0:32
                t1 = mem64[stack + frame.fg_c]
                mem32[a1 + font.DrawParams.fg_argb] = t1:32
                mem32[a1 + font.DrawParams.flags] = t0:32
                mem32[a1 + font.DrawParams.cell_w] = t0:32
                mem32[a1 + font.DrawParams._pad] = t0:32

                a0 := fsvc
                a2 := tptr
                a3 := tlen
                invoke font.measure_text
                t0 = sext32(r0)
                t0 >>>= 1
                t1 := cen_x
                t1 <<= 6
                t1 -= t0
                addr_stack @a1, frame.params
                mem32[a1 + font.DrawParams.x_q6] = t1:32

                a0 := fsvc
                a1 = font.FACE_SANS_SEMIBOLD
                a2 = mem64[stack + frame.ppem_q6]
                addr_stack @a3, frame.metrics
                invoke font.line_metrics
                addr_stack @a3, frame.metrics
                t0 = smem32[a3 + font.LineMetrics.ascent_px]
                t1 = smem32[a3 + font.LineMetrics.descent_px]
                t0 -= t1
                t0 >>>= 1
                t0 += cen_y
                addr_stack @a2, frame.params
                mem32[a2 + font.DrawParams.base_y] = t0:32

                a0 := fsvc
                a1 := dst_s
                a3 := tptr
                a4 := tlen
                invoke font.draw_text
            end
            ret
        end

    // composite_lock_screen(rx, ry, rw, rh) — renders blurred wallpaper, frosted scrim & Pantheon lock card
    align 4
    composite_lock_screen:
        do
            let rx @ abi.s0, ry @ abi.s1, rw @ abi.s2, rh @ abi.s3, sc_q @ abi.s4, card_lx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u8[blit.BlitSurface.SIZE], sh_spec: u8[effects.ShadowSpec.SIZE], box_spec: u8[surface.RoundedBoxSpec.SIZE], card_ly: u64, sw: u64, sh: u64, acc500: u64, acc300: u64, cx_px: u64, cy_px: u64, cw_px: u64, ch_px: u64, tmp0: u64, tmp1: u64, tmp2: u64, tmp3: u64, init_ch: u8[8]), align 16
                rx:32 := a0:32
                ry:32 := a1:32
                rw:32 := a2:32
                rh:32 := a3:32
                if rw == 0 then
                    goto .done
                end
                if rh == 0 then
                    goto .done
                end

                addr @t0, pstate.comp
                a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                a3:32 = mem32[t0 + pstate.CompositorState.screen_h]
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sw] = a2
                mem64[stack + frame.sh] = a3

                // 1. Init clipped BlitSurface over scanout_va
                addr_stack @a0, frame.surf
                a1 = mem64[t0 + pstate.CompositorState.scanout_va]
                a4 := a2
                invoke blit.surface_init

                addr_stack @a0, frame.surf
                a1 := rx
                a2 := ry
                a3 := rx
                a3 += rw
                a4 := ry
                a4 += rh
                invoke blit.set_clip

                // 2. Blurred wallpaper backdrop (reusing overview_blur_va, direct wallpaper fallback on OOM)
                addr @t0, pstate.comp
                a0 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                a1 = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
                if a0 ~= 0 then
                    if a1 ~= 0 then
                        a2 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                        a3 = mem64[t0 + pstate.CompositorState.overview_blur_bytes]
                        if a2 == 0 then
                            goto .alloc_blur
                        elseif a3 ~= a1 then
                        .alloc_blur:
                            invoke pstate.release_overview_blur
                            addr @t0, pstate.comp
                            a0 = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
                            invoke rt.alloc_rw_vmo
                            if r0 ~= 0 then
                                addr @t0, pstate.comp
                                mem64[t0 + pstate.CompositorState.overview_blur_va] = r0
                                mem64[t0 + pstate.CompositorState.overview_blur_vmo] = r1
                                a1 = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
                                mem64[t0 + pstate.CompositorState.overview_blur_bytes] = a1
                                t1 = 0
                                mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                            end
                            addr @t0, pstate.comp
                        end

                        a2 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                        if a2 ~= 0 then
                            t1:32 = mem32[t0 + pstate.CompositorState.overview_blur_valid]
                            if t1:32 ~= pstate.OVERVIEW_BLUR_LOCK then
                                a0 := a2
                                a1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                                a2:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                                a3 = mem64[stack + frame.sh]
                                a2 *= a3
                                invoke mem.copy

                                addr @t0, pstate.comp
                                a0 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                                a1 = mem64[stack + frame.sw]
                                a2 = mem64[stack + frame.sh]
                                a3 := a1
                                a4 = 12
                                invoke pstate.parallel_blur_backdrop

                                addr @t0, pstate.comp
                                t1 = pstate.OVERVIEW_BLUR_LOCK
                                mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                            end
                            a1 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                        else
                            a1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                        end

                        // Copy dirty rect [rx..rx+rw) x [ry..ry+rh) from src (a1) -> scanout_va
                        mem64[stack + frame.tmp0] = a1          // src_va
                        a0 = mem64[t0 + pstate.CompositorState.scanout_va]
                        mem64[stack + frame.tmp1] = a0          // dst_va
                        t1:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                        mem64[stack + frame.tmp2] = t1          // stride_bytes
                        a2 := ry
                        a3 := ry
                        a3 += rh
                        mem64[stack + frame.tmp3] = a3          // y_end
                        while a2 <u a3 do
                            a4 := a2
                            t0 = mem64[stack + frame.tmp2]
                            a4 *= t0
                            t1 := rx
                            t1 <<= 2
                            a4 += t1
                            a0 = mem64[stack + frame.tmp1]
                            a0 += a4
                            a1 = mem64[stack + frame.tmp0]
                            a1 += a4
                            // Save loop y in card_lx temporarily (unused until step 4)
                            card_lx := a2
                            a2 := rw
                            a2 <<= 2
                            invoke mem.copy
                            a2 := card_lx
                            a2 += 1
                            a3 = mem64[stack + frame.tmp3]
                        end
                        goto .draw_scrim
                    end
                end

                // Fallback solid backdrop if wallpaper_va unavailable
                addr_stack @a0, frame.surf
                a1 := rx
                a2 := ry
                a3 := rw
                a4 := rh
                movi @a5, 0xFF0D111A
                invoke blit.blend_straight_rect

            .draw_scrim:
                // 3. Translucent frosted scrim (0x980D111A)
                addr_stack @a0, frame.surf
                a1 := rx
                a2 := ry
                a3 := rw
                a4 := rh
                movi @a5, 0x980D111A
                invoke blit.blend_straight_rect

                // 4. Resolve active Aqua accent shades
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.accent]
                a1 = color.SHADE_500
                invoke color.accent_shade
                mem64[stack + frame.acc500] = r0

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.accent]
                a1 = color.SHADE_300
                invoke color.accent_shade
                mem64[stack + frame.acc300] = r0

                // 5. Compute centered logical card origin (320 x 270 pt)
                a0 = mem64[stack + frame.sw]
                a1 := sc_q
                invoke math.px_to_pt
                card_lx := r0
                card_lx -= LOCK_CARD_W_PT
                card_lx >>>= 1

                a0 = mem64[stack + frame.sh]
                a1 := sc_q
                invoke math.px_to_pt
                r0 -= LOCK_CARD_H_PT
                r0 >>>= 1
                mem64[stack + frame.card_ly] = r0

                // Scale card rect to physical px
                a0 := card_lx
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.cx_px] = r0

                a0 = mem64[stack + frame.card_ly]
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.cy_px] = r0

                a0 = LOCK_CARD_W_PT
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.cw_px] = r0

                a0 = LOCK_CARD_H_PT
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.ch_px] = r0

                // 6. Card elevation drop shadow
                a0 = 12
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tmp0] = r0                  // card_rad_px

                a0 = 10
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tmp1] = r0                  // sh_off_y

                a0 = 24
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tmp2] = r0                  // sh_spread

                addr_stack @a1, frame.sh_spec
                t0 = mem64[stack + frame.cx_px]
                mem32[a1 + effects.ShadowSpec.x] = t0:32
                t0 = mem64[stack + frame.cy_px]
                mem32[a1 + effects.ShadowSpec.y] = t0:32
                t0 = mem64[stack + frame.cw_px]
                mem32[a1 + effects.ShadowSpec.width] = t0:32
                t0 = mem64[stack + frame.ch_px]
                mem32[a1 + effects.ShadowSpec.height] = t0:32
                t0 = mem64[stack + frame.tmp0]
                mem32[a1 + effects.ShadowSpec.corner_radius] = t0:32
                t0 = mem64[stack + frame.tmp1]
                mem32[a1 + effects.ShadowSpec.offset_y] = t0:32
                t0 = mem64[stack + frame.tmp2]
                mem32[a1 + effects.ShadowSpec.spread] = t0:32
                t0 = 110
                mem32[a1 + effects.ShadowSpec.alpha] = t0:32
                addr_stack @a0, frame.surf
                invoke effects.draw_elevation_shadow

                // 7. Frosted card rounded box with 1px translucent border
                addr_stack @a1, frame.box_spec
                t0 = mem64[stack + frame.cx_px]
                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                t0 = mem64[stack + frame.cy_px]
                mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                t0 = mem64[stack + frame.cw_px]
                mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                t0 = mem64[stack + frame.ch_px]
                mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                t0 = mem64[stack + frame.tmp0]
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                movi @t0, 0xE81C2029
                mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                movi @t0, 0xE8161922
                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                movi @t0, 0x38FFFFFF
                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                movi @t0, 0x20FFFFFF
                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                addr_stack @a0, frame.surf
                invoke surface.draw_bordered_box

                // 8. Centered avatar circle (64 pt diameter = 32 pt radius, tinted with Aqua accent)
                a0 := card_lx
                a0 += 160
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp0] = r0                  // av_cx_px

                a0 = mem64[stack + frame.card_ly]
                a0 += 54
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp1] = r0                  // av_cy_px

                a0 = 32
                a1 := sc_q
                invoke math.scale_q16_min1
                a3 := r0
                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tmp0]
                a2 = mem64[stack + frame.tmp1]
                a4 = mem64[stack + frame.acc500]
                invoke blit.fill_disc_aa

                // User initial glyph inside avatar
                t1 = 'R'
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.lock_display_len]
                if a0:32 >u 0 then
                    addr @t0, pstate.lock_display_name
                    a1 = mem8[t0]
                    if a1 >=u 33 then
                        if a1 <=u 126 then
                            if a1 >=u 'a' then
                                if a1 <=u 'z' then
                                    a1 -= 32
                                end
                            end
                            t1 := a1
                        end
                    end
                end
                addr_stack @a3, frame.init_ch
                mem8[a3] = t1
                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tmp0]
                a2 = mem64[stack + frame.tmp1]
                movi @a4, (24 << 16) | 1
                movi @a5, 0xFFFFFFFF
                invoke draw_lock_text

                // 9. User display_name (fallback "Ruby User")
                a0 = mem64[stack + frame.card_ly]
                a0 += 104
                a1 := sc_q
                invoke math.scale_q16
                a2 := r0
                addr @t0, pstate.comp
                a4:32 = mem32[t0 + pstate.CompositorState.lock_display_len]
                if a4:32 >u 0 then
                    addr @a3, pstate.lock_display_name
                else
                    addr @a3, str_default_user
                    a4 = 9
                end
                movi @t0, 15 << 16
                a4 |= t0
                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tmp0]                  // center_x_px
                movi @a5, 0xFFF5F7FA
                invoke draw_lock_text

                // 10. Password input pill (card_lx + 32, card_ly + 128, 256 x 36 pt)
                a0 := card_lx
                a0 += 32
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp1] = r0                  // pill_x

                a0 = mem64[stack + frame.card_ly]
                a0 += 128
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp2] = r0                  // pill_y

                a0 = 256
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tmp3] = r0                  // pill_w

                a0 = 36
                a1 := sc_q
                invoke math.scale_q16_min1
                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.height] = r0:32

                a0 = 8
                a1 := sc_q
                invoke math.scale_q16_min1
                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = r0:32

                t0 = mem64[stack + frame.tmp1]
                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                t0 = mem64[stack + frame.tmp2]
                mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                t0 = mem64[stack + frame.tmp3]
                mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                movi @t0, 0xCC11141C
                mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                t0 = mem64[stack + frame.acc500]
                movi @t1, 0x00FFFFFF
                t0 &= t1
                movi @t1, 0x99000000
                t0 |= t1
                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                movi @t0, 0x10FFFFFF
                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                addr_stack @a0, frame.surf
                invoke surface.draw_bordered_box

                // Password masked bullets OR hint caption inside pill
                a0 = mem64[stack + frame.card_ly]
                a0 += 146
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp2] = r0                  // pill_cy_px

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.lock_pass_chars]
                if a0:32 >u 0 then
                    if a0 >u LOCK_MAX_BULLETS then
                        a0 = LOCK_MAX_BULLETS
                    end
                    mem64[stack + frame.tmp1] = a0              // n_bullets
                    a0 = 10
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.tmp3] = r0              // step_px

                    a0 = 3
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    // Store bullet_r in box_spec.x scratch slot (unused now)
                    addr_stack @t0, frame.box_spec
                    mem32[t0] = r0:32

                    // start_x = center_x - ((n - 1) * step) / 2
                    a0 = mem64[stack + frame.tmp1]
                    a0 -= 1
                    a1 = mem64[stack + frame.tmp3]
                    a0 *= a1
                    a0 >>>= 1
                    t0 = mem64[stack + frame.tmp0]
                    t0 -= a0
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + 4] = t0:32                       // cur_bx
                    t1 = 0
                    mem32[a1 + 8] = t1:32                       // idx = 0
                    t0 = mem64[stack + frame.tmp1]
                    while t1 <u t0 do
                        addr_stack @a0, frame.surf
                        addr_stack @t0, frame.box_spec
                        a1 = smem32[t0 + 4]
                        a2 = mem64[stack + frame.tmp2]
                        a3:32 = mem32[t0]
                        movi @a4, 0xFFF0F4F8
                        invoke blit.fill_disc_aa

                        addr_stack @t0, frame.box_spec
                        a1 = smem32[t0 + 4]
                        a2 = mem64[stack + frame.tmp3]
                        a1 += a2
                        mem32[t0 + 4] = a1:32
                        t1:32 = mem32[t0 + 8]
                        t1 += 1
                        mem32[t0 + 8] = t1:32
                        t0 = mem64[stack + frame.tmp1]
                    end
                else
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                    t1 &= LOCK_FLAG_PASSWORDLESS
                    if t1 ~= 0 then
                        addr @a3, str_hint_nopass
                        movi @a4, (11 << 16) | 27
                    else
                        addr @a3, str_hint_enter
                        movi @a4, (11 << 16) | 14
                    end
                    addr_stack @a0, frame.surf
                    a1 = mem64[stack + frame.tmp0]
                    a2 = mem64[stack + frame.tmp2]
                    movi @a5, 0xFF9AA4B2
                    invoke draw_lock_text
                end

                // 10b. Crisp 2-letter keymap layout badge inside right edge of password pill (e.g. US, DE, FR)
                a0 := card_lx
                a0 += 268
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp1] = r0                  // badge_cx_px

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.active_keymap]
                invoke keymap.keymap_badge                      // ret0 = ptr, ret1 = 2
                a3 := r0
                a4 := r1
                movi @t0, 10 << 16
                a4 |= t0
                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tmp1]
                a2 = mem64[stack + frame.tmp2]
                movi @a5, 0xFFB8C4D4
                invoke draw_lock_text

                // 11. Inline red error caption if lock_error_len > 0
                addr @t0, pstate.lock_error_len
                a4:32 = mem32[t0]
                if a4:32 >u 0 then
                    mem64[stack + frame.tmp1] = a4
                    a0 = mem64[stack + frame.card_ly]
                    a0 += 178
                    a1 := sc_q
                    invoke math.scale_q16
                    a2 := r0
                    addr_stack @a0, frame.surf
                    a1 = mem64[stack + frame.tmp0]
                    addr @a3, pstate.lock_error_msg
                    a4 = mem64[stack + frame.tmp1]
                    movi @t0, 11 << 16
                    a4 |= t0
                    movi @a5, 0xFFFF6B6B
                    invoke draw_lock_text
                end

                // 12. Primary Aqua-accented Unlock button (card_lx + 32, card_ly + 194, 256 x 34 pt)
                a0 := card_lx
                a0 += 32
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp1] = r0

                a0 = mem64[stack + frame.card_ly]
                a0 += 194
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp2] = r0

                a0 = 256
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tmp3] = r0

                a0 = 34
                a1 := sc_q
                invoke math.scale_q16_min1
                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.height] = r0:32

                a0 = 8
                a1 := sc_q
                invoke math.scale_q16_min1
                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = r0:32

                t0 = mem64[stack + frame.tmp1]
                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                t0 = mem64[stack + frame.tmp2]
                mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                t0 = mem64[stack + frame.tmp3]
                mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                if t1:32 == 1 then
                    t0 = mem64[stack + frame.acc300]
                else
                    t0 = mem64[stack + frame.acc500]
                end
                mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                movi @t0, 0x30FFFFFF
                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                movi @t0, 0x28FFFFFF
                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                addr_stack @a0, frame.surf
                invoke surface.draw_bordered_box

                a0 = mem64[stack + frame.card_ly]
                a0 += 211
                a1 := sc_q
                invoke math.scale_q16
                a2 := r0
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                t1 &= LOCK_FLAG_SUBMITTING
                if t1 ~= 0 then
                    addr @a3, str_btn_signing_in
                    movi @a4, (12 << 16) | 12
                else
                    addr @a3, str_btn_unlock
                    movi @a4, (12 << 16) | 6
                end
                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tmp0]
                movi @a5, 0xFFFFFFFF
                invoke draw_lock_text

                // 13. Secondary bottom triggers: Log Out (hover 2) & Shut Down (hover 3)
                a0 = mem64[stack + frame.card_ly]
                a0 += 238
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp2] = r0                  // bot_y_px

                a0 = mem64[stack + frame.card_ly]
                a0 += 250
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tmp3] = r0                  // bot_cy_px

                // Log Out hover pill
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                if t1:32 == 2 then
                    a0 := card_lx
                    a0 += 32
                    a1 := sc_q
                    invoke math.scale_q16
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.x] = r0:32
                    a0 = 120
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.width] = r0:32
                    a0 = 24
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.height] = r0:32
                    a0 = 6
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = r0:32
                    t0 = mem64[stack + frame.tmp2]
                    mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t0, 0x26FFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    movi @t0, 0x22FFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    addr_stack @a0, frame.surf
                    invoke surface.draw_bordered_box
                end

                a0 := card_lx
                a0 += 92
                a1 := sc_q
                invoke math.scale_q16
                a1 := r0
                addr_stack @a0, frame.surf
                a2 = mem64[stack + frame.tmp3]
                addr @a3, str_btn_logout
                movi @a4, (11 << 16) | 7
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                if t1:32 == 2 then
                    movi @a5, 0xFFFFFFFF
                else
                    movi @a5, 0xFFD0D6E0
                end
                invoke draw_lock_text

                // Shut Down hover pill
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                if t1:32 == 3 then
                    a0 := card_lx
                    a0 += 168
                    a1 := sc_q
                    invoke math.scale_q16
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.x] = r0:32
                    a0 = 120
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.width] = r0:32
                    a0 = 24
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.height] = r0:32
                    a0 = 6
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = r0:32
                    t0 = mem64[stack + frame.tmp2]
                    mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t0, 0x26FFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    movi @t0, 0x22FFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    addr_stack @a0, frame.surf
                    invoke surface.draw_bordered_box
                end

                a0 := card_lx
                a0 += 228
                a1 := sc_q
                invoke math.scale_q16
                a1 := r0
                addr_stack @a0, frame.surf
                a2 = mem64[stack + frame.tmp3]
                addr @a3, str_btn_shutdown
                movi @a4, (11 << 16) | 9
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                if t1:32 == 3 then
                    movi @a5, 0xFFFFFFFF
                else
                    movi @a5, 0xFFD0D6E0
                end
                invoke draw_lock_text

            .done:
            end
            ret
        end

    // submit_unlock() — submits UnlockAttemptMsg over HANDLE_SHELL and immediately scrubs password bytes
    align 4
    submit_unlock:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // Guard against double-submit while an unlock attempt is already in flight
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.lock_flags]
            a0 &= LOCK_FLAG_SUBMITTING
            if a0 ~= 0 then
                ret
            end

            frame save abi.lr, locals(msg: u8[proto.UnlockAttemptMsg.SIZE]), align 16
                // Enforce rate-limit cooldown if active
                addr @t0, pstate.comp
                a0 = mem64[t0 + pstate.CompositorState.lock_cooldown_until_ns]
                if a0 ~= 0 then
                    invoke usys.u_clock_monotonic
                    addr @t0, pstate.comp
                    a1 = mem64[t0 + pstate.CompositorState.lock_cooldown_until_ns]
                    if r0 <u a1 then
                        addr @a0, str_err_cooldown
                        a1 = 25
                        invoke set_lock_error
                        goto .done
                    end
                    t1 = 0
                    mem64[t0 + pstate.CompositorState.lock_cooldown_until_ns] = t1
                end

                // Immediate passwordless unlock when passwordless_ok && lock_pass_len == 0
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                a0 &= LOCK_FLAG_PASSWORDLESS
                if a0 ~= 0 then
                    a1:32 = mem32[t0 + pstate.CompositorState.lock_pass_len]
                    if a1:32 == 0 then
                        invoke exit_lock_mode
                        goto .done
                    end
                end

                // Build UnlockAttemptMsg on stack & send over HANDLE_SHELL
                t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                if t1:32 == 0 then
                    addr @a0, pstate.lock_password
                    a1 = 72
                    invoke mem.secure_zero
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.lock_pass_len] = t1:32
                    mem32[t0 + pstate.CompositorState.lock_pass_chars] = t1:32
                    addr @a0, str_err_no_auth
                    a1 = 26
                    invoke set_lock_error
                    goto .done
                end

                addr_stack @a0, frame.msg
                a1 = proto.UnlockAttemptMsg.SIZE
                invoke mem.zero

                addr_stack @t0, frame.msg
                t1 = proto.SHELL_UNLOCK_ATTEMPT
                mem16[t0 + proto.Header.kind] = t1
                t1 = proto.UnlockAttemptMsg.SIZE
                mem32[t0 + proto.Header.size] = t1:32

                addr @a1, pstate.comp
                a2:32 = mem32[a1 + pstate.CompositorState.lock_user_len]
                if a2 >u 31 then
                    a2 = 31
                end
                mem16[t0 + proto.UnlockAttemptMsg.user_len] = a2
                if a2 >u 0 then
                    a0 := t0
                    a0 += proto.UnlockAttemptMsg.username
                    addr @a1, pstate.lock_username
                    invoke mem.copy
                end

                addr_stack @t0, frame.msg
                addr @a1, pstate.comp
                a2:32 = mem32[a1 + pstate.CompositorState.lock_pass_len]
                if a2 >u 71 then
                    a2 = 71
                end
                mem16[t0 + proto.UnlockAttemptMsg.pass_len] = a2
                if a2 >u 0 then
                    a0 := t0
                    a0 += proto.UnlockAttemptMsg.password
                    addr @a1, pstate.lock_password
                    invoke mem.copy
                end

                movi @a0, pstate.HANDLE_SHELL
                addr_stack @a1, frame.msg
                a2 = proto.UnlockAttemptMsg.SIZE
                invoke pstate.send_channel_bytes

                // IMMEDIATELY scrub both stack message and BSS password buffer via mem.secure_zero!
                addr_stack @a0, frame.msg
                a1 = proto.UnlockAttemptMsg.SIZE
                invoke mem.secure_zero

                addr @a0, pstate.lock_password
                a1 = 72
                invoke mem.secure_zero

                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.lock_pass_len] = t1:32
                mem32[t0 + pstate.CompositorState.lock_pass_chars] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                t1 |= LOCK_FLAG_SUBMITTING
                mem32[t0 + pstate.CompositorState.lock_flags] = t1:32
                addr @t0, pstate.lock_error_len
                t1 = 0
                mem32[t0] = t1:32
                invoke pstate.mark_full_repaint
            .done:
            end
            ret
        end

    // lock_handle_key(hid_code, utf32, mods, key_flags)
    align 4
    lock_handle_key:
        do
            let hid @ abi.s0, utf @ abi.s1, mods @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            // Ignore key-up events
            movi @t0, devt.KEY_DOWN | devt.KEY_REPEAT
            t1 := a3
            t1 &= t0
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                hid:32 := a0:32
                utf:32 := a1:32
                mods:32 := a2:32

                // Super+Shift+Space -> cycle active_keymap while locked (never spawns any process!)
                if hid == HID_KEY_SPACE then
                    movi @t0, devt.MOD_SUPER | devt.MOD_SHIFT
                    t1 := mods
                    t1 &= t0
                    if t1 == t0 then
                        addr @t0, pstate.comp
                        a3:32 = mem32[t0 + pstate.CompositorState.active_keymap]
                        a3 += 1
                        if a3 >=u proto.KEYMAP_COUNT then
                            a3 = 0
                        end
                        mem32[t0 + pstate.CompositorState.active_keymap] = a3:32
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                        if t1:32 ~= 0 then
                            movi @a0, pstate.HANDLE_SHELL
                            a1 = proto.SHELL_SET_KEYMAP
                            a2 = 0
                            invoke pstate.send_header
                        end
                        invoke pstate.mark_full_repaint
                        goto .done
                    end
                end

                if hid == HID_KEY_BACKSPACE then
                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.lock_pass_len]
                    if a0:32 >u 0 then
                        addr @t1, pstate.lock_password
                        // Pop one full UTF-8 codepoint (skip trailing 0x80..0xBF continuation bytes)
                        while a0:32 >u 0 do
                            a0 -= 1
                            a2 = mem8[t1 + a0]
                            a1 = 0
                            mem8[t1 + a0] = a1
                            a2 &= 0xC0
                            if a2 ~= 0x80 then
                                break
                            end
                        end
                        mem32[t0 + pstate.CompositorState.lock_pass_len] = a0:32
                        a1:32 = mem32[t0 + pstate.CompositorState.lock_pass_chars]
                        if a1:32 >u 0 then
                            a1 -= 1
                            mem32[t0 + pstate.CompositorState.lock_pass_chars] = a1:32
                        end
                        addr @t0, pstate.lock_error_len
                        a1 = 0
                        mem32[t0] = a1:32
                        invoke pstate.mark_full_repaint
                    end
                    goto .done
                elseif hid == HID_KEY_ESC then
                .clear_pass:
                    addr @a0, pstate.lock_password
                    a1 = 72
                    invoke mem.secure_zero
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.lock_pass_len] = t1:32
                    mem32[t0 + pstate.CompositorState.lock_pass_chars] = t1:32
                    mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32
                    addr @t0, pstate.lock_error_len
                    mem32[t0] = t1:32
                    invoke pstate.mark_full_repaint
                    goto .done
                elseif hid == HID_KEY_U then
                    t0 := mods
                    t0 &= devt.MOD_CTRL
                    if t0 ~= 0 then
                        goto .clear_pass
                    end
                elseif hid == HID_KEY_ENTER then
                    invoke submit_unlock
                    goto .done
                elseif hid == HID_KEY_KP_ENTER then
                    invoke submit_unlock
                    goto .done
                end

                // Printable Unicode scalar (utf >= 0x20, != 0x7F, valid scalar) without Ctrl/Alt/Super (MOD_ALTGR allowed!)
                movi @t0, devt.MOD_CTRL | devt.MOD_ALT | devt.MOD_SUPER
                t1 := mods
                t1 &= t0
                if t1 == 0 then
                    if utf >=u 0x20 then
                        if utf ~= 0x7F then
                            movi @t0, 0x10FFFF
                            if utf <=u t0 then
                                movi @t0, 0xD800
                                if utf >=u t0 then
                                    movi @t0, 0xDFFF
                                    if utf <=u t0 then
                                        goto .done
                                    end
                                end
                                addr @t0, pstate.comp
                                a0:32 = mem32[t0 + pstate.CompositorState.lock_pass_len]
                                addr @t1, pstate.lock_password
                                t1 += a0
                                if utf <=u 0x7F then
                                    if a0 <=u 70 then
                                        mem8[t1] = utf
                                        a0 += 1
                                        goto .utf8_ok
                                    end
                                elseif utf <=u 0x7FF then
                                    if a0 <=u 69 then
                                        a1 := utf
                                        a1 >>= 6
                                        a1 |= 0xC0
                                        mem8[t1] = a1
                                        a1 := utf
                                        a1 &= 0x3F
                                        a1 |= 0x80
                                        mem8[t1 + 1] = a1
                                        a0 += 2
                                        goto .utf8_ok
                                    end
                                else
                                    movi @a2, 0xFFFF
                                    if utf <=u a2 then
                                        if a0 <=u 68 then
                                            a1 := utf
                                            a1 >>= 12
                                            a1 |= 0xE0
                                            mem8[t1] = a1
                                            a1 := utf
                                            a1 >>= 6
                                            a1 &= 0x3F
                                            a1 |= 0x80
                                            mem8[t1 + 1] = a1
                                            a1 := utf
                                            a1 &= 0x3F
                                            a1 |= 0x80
                                            mem8[t1 + 2] = a1
                                            a0 += 3
                                            goto .utf8_ok
                                        end
                                    else
                                        if a0 <=u 67 then
                                            a1 := utf
                                            a1 >>= 18
                                            a1 |= 0xF0
                                            mem8[t1] = a1
                                            a1 := utf
                                            a1 >>= 12
                                            a1 &= 0x3F
                                            a1 |= 0x80
                                            mem8[t1 + 1] = a1
                                            a1 := utf
                                            a1 >>= 6
                                            a1 &= 0x3F
                                            a1 |= 0x80
                                            mem8[t1 + 2] = a1
                                            a1 := utf
                                            a1 &= 0x3F
                                            a1 |= 0x80
                                            mem8[t1 + 3] = a1
                                            a0 += 4
                                            goto .utf8_ok
                                        end
                                    end
                                end
                                goto .done
                            .utf8_ok:
                                mem32[t0 + pstate.CompositorState.lock_pass_len] = a0:32
                                a1:32 = mem32[t0 + pstate.CompositorState.lock_pass_chars]
                                a1 += 1
                                mem32[t0 + pstate.CompositorState.lock_pass_chars] = a1:32
                                addr @t0, pstate.lock_error_len
                                t1 = 0
                                mem32[t0] = t1:32
                                invoke pstate.mark_full_repaint
                            end
                        end
                    end
                end
            .done:
            end
            ret
        end

    // lock_handle_pointer(kind, px_x, px_y, btn)
    align 4
    lock_handle_pointer:
        do
            let kind @ abi.s0, btn @ abi.s1, lx @ abi.s2, ly @ abi.s3, card_lx @ abi.s4, card_ly @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                kind:32 := a0:32
                btn:32 := a3:32
                lx = sext32(a1)
                ly = sext32(a2)

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a0 := lx
                invoke math.px_to_pt
                lx := r0

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a0 := ly
                invoke math.px_to_pt
                ly := r0

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.px_to_pt
                card_lx := r0
                card_lx -= LOCK_CARD_W_PT
                card_lx >>>= 1

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.px_to_pt
                card_ly := r0
                card_ly -= LOCK_CARD_H_PT
                card_ly >>>= 1

                // Local coords inside 320 x 270 card
                lx -= card_lx
                ly -= card_ly

                // Hit-test 3 buttons: 1=Unlock, 2=Log Out, 3=Shut Down
                a0 = 0
                if lx >=s 32 then
                    if lx <s 288 then
                        if ly >=s 194 then
                            if ly <s 228 then
                                a0 = 1
                            end
                        end
                    end
                end
                if a0 == 0 then
                    if ly >=s 238 then
                        if ly <s 262 then
                            if lx >=s 32 then
                                if lx <s 152 then
                                    a0 = 2
                                end
                            end
                            if lx >=s 168 then
                                if lx <s 288 then
                                    a0 = 3
                                end
                            end
                        end
                    end
                end

                if kind == proto.POINTER_MOVE then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                    if t1:32 ~= a0:32 then
                        mem32[t0 + pstate.CompositorState.lock_hover_btn] = a0:32
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                        invoke pstate.mark_full_repaint
                    end
                elseif kind == proto.POINTER_DOWN then
                    if btn == 1 then
                        addr @t0, pstate.lock_pressed_btn
                        mem32[t0] = a0:32
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.lock_hover_btn]
                        if t1:32 ~= a0:32 then
                            mem32[t0 + pstate.CompositorState.lock_hover_btn] = a0:32
                            t1 = 1
                            mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                            invoke pstate.mark_full_repaint
                        end
                    end
                elseif kind == proto.POINTER_UP then
                    if btn == 1 then
                        addr @t0, pstate.lock_pressed_btn
                        t1:32 = mem32[t0]
                        a1 = 0
                        mem32[t0] = a1:32
                        addr @t0, pstate.comp
                        mem32[t0 + pstate.CompositorState.lock_hover_btn] = a0:32
                        if t1:32 ~= 0 then
                            if t1:32 == a0:32 then
                                if a0 == 1 then
                                    invoke submit_unlock
                                elseif a0 == 2 then
                                    t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                    if t1:32 ~= 0 then
                                        movi @a0, pstate.HANDLE_SHELL
                                        a1 = proto.SHELL_LOG_OUT
                                        a2 = 0
                                        a3 = 0
                                        invoke pstate.send_header
                                    end
                                elseif a0 == 3 then
                                    t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                    if t1:32 ~= 0 then
                                        movi @a0, pstate.HANDLE_SHELL
                                        a1 = proto.SHELL_POWER_OFF
                                        a2 = 0
                                        a3 = 0
                                        invoke pstate.send_header
                                    end
                                end
                            end
                        end
                    end
                end
            end
            ret
        end
end
