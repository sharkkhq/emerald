// user/emerald/porygon/anim.asm — Porygon Monotonic-Clock Animation Engine (0% Idle CPU)
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.
//
// Arms a 16 ms SYS_PORT_TIMER (KEY_ANIM_TIMER) ONLY while anim_active != 0.
// When all tracks reach end_val (or when reduce_motion != 0), no timer is armed -> strict 0% idle CPU.

import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/motion.asm" as motion
import "user/lib/emerald/protocol.asm" as proto
import "user/emerald/porygon/state.asm" as pstate

// ============================================================================
// Constants & Animation Track Layout
// ============================================================================

MAX_TRACKS               = 32
ANIM_FRAME_NS            = 16000000           // 16 ms (~60 Hz)
ANIM_WIN_OPEN_NS         = 130000000          // 130 ms window open scale + fade
ANIM_DIALOG_OPEN_NS      = 110000000          // 110 ms dialog / popover open
ANIM_WS_SLIDE_NS         = 160000000          // 160 ms workspace slide
ANIM_OVERVIEW_NS         = 160000000          // 160 ms Multitasking View transition
ANIM_DOCK_SLIDE_NS       = 200000000          // 200 ms smooth dock intellihide slide
ANIM_WALLPAPER_FADE_NS   = 220000000          // 220 ms linear-light wallpaper crossfade
ANIM_SHADOW_FOCUS_NS     = 140000000          // 140 ms elevation shadow focus shift
ANIM_ACCENT_FADE_NS      = 160000000          // 160 ms desktop accent color morph
ANIM_WIN_CLOSE_NS        = 105000000          // 105 ms window / dialog / popover close fade
ANIM_ALTTAB_NS           = 105000000          // 105 ms Alt+Tab card fade
ANIM_SNAP_PREVIEW_NS     = 95000000           // 95 ms edge-snap preview fade
ANIM_WIN_GEOM_NS         = 145000000          // 145 ms maximize / restore / tile morph

PROP_NONE                = 0
PROP_WIN_OPEN            = 1                  // target_slot = surface slot, 0..65536
PROP_WS_SLIDE            = 2                  // target_slot = -1, +/-screen_w -> 0 px
PROP_OVERVIEW            = 3                  // target_slot = -1, 0..65536
PROP_DOCK_SLIDE          = 4                  // target_slot = -1, 0..hidden_px (px)
PROP_WALLPAPER_FADE      = 5                  // target_slot = -1/0, 0 -> 255 (ease_in_out_cubic)
PROP_SHADOW_FOCUS        = 6                  // target_slot = surface slot, 0..65536 (localized dirty)
PROP_ACCENT_FADE         = 7                  // target_slot = -1/0, 0 -> 65536
PROP_WIN_CLOSE           = 8                  // target_slot = surface slot, cur -> 0 (finalize on done)
PROP_ALTTAB              = 9                  // target_slot = -1, 0..65536 (clear alttab_exiting on done)
PROP_SNAP_PREVIEW        = 10                 // target_slot = -1, 0..65536
PROP_WIN_GEOM            = 11                 // target_slot = surface slot, 0 -> 65536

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

contract cancel_slot
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract cancel_prop
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract cancel_slot_prop
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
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

