// user/emerald/porygon/anim.asm — Porygon Monotonic-Clock Animation Engine (0% Idle CPU)
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.
//
// Arms a 16 ms SYS_PORT_TIMER (KEY_ANIM_TIMER) ONLY while anim_active != 0.
// When all tracks reach end_val, no timer is re-armed -> strict 0% idle CPU.

import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/emerald/protocol.asm" as proto
import "user/emerald/porygon/state.asm" as pstate

// ============================================================================
// Constants & Animation Track Layout
// ============================================================================

MAX_TRACKS             = 16
ANIM_FRAME_NS          = 16000000           // 16 ms (~60 Hz)
ANIM_WIN_OPEN_NS       = 120000000          // 120 ms subtle window open scale-in
ANIM_WS_SLIDE_NS       = 160000000          // 160 ms workspace slide
ANIM_OVERVIEW_NS       = 160000000          // 160 ms Multitasking View transition
ANIM_DOCK_SLIDE_NS     = 200000000          // 200 ms smooth dock intellihide slide

PROP_NONE              = 0
PROP_WIN_OPEN          = 1                  // target_slot = surface slot, 0..65536
PROP_WS_SLIDE          = 2                  // target_slot = -1, +/-screen_w -> 0 px
PROP_OVERVIEW          = 3                  // target_slot = -1, 0..65536
PROP_DOCK_SLIDE        = 4                  // target_slot = -1, 0..hidden_px (px)

struct AnimTrack, layout=c
    active:            u32                  // +0x00  0=free, 1=running
    prop:              u32                  // +0x04  PROP_*
    target_slot:       i32                  // +0x08  surface slot index or -1
    cur_val:           i32                  // +0x0C  current eased value
    start_val:         i32                  // +0x10  initial value
    end_val:           i32                  // +0x14  target value
    start_ns:          u64                  // +0x18  monotonic start timestamp
    duration_ns:       u64                  // +0x20  duration in ns (> 0)
    _pad:              u64                  // +0x28  alignment tail
end
assert AnimTrack.SIZE == 48
assert AnimTrack.ALIGN == 8

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract ease_out_cubic_q16
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract cancel_slot
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract arm_timer_if_needed
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract mark_dock_band_dirty
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract start
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract tick
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

// ============================================================================
// BSS Animation Pool
// ============================================================================

region bss, nobits, align=16
    tracks: reserve u8[MAX_TRACKS * AnimTrack.SIZE]
end

// ============================================================================
// Executable Implementation
// ============================================================================