contract dirty_win_geom_rect
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract apply_prop_value
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract start
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract tick
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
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

    // cancel_prop(prop: u32) — cancels any running track with matching prop
    align 4
    cancel_prop:
        do
            let want_p @ abi.arg0, i @ abi.arg1, tr @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            addr @tr, tracks
            i = 0
            while i <u MAX_TRACKS do
                t0:32 = mem32[tr + AnimTrack.active]
                if t0:32 ~= 0 then
                    t1:32 = mem32[tr + AnimTrack.prop]
                    if t1:32 == want_p:32 then
                        t0 = 0
                        mem32[tr + AnimTrack.active] = t0:32
                    end
                end
                tr += AnimTrack.SIZE
                i += 1
            end
            ret
        end

    // cancel_slot_prop(slot_idx: i32, prop: u32) — cancels any running track matching (slot_idx, prop)
    align 4
    cancel_slot_prop:
        do
            let want_s @ abi.arg0, want_p @ abi.arg1, i @ abi.arg2, tr @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            want_s = sext32(want_s)
            addr @tr, tracks
            i = 0
            while i <u MAX_TRACKS do
                t0:32 = mem32[tr + AnimTrack.active]
                if t0:32 ~= 0 then
                    t1:32 = mem32[tr + AnimTrack.prop]
                    if t1:32 == want_p:32 then
                        t1 = smem32[tr + AnimTrack.target_slot]
                        if t1 == want_s then
                            t0 = 0
                            mem32[tr + AnimTrack.active] = t0:32
                        end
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

    // dirty_win_geom_rect(slotp: *SurfaceSlot, q16: u32) — dirties interpolated logical rect + SHADOW_MARGIN_PT
    align 4
    dirty_win_geom_rect:
        do
            let slotp @ abi.s0, q @ abi.s1, rx @ abi.s2, ry @ abi.s3, rw @ abi.s4, rh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                slotp := a0
                q:32 := a1:32
                movi @t0, math.SCALE_ONE
                if q:32 >=u t0:32 then
                    rx = smem32[slotp + pstate.SurfaceSlot.x]
                    ry = smem32[slotp + pstate.SurfaceSlot.y]
                    rw:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    rh:32 = mem32[slotp + pstate.SurfaceSlot.height]
                else
                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_x]
                    a1 = smem32[slotp + pstate.SurfaceSlot.x]
                    a2 := q
                    invoke motion.lerp_i32
                    rx := r0

                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_y]
                    a1 = smem32[slotp + pstate.SurfaceSlot.y]
                    a2 := q
                    invoke motion.lerp_i32
                    ry := r0

                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_w]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    a2 := q
                    invoke motion.lerp_i32
                    if r0 <s 1 then
                        r0 = 1
                    end
                    rw := r0

                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_h]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    a2 := q
                    invoke motion.lerp_i32
                    if r0 <s 1 then
                        r0 = 1
                    end
                    rh := r0
                end

                a0 := rx
                a1 := ry
                a2 := rw
                a3 := rh
                a4 = pstate.SHADOW_MARGIN_PT
                invoke pstate.add_dirty_logical
            end
            ret
        end

    // apply_prop_value(prop: u32, target_slot: i32, cval: i32, completed: u32) -> ret0 = dirty_kind
    // dirty_kind: 0 = none / localized dirty already added, 1 = need full repaint, 2 = dock band dirty
    // Runs completion side-effects uniformly for both tick() and reduce_motion immediate snaps.
    align 4
    apply_prop_value:
        do
            let prop @ abi.s0, tslot @ abi.s1, cval @ abi.s2, done @ abi.s3, i @ abi.s4, dkind @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                prop:32 := a0:32
                tslot = sext32(a1)
                cval = sext32(a2)
                done:32 := a3:32
                dkind = 0

                addr @t0, pstate.comp
                if prop == PROP_WS_SLIDE then
                    mem32[t0 + pstate.CompositorState.ws_slide_px] = cval:32
                    dkind = 1
                elseif prop == PROP_OVERVIEW then
                    mem32[t0 + pstate.CompositorState.overview_anim_q16] = cval:32
                    dkind = 1
                    if done ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                        if t1:32 ~= 0 then
                            t1 = 0
                            mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                            mem32[t0 + pstate.CompositorState.overview_exiting] = t1:32
                            mem32[t0 + pstate.CompositorState.overview_dragging] = t1:32
                            t1 = pstate.SLOT_NONE
                            mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32
                            mem32[t0 + pstate.CompositorState.overview_drag_slot] = t1:32
                            mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
                            movi @t1, math.SCALE_ONE
                            mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32
                            i = 0
                            while i <u pstate.MAX_SURFACES do
                                a0 := i
                                invoke pstate.slot_ptr
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                if t1:32 >=u 2 then
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                    if t1:32 == 0 then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                        if t1:32 == proto.ROLE_WINDOW then
                                            a0 := r0
                                            invoke pstate.send_configure
                                        end
                                    end
                                end
                                i += 1
                            end
                            invoke pstate.broadcast_window_list
                        end
                    end
                elseif prop == PROP_DOCK_SLIDE then
                    mem32[t0 + pstate.CompositorState.dock_slide_px] = cval:32
                    dkind = 2
                elseif prop == PROP_WIN_OPEN then
                    if tslot >=s 0 then
                        if tslot <s pstate.MAX_SURFACES then
                            a0 := tslot
                            invoke pstate.slot_ptr
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            if t1:32 >=u 2 then
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                if t1:32 == 0 then
                                    mem32[r0 + pstate.SurfaceSlot.open_anim_q16] = cval:32
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                    if t1:32 == proto.ROLE_DIALOG then
                                        dkind = 1
                                    else
                                        t0 := r0
                                        a0 = smem32[t0 + pstate.SurfaceSlot.x]
                                        a1 = smem32[t0 + pstate.SurfaceSlot.y]
                                        a2:32 = mem32[t0 + pstate.SurfaceSlot.width]
                                        a3:32 = mem32[t0 + pstate.SurfaceSlot.height]
                                        a4 = pstate.SHADOW_MARGIN_PT
                                        invoke pstate.add_dirty_logical
                                    end
                                end
                            end
                        end
                    end
                elseif prop == PROP_WALLPAPER_FADE then
                    if done ~= 0 then
                        cval = 255
                    elseif cval <s 0 then
                        cval = 0
                    elseif cval >s 255 then
                        cval = 255
                    end
                    mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = cval:32
                    if done ~= 0 then
                        invoke pstate.release_wallpaper_prev
                    end
                    dkind = 1
                elseif prop == PROP_SHADOW_FOCUS then
                    if tslot >=s 0 then
                        if tslot <s pstate.MAX_SURFACES then
                            a0 := tslot
                            invoke pstate.slot_ptr
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            if t1:32 >=u 2 then
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                if t1:32 == 0 then
                                    mem32[r0 + pstate.SurfaceSlot.shadow_focus_q16] = cval:32
                                    // Localized damage ONLY: slot rect + SHADOW_MARGIN_PT (never full repaint)
                                    t0 := r0
                                    a0 = smem32[t0 + pstate.SurfaceSlot.x]
                                    a1 = smem32[t0 + pstate.SurfaceSlot.y]
                                    a2:32 = mem32[t0 + pstate.SurfaceSlot.width]
                                    a3:32 = mem32[t0 + pstate.SurfaceSlot.height]
                                    a4 = pstate.SHADOW_MARGIN_PT
                                    invoke pstate.add_dirty_logical
                                end
                            end
                        end
                    end
                elseif prop == PROP_ACCENT_FADE then
                    mem32[t0 + pstate.CompositorState.accent_fade_q16] = cval:32
                    if done ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.accent]
                        mem32[t0 + pstate.CompositorState.prev_accent] = t1:32
                    end
                    // Only repaint full screen if Porygon currently draws visible accent-tinted chrome
                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                    if t1:32 ~= 0 then
                        dkind = 1
                    else
                        t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                        if t1:32 ~= 0 then
                            dkind = 1
                        else
                            t1:32 = mem32[t0 + pstate.CompositorState.snap_anim_q16]
                            if t1:32 ~= 0 then
                                dkind = 1
                            else
                                t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                                if t1:32 == pstate.GRAB_DRAG then
                                    dkind = 1
                                end
                            end
                        end
                    end
                elseif prop == PROP_WIN_CLOSE then
                    if tslot >=s 0 then
                        if tslot <s pstate.MAX_SURFACES then
                            a0 := tslot
                            invoke pstate.slot_ptr
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            if t1:32 >=u 2 then
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                if t1:32 ~= 0 then
                                    mem32[r0 + pstate.SurfaceSlot.open_anim_q16] = cval:32
                                    if done ~= 0 then
                                        a0 := tslot
                                        invoke pstate.finalize_closing_surface
                                    else
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                        if t1:32 == proto.ROLE_DIALOG then
                                            dkind = 1
                                        else
                                            t0 := r0
                                            a0 = smem32[t0 + pstate.SurfaceSlot.x]
                                            a1 = smem32[t0 + pstate.SurfaceSlot.y]
                                            a2:32 = mem32[t0 + pstate.SurfaceSlot.width]
                                            a3:32 = mem32[t0 + pstate.SurfaceSlot.height]
                                            a4 = pstate.SHADOW_MARGIN_PT
                                            invoke pstate.add_dirty_logical
                                        end
                                    end
                                end
                            end
                        end
                    end
                elseif prop == PROP_ALTTAB then
                    mem32[t0 + pstate.CompositorState.alttab_anim_q16] = cval:32
                    if done ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
                        if t1:32 ~= 0 then
                            t1 = 0
                            mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                            mem32[t0 + pstate.CompositorState.alttab_active] = t1:32
                        end
                    end
                    dkind = 1
                elseif prop == PROP_SNAP_PREVIEW then
                    mem32[t0 + pstate.CompositorState.snap_anim_q16] = cval:32
                    if done ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.snap_preview_mode]
                        if t1:32 == pstate.SNAP_NONE then
                            t1 = pstate.SNAP_NONE
                            mem32[t0 + pstate.CompositorState.snap_last_zone] = t1:32
                        end
                    end
                    dkind = 1
                elseif prop == PROP_WIN_GEOM then
                    if tslot >=s 0 then
                        if tslot <s pstate.MAX_SURFACES then
                            a0 := tslot
                            invoke pstate.slot_ptr
                            i := r0
                            t1:32 = mem32[i + pstate.SurfaceSlot.in_use]
                            if t1:32 >=u 2 then
                                t1:32 = mem32[i + pstate.SurfaceSlot.closing]
                                if t1:32 == 0 then
                                    a1:32 = mem32[i + pstate.SurfaceSlot.geom_anim_q16]
                                    mem32[i + pstate.SurfaceSlot.geom_anim_q16] = cval:32
                                    a0 := i
                                    invoke dirty_win_geom_rect
                                    a0 := i
                                    a1 := cval
                                    invoke dirty_win_geom_rect
                                end
                            end
                        end
                    end
                end

                r0 := dkind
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

                // When reduce_motion != 0, immediately apply end_val with completion side-effects & arm NO timer!
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.reduce_motion]
                if t1:32 ~= 0 then
                    a0 := tslot
                    a1 := prop
                    invoke cancel_slot_prop
                    if prop == PROP_DOCK_SLIDE then
                        addr @t0, pstate.comp
                        mem32[t0 + pstate.CompositorState.dock_slide_target] = eval:32
                    end
                    a0 := prop
                    a1 := tslot
                    a2 := eval
                    a3 = 1
                    invoke apply_prop_value
                    if r0 == 1 then
                        invoke pstate.mark_full_repaint
                    elseif r0 == 2 then
                        invoke mark_dock_band_dirty
                    end
                    goto .done
                end

                // Find existing track with same (prop, target_slot), else first free track, else evict non-close track
                chosen = 0
                a0 = 0                      // free_ptr
                a3 = 0                      // fallback non-PROP_WIN_CLOSE track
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
                        if a3 == 0 then
                            if t0:32 ~= PROP_WIN_CLOSE then
                                a3 := a1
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
                    elseif a3 ~= 0 then
                        chosen := a3
                    else
                        addr @chosen, tracks
                        // Finalize evicted PROP_WIN_CLOSE slot so no VMO can ever leak
                        t0:32 = mem32[chosen + AnimTrack.active]
                        if t0:32 ~= 0 then
                            t0:32 = mem32[chosen + AnimTrack.prop]
                            if t0:32 == PROP_WIN_CLOSE then
                                a0 = smem32[chosen + AnimTrack.target_slot]
                                invoke pstate.finalize_closing_surface
                            end
                        end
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

                if prop == PROP_DOCK_SLIDE then
                    addr @t0, pstate.comp
                    mem32[t0 + pstate.CompositorState.dock_slide_target] = eval:32
                end

                // Sync initial value to cached compositor/surface field & mark appropriate damage
                a0 := prop
                a1 := tslot
                a2 := sval
                a3 = 0
                invoke apply_prop_value
                if r0 == 1 then
                    invoke pstate.mark_full_repaint
                elseif r0 == 2 then
                    invoke mark_dock_band_dirty
                end

                addr @t0, pstate.comp
                t1 = 1
                mem32[t0 + pstate.CompositorState.anim_active] = t1:32
                invoke arm_timer_if_needed
            .done:
            end
            ret
        end

    // tick() — advances all active tracks on KEY_ANIM_TIMER expiry & re-arms ONLY if still active
    align 4
    tick:
        do
            let now_ns @ abi.s0, i @ abi.s1, tr @ abi.s2, still @ abi.s3, cval @ abi.s4, prop @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(need_full: u64, dock_dirty: u64, completed: u64), align 16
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
                            // Track completed: snap to exact end_val and deactivate (0% idle CPU)
                            cval = smem32[tr + AnimTrack.end_val]
                            mem32[tr + AnimTrack.cur_val] = cval:32
                            t0 = 0
                            mem32[tr + AnimTrack.active] = t0:32
                            t0 = 1
                            mem64[stack + frame.completed] = t0
                        else
                            // Shared motion.progress_q16 -> motion.ease_* -> motion.lerp_i32
                            a1 := t1
                            invoke motion.progress_q16
                            a0 := r0
                            if prop == PROP_WALLPAPER_FADE then
                                invoke motion.ease_in_out_cubic
                            else
                                invoke motion.ease_out_cubic
                            end
                            a2 := r0
                            a0 = smem32[tr + AnimTrack.start_val]
                            a1 = smem32[tr + AnimTrack.end_val]
                            invoke motion.lerp_i32
                            cval := r0
                            mem32[tr + AnimTrack.cur_val] = cval:32
                            still += 1
                            t0 = 0
                            mem64[stack + frame.completed] = t0
                        end

                        a0 := prop
                        a1 = smem32[tr + AnimTrack.target_slot]
                        a2 := cval
                        a3 = mem64[stack + frame.completed]
                        invoke apply_prop_value
                        if r0 == 1 then
                            t1 = 1
                            mem64[stack + frame.need_full] = t1
                        elseif r0 == 2 then
                            t1 = 1
                            mem64[stack + frame.dock_dirty] = t1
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