region text, align=16

    // ease_out_cubic_q16(t_q16: u32 in 0..65536) -> ret0 = 65536 - ((65536 - t)^3 >> 32)
    align 4
    ease_out_cubic_q16:
        do
            let t @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, 65536
            if t >=u t0 then
                r0 := t0
                ret
            end
            // inv = 65536 - t (in 1..65536)
            t1 := t0
            t1 -= t
            // inv2 = (inv * inv) >> 16
            r0 := t1
            r0 *= t1
            r0 >>= 16
            // inv3 = (inv2 * inv) >> 16
            r0 *= t1
            r0 >>= 16
            // out = 65536 - inv3
            t0 -= r0
            r0 := t0
            ret
        end

    // cancel_slot(slot_idx: i32) — cancels any running track targeting slot_idx
    align 4
    cancel_slot:
        do
            let want @ abi.arg0, i @ abi.arg1, tr @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            want = sext32(want)
            addr @tr, tracks
            i = 0
            while i <u MAX_TRACKS do
                t0:32 = mem32[tr + AnimTrack.active]
                if t0:32 ~= 0 then
                    t1 = smem32[tr + AnimTrack.target_slot]
                    if t1 == want then
                        t0 = 0
                        mem32[tr + AnimTrack.active] = t0:32
                    end
                end
                tr += AnimTrack.SIZE
                i += 1
            end
            ret
        end

    // arm_timer_if_needed() — arms 16 ms KEY_ANIM_TIMER ONLY while comp.anim_active != 0
    align 4
    arm_timer_if_needed:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.anim_active]
            if t1:32 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.anim_timer_armed]
            if t1:32 ~= 0 then
                ret
            end
            frame save abi.lr, align 16
                invoke usys.u_clock_monotonic
                a2 := r0
                movi @t1, ANIM_FRAME_NS
                a2 += t1
                a0 = sc.SYS_PORT_TIMER
                addr @t0, pstate.comp
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                a3 = pstate.KEY_ANIM_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, pstate.comp
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.anim_timer_armed] = t1:32
                end
            end
            ret
        end

    // mark_dock_band_dirty() — marks bottom dock band dirty for smooth dock slide without full repaint
    align 4
    mark_dock_band_dirty:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke pstate.dock_clearance_pt
                a0 := r0
                if a0 == 0 then
                    a0 = 82
                end
                a0 += 64
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.scale_q16_min1
                a3 := r0
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if a3 >u t1 then
                    a3 := t1
                end
                a1 := t1
                a1 -= a3
                a0 = 0
                a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                invoke pstate.add_dirty_px
            end
            ret
        end

    // start(prop: u32, target_slot: i32, start_val: i32, end_val: i32, duration_ns: u64)
    align 4
    start:
        do
            let prop @ abi.s0, tslot @ abi.s1, sval @ abi.s2, eval @ abi.s3, dur @ abi.s4, chosen @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                prop:32 := a0:32
                tslot = sext32(a1)
                sval = sext32(a2)
                eval = sext32(a3)
                dur := a4
                if dur == 0 then
                    movi @dur, ANIM_WIN_OPEN_NS
                end

                // Find existing track with same (prop, target_slot), else first free track, else slot 0
                chosen = 0
                a0 = 0                      // free_ptr
                addr @a1, tracks
                a2 = 0
                while a2 <u MAX_TRACKS do
                    t0:32 = mem32[a1 + AnimTrack.active]
                    if t0:32 ~= 0 then
                        t0:32 = mem32[a1 + AnimTrack.prop]
                        if t0:32 == prop:32 then
                            t1 = smem32[a1 + AnimTrack.target_slot]
                            if t1 == tslot then
                                chosen := a1
                                break
                            end
                        end
                    else
                        if a0 == 0 then
                            a0 := a1
                        end
                    end
                    a1 += AnimTrack.SIZE
                    a2 += 1
                end
                if chosen == 0 then
                    if a0 ~= 0 then
                        chosen := a0
                    else
                        addr @chosen, tracks
                    end
                end

                invoke usys.u_clock_monotonic
                t0 = 1
                mem32[chosen + AnimTrack.active] = t0:32
                mem32[chosen + AnimTrack.prop] = prop:32
                mem32[chosen + AnimTrack.target_slot] = tslot:32
                mem32[chosen + AnimTrack.cur_val] = sval:32
                mem32[chosen + AnimTrack.start_val] = sval:32
                mem32[chosen + AnimTrack.end_val] = eval:32
                mem64[chosen + AnimTrack.start_ns] = r0
                mem64[chosen + AnimTrack.duration_ns] = dur

                // Sync initial value to cached compositor/surface field
                addr @t0, pstate.comp
                if prop == PROP_WS_SLIDE then
                    mem32[t0 + pstate.CompositorState.ws_slide_px] = sval:32
                elseif prop == PROP_OVERVIEW then
                    mem32[t0 + pstate.CompositorState.overview_anim_q16] = sval:32
                elseif prop == PROP_DOCK_SLIDE then
                    mem32[t0 + pstate.CompositorState.dock_slide_px] = sval:32
                    mem32[t0 + pstate.CompositorState.dock_slide_target] = eval:32
                elseif prop == PROP_WIN_OPEN then
                    if tslot >=s 0 then
                        if tslot <s pstate.MAX_SURFACES then
                            a0 := tslot
                            invoke pstate.slot_ptr
                            mem32[r0 + pstate.SurfaceSlot.open_anim_q16] = sval:32
                        end
                    end
                end

                addr @t0, pstate.comp
                t1 = 1
                mem32[t0 + pstate.CompositorState.anim_active] = t1:32
                if prop == PROP_DOCK_SLIDE then
                    invoke mark_dock_band_dirty
                else
                    invoke pstate.mark_full_repaint
                end
                invoke arm_timer_if_needed
            end
            ret
        end

    // tick() — advances all active tracks on KEY_ANIM_TIMER expiry & re-arms ONLY if still active
    align 4
    tick:
        do
            let now_ns @ abi.s0, i @ abi.s1, tr @ abi.s2, still @ abi.s3, cval @ abi.s4, prop @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(need_full: u64, dock_dirty: u64), align 16
                t1 = 0
                mem64[stack + frame.need_full] = t1
                mem64[stack + frame.dock_dirty] = t1

                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.anim_timer_armed] = t1:32
                // Default ws_slide_px = 0, overview_anim_q16 = SCALE_ONE when no track overrides them
                mem32[t0 + pstate.CompositorState.ws_slide_px] = t1:32
                movi @t1, math.SCALE_ONE
                mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32

                invoke usys.u_clock_monotonic
                now_ns := r0

                still = 0
                addr @tr, tracks
                i = 0
                while i <u MAX_TRACKS do
                    t0:32 = mem32[tr + AnimTrack.active]
                    if t0:32 ~= 0 then
                        prop:32 = mem32[tr + AnimTrack.prop]
                        t0 = mem64[tr + AnimTrack.start_ns]
                        t1 = mem64[tr + AnimTrack.duration_ns]
                        if now_ns <=u t0 then
                            a0 = 0
                        else
                            a0 := now_ns
                            a0 -= t0
                        end

                        if a0 >=u t1 then
                            // Track completed: snap to exact end_val and deactivate!
                            cval = smem32[tr + AnimTrack.end_val]
                            mem32[tr + AnimTrack.cur_val] = cval:32
                            t0 = 0
                            mem32[tr + AnimTrack.active] = t0:32
                        else
                            // t_q16 = (elapsed << 16) / duration_ns
                            a0 <<= 16
                            a1 := t1
                            invoke math.divide_unsigned_64
                            a0 := r0
                            invoke ease_out_cubic_q16
                            // cval = start_val + ((end_val - start_val) * ease_q16) >>> 16
                            t0 = smem32[tr + AnimTrack.start_val]
                            t1 = smem32[tr + AnimTrack.end_val]
                            t1 -= t0
                            t1 *= r0
                            t1 >>>= 16
                            cval := t0
                            cval += t1
                            mem32[tr + AnimTrack.cur_val] = cval:32
                            still += 1
                        end

                        // Propagate updated value to compositor / surface cache
                        addr @t0, pstate.comp
                        if prop == PROP_WS_SLIDE then
                            mem32[t0 + pstate.CompositorState.ws_slide_px] = cval:32
                            t1 = 1
                            mem64[stack + frame.need_full] = t1
                        elseif prop == PROP_OVERVIEW then
                            mem32[t0 + pstate.CompositorState.overview_anim_q16] = cval:32
                            t1 = 1
                            mem64[stack + frame.need_full] = t1
                            // If symmetric overview exit zoom just completed, finalize exit cleanly!
                            t1:32 = mem32[tr + AnimTrack.active]
                            if t1:32 == 0 then
                                t1:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                                if t1:32 ~= 0 then
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                                    mem32[t0 + pstate.CompositorState.overview_exiting] = t1:32
                                    mem32[t0 + pstate.CompositorState.overview_dragging] = t1:32
                                    t1 = pstate.SLOT_NONE
                                    mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32
                                    mem32[t0 + pstate.CompositorState.overview_drag_slot] = t1:32
                                    movi @t1, math.SCALE_ONE
                                    mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32
                                    a1 = 0
                                    while a1 <u pstate.MAX_SURFACES do
                                        mem64[stack + frame.dock_dirty] = a1
                                        a0 := a1
                                        invoke pstate.slot_ptr
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                        if t1:32 >=u 2 then
                                            t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                            if t1:32 == proto.ROLE_WINDOW then
                                                a0 := r0
                                                invoke pstate.send_configure
                                            end
                                        end
                                        a1 = mem64[stack + frame.dock_dirty]
                                        a1 += 1
                                    end
                                    t1 = 0
                                    mem64[stack + frame.dock_dirty] = t1
                                    invoke pstate.broadcast_window_list
                                end
                            end
                        elseif prop == PROP_DOCK_SLIDE then
                            mem32[t0 + pstate.CompositorState.dock_slide_px] = cval:32
                            t1 = 1
                            mem64[stack + frame.dock_dirty] = t1
                        elseif prop == PROP_WIN_OPEN then
                            t1 = 1
                            mem64[stack + frame.need_full] = t1
                            a0 = smem32[tr + AnimTrack.target_slot]
                            if a0 >=s 0 then
                                if a0 <s pstate.MAX_SURFACES then
                                    invoke pstate.slot_ptr
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                    if t1:32 >=u 2 then
                                        mem32[r0 + pstate.SurfaceSlot.open_anim_q16] = cval:32
                                    end
                                end
                            end
                        end
                    end
                    tr += AnimTrack.SIZE
                    i += 1
                end

                addr @t0, pstate.comp
                if still ~= 0 then
                    t1 = 1
                else
                    t1 = 0
                end
                mem32[t0 + pstate.CompositorState.anim_active] = t1:32
                t0 = mem64[stack + frame.need_full]
                if t0 ~= 0 then
                    invoke pstate.mark_full_repaint
                else
                    t0 = mem64[stack + frame.dock_dirty]
                    if t0 ~= 0 then
                        invoke mark_dock_band_dirty
                    end
                end
                invoke arm_timer_if_needed
            end
            ret
        end

end
