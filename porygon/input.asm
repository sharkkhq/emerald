// user/emerald/porygon/input.asm — Porygon Hardware Input Drain, Hit-Testing, Focus, Grabs, Tiling & Hotkeys
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.

import "l0/types.asm" as typ
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/motion.asm" as motion
import "user/lib/emerald/protocol.asm" as proto
import "user/emerald/porygon/state.asm" as pstate
import "user/emerald/porygon/anim.asm" as anim
import "user/emerald/porygon/lock.asm" as lock
import "user/emerald/porygon/keymap.asm" as keymap

// ============================================================================
// Constants
// ============================================================================

HID_KEY_L              = 0x0F
HID_KEY_S              = 0x16
HID_KEY_1              = 0x1E
HID_KEY_9              = 0x26
HID_KEY_ENTER          = 0x28
HID_KEY_ESC            = 0x29
HID_KEY_TAB            = 0x2B
HID_KEY_SPACE          = 0x2C
HID_KEY_F4             = 0x3D
HID_KEY_DELETE         = 0x4C
HID_KEY_RIGHT          = 0x4F
HID_KEY_LEFT           = 0x50
HID_KEY_DOWN           = 0x51
HID_KEY_UP             = 0x52
HID_KEY_LALT           = 0xE2
HID_KEY_LMETA          = 0xE3
HID_KEY_RALT           = 0xE6
HID_KEY_RMETA          = 0xE7

HOT_CORNER_COOLDOWN_NS = 300000000          // 300 ms debounce cooldown
RESIZE_HALO_PT         = 10                 // Invisible 10pt outer CSD resize halo
RESIZE_CORNER_PT       = 16                 // 16pt L-shaped outer corner snap zone

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract hit_test_logical
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract hit_test_resize_halo
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract edges_to_cursor
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract dirty_snap_rect
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract hit_test_overview_ws
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract mark_overview_card_dirty
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract overview_cycle_hover
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract set_focus
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract send_pointer_event
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 416
    stack_net 0
end

contract send_scroll_event
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 416
    stack_net 0
end

contract apply_window_state
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract snapshot_geom_start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract find_modal_dialog_for_slot
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract alttab_step
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract alttab_commit
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1408
    stack_net 0
end

contract deliver_drag_drop
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1408
    stack_net 0
end

contract reconcile_hover
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract cancel_active_interactions
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract switch_workspace
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1152
    stack_net 0
end

contract toggle_overview
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1152
    stack_net 0
end

contract dismiss_popovers
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract dismiss_key_grab_panel
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract handle_grab_motion
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract handle_overview_click
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract update_dock_intellihide
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract clamp_pointer_outputs
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract process_input_event
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1792
    stack_net 0
end

contract drain_hardware_input
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1920
    stack_net 0
end

// ============================================================================
// Read-Only Keymaps & Log Strings + BSS Event Scratch
// ============================================================================

region rodata, align=8
    str_moved_pfx:    byte "[porygon] moved ", 0
    str_moved_to:     byte " to ", 0
    str_resized_pfx:  byte "[porygon] resized ", 0
    str_snapped_pfx:  byte "[porygon] snapped ", 0
    str_mode_eq:      byte " mode=", 0
    str_alttab_open:  byte "[porygon] alttab open count=", 0
    str_alttab_done:  byte "[porygon] alttab commit slot=", 0
    str_drop_pfx:     byte "[porygon] drop target=", 0
    str_kind_eq:      byte " kind=", 0
    str_len_eq:       byte " len=", 0
    str_hot_corner:   byte "[porygon] hot_corner overview\n", 0
    str_comma:        byte ",", 0
    str_x:            byte "x", 0
    str_nl:           byte "\n", 0
end

region bss, nobits, align=16
    hw_ev_buf:  reserve u8[16 * devt.InputEvent.SIZE]
    hw_ovf_buf: reserve u8[devt.InputOverflowSnapshot.SIZE]
end

// ============================================================================
// Executable Implementation
// ============================================================================

region text, align=16

    // hit_test_logical(lx: i32, ly: i32) -> ret0 = slot_idx or SLOT_NONE (-1)
    // Strictly top-down: overlay panels -> popovers -> top/bottom panels -> dialogs -> windows on active workspace
    align 4
    hit_test_logical:
        do
            let lx @ abi.s0, ly @ abi.s1, pass @ abi.s2, best_slot @ abi.s3, best_z @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(cur_i: u64, cur_slotp: u64, loc_x: u64, loc_y: u64, ex_px: u64), align 16
                lx = sext32(a0)
                ly = sext32(a1)

                pass = 0
                while pass <u 5 do
                    best_slot = pstate.SLOT_NONE
                    best_z = 0
                    a2 = 0
                    while a2 <u pstate.MAX_SURFACES do
                        a0 := a2
                        invoke pstate.slot_ptr
                        a3 := r0
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.in_use]
                        if t0:32 <u 2 then
                            goto .next_s
                        end
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.closing]
                        if t0:32 ~= 0 then
                            goto .next_s
                        end

                        a4:32 = mem32[a3 + pstate.SurfaceSlot.role]
                        a5 = 0
                        if pass == 0 then
                            if a4:32 == proto.ROLE_PANEL then
                                t0:32 = mem32[a3 + pstate.SurfaceSlot.panel_visible]
                                if t0:32 ~= 0 then
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.anchor]
                                    if t0:32 == proto.ANCHOR_OVERLAY then
                                        a5 = 1
                                    end
                                end
                            end
                        elseif pass == 1 then
                            if a4:32 == proto.ROLE_POPOVER then
                                a5 = 1
                            end
                        elseif pass == 2 then
                            if a4:32 == proto.ROLE_PANEL then
                                t0:32 = mem32[a3 + pstate.SurfaceSlot.panel_visible]
                                if t0:32 ~= 0 then
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.anchor]
                                    if t0:32 == proto.ANCHOR_TOP then
                                        a5 = 1
                                    elseif t0:32 == proto.ANCHOR_BOTTOM then
                                        // Skip hit-testing ANCHOR_BOTTOM dock when fully slid off-screen
                                        addr @t1, pstate.comp
                                        t0 = smem32[t1 + pstate.CompositorState.dock_slide_target]
                                        if t0 >s 0 then
                                            t1 = smem32[t1 + pstate.CompositorState.dock_slide_px]
                                            if t1 <s t0 then
                                                a5 = 1
                                            end
                                        else
                                            a5 = 1
                                        end
                                    end
                                end
                            end
                        elseif pass == 3 then
                            if a4:32 == proto.ROLE_DIALOG then
                                addr @t1, pstate.comp
                                t0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                t1:32 = mem32[a3 + pstate.SurfaceSlot.workspace]
                                if t0:32 == t1:32 then
                                    a5 = 1
                                end
                            end
                        else
                            if a4:32 == proto.ROLE_WINDOW then
                                addr @t1, pstate.comp
                                t0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                t1:32 = mem32[a3 + pstate.SurfaceSlot.workspace]
                                if t0:32 == t1:32 then
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.states]
                                    t0 &= proto.STATE_MINIMIZED
                                    if t0 == 0 then
                                        a5 = 1
                                    end
                                end
                            end
                        end

                        if a5 == 0 then
                            goto .next_s
                        end

                        // Bounds check: x <= lx < x + width && y <= ly < y + height
                        t0 = smem32[a3 + pstate.SurfaceSlot.x]
                        t1 = smem32[a3 + pstate.SurfaceSlot.width]
                        if lx <s t0 then
                            goto .next_s
                        end
                        t0 += t1
                        if lx >=s t0 then
                            goto .next_s
                        end

                        t0 = smem32[a3 + pstate.SurfaceSlot.y]
                        t1 = smem32[a3 + pstate.SurfaceSlot.height]
                        if ly <s t0 then
                            goto .next_s
                        end
                        t0 += t1
                        if ly >=s t0 then
                            goto .next_s
                        end

                        // ROLE_PANEL transparent-pixel pass-through outside exclusive_zone
                        // (ensures Wingull toasts, popovers, closing animations, or oversized panels
                        // NEVER intercept clicks over an underlying window's top chrome or steal focus;
                        // clicking empty desktop or an app outside an open popover card still dismisses
                        // the key-grab panel cleanly via dismiss_key_grab_panel / set_focus!)
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.role]
                        if t0:32 == proto.ROLE_PANEL then
                            t1:32 = mem32[a3 + pstate.SurfaceSlot.anchor]
                            if t1:32 == proto.ANCHOR_TOP then
                                a5 = 1
                            elseif t1:32 == proto.ANCHOR_BOTTOM then
                                a5 = 2
                            else
                                a5 = 0
                            end
                            if a5 ~= 0 then
                                mem64[stack + frame.cur_i] = a2
                                mem64[stack + frame.cur_slotp] = a3
                                addr @t0, pstate.comp
                                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                a0:32 = mem32[a3 + pstate.SurfaceSlot.exclusive_zone]
                                invoke math.scale_q16
                                mem64[stack + frame.ex_px] = r0

                                a3 = mem64[stack + frame.cur_slotp]
                                a0 := ly
                                t0 = smem32[a3 + pstate.SurfaceSlot.y]
                                a0 -= t0
                                addr @t0, pstate.comp
                                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                invoke math.scale_q16
                                mem64[stack + frame.loc_y] = r0

                                a3 = mem64[stack + frame.cur_slotp]
                                t1:32 = mem32[a3 + pstate.SurfaceSlot.anchor]
                                a4 = 0
                                if t1:32 == proto.ANCHOR_TOP then
                                    t0 = mem64[stack + frame.ex_px]
                                    if r0 >=s t0 then
                                        a4 = 1
                                    end
                                else
                                    a0:32 = mem32[a3 + pstate.SurfaceSlot.height]
                                    addr @t0, pstate.comp
                                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                    invoke math.scale_q16_min1
                                    t0 = mem64[stack + frame.ex_px]
                                    r0 -= t0
                                    t1 = mem64[stack + frame.loc_y]
                                    if t1 <s r0 then
                                        a4 = 1
                                    end
                                end

                                if a4 ~= 0 then
                                    a3 = mem64[stack + frame.cur_slotp]
                                    t0 = mem64[a3 + pstate.SurfaceSlot.act_va]
                                    if t0 == 0 then
                                        a2 = mem64[stack + frame.cur_i]
                                        goto .next_s
                                    end
                                    a0 := lx
                                    t1 = smem32[a3 + pstate.SurfaceSlot.x]
                                    a0 -= t1
                                    addr @t1, pstate.comp
                                    a1:32 = mem32[t1 + pstate.CompositorState.scale_q16]
                                    invoke math.scale_q16
                                    a3 = mem64[stack + frame.cur_slotp]
                                    a0 := r0
                                    a1 = mem64[stack + frame.loc_y]
                                    if a0 <s 0 then
                                        a2 = mem64[stack + frame.cur_i]
                                        goto .next_s
                                    end
                                    if a1 <s 0 then
                                        a2 = mem64[stack + frame.cur_i]
                                        goto .next_s
                                    end
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.act_width]
                                    t1:32 = mem32[a3 + pstate.SurfaceSlot.act_height]
                                    if a0 >=s t0 then
                                        a2 = mem64[stack + frame.cur_i]
                                        goto .next_s
                                    end
                                    if a1 >=s t1 then
                                        a2 = mem64[stack + frame.cur_i]
                                        goto .next_s
                                    end
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.act_slot_idx]
                                    t1 = mem64[a3 + pstate.SurfaceSlot.act_slot_stride]
                                    t0 *= t1
                                    t1 = mem64[a3 + pstate.SurfaceSlot.act_va]
                                    t1 += t0
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.act_stride_bytes]
                                    a1 *= t0
                                    t1 += a1
                                    a0 <<= 2
                                    t1 += a0
                                    t0 = mem8[t1 + 3]
                                    if t0 <u 8 then
                                        a2 = mem64[stack + frame.cur_i]
                                        goto .next_s
                                    end
                                end
                                a2 = mem64[stack + frame.cur_i]
                                a3 = mem64[stack + frame.cur_slotp]
                            end
                        end

                        // Pick highest z_order within this layer
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.z_order]
                        if best_slot <s 0 then
                            best_slot := a2
                            best_z := t0
                        elseif t0 >=u best_z then
                            best_slot := a2
                            best_z := t0
                        end

                    .next_s:
                        a2 += 1
                    end

                    if best_slot >=s 0 then
                        r0 := best_slot
                        goto .done
                    end
                    pass += 1
                end
                r0 = pstate.SLOT_NONE
            .done:
            end
            ret
        end

    // set_focus(new_slot: i32) — updates focus, raises Z order, sends EVENT_FOCUS + EVENT_CONFIGURED
    align 4
    set_focus:
        do
            let new_s @ abi.s0, old_s @ abi.s1, slotp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                new_s = sext32(a0)

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    if new_s >=s 0 then
                        goto .done
                    end
                end
                old_s = smem32[t0 + pstate.CompositorState.focused_slot]

                if new_s == old_s then
                    // Still raise Z order if valid window
                    if new_s >=s 0 then
                        if new_s <s pstate.MAX_SURFACES then
                            a0 := new_s
                            invoke pstate.slot_ptr
                            slotp := r0
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.next_z_order]
                            t1 += 1
                            mem32[t0 + pstate.CompositorState.next_z_order] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.z_order] = t1:32
                            invoke pstate.invalidate_all_backdrop_caches
                        end
                    end
                    goto .done
                end

                // Clear pending dead-key compose state whenever focus changes (5-point security mandate)
                t1 = 0
                mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32

                // Unfocus old surface & animate outgoing elevation shadow (140 ms -> 0)
                if old_s >=s 0 then
                    if old_s <s pstate.MAX_SURFACES then
                        a0 := old_s
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t0:32 == 0 then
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

                                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                if t0:32 ~= proto.ROLE_PANEL then
                                    a2:32 = mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16]
                                    if a2:32 ~= 0 then
                                        a0 = anim.PROP_SHADOW_FOCUS
                                        a1 := old_s
                                        a3 = 0
                                        movi @a4, anim.ANIM_SHADOW_FOCUS_NS
                                        invoke anim.start
                                    else
                                        a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                        a1 = smem32[slotp + pstate.SurfaceSlot.y]
                                        a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                        a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                        a4 = pstate.SHADOW_MARGIN_PT
                                        invoke pstate.add_dirty_logical
                                    end
                                end
                            end
                        end
                    end
                end

                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.focused_slot] = new_s:32

                // Focus new surface & animate incoming elevation shadow (140 ms -> 65536)
                if new_s >=s 0 then
                    if new_s <s pstate.MAX_SURFACES then
                        a0 := new_s
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t0:32 == 0 then
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.next_z_order]
                                t1 += 1
                                mem32[t0 + pstate.CompositorState.next_z_order] = t1:32
                                mem32[slotp + pstate.SurfaceSlot.z_order] = t1:32
                                invoke pstate.invalidate_all_backdrop_caches

                                t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                t0 |= proto.STATE_FOCUSED
                                mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                a1 = proto.EVENT_FOCUS
                                a2 = 0
                                a3 = 1
                                invoke pstate.send_header

                                a0 := slotp
                                invoke pstate.send_configure

                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                                if t1:32 == 0 then
                                    addr @a1, pstate.clip_offer
                                    t0 = mem64[a1 + pstate.DataOfferSlot.offer_id]
                                    if t0 ~= 0 then
                                        a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                        a2 = 0
                                        a3 = 0
                                        invoke pstate.send_data_offer_event
                                    end
                                end

                                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                if t0:32 ~= proto.ROLE_PANEL then
                                    // Update authoritative active_app_slot (never wiped by ROLE_PANEL key-grab!)
                                    addr @t0, pstate.comp
                                    mem32[t0 + pstate.CompositorState.active_app_slot] = new_s:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                                    mem32[t0 + pstate.CompositorState.active_app_surface_id] = t1:32

                                    a2:32 = mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16]
                                    movi @t0, math.SCALE_ONE
                                    if a2:32 ~= t0:32 then
                                        a0 = anim.PROP_SHADOW_FOCUS
                                        a1 := new_s
                                        movi @a3, math.SCALE_ONE
                                        movi @a4, anim.ANIM_SHADOW_FOCUS_NS
                                        invoke anim.start
                                    else
                                        a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                        a1 = smem32[slotp + pstate.SurfaceSlot.y]
                                        a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                        a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                        a4 = pstate.SHADOW_MARGIN_PT
                                        invoke pstate.add_dirty_logical
                                    end
                                end
                            end
                        end
                    end
                else
                    // Focus cleared to desktop / lock screen -> clear active_app_slot
                    addr @t0, pstate.comp
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.active_app_slot] = t1:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.active_app_surface_id] = t1:32
                end

                invoke pstate.broadcast_window_list
                a0 = 0
                invoke pstate.broadcast_active_menu
            .done:
            end
            ret
        end

    // send_pointer_event(slot_ptr, kind, px_x, px_y, button, press_serial)
    align 4
    send_pointer_event:
        do
            let slotp @ abi.s0, kind @ abi.s1, pxx @ abi.s2, pxy @ abi.s3, btn @ abi.s4, pser @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: u8[proto.PointerEvent.SIZE], sc_q: u64, xq8: u64, yq8: u64), align 16
                slotp := a0
                kind := a1
                pxx = sext32(a2)
                pxy = sext32(a3)
                btn := a4
                pser := a5

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a1

                // Surface origin in physical px -> local delta -> Q24.8 logical points
                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxx
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.xq8] = r0

                a0 = smem32[slotp + pstate.SurfaceSlot.y]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxy
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.yq8] = r0

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_POINTER
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.PointerEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.serial] = pser:32
                addr @a1, pstate.pending_ptr_flags
                t1:32 = mem32[a1]
                mem32[t0 + proto.Header.aux] = t1:32
                t1 = 0
                mem32[a1] = t1:32

                mem32[t0 + proto.PointerEvent.kind] = kind:32
                t1 = mem64[stack + frame.xq8]
                mem32[t0 + proto.PointerEvent.x_q8] = t1:32
                t1 = mem64[stack + frame.yq8]
                mem32[t0 + proto.PointerEvent.y_q8] = t1:32
                mem32[t0 + proto.PointerEvent.button] = btn:32
                addr @a1, pstate.comp
                t1:32 = mem32[a1 + pstate.CompositorState.key_mods]
                mem32[t0 + proto.PointerEvent.modifiers] = t1:32
                mem32[t0 + proto.PointerEvent.press_serial] = pser:32
                t1 = 0
                mem32[t0 + proto.PointerEvent.scroll_y] = t1:32

                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.PointerEvent.SIZE
                invoke pstate.send_channel_bytes
            end
            ret
        end

    // send_scroll_event(slot_ptr, px_x, px_y, scroll_y)
    align 4
    send_scroll_event:
        do
            let slotp @ abi.s0, pxx @ abi.s1, pxy @ abi.s2, scy @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ev: u8[proto.PointerEvent.SIZE], sc_q: u64, xq8: u64, yq8: u64), align 16
                slotp := a0
                pxx = sext32(a1)
                pxy = sext32(a2)
                scy := a3

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a1

                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxx
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.xq8] = r0

                a0 = smem32[slotp + pstate.SurfaceSlot.y]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxy
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.yq8] = r0

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_POINTER
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.PointerEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32
                t1 = proto.POINTER_SCROLL
                mem32[t0 + proto.PointerEvent.kind] = t1:32
                t1 = mem64[stack + frame.xq8]
                mem32[t0 + proto.PointerEvent.x_q8] = t1:32
                t1 = mem64[stack + frame.yq8]
                mem32[t0 + proto.PointerEvent.y_q8] = t1:32
                t1 = 0
                mem32[t0 + proto.PointerEvent.button] = t1:32
                addr @a1, pstate.comp
                t1:32 = mem32[a1 + pstate.CompositorState.key_mods]
                mem32[t0 + proto.PointerEvent.modifiers] = t1:32
                t1 = 0
                mem32[t0 + proto.PointerEvent.press_serial] = t1:32
                mem32[t0 + proto.PointerEvent.scroll_y] = scy:32

                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.PointerEvent.SIZE
                invoke pstate.send_channel_bytes
            end
            ret
        end

    // snapshot_geom_start(slot_ptr) — snapshots current live (or mid-morph interpolated) logical rect into geom_start_*
    align 4
    snapshot_geom_start:
        do
            let slotp @ abi.s0, q @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                slotp := a0
                q:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                movi @t0, math.SCALE_ONE
                if q:32 <u t0:32 then
                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_x]
                    a1 = smem32[slotp + pstate.SurfaceSlot.x]
                    a2 := q
                    invoke motion.lerp_i32
                    mem32[slotp + pstate.SurfaceSlot.geom_start_x] = r0:32

                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_y]
                    a1 = smem32[slotp + pstate.SurfaceSlot.y]
                    a2 := q
                    invoke motion.lerp_i32
                    mem32[slotp + pstate.SurfaceSlot.geom_start_y] = r0:32

                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_w]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    a2 := q
                    invoke motion.lerp_i32
                    if r0 <s 1 then
                        r0 = 1
                    end
                    mem32[slotp + pstate.SurfaceSlot.geom_start_w] = r0:32

                    a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_h]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    a2 := q
                    invoke motion.lerp_i32
                    if r0 <s 1 then
                        r0 = 1
                    end
                    mem32[slotp + pstate.SurfaceSlot.geom_start_h] = r0:32
                else
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    mem32[slotp + pstate.SurfaceSlot.geom_start_x] = a0:32
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    mem32[slotp + pstate.SurfaceSlot.geom_start_y] = a0:32
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    mem32[slotp + pstate.SurfaceSlot.geom_start_w] = a0:32
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    mem32[slotp + pstate.SurfaceSlot.geom_start_h] = a0:32
                end
            end
            ret
        end

    // apply_window_state(slot_idx, req: proto.REQUEST_*)
    align 4
    apply_window_state:
        do
            let sidx @ abi.s0, req @ abi.s1, slotp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u pstate.MAX_SURFACES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                sidx := a0
                req := a1
                invoke pstate.slot_ptr
                slotp := r0
                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                if t0:32 <u 2 then
                    goto .done
                end

                // Resolve REQUEST_TOGGLE_MAX
                if req == proto.REQUEST_TOGGLE_MAX then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t0 &= proto.STATE_MAXIMIZED
                    if t0 ~= 0 then
                        req = proto.REQUEST_RESTORE
                    else
                        req = proto.REQUEST_MAXIMIZE
                    end
                end

                if req == proto.REQUEST_MINIMIZE then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t0 |= proto.STATE_MINIMIZED
                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    a4 = pstate.SHADOW_MARGIN_PT
                    invoke pstate.add_dirty_logical
                    a0 := sidx
                    a1 = smem32[slotp + pstate.SurfaceSlot.x]
                    a2 = smem32[slotp + pstate.SurfaceSlot.y]
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    a4:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    a5 = pstate.SHADOW_MARGIN_PT
                    invoke pstate.invalidate_backdrops_above_logical
                    a0 := sidx
                    invoke pstate.backdrop_cache_ptr
                    if r0 ~= 0 then
                        t1 = 1
                        mem32[r0 + pstate.SurfaceBackdropCache.dirty] = t1:32
                    end

                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.capture_slot]
                    if t1:32 == sidx:32 then
                        t1 = pstate.SLOT_NONE
                        mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.focused_slot]
                    if t1:32 == sidx:32 then
                        a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                        invoke pstate.find_topmost_window
                        a0 := r0
                        invoke set_focus
                        invoke pstate.broadcast_window_list
                    else
                        a0 := slotp
                        invoke pstate.send_configure
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.active_app_slot]
                        if t1:32 == sidx:32 then
                            t1 = pstate.SLOT_NONE
                            mem32[t0 + pstate.CompositorState.active_app_slot] = t1:32
                            t1 = 0
                            mem32[t0 + pstate.CompositorState.active_app_surface_id] = t1:32
                            a0 = 0
                            invoke pstate.broadcast_active_menu
                        end
                        invoke pstate.broadcast_window_list
                    end
                    addr @t0, pstate.comp
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    invoke reconcile_hover
                    invoke update_dock_intellihide
                elseif req == proto.REQUEST_MAXIMIZE then
                    // Snapshot starting geometry (mid-morph interpolated if already animating) for 145 ms PROP_WIN_GEOM
                    t1 = 0
                    mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                    a0 := slotp
                    invoke snapshot_geom_start

                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t1 := t0
                    movi @a0, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 &= a0
                    if t1 == 0 then
                        // Save pre-maximize geometry
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                        mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                        mem32[slotp + pstate.SurfaceSlot.saved_y] = a0:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        mem32[slotp + pstate.SurfaceSlot.saved_width] = a0:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        mem32[slotp + pstate.SurfaceSlot.saved_height] = a0:32
                    end
                    addr @a1, pstate.comp
                    a0:32 = mem32[a1 + pstate.CompositorState.work_x]
                    mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                    a0:32 = mem32[a1 + pstate.CompositorState.work_y]
                    mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                    a0:32 = mem32[a1 + pstate.CompositorState.work_w]
                    mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                    a0:32 = mem32[a1 + pstate.CompositorState.work_h]
                    mem32[slotp + pstate.SurfaceSlot.height] = a0:32

                    t1 = proto.STATE_MINIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 = ~t1
                    t0 &= t1
                    t0 |= proto.STATE_MAXIMIZED
                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                    // Trigger PROP_WIN_GEOM if geometry changed
                    a2 = 0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_x]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_y]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_w]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_h]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    if a2 ~= 0 then
                        a0 = anim.PROP_WIN_GEOM
                        a1 := sidx
                        a2 = 0
                        movi @a3, math.SCALE_ONE
                        movi @a4, anim.ANIM_WIN_GEOM_NS
                        invoke anim.start
                    end

                    a0 := slotp
                    invoke pstate.send_configure
                    invoke update_dock_intellihide
                    invoke pstate.mark_full_repaint
                    invoke pstate.broadcast_window_list
                elseif req == proto.REQUEST_RESTORE then
                    // Snapshot starting geometry (mid-morph interpolated if already animating) for 145 ms PROP_WIN_GEOM
                    t1 = 0
                    mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                    a0 := slotp
                    invoke snapshot_geom_start

                    // Separate unminimize from unmaximize/untile:
                    // - If STATE_MINIMIZED is set: ONLY clear STATE_MINIMIZED, preserving MAXIMIZED/TILED_* and current geometry.
                    // - Otherwise: clear MAXIMIZED/TILED_* and restore saved_* geometry.
                    // In both cases, clamp resulting geometry into work_x/work_y/work_w/work_h.
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t1 := t0
                    t1 &= proto.STATE_MINIMIZED
                    if t1 ~= 0 then
                        t1 = proto.STATE_MINIMIZED
                        t1 = ~t1
                        t0 &= t1
                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                    else
                        t1 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                        t1 = ~t1
                        t0 &= t1
                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                        a0:32 = mem32[slotp + pstate.SurfaceSlot.saved_width]
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.saved_height]
                        if a0 >u 0 then
                            if a1 >u 0 then
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.saved_x]
                                mem32[slotp + pstate.SurfaceSlot.x] = a2:32
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.saved_y]
                                mem32[slotp + pstate.SurfaceSlot.y] = a2:32
                                mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                                mem32[slotp + pstate.SurfaceSlot.height] = a1:32
                            end
                        end
                    end

                    // Clamp geometry into current work area (guards against off-screen restore after display/scale change)
                    addr @a4, pstate.comp
                    a2 = smem32[a4 + pstate.CompositorState.work_w]
                    a3 = smem32[a4 + pstate.CompositorState.work_h]
                    if a2 >s 0 then
                        if a3 >s 0 then
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            if a0 >u a2 then
                                a0 := a2
                                mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                            end
                            a1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            if a1 >u a3 then
                                a1 := a3
                                mem32[slotp + pstate.SurfaceSlot.height] = a1:32
                            end
                            t0 = smem32[slotp + pstate.SurfaceSlot.x]
                            t1 = smem32[a4 + pstate.CompositorState.work_x]
                            a2 += t1
                            a2 -= a0
                            if t0 >s a2 then
                                t0 := a2
                            end
                            if t0 <s t1 then
                                t0 := t1
                            end
                            mem32[slotp + pstate.SurfaceSlot.x] = t0:32

                            t0 = smem32[slotp + pstate.SurfaceSlot.y]
                            t1 = smem32[a4 + pstate.CompositorState.work_y]
                            a3 += t1
                            a3 -= a1
                            if t0 >s a3 then
                                t0 := a3
                            end
                            if t0 <s t1 then
                                t0 := t1
                            end
                            mem32[slotp + pstate.SurfaceSlot.y] = t0:32
                        end
                    end

                    // Trigger PROP_WIN_GEOM if geometry changed
                    a2 = 0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_x]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_y]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_w]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_h]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    if t0:32 ~= t1:32 then
                        a2 = 1
                    end
                    if a2 ~= 0 then
                        a0 = anim.PROP_WIN_GEOM
                        a1 := sidx
                        a2 = 0
                        movi @a3, math.SCALE_ONE
                        movi @a4, anim.ANIM_WIN_GEOM_NS
                        invoke anim.start
                    end

                    a0 := slotp
                    invoke pstate.send_configure
                    invoke update_dock_intellihide
                    invoke pstate.mark_full_repaint
                    invoke pstate.broadcast_window_list
                end
            .done:
            end
            ret
        end

    // find_modal_dialog_for_slot(parent_slot: i32) -> ret0 = dialog_slot or SLOT_NONE
    // Returns the topmost (highest z_order) active ROLE_DIALOG whose parent_id matches parent_slot.
    align 4
    find_modal_dialog_for_slot:
        do
            let pslot @ abi.arg0, want_id @ abi.arg1, i @ abi.arg2, ptr @ abi.arg3
            let best_z @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            pslot = sext32(pslot)
            if pslot <s 0 then
                r0 = pstate.SLOT_NONE
                ret
            end
            if pslot >=s pstate.MAX_SURFACES then
                r0 = pstate.SLOT_NONE
                ret
            end
            ptr := pslot
            movi @t0, pstate.SurfaceSlot.SIZE
            ptr *= t0
            addr @t0, pstate.surfaces
            ptr += t0
            want_id:32 = mem32[ptr + pstate.SurfaceSlot.surface_id]
            if want_id == 0 then
                r0 = pstate.SLOT_NONE
                ret
            end

            r0 = pstate.SLOT_NONE
            best_z = 0
            addr @ptr, pstate.surfaces
            i = 0
            while i <u pstate.MAX_SURFACES do
                t0:32 = mem32[ptr + pstate.SurfaceSlot.in_use]
                if t0:32 >=u 2 then
                    t0:32 = mem32[ptr + pstate.SurfaceSlot.closing]
                    if t0:32 == 0 then
                        t0:32 = mem32[ptr + pstate.SurfaceSlot.role]
                        if t0:32 == proto.ROLE_DIALOG then
                            t1:32 = mem32[ptr + pstate.SurfaceSlot.parent_id]
                            if t1:32 == want_id:32 then
                                t0:32 = mem32[ptr + pstate.SurfaceSlot.z_order]
                                if r0 <s 0 then
                                    r0 := i
                                    best_z := t0
                                elseif t0 >=u best_z then
                                    r0 := i
                                    best_z := t0
                                end
                            end
                        end
                    end
                end
                ptr += pstate.SurfaceSlot.SIZE
                i += 1
            end
            ret
        end

    // alttab_step(reverse: u32) — opens Alt+Tab switcher (105 ms fade-in) or cycles active selection
    align 4
    alttab_step:
        do
            let rev @ abi.s0, cnt @ abi.s1, i @ abi.s2, j @ abi.s3, act_ws @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                rev := a0
                invoke cancel_active_interactions
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                if t1:32 ~= 0 then
                    t1:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
                    if t1:32 == 0 then
                        cnt:32 = mem32[t0 + pstate.CompositorState.alttab_count]
                        if cnt == 0 then
                            goto .done
                        end
                        i:32 = mem32[t0 + pstate.CompositorState.alttab_index]
                        if rev ~= 0 then
                            if i == 0 then
                                i := cnt
                                i -= 1
                            else
                                i -= 1
                            end
                        else
                            i += 1
                            if i >=u cnt then
                                i = 0
                            end
                        end
                        mem32[t0 + pstate.CompositorState.alttab_index] = i:32
                        invoke pstate.mark_full_repaint
                        goto .done
                    end
                end

                // Collect open non-closing ROLE_WINDOW surfaces on active workspace
                act_ws:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                cnt = 0
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                if t0:32 == act_ws:32 then
                                    addr @t1, pstate.alttab_slots
                                    mem32[t1 + cnt * 4] = i:32
                                    cnt += 1
                                end
                            end
                        end
                    end
                    i += 1
                end
                if cnt == 0 then
                    goto .done
                end

                // Insertion sort alttab_slots[0..cnt) descending by z_order (MRU first)
                i = 1
                while i <u cnt do
                    addr @a1, pstate.alttab_slots
                    a2:32 = mem32[a1 + i * 4]
                    a0 := a2
                    invoke pstate.slot_ptr
                    a3:32 = mem32[r0 + pstate.SurfaceSlot.z_order]
                    j := i
                    while j >u 0 do
                        a0 := j
                        a0 -= 1
                        t0:32 = mem32[a1 + a0 * 4]
                        t1 := t0
                        movi @a0, pstate.SurfaceSlot.SIZE
                        t1 *= a0
                        addr @a0, pstate.surfaces
                        t1 += a0
                        t1:32 = mem32[t1 + pstate.SurfaceSlot.z_order]
                        if t1:32 >=u a3:32 then
                            break
                        end
                        mem32[a1 + j * 4] = t0:32
                        j -= 1
                    end
                    mem32[a1 + j * 4] = a2:32
                    i += 1
                end

                addr @t0, pstate.comp
                a2 = 0
                t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                if t1:32 ~= 0 then
                    a2:32 = mem32[t0 + pstate.CompositorState.alttab_anim_q16]
                end
                t1 = 1
                mem32[t0 + pstate.CompositorState.alttab_active] = t1:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                mem32[t0 + pstate.CompositorState.alttab_count] = cnt:32
                if cnt >u 1 then
                    if rev ~= 0 then
                        t1 := cnt
                        t1 -= 1
                    else
                        t1 = 1
                    end
                else
                    t1 = 0
                end
                mem32[t0 + pstate.CompositorState.alttab_index] = t1:32

                a0 = anim.PROP_ALTTAB
                a1 = pstate.SLOT_NONE
                movi @a3, math.SCALE_ONE
                movi @a4, anim.ANIM_ALTTAB_NS
                invoke anim.start

                addr @a0, str_alttab_open
                invoke pstate.log_cstr
                a0 := cnt
                invoke pstate.log_u64_dec
                addr @a0, str_nl
                invoke pstate.log_cstr

                invoke pstate.mark_full_repaint
            .done:
            end
            ret
        end

    // alttab_commit() — activates & raises selected Alt+Tab window on Alt release, fades card out (105 ms)
    align 4
    alttab_commit:
        do
            let chosen @ abi.s0, slotp @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
            if t1:32 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
            if t1:32 ~= 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                t1 = 1
                mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                a0:32 = mem32[t0 + pstate.CompositorState.alttab_index]
                a1:32 = mem32[t0 + pstate.CompositorState.alttab_count]
                if a0 <u a1 then
                    addr @t1, pstate.alttab_slots
                    chosen:32 = mem32[t1 + a0 * 4]
                    if chosen <u pstate.MAX_SURFACES then
                        a0 := chosen
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t0:32 == 0 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                t0 &= proto.STATE_MINIMIZED
                                if t0 ~= 0 then
                                    a0 := chosen
                                    a1 = proto.REQUEST_RESTORE
                                    invoke apply_window_state
                                end
                                a0 := chosen
                                invoke find_modal_dialog_for_slot
                                if r0 >=s 0 then
                                    chosen := r0
                                end
                                a0 := chosen
                                invoke set_focus

                                addr @a0, str_alttab_done
                                invoke pstate.log_cstr
                                a0 := chosen
                                invoke pstate.log_u64_dec
                                addr @a0, str_nl
                                invoke pstate.log_cstr
                            end
                        end
                    end
                end
                addr @t0, pstate.comp
                a2:32 = mem32[t0 + pstate.CompositorState.alttab_anim_q16]
                a0 = anim.PROP_ALTTAB
                a1 = pstate.SLOT_NONE
                a3 = 0
                movi @a4, anim.ANIM_ALTTAB_NS
                invoke anim.start
                invoke pstate.mark_full_repaint
            end
            ret
        end

    // deliver_drag_drop(px_x: i32, px_y: i32) — delivers EVENT_DROP (+ optional handle) to target surface
    align 4
    deliver_drag_drop:
        do
            let pxx @ abi.s0, pxy @ abi.s1, slotp @ abi.s2, sc_q @ abi.s3, plen @ abi.s4, drag_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(buf: u8[proto.DropEvent.SIZE + 256], xq8: u64, yq8: u64, dkind: u64, hit_s: u64), align 16
                pxx = sext32(a0)
                pxy = sext32(a1)

                addr @t0, pstate.comp
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a0:32 = mem32[t0 + pstate.CompositorState.drag_kind]
                mem64[stack + frame.dkind] = a0
                plen:32 = mem32[t0 + pstate.CompositorState.drag_payload_len]
                if plen >u proto.MAX_DRAG_PAYLOAD then
                    plen = proto.MAX_DRAG_PAYLOAD
                end
                drag_h = mem64[t0 + pstate.CompositorState.drag_handle]

                // Hit-test target surface under release point
                a0 := pxx
                a1 := sc_q
                invoke math.px_to_pt
                mem64[stack + frame.xq8] = r0
                a0 := pxy
                a1 := sc_q
                invoke math.px_to_pt
                a1 := r0
                a0 = mem64[stack + frame.xq8]
                invoke hit_test_logical
                if r0 <s 0 then
                    invoke pstate.close_drag_handle
                    goto .done
                end
                mem64[stack + frame.hit_s] = r0

                a0 := r0
                invoke pstate.slot_ptr
                slotp := r0

                // Compute surface-local drop coords in Q24.8 points
                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 := sc_q
                invoke math.scale_q16
                t0 := r0
                a0 := pxx
                a0 -= t0
                a1 := sc_q
                invoke math.px_to_pt_q8
                mem64[stack + frame.xq8] = r0

                a0 = smem32[slotp + pstate.SurfaceSlot.y]
                a1 := sc_q
                invoke math.scale_q16
                t0 := r0
                a0 := pxy
                a0 -= t0
                a1 := sc_q
                invoke math.px_to_pt_q8
                mem64[stack + frame.yq8] = r0

                // Lazy typed DataOffer drag path (zero payload bytes through Porygon!)
                addr @t0, pstate.active_drag_offer
                t1 = mem64[t0 + pstate.DataOfferSlot.offer_id]
                if t1 ~= 0 then
                    addr @t0, pstate.delivered_offer_head
                    a0:32 = mem32[t0]
                    a0 &= (pstate.MAX_DELIVERED_OFFERS - 1)
                    t1 := a0
                    t1 += 1
                    t1 &= (pstate.MAX_DELIVERED_OFFERS - 1)
                    mem32[t0] = t1:32

                    movi @t1, pstate.DataOfferSlot.SIZE
                    a0 *= t1
                    addr @t0, pstate.delivered_offers
                    a0 += t0
                    plen := a0

                    addr @a1, pstate.active_drag_offer
                    movi @a2, pstate.DataOfferSlot.SIZE
                    invoke mem.copy

                    addr @t0, pstate.active_drag_offer
                    t1 = 0
                    mem64[t0 + pstate.DataOfferSlot.offer_id] = t1

                    a0 = mem64[stack + frame.hit_s]
                    mem32[plen + pstate.DataOfferSlot.target_slot] = a0:32
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                    mem32[plen + pstate.DataOfferSlot.target_surface_id] = a0:32
                    t1 = pstate.DROP_OFFER_MAX_REQS
                    mem16[plen + pstate.DataOfferSlot.remaining_reqs] = t1

                    invoke usys.u_clock_monotonic
                    movi @t1, pstate.DROP_OFFER_TTL_NS
                    r0 += t1
                    mem64[plen + pstate.DataOfferSlot.deadline_ns] = r0

                    a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                    a1 := plen
                    a2 = mem64[stack + frame.xq8]
                    a3 = mem64[stack + frame.yq8]
                    invoke pstate.send_data_offer_event
                    plen = 0
                    goto .focus_target
                end

                addr_stack @t0, frame.buf
                t1 = proto.EVENT_DROP
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 := plen
                t1 += proto.DropEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32

                t1 = mem64[stack + frame.xq8]
                mem32[t0 + proto.DropEvent.x_q8] = t1:32
                t1 = mem64[stack + frame.yq8]
                mem32[t0 + proto.DropEvent.y_q8] = t1:32
                t1 = mem64[stack + frame.dkind]
                mem32[t0 + proto.DropEvent.kind] = t1:32
                mem32[t0 + proto.DropEvent.payload_len] = plen:32
                t1 = 0
                mem64[t0 + proto.DropEvent._reserved] = t1

                // Append inline payload bytes
                a0 := t0
                a0 += proto.DropEvent.SIZE
                addr @a1, pstate.drag_payload
                a2 := plen
                invoke mem.copy

                // Send DropEvent + optional moved handle
                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                addr_stack @a1, frame.buf
                a2 := plen
                a2 += proto.DropEvent.SIZE
                a3 := drag_h
                invoke pstate.send_channel_bytes_handle
                if r0 == err.OK then
                    // Ownership moved into channel message
                    addr @t0, pstate.comp
                    t1 = 0
                    mem64[t0 + pstate.CompositorState.drag_handle] = t1
                else
                    invoke pstate.close_drag_handle
                end

                // Focus/raise ROLE_WINDOW drop target if not already focused (respecting modal dialog guard)
            .focus_target:
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 == proto.ROLE_WINDOW then
                    addr @t0, pstate.comp
                    t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                    a0 = mem64[stack + frame.hit_s]
                    if t1 ~= a0 then
                        invoke find_modal_dialog_for_slot
                        if r0 >=s 0 then
                            a0 := r0
                        else
                            a0 = mem64[stack + frame.hit_s]
                        end
                        invoke set_focus
                    end
                end

                addr @a0, str_drop_pfx
                invoke pstate.log_cstr
                a0:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                invoke pstate.log_u64_dec
                addr @a0, str_kind_eq
                invoke pstate.log_cstr
                a0 = mem64[stack + frame.dkind]
                invoke pstate.log_u64_dec
                addr @a0, str_len_eq
                invoke pstate.log_cstr
                a0 := plen
                invoke pstate.log_u64_dec
                addr @a0, str_nl
                invoke pstate.log_cstr
            .done:
            end
            ret
        end

    // reconcile_hover(px_x: i32, px_y: i32) — updates hover_slot & sends POINTER_LEAVE / POINTER_ENTER
    align 4
    reconcile_hover:
        do
            let pxx @ abi.s0, pxy @ abi.s1, hit_s @ abi.s2, sc_q @ abi.s3, lx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pxx = sext32(a0)
                pxy = sext32(a1)
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.overview_active]
                if a0:32 ~= 0 then
                    goto .done
                end
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a0 := pxx
                a1 := sc_q
                invoke math.px_to_pt
                lx := r0
                a0 := pxy
                a1 := sc_q
                invoke math.px_to_pt
                a1 := r0
                a0 := lx
                invoke hit_test_logical
                hit_s := r0
                if hit_s >=s 0 then
                    a0 := hit_s
                    invoke find_modal_dialog_for_slot
                    if r0 >=s 0 then
                        hit_s = pstate.SLOT_NONE
                    end
                end

                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                if a0 ~= hit_s then
                    if a0 >=s 0 then
                        if a0 <s pstate.MAX_SURFACES then
                            invoke pstate.slot_ptr
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                            if t0:32 >=u 2 then
                                if t1:32 == 0 then
                                    a0 := r0
                                    a1 = proto.POINTER_LEAVE
                                    a2 := pxx
                                    a3 := pxy
                                    a4 = 0
                                    a5 = 0
                                    invoke send_pointer_event
                                end
                            end
                        end
                    end
                    addr @t0, pstate.comp
                    mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                        mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    end
                    if hit_s >=s 0 then
                        a0 := hit_s
                        invoke pstate.slot_ptr
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                a0 := r0
                                a1 = proto.POINTER_ENTER
                                a2 := pxx
                                a3 := pxy
                                a4 = 0
                                a5 = 0
                                invoke send_pointer_event
                            end
                        end
                    end
                end
            .done:
            end
            ret
        end

    // hit_test_resize_halo(lx_pt: i32, ly_pt: i32) -> (ret0=slot_idx or -1, ret1=edge_mask)
    // Checks invisible 10pt outer ring [x-10, x+w+10) x [y-10, y+h+10) outside [x, x+w) x [y, y+h)
    // with 16pt L-shaped outer corner snap zones on top-to-bottom visible non-maximized,
    // non-tiled FLAG_RESIZABLE ROLE_WINDOWs on active_workspace.
    align 4
    hit_test_resize_halo:
        do
            let lx @ abi.s0, ly @ abi.s1, best_s @ abi.s2, best_e @ abi.s3, best_z @ abi.s4, i @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                lx = sext32(a0)
                ly = sext32(a1)
                best_s = pstate.SLOT_NONE
                best_e = 0
                best_z = 0

                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    a5 := r0
                    t0:32 = mem32[a5 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[a5 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                            addr @t1, pstate.comp
                            a0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                            t0:32 = mem32[a5 + pstate.SurfaceSlot.workspace]
                            if t0:32 == a0:32 then
                                t0:32 = mem32[a5 + pstate.SurfaceSlot.surface_flags]
                                t0 &= proto.FLAG_RESIZABLE
                                if t0 ~= 0 then
                                    t0:32 = mem32[a5 + pstate.SurfaceSlot.states]
                                    movi @t1, proto.STATE_MINIMIZED | proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                                    t0 &= t1
                                    if t0 == 0 then
                                        // Modal ROLE_DIALOG guard: never allow halo resize on a modal-blocked parent
                                        a0 := i
                                        invoke find_modal_dialog_for_slot
                                        if r0 <s 0 then
                                            // Outer box [wx - 8, wx + ww + 8) x [wy - 8, wy + wh + 8)
                                            a0 = smem32[a5 + pstate.SurfaceSlot.x]
                                            a1 = smem32[a5 + pstate.SurfaceSlot.y]
                                            a2:32 = mem32[a5 + pstate.SurfaceSlot.width]
                                            a3:32 = mem32[a5 + pstate.SurfaceSlot.height]
                                            t0 := a0
                                            t0 -= RESIZE_HALO_PT
                                            if lx >=s t0 then
                                                t0 := a0
                                                t0 += a2
                                                t0 += RESIZE_HALO_PT
                                                if lx <s t0 then
                                                    t0 := a1
                                                    t0 -= RESIZE_HALO_PT
                                                    if ly >=s t0 then
                                                        t0 := a1
                                                        t0 += a3
                                                        t0 += RESIZE_HALO_PT
                                                        if ly <s t0 then
                                                            // Compute exact edge bitmask (non-zero iff outside inner rect!)
                                                            a4 = 0
                                                            if lx <s a0 then
                                                                a4 |= proto.EDGE_LEFT
                                                            else
                                                                t0 := a0
                                                                t0 += a2
                                                                if lx >=s t0 then
                                                                    a4 |= proto.EDGE_RIGHT
                                                                end
                                                            end
                                                            if ly <s a1 then
                                                                a4 |= proto.EDGE_TOP
                                                            else
                                                                t0 := a1
                                                                t0 += a3
                                                                if ly >=s t0 then
                                                                    a4 |= proto.EDGE_BOTTOM
                                                                end
                                                            end
                                                            if a4 ~= 0 then
                                                                // L-shaped 16pt outer corner snap zones
                                                                movi @t1, proto.EDGE_LEFT | proto.EDGE_RIGHT
                                                                t0 := a4
                                                                t0 &= t1
                                                                if t0 ~= 0 then
                                                                    movi @t1, proto.EDGE_TOP | proto.EDGE_BOTTOM
                                                                    t0 := a4
                                                                    t0 &= t1
                                                                    if t0 == 0 then
                                                                        t0 := a1
                                                                        t0 += RESIZE_CORNER_PT
                                                                        if ly <s t0 then
                                                                            a4 |= proto.EDGE_TOP
                                                                        else
                                                                            t0 := a1
                                                                            t0 += a3
                                                                            t0 -= RESIZE_CORNER_PT
                                                                            if ly >=s t0 then
                                                                                a4 |= proto.EDGE_BOTTOM
                                                                            end
                                                                        end
                                                                    end
                                                                else
                                                                    t0 := a0
                                                                    t0 += RESIZE_CORNER_PT
                                                                    if lx <s t0 then
                                                                        a4 |= proto.EDGE_LEFT
                                                                    else
                                                                        t0 := a0
                                                                        t0 += a2
                                                                        t0 -= RESIZE_CORNER_PT
                                                                        if lx >=s t0 then
                                                                            a4 |= proto.EDGE_RIGHT
                                                                        end
                                                                    end
                                                                end
                                                                t0:32 = mem32[a5 + pstate.SurfaceSlot.z_order]
                                                                if best_s <s 0 then
                                                                    best_s := i
                                                                    best_e := a4
                                                                    best_z := t0
                                                                elseif t0 >=u best_z then
                                                                    best_s := i
                                                                    best_e := a4
                                                                    best_z := t0
                                                                end
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        end
                    end
                    i += 1
                end

                r0 := best_s
                r1 := best_e
            end
            ret
        end

    // edges_to_cursor(edge_mask: u32) -> ret0 = proto.CURSOR_*_RESIZE
    align 4
    edges_to_cursor:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, proto.EDGE_LEFT | proto.EDGE_TOP
            t1 := a0
            t1 &= t0
            if t1 == t0 then
                r0 = proto.CURSOR_NWSE_RESIZE
                ret
            end
            movi @t0, proto.EDGE_RIGHT | proto.EDGE_BOTTOM
            t1 := a0
            t1 &= t0
            if t1 == t0 then
                r0 = proto.CURSOR_NWSE_RESIZE
                ret
            end
            movi @t0, proto.EDGE_RIGHT | proto.EDGE_TOP
            t1 := a0
            t1 &= t0
            if t1 == t0 then
                r0 = proto.CURSOR_NESW_RESIZE
                ret
            end
            movi @t0, proto.EDGE_LEFT | proto.EDGE_BOTTOM
            t1 := a0
            t1 &= t0
            if t1 == t0 then
                r0 = proto.CURSOR_NESW_RESIZE
                ret
            end
            movi @t0, proto.EDGE_LEFT | proto.EDGE_RIGHT
            t1 := a0
            t1 &= t0
            if t1 ~= 0 then
                r0 = proto.CURSOR_EW_RESIZE
                ret
            end
            r0 = proto.CURSOR_NS_RESIZE
            ret
        end

    // dirty_snap_rect(snap_mode: u32) — marks only the edge-snap preview target rect dirty
    align 4
    dirty_snap_rect:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            if a0 == pstate.SNAP_NONE then
                ret
            end
            frame save abi.lr, align 16
                t1 := a0
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.work_x]
                a1 = smem32[t0 + pstate.CompositorState.work_y]
                a2:32 = mem32[t0 + pstate.CompositorState.work_w]
                a3:32 = mem32[t0 + pstate.CompositorState.work_h]
                if t1 == pstate.SNAP_LEFT then
                    a2 >>= 1
                elseif t1 == pstate.SNAP_RIGHT then
                    t0 := a2
                    t0 >>= 1
                    a0 += t0
                    a2 -= t0
                end
                a4 = 12
                invoke pstate.add_dirty_logical
            end
            ret
        end

    // hit_test_overview_ws(px_x: i32, px_y: i32) -> ret0 = 0..3 (workspace card), 4 (`+` card), or -1 (miss)
    align 4
    hit_test_overview_ws:
        do
            let pxx @ abi.s0, pxy @ abi.s1, cols @ abi.s2, i @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sc_q: u64, ws_cw: u64, ws_ch: u64, ws_gap: u64, ws_addw: u64, gx: u64, gy: u64), align 16
                pxx = sext32(a0)
                pxy = sext32(a1)
                res = pstate.SLOT_NONE

                addr @t0, pstate.comp
                cols:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                if cols == 0 then
                    cols = 1
                end
                if cols >u 4 then
                    cols = 4
                end
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a1

                a0 = 108
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_cw] = r0
                a0 = 68
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_ch] = r0
                a0 = 14
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_gap] = r0
                a0 = 64
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_addw] = r0

                a0 = 108
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                t1 := r0
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if a0 >u t1 then
                    a0 -= t1
                else
                    a0 = 0
                end
                mem64[stack + frame.gy] = a0

                a1 = mem64[stack + frame.ws_ch]
                a1 += a0
                if pxy >=s a0 then
                    if pxy <s a1 then
                        a0 = mem64[stack + frame.ws_cw]
                        a1 = mem64[stack + frame.ws_gap]
                        a0 += a1
                        a0 *= cols
                        a0 -= a1
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        if t1 >u a0 then
                            t1 -= a0
                            t1 >>= 1
                        else
                            t1 = 0
                        end
                        mem64[stack + frame.gx] = t1

                        i = 0
                        while i <u cols do
                            a0 = mem64[stack + frame.ws_cw]
                            a1 = mem64[stack + frame.ws_gap]
                            a0 += a1
                            a0 *= i
                            t1 = mem64[stack + frame.gx]
                            a0 += t1
                            if pxx >=s a0 then
                                a1 = mem64[stack + frame.ws_cw]
                                a1 += a0
                                if pxx <s a1 then
                                    res := i
                                    goto .done
                                end
                            end
                            i += 1
                        end

                        if cols <u 4 then
                            a0 = mem64[stack + frame.ws_cw]
                            a1 = mem64[stack + frame.ws_gap]
                            a0 += a1
                            a0 *= cols
                            t1 = mem64[stack + frame.gx]
                            a0 += t1
                            if pxx >=s a0 then
                                a1 = mem64[stack + frame.ws_addw]
                                a1 += a0
                                if pxx <s a1 then
                                    res = 4
                                end
                            end
                        end
                    end
                end
            .done:
                r0 := res
            end
            ret
        end

    // mark_overview_card_dirty(slot_idx: i32) — dirties an overview thumbnail card's expanded bounds
    // (including the protruding -8pt top-left close pill and 2px Aqua hover ring).
    align 4
    mark_overview_card_dirty:
        do
            let slotp @ abi.s0, pad_lt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            a0 = sext32(a0)
            if a0 <s 0 then
                ret
            end
            if a0 >=s pstate.MAX_SURFACES then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                invoke pstate.slot_ptr
                slotp := r0
                t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                t1:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                if t0:32 >u 0 then
                    if t1:32 >u 0 then
                        addr @t0, pstate.comp
                        a0 = 8
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.scale_q16_min1
                        pad_lt := r0
                        pad_lt += 2

                        a0 = smem32[slotp + pstate.SurfaceSlot.overview_x]
                        a0 -= pad_lt
                        a1 = smem32[slotp + pstate.SurfaceSlot.overview_y]
                        a1 -= pad_lt
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                        a2 += pad_lt
                        a2 += 4
                        a3:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                        a3 += pad_lt
                        a3 += 4
                        invoke pstate.add_dirty_px
                    end
                end
            end
            ret
        end

    // overview_cycle_hover(dir: i32) — cycles overview_hover_slot (+1 next / -1 prev) across active workspace windows
    align 4
    overview_cycle_hover:
        do
            let dir @ abi.s0, cnt @ abi.s1, cur_pos @ abi.s2, i @ abi.s3, cur_h @ abi.s4
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(list: u32[pstate.MAX_SURFACES]), align 16
                dir = sext32(a0)
                addr @t0, pstate.comp
                cur_h = smem32[t0 + pstate.CompositorState.overview_hover_slot]
                if cur_h <s 0 then
                    cur_h = smem32[t0 + pstate.CompositorState.focused_slot]
                end

                cnt = 0
                cur_pos = pstate.SLOT_NONE
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                addr @t1, pstate.comp
                                a0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                if t0:32 == a0:32 then
                                    addr_stack @t1, frame.list
                                    mem32[t1 + cnt * 4] = i:32
                                    if i == cur_h then
                                        cur_pos := cnt
                                    end
                                    cnt += 1
                                end
                            end
                        end
                    end
                    i += 1
                end

                if cnt >u 0 then
                    if cur_pos <s 0 then
                        cur_pos = 0
                    elseif dir <s 0 then
                        if cur_pos == 0 then
                            cur_pos := cnt
                            cur_pos -= 1
                        else
                            cur_pos -= 1
                        end
                    else
                        cur_pos += 1
                        if cur_pos >=u cnt then
                            cur_pos = 0
                        end
                    end
                    addr_stack @t1, frame.list
                    i:32 = mem32[t1 + cur_pos * 4]
                    addr @t0, pstate.comp
                    mem32[t0 + pstate.CompositorState.overview_hover_slot] = i:32
                    if i ~= cur_h then
                        a0 := cur_h
                        invoke mark_overview_card_dirty
                        a0 := i
                        invoke mark_overview_card_dirty
                    end
                end
            end
            ret
        end

    // cancel_active_interactions() — cancels active implicit pointer capture (sending POINTER_CANCEL)
    // and any active WM move/resize/drag grab (clearing STATE_RESIZING + sending EVENT_CONFIGURED).
    align 4
    cancel_active_interactions:
        do
            let slotp @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                // 1. Cancel implicit pointer capture & send POINTER_CANCEL if valid
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.capture_slot]
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                if a0 >=s 0 then
                    if a0 <s pstate.MAX_SURFACES then
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                addr @t0, pstate.comp
                                a0 := slotp
                                a1 = proto.POINTER_CANCEL
                                a2 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                                a3 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                                a4 = 0
                                a5 = 0
                                invoke send_pointer_event
                            end
                        end
                    end
                end

                // 2. Cancel active WM move/resize/drag grab
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                if a0:32 ~= pstate.GRAB_NONE then
                    if a0:32 == pstate.GRAB_RESIZE then
                        a0 = smem32[t0 + pstate.CompositorState.grab_slot]
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                slotp := r0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                if t0:32 >=u 2 then
                                    if t1:32 == 0 then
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
            end
            ret
        end

    // switch_workspace(ws_idx: u32)
    align 4
    switch_workspace:
        do
            let ws @ abi.s0, best_s @ abi.s1, best_z @ abi.s2, i @ abi.s3, old_ws @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ws:32 := a0:32
                if ws >=u pstate.MAX_WORKSPACES then
                    ws = pstate.MAX_WORKSPACES - 1
                end
                // Cancel any active pointer grab, capture, Alt+Tab, or open popovers/key-grab panels
                invoke cancel_active_interactions
                addr @t0, pstate.comp
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.alttab_active] = t1:32
                mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                mem32[t0 + pstate.CompositorState.alttab_anim_q16] = t1:32
                a0 = anim.PROP_ALTTAB
                invoke anim.cancel_prop
                a0 = pstate.SLOT_NONE
                invoke dismiss_popovers
                a0 = pstate.SLOT_NONE
                invoke dismiss_key_grab_panel

                addr @t0, pstate.comp
                old_ws:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                mem32[t0 + pstate.CompositorState.active_workspace] = ws:32
                t1:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                a0 := ws
                a0 += 1
                if a0 >u t1 then
                    mem32[t0 + pstate.CompositorState.workspace_count] = a0:32
                end

                // Trigger smooth 160 ms outgoing + incoming horizontal slide transition when workspace changes
                if ws:32 ~= old_ws:32 then
                    mem32[t0 + pstate.CompositorState.prev_workspace] = old_ws:32
                    a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                    if ws:32 <u old_ws:32 then
                        t1 = 0
                        t1 -= a2
                        a2 := t1
                    end
                    a0 = anim.PROP_WS_SLIDE
                    a1 = pstate.SLOT_NONE
                    a3 = 0
                    movi @a4, anim.ANIM_WS_SLIDE_NS
                    invoke anim.start
                end

                // Find highest-Z visible window/dialog on target workspace
                a0 := ws
                invoke pstate.find_topmost_window
                a0 := r0
                invoke set_focus
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                invoke reconcile_hover
                invoke update_dock_intellihide
                invoke pstate.mark_full_repaint
                invoke pstate.broadcast_window_list
            end
            ret
        end

    // toggle_overview() — toggles Multitasking View with symmetric 160ms enter & exit zoom animations
    align 4
    toggle_overview:
        do
            let i @ abi.s0, now_on @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                // Cancel any active pointer grab, capture, Alt+Tab, or overview drag
                invoke cancel_active_interactions
                addr @t0, pstate.comp
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.overview_drag_slot] = t1:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.alttab_active] = t1:32
                mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                mem32[t0 + pstate.CompositorState.alttab_anim_q16] = t1:32
                mem32[t0 + pstate.CompositorState.overview_dragging] = t1:32
                a0 = anim.PROP_ALTTAB
                invoke anim.cancel_prop

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.overview_active]
                a1:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                i = 0                       // 1 if re-entering while overview_exiting == 1
                if a0:32 == 0 then
                    now_on = 1
                elseif a1:32 ~= 0 then
                    now_on = 1
                    i = 1
                else
                    now_on = 0
                end

                if now_on ~= 0 then
                    // Dismiss open popovers & key-grab panels on overview entry
                    a0 = pstate.SLOT_NONE
                    invoke dismiss_popovers
                    a0 = pstate.SLOT_NONE
                    invoke dismiss_key_grab_panel

                    // Enter Multitasking View (0 or current overview_anim_q16 on re-entry -> 65536 over 160 ms)
                    addr @t0, pstate.comp
                    if i ~= 0 then
                        a2:32 = mem32[t0 + pstate.CompositorState.overview_anim_q16]
                    else
                        a2 = 0
                    end
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.overview_exiting] = t1:32
                    t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                    mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32

                    a0 = anim.PROP_OVERVIEW
                    a1 = pstate.SLOT_NONE
                    movi @a3, math.SCALE_ONE
                    movi @a4, anim.ANIM_OVERVIEW_NS
                    invoke anim.start

                    i = 0
                    while i <u pstate.MAX_SURFACES do
                        a0 := i
                        invoke pstate.slot_ptr
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                                a0 := r0
                                invoke pstate.send_configure
                            end
                        end
                        i += 1
                    end
                    invoke update_dock_intellihide
                    invoke pstate.mark_full_repaint
                    invoke pstate.broadcast_window_list
                else
                    // Symmetric Multitasking View exit zoom (overview_anim_q16 -> 0 over 160 ms)
                    a2:32 = mem32[t0 + pstate.CompositorState.overview_anim_q16]
                    if a2:32 == 0 then
                        // Already at 0 -> immediate clean exit
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                        mem32[t0 + pstate.CompositorState.overview_exiting] = t1:32
                        t1 = pstate.SLOT_NONE
                        mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32
                        movi @t1, math.SCALE_ONE
                        mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32
                        i = 0
                        while i <u pstate.MAX_SURFACES do
                            a0 := i
                            invoke pstate.slot_ptr
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            if t0:32 >=u 2 then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                if t0:32 == proto.ROLE_WINDOW then
                                    a0 := r0
                                    invoke pstate.send_configure
                                end
                            end
                            i += 1
                        end
                        invoke update_dock_intellihide
                        invoke pstate.mark_full_repaint
                        invoke pstate.broadcast_window_list
                    else
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.overview_exiting] = t1:32
                        a0 = anim.PROP_OVERVIEW
                        a1 = pstate.SLOT_NONE
                        a3 = 0
                        movi @a4, anim.ANIM_OVERVIEW_NS
                        invoke anim.start
                        invoke update_dock_intellihide
                        invoke pstate.mark_full_repaint
                    end
                end
            end
            ret
        end

    // dismiss_popovers(clicked_slot: i32) — sends EVENT_CLOSE_REQUESTED to open popovers other than clicked_slot
    align 4
    dismiss_popovers:
        do
            let keep @ abi.s0, i @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                keep = sext32(a0)
                i = 0
                while i <u pstate.MAX_SURFACES do
                    if i ~= keep then
                        a0 := i
                        invoke pstate.slot_ptr
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                            if t0:32 == 0 then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                if t0:32 == proto.ROLE_POPOVER then
                                    a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                                    a1 = proto.EVENT_CLOSE_REQUESTED
                                    a2 = 0
                                    a3 = 0
                                    invoke pstate.send_header
                                end
                            end
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // dismiss_key_grab_panel(except_slot: i32)
    // Dismisses a focused FLAG_KEY_GRAB panel (Wingull popover / Pelipper context menu) unless it is except_slot.
    align 4
    dismiss_key_grab_panel:
        do
            let ex @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            ex = sext32(ex)
            addr @t0, pstate.comp
            t0 = smem32[t0 + pstate.CompositorState.focused_slot]
            if t0 <s 0 then
                ret
            end
            if t0 == ex then
                ret
            end
            if t0 >=s pstate.MAX_SURFACES then
                ret
            end
            frame save abi.lr, align 16
                ex := t0
                invoke pstate.slot_ptr
                t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                if t1:32 == proto.ROLE_PANEL then
                    t1:32 = mem32[r0 + pstate.SurfaceSlot.surface_flags]
                    t1 &= proto.FLAG_KEY_GRAB
                    if t1 ~= 0 then
                        addr @t0, pstate.comp
                        t1 = pstate.SLOT_NONE
                        mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                        ex:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                        invoke pstate.find_topmost_window
                        ex := r0
                        invoke set_focus
                    end
                end
            end
            ret
        end

    // handle_grab_motion(px_x: i32, px_y: i32)
    align 4
    handle_grab_motion:
        do
            let pxx @ abi.s0, pxy @ abi.s1, slotp @ abi.s2, dlt_x @ abi.s3, dlt_y @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(gmode: u64, gedges: u64, nx: u64, ny: u64, nw: u64, nh: u64, size_chg: u64, lx: u64, ly: u64, act_w_pt: u64, act_h_pt: u64), align 16
                pxx = sext32(a0)
                pxy = sext32(a1)

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                mem64[stack + frame.gmode] = a0
                if a0 == pstate.GRAB_NONE then
                    goto .done
                end
                if a0 == pstate.GRAB_DRAG then
                    invoke update_dock_intellihide
                    addr @t0, pstate.comp
                    sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    a0 := pxx
                    a1 := sc_q
                    invoke math.px_to_pt
                    dlt_x := r0
                    a0 := pxy
                    a1 := sc_q
                    invoke math.px_to_pt
                    a1 := r0
                    a0 := dlt_x
                    invoke hit_test_logical
                    dlt_y := r0

                    addr @t0, pstate.comp
                    a0 = smem32[t0 + pstate.CompositorState.drag_hover_slot]
                    if a0 ~= dlt_y then
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                if t0:32 >=u 2 then
                                    if t1:32 == 0 then
                                        a0 := r0
                                        a1 = proto.POINTER_LEAVE
                                        a2 := pxx
                                        a3 := pxy
                                        a4 = 0
                                        a5 = 0
                                        invoke send_pointer_event
                                    end
                                end
                            end
                        end
                        addr @t0, pstate.comp
                        mem32[t0 + pstate.CompositorState.drag_hover_slot] = dlt_y:32
                    end
                    if dlt_y >=s 0 then
                        if dlt_y <s pstate.MAX_SURFACES then
                            a0 := dlt_y
                            invoke pstate.slot_ptr
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                            if t0:32 >=u 2 then
                                if t1:32 == 0 then
                                    a0 := r0
                                    a1 = proto.POINTER_DRAG_MOVE
                                    a2 := pxx
                                    a3 := pxy
                                    a4 = 1
                                    a5 = 0
                                    invoke send_pointer_event
                                end
                            end
                        end
                    end
                    goto .done
                end
                a1:32 = mem32[t0 + pstate.CompositorState.grab_edges]
                mem64[stack + frame.gedges] = a1
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                a0 = smem32[t0 + pstate.CompositorState.grab_slot]
                if a0 <s 0 then
                    goto .done
                end
                if a0 >=s pstate.MAX_SURFACES then
                    goto .done
                end
                invoke pstate.slot_ptr
                slotp := r0
                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                if t0:32 <u 2 then
                    goto .done
                end

                // Compute logical pointer delta from grab start
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.grab_start_px_x]
                a2 := pxx
                a2 -= a0
                a0 := a2
                a1 := sc_q
                invoke math.px_to_pt
                dlt_x := r0

                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.grab_start_px_y]
                a2 := pxy
                a2 -= a0
                a0 := a2
                a1 := sc_q
                invoke math.px_to_pt
                dlt_y := r0

                // Also compute logical pointer position for edge-snap tests
                a0 := pxx
                a1 := sc_q
                invoke math.px_to_pt
                mem64[stack + frame.lx] = r0
                a0 := pxy
                a1 := sc_q
                invoke math.px_to_pt
                mem64[stack + frame.ly] = r0

                // Compute active buffer logical extent during GRAB_RESIZE so shrinking never leaves ghost pixels
                t0 = 0
                mem64[stack + frame.act_w_pt] = t0
                mem64[stack + frame.act_h_pt] = t0
                t0 = mem64[stack + frame.gmode]
                if t0 == pstate.GRAB_RESIZE then
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                    if a0:32 >u 0 then
                        a1 := sc_q
                        invoke math.px_to_pt
                        r0 += 1
                        mem64[stack + frame.act_w_pt] = r0
                    end
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                    if a0:32 >u 0 then
                        a1 := sc_q
                        invoke math.px_to_pt
                        r0 += 1
                        mem64[stack + frame.act_h_pt] = r0
                    end
                end

                // Mark old window bounds dirty (expanded to cover anchored active buffer during GRAB_RESIZE)
                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 = smem32[slotp + pstate.SurfaceSlot.y]
                a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                t0 = mem64[stack + frame.act_w_pt]
                if t0 >s a2 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_LEFT
                    if t1 ~= 0 then
                        a0 += a2
                        a0 -= t0
                    end
                    a2 := t0
                end
                t0 = mem64[stack + frame.act_h_pt]
                if t0 >s a3 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_TOP
                    if t1 ~= 0 then
                        a1 += a3
                        a1 -= t0
                    end
                    a3 := t0
                end
                a4 = pstate.SHADOW_MARGIN_PT
                invoke pstate.add_dirty_logical
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.grab_slot]
                a1 = smem32[slotp + pstate.SurfaceSlot.x]
                a2 = smem32[slotp + pstate.SurfaceSlot.y]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a4:32 = mem32[slotp + pstate.SurfaceSlot.height]
                t0 = mem64[stack + frame.act_w_pt]
                if t0 >s a3 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_LEFT
                    if t1 ~= 0 then
                        a1 += a3
                        a1 -= t0
                    end
                    a3 := t0
                end
                t0 = mem64[stack + frame.act_h_pt]
                if t0 >s a4 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_TOP
                    if t1 ~= 0 then
                        a2 += a4
                        a2 -= t0
                    end
                    a4 := t0
                end
                a5 = pstate.SHADOW_MARGIN_PT
                invoke pstate.invalidate_backdrops_above_logical

                t0 = mem64[stack + frame.gmode]
                if t0 == pstate.GRAB_MOVE then
                    addr @a2, pstate.comp
                    a0:32 = mem32[a2 + pstate.CompositorState.work_y]
                    a1:32 = mem32[a2 + pstate.CompositorState.work_w]
                    t0 = mem64[stack + frame.ly]
                    t1 := a0
                    t1 += 8
                    a3 = mem64[stack + frame.lx]

                    // Compute edge-snap preview mode (committed cleanly on button release!)
                    a4 = pstate.SNAP_NONE
                    if t0 <=s t1 then
                        a4 = pstate.SNAP_MAXIMIZE
                    elseif a3 <=s 10 then
                        a4 = pstate.SNAP_LEFT
                    else
                        t1 := a1
                        t1 -= 10
                        if a3 >=s t1 then
                            a4 = pstate.SNAP_RIGHT
                        end
                    end

                    t0:32 = mem32[a2 + pstate.CompositorState.snap_preview_mode]
                    mem32[a2 + pstate.CompositorState.snap_preview_mode] = a4:32
                    if a4:32 ~= t0:32 then
                        mem64[stack + frame.nx] = a4
                        mem64[stack + frame.ny] = t0
                        if a4:32 ~= pstate.SNAP_NONE then
                            mem32[a2 + pstate.CompositorState.snap_last_zone] = a4:32
                            if t0:32 == pstate.SNAP_NONE then
                                a2:32 = mem32[a2 + pstate.CompositorState.snap_anim_q16]
                            else
                                a2 = 0
                            end
                            a0 = anim.PROP_SNAP_PREVIEW
                            a1 = pstate.SLOT_NONE
                            movi @a3, math.SCALE_ONE
                            movi @a4, anim.ANIM_SNAP_PREVIEW_NS
                            invoke anim.start
                        else
                            mem32[a2 + pstate.CompositorState.snap_last_zone] = t0:32
                            a2:32 = mem32[a2 + pstate.CompositorState.snap_anim_q16]
                            a0 = anim.PROP_SNAP_PREVIEW
                            a1 = pstate.SLOT_NONE
                            a3 = 0
                            movi @a4, anim.ANIM_SNAP_PREVIEW_NS
                            invoke anim.start
                        end
                        a0 = mem64[stack + frame.ny]
                        invoke dirty_snap_rect
                        a0 = mem64[stack + frame.nx]
                        invoke dirty_snap_rect
                        addr @a2, pstate.comp
                    elseif a4:32 ~= pstate.SNAP_NONE then
                        a0 := a4
                        invoke dirty_snap_rect
                        addr @a2, pstate.comp
                    end

                    // Smooth free drag move while dragging (preview ghost renders behind window!)
                    a0 = smem32[a2 + pstate.CompositorState.work_y]
                    a1 = smem32[a2 + pstate.CompositorState.work_h]
                    a1 += a0
                    a1 -= 38
                    t0 = smem32[a2 + pstate.CompositorState.grab_orig_x]
                    t1 = smem32[a2 + pstate.CompositorState.grab_orig_y]
                    t0 += dlt_x
                    t1 += dlt_y
                    if t1 >s a1 then
                        t1 := a1
                    end
                    if t1 <s a0 then
                        t1 := a0
                    end
                    // Horizontal X clamp: keep at least 64 pt of window visible within [work_x, work_x + work_w)
                    a0 = smem32[a2 + pstate.CompositorState.work_x]
                    a1 = smem32[a2 + pstate.CompositorState.work_w]
                    a3:32 = mem32[a2 + pstate.CompositorState.grab_orig_w]
                    a4 := a0
                    if a3 >u 64 then
                        a4 += 64
                        a4 -= a3
                    end
                    a1 += a0
                    a1 -= 64
                    if a1 <s a4 then
                        a1 := a4
                    end
                    if t0 >s a1 then
                        t0 := a1
                    end
                    if t0 <s a4 then
                        t0 := a4
                    end
                    mem64[stack + frame.nx] = t0
                    mem64[stack + frame.ny] = t1
                    t0:32 = mem32[a2 + pstate.CompositorState.grab_orig_w]
                    mem64[stack + frame.nw] = t0
                    t0:32 = mem32[a2 + pstate.CompositorState.grab_orig_h]
                    mem64[stack + frame.nh] = t0

                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t1 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 = ~t1
                    t0 &= t1
                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                else
                    // GRAB_RESIZE: 8-edge anchored resize (opposite edge stays strictly pinned!)
                    addr @a2, pstate.comp
                    a0 = smem32[a2 + pstate.CompositorState.grab_orig_x]
                    a1 = smem32[a2 + pstate.CompositorState.grab_orig_w]
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.min_width]
                    if a3 <s 64 then
                        a3 = 64
                    end

                    t0 = mem64[stack + frame.gedges]
                    t1 := t0
                    t1 &= proto.EDGE_LEFT
                    if t1 ~= 0 then
                        // Right edge pinned: right = orig_x + orig_w; nw = max(min_w, orig_w - dlt_x); nx = right - nw
                        a4 := a0
                        a4 += a1
                        a1 -= dlt_x
                        if a1 <s a3 then
                            a1 := a3
                        end
                        a0 := a4
                        a0 -= a1
                    else
                        t1 := t0
                        t1 &= proto.EDGE_RIGHT
                        if t1 ~= 0 then
                            a1 += dlt_x
                            if a1 <s a3 then
                                a1 := a3
                            end
                        end
                    end
                    mem64[stack + frame.nx] = a0
                    mem64[stack + frame.nw] = a1

                    a0 = smem32[a2 + pstate.CompositorState.grab_orig_y]
                    a1 = smem32[a2 + pstate.CompositorState.grab_orig_h]
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.min_height]
                    if a3 <s 48 then
                        a3 = 48
                    end

                    t0 = mem64[stack + frame.gedges]
                    t1 := t0
                    t1 &= proto.EDGE_TOP
                    if t1 ~= 0 then
                        // Bottom edge pinned: bottom = orig_y + orig_h; nh = max(min_h, orig_h - dlt_y); ny = max(work_y, bottom - nh)
                        a4 := a0
                        a4 += a1
                        a1 -= dlt_y
                        if a1 <s a3 then
                            a1 := a3
                        end
                        a0 := a4
                        a0 -= a1
                        t1 = smem32[a2 + pstate.CompositorState.work_y]
                        if a0 <s t1 then
                            a0 := t1
                            a1 := a4
                            a1 -= a0
                            if a1 <s a3 then
                                a1 := a3
                            end
                        end
                    else
                        t1 := t0
                        t1 &= proto.EDGE_BOTTOM
                        if t1 ~= 0 then
                            a1 += dlt_y
                            if a1 <s a3 then
                                a1 := a3
                            end
                        end
                    end
                    mem64[stack + frame.ny] = a0
                    mem64[stack + frame.nh] = a1
                end

                // Check if width or height changed
                t0 = 0
                mem64[stack + frame.size_chg] = t0
                a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a1 = mem64[stack + frame.nw]
                if a0:32 ~= a1:32 then
                    t0 = 1
                    mem64[stack + frame.size_chg] = t0
                end
                a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                a1 = mem64[stack + frame.nh]
                if a0:32 ~= a1:32 then
                    t0 = 1
                    mem64[stack + frame.size_chg] = t0
                end

                // Commit geometry
                t0 = mem64[stack + frame.nx]
                mem32[slotp + pstate.SurfaceSlot.x] = t0:32
                t0 = mem64[stack + frame.ny]
                mem32[slotp + pstate.SurfaceSlot.y] = t0:32
                t0 = mem64[stack + frame.nw]
                mem32[slotp + pstate.SurfaceSlot.width] = t0:32
                t0 = mem64[stack + frame.nh]
                mem32[slotp + pstate.SurfaceSlot.height] = t0:32

                // Mark new window bounds dirty (expanded to cover anchored active buffer during GRAB_RESIZE)
                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 = smem32[slotp + pstate.SurfaceSlot.y]
                a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                t0 = mem64[stack + frame.act_w_pt]
                if t0 >s a2 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_LEFT
                    if t1 ~= 0 then
                        a0 += a2
                        a0 -= t0
                    end
                    a2 := t0
                end
                t0 = mem64[stack + frame.act_h_pt]
                if t0 >s a3 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_TOP
                    if t1 ~= 0 then
                        a1 += a3
                        a1 -= t0
                    end
                    a3 := t0
                end
                a4 = pstate.SHADOW_MARGIN_PT
                invoke pstate.add_dirty_logical
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.grab_slot]
                a1 = smem32[slotp + pstate.SurfaceSlot.x]
                a2 = smem32[slotp + pstate.SurfaceSlot.y]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a4:32 = mem32[slotp + pstate.SurfaceSlot.height]
                t0 = mem64[stack + frame.act_w_pt]
                if t0 >s a3 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_LEFT
                    if t1 ~= 0 then
                        a1 += a3
                        a1 -= t0
                    end
                    a3 := t0
                end
                t0 = mem64[stack + frame.act_h_pt]
                if t0 >s a4 then
                    t1 = mem64[stack + frame.gedges]
                    t1 &= proto.EDGE_TOP
                    if t1 ~= 0 then
                        a2 += a4
                        a2 -= t0
                    end
                    a4 := t0
                end
                a5 = pstate.SHADOW_MARGIN_PT
                invoke pstate.invalidate_backdrops_above_logical
                a0 := slotp
                invoke pstate.backdrop_cache_for_ptr
                if r0 ~= 0 then
                    t1 = 1
                    mem32[r0 + pstate.SurfaceBackdropCache.dirty] = t1:32
                end

                t0 = mem64[stack + frame.size_chg]
                if t0 ~= 0 then
                    a0 := slotp
                    invoke pstate.send_configure
                    invoke pstate.broadcast_window_list
                end
            .done:
            end
            ret
        end

    // handle_overview_click(px_x: i32, px_y: i32) — handles miniature workspace cards, `+` add workspace,
    // top-left HiDPI window close `x` pill, and thumbnail press (click or drag-to-workspace)
    align 4
    handle_overview_click:
        do
            let pxx @ abi.s0, pxy @ abi.s1, i @ abi.s2, slotp @ abi.s3, close_sz @ abi.s4, close_off @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pxx = sext32(a0)
                pxy = sext32(a1)

                // 1. Check Gala miniature workspace cards + `+` Add Workspace card
                a0 := pxx
                a1 := pxy
                invoke hit_test_overview_ws
                if r0 >=s 0 then
                    if r0 == 4 then
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                        if a1 <u 4 then
                            a0 := a1
                            a0 += 1
                            mem32[t0 + pstate.CompositorState.workspace_count] = a0:32
                            a0 := a1
                            invoke switch_workspace
                        end
                    else
                        a0 := r0
                        invoke switch_workspace
                    end
                    goto .done
                end

                // 2. Check top-left HiDPI-scaled red close `x` pill (22pt at (ox - 8pt, oy - 8pt))
                // ONLY on the currently hovered/focused thumbnail so non-hovered cards never trigger invisible close pills!
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a0 = 22
                invoke math.scale_q16_min1
                close_sz := r0
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a0 = 8
                invoke math.scale_q16_min1
                close_off := r0

                addr @t0, pstate.comp
                i = smem32[t0 + pstate.CompositorState.overview_hover_slot]
                if i <s 0 then
                    i = smem32[t0 + pstate.CompositorState.hover_slot]
                end
                if i >=s 0 then
                    if i <s pstate.MAX_SURFACES then
                        a0 := i
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t0:32 == 0 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                                if t0 >u 0 then
                                    if t1 >u 0 then
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.overview_x]
                                        if a0 >=u close_off then
                                            a0 -= close_off
                                        else
                                            a0 = 0
                                        end
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.overview_y]
                                        if a1 >=u close_off then
                                            a1 -= close_off
                                        else
                                            a1 = 0
                                        end
                                        if pxx >=s a0 then
                                            a0 += close_sz
                                            if pxx <s a0 then
                                                if pxy >=s a1 then
                                                    a1 += close_sz
                                                    if pxy <s a1 then
                                                        a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                                        a1 = proto.EVENT_CLOSE_REQUESTED
                                                        a2 = 0
                                                        a3 = 0
                                                        invoke pstate.send_header
                                                        invoke pstate.mark_full_repaint
                                                        goto .done
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

                // 3. Check window thumbnail bounds -> begin click / drag-to-workspace tracking
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                            if t0 >u 0 then
                                if t1 >u 0 then
                                    a0:32 = mem32[slotp + pstate.SurfaceSlot.overview_x]
                                    a1:32 = mem32[slotp + pstate.SurfaceSlot.overview_y]
                                    if pxx >=s a0 then
                                        a0 += t0
                                        if pxx <s a0 then
                                            if pxy >=s a1 then
                                                a1 += t1
                                                if pxy <s a1 then
                                                    addr @t0, pstate.comp
                                                    a0 = smem32[t0 + pstate.CompositorState.overview_hover_slot]
                                                    if a0 <s 0 then
                                                        a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                                    end
                                                    mem32[t0 + pstate.CompositorState.overview_drag_slot] = i:32
                                                    mem32[t0 + pstate.CompositorState.overview_drag_start_x] = pxx:32
                                                    mem32[t0 + pstate.CompositorState.overview_drag_start_y] = pxy:32
                                                    t1 = 0
                                                    mem32[t0 + pstate.CompositorState.overview_dragging] = t1:32
                                                    mem32[t0 + pstate.CompositorState.overview_hover_slot] = i:32
                                                    if a0 ~= i then
                                                        invoke mark_overview_card_dirty
                                                        a0 := i
                                                        invoke mark_overview_card_dirty
                                                    end
                                                    goto .done
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end
            .done:
            end
            ret
        end

    // update_dock_intellihide() — evaluates dock intellihide (maximized or overlapping windows on
    // active workspace, DPI-scaled bottom-edge reveal hotspot, hover over dock, overview visibility)
    // and drives smooth 200ms PROP_DOCK_SLIDE animation whenever target_slide changes.
    align 4
    update_dock_intellihide:
        do
            let dock_slotp @ abi.s0, hidden_px @ abi.s1, should_hide @ abi.s2, sc_q @ abi.s3, i @ abi.s4, limit_pt @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.dock_intellihide]
            if t1:32 == 0 then
                t1 = smem32[t0 + pstate.CompositorState.dock_slide_px]
                if t1 == 0 then
                    t1 = smem32[t0 + pstate.CompositorState.dock_slide_target]
                    if t1 == 0 then
                        ret
                    end
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(dock_x0: u64, dock_x1: u64, clear_pt: u64), align 16
                addr @t0, pstate.comp
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                // Find active ANCHOR_BOTTOM panel
                dock_slotp = 0
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                        if t0:32 == proto.ROLE_PANEL then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.anchor]
                            if t0:32 == proto.ANCHOR_BOTTOM then
                                dock_slotp := r0
                                break
                            end
                        end
                    end
                    i += 1
                end
                if dock_slotp == 0 then
                    goto .done
                end

                // Compute hidden_px = scale_q16_min1(exclusive_zone + 12, sc_q)
                a0:32 = mem32[dock_slotp + pstate.SurfaceSlot.exclusive_zone]
                if a0:32 == 0 then
                    a0 = 74
                end
                a0 += 12
                a1 := sc_q
                invoke math.scale_q16_min1
                hidden_px := r0

                should_hide = 0

                // If intellihide was just disabled while dock is hidden, smoothly slide back in
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.dock_intellihide]
                if t1:32 == 0 then
                    goto .apply
                end

                // Keep dock visible in Multitasking View (unless exiting overview) or when panel holds key grab
                t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                if t1:32 ~= 0 then
                    t1:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                    if t1:32 == 0 then
                        goto .apply
                    end
                end
                t1:32 = mem32[dock_slotp + pstate.SurfaceSlot.surface_flags]
                t1 &= proto.FLAG_KEY_GRAB
                if t1 ~= 0 then
                    goto .apply
                end

                // Keep dock visible if pointer is within DPI-scaled bottom-edge reveal strip (4 pt)
                a0 = 4
                a1 := sc_q
                invoke math.scale_q16_min1
                addr @t0, pstate.comp
                a2:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if a2 >u r0 then
                    a2 -= r0
                else
                    a2 = 0
                end
                a3 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                if a3 >=s a2 then
                    goto .apply
                end

                // Compute dock clearance in pt (used for hover band & overlap detection)
                invoke pstate.dock_clearance_pt
                if r0 == 0 then
                    r0 = 82
                end
                mem64[stack + frame.clear_pt] = r0

                // Keep dock visible while pointer is hovering over the visible dock capsule
                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.dock_slide_px]
                if a0 <s hidden_px then
                    a0 = smem32[dock_slotp + pstate.SurfaceSlot.x]
                    a1 := sc_q
                    invoke math.scale_q16
                    mem64[stack + frame.dock_x0] = r0
                    a0 = smem32[dock_slotp + pstate.SurfaceSlot.x]
                    t1 = smem32[dock_slotp + pstate.SurfaceSlot.width]
                    a0 += t1
                    a1 := sc_q
                    invoke math.scale_q16
                    mem64[stack + frame.dock_x1] = r0

                    a0 = mem64[stack + frame.clear_pt]
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.screen_h]
                    if a2 >u r0 then
                        a2 -= r0
                    else
                        a2 = 0
                    end
                    a3 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    if a3 >=s a2 then
                        a4 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        t1 = mem64[stack + frame.dock_x0]
                        if a4 >=s t1 then
                            t1 = mem64[stack + frame.dock_x1]
                            if a4 <s t1 then
                                goto .apply
                            end
                        end
                    end
                end

                // Hide if any visible non-minimized ROLE_WINDOW on active workspace is maximized
                // or actually overlaps the dock capsule rect ([dock_x + 12, dock_x + dock_w - 12) x [screen_h - ez, screen_h))
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a1 := sc_q
                invoke math.px_to_pt
                limit_pt := r0
                t1:32 = mem32[dock_slotp + pstate.SurfaceSlot.exclusive_zone]
                if t1:32 == 0 then
                    t1 = 74
                end
                if limit_pt >s t1 then
                    limit_pt -= t1
                else
                    limit_pt = 0
                end
                a0 = smem32[dock_slotp + pstate.SurfaceSlot.x]
                a0 += 12
                mem64[stack + frame.dock_x0] = a0
                a0 = smem32[dock_slotp + pstate.SurfaceSlot.x]
                t1 = smem32[dock_slotp + pstate.SurfaceSlot.width]
                a0 += t1
                a0 -= 12
                mem64[stack + frame.dock_x1] = a0

                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                            addr @t1, pstate.comp
                            a1:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                            a2:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                            if a1:32 == a2:32 then
                                a1:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                a2 := a1
                                a2 &= proto.STATE_MINIMIZED
                                if a2 == 0 then
                                    a2 := a1
                                    a2 &= proto.STATE_MAXIMIZED
                                    if a2 ~= 0 then
                                        should_hide = 1
                                        break
                                    end
                                    a2 = smem32[r0 + pstate.SurfaceSlot.y]
                                    a3 = smem32[r0 + pstate.SurfaceSlot.height]
                                    a2 += a3
                                    if a2 >s limit_pt then
                                        a3 = smem32[r0 + pstate.SurfaceSlot.x]
                                        a4 = mem64[stack + frame.dock_x1]
                                        if a3 <s a4 then
                                            a4 = smem32[r0 + pstate.SurfaceSlot.width]
                                            a3 += a4
                                            a4 = mem64[stack + frame.dock_x0]
                                            if a3 >s a4 then
                                                should_hide = 1
                                                break
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        end
                    end
                    i += 1
                end

            .apply:
                if should_hide ~= 0 then
                    a3 := hidden_px
                else
                    a3 = 0
                end
                // Keep panel_visible = 1 while dock_slide_px < hidden_px (or showing)
                addr @t0, pstate.comp
                a2 = smem32[t0 + pstate.CompositorState.dock_slide_px]
                if a3 == 0 then
                    t1 = 1
                    mem32[dock_slotp + pstate.SurfaceSlot.panel_visible] = t1:32
                elseif a2 <s hidden_px then
                    t1 = 1
                    mem32[dock_slotp + pstate.SurfaceSlot.panel_visible] = t1:32
                end

                t1 = smem32[t0 + pstate.CompositorState.dock_slide_target]
                if a3 ~= t1 then
                    a0 = anim.PROP_DOCK_SLIDE
                    a1 = -1
                    movi @a4, anim.ANIM_DOCK_SLIDE_NS
                    invoke anim.start
                end
            .done:
            end
            ret
        end

    // drain_hardware_input() — drains DEV_OP_INPUT_READ batches, routes pointer/keyboard/hotkeys
    align 4
    // clamp_pointer_outputs(px: i32, py: i32) -> (ret0 = clamped_x, ret1 = clamped_y)
    // Fast-path for single-monitor (output_count <= 1); multi-monitor clamps to the union of active output rects.
    align 4
    clamp_pointer_outputs:
        do
            let px @ abi.s0, py @ abi.s1, best_x @ abi.s2, best_y @ abi.s3, best_d @ abi.s4, outp @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.output_count]
            if t1:32 <=u 1 then
                r0 = sext32(a0)
                r1 = sext32(a1)
                if r0 <s 0 then
                    r0 = 0
                end
                if r1 <s 0 then
                    r1 = 0
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                if t1 >u 0 then
                    t1 -= 1
                end
                if r0 >s t1 then
                    r0 := t1
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if t1 >u 0 then
                    t1 -= 1
                end
                if r1 >s t1 then
                    r1 := t1
                end
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                px = sext32(a0)
                py = sext32(a1)

                // Pass 1: if (px, py) already lies inside any enabled output rect, accept as-is
                addr @outp, pstate.comp
                a5:32 = mem32[outp + pstate.CompositorState.output_count]
                if a5 >u devt.DISP_MAX_OUTPUTS then
                    a5 = devt.DISP_MAX_OUTPUTS
                end
                outp += pstate.CompositorState.outputs
                a0 = 0
                while a0 <u a5 do
                    t0:32 = mem32[outp + pstate.OutputSlot.enabled]
                    if t0:32 ~= 0 then
                        a1 = smem32[outp + pstate.OutputSlot.origin_x_px]
                        a2:32 = mem32[outp + pstate.OutputSlot.width_px]
                        a3 = smem32[outp + pstate.OutputSlot.origin_y_px]
                        a4:32 = mem32[outp + pstate.OutputSlot.height_px]
                        if px >=s a1 then
                            t0 := a1
                            t0 += a2
                            if px <s t0 then
                                if py >=s a3 then
                                    t0 := a3
                                    t0 += a4
                                    if py <s t0 then
                                        r0 := px
                                        r1 := py
                                        goto .done
                                    end
                                end
                            end
                        end
                    end
                    outp += pstate.OutputSlot.SIZE
                    a0 += 1
                end

                // Pass 2: snap to nearest valid point across all enabled outputs (handles non-rectangular void space)
                best_x = 0
                best_y = 0
                movi @best_d, 0x7FFFFFFFFFFFFFFF
                addr @outp, pstate.comp
                outp += pstate.CompositorState.outputs
                a0 = 0
                while a0 <u a5 do
                    t0:32 = mem32[outp + pstate.OutputSlot.enabled]
                    if t0:32 ~= 0 then
                        a1 = smem32[outp + pstate.OutputSlot.origin_x_px]
                        a2:32 = mem32[outp + pstate.OutputSlot.width_px]
                        a3 = smem32[outp + pstate.OutputSlot.origin_y_px]
                        a4:32 = mem32[outp + pstate.OutputSlot.height_px]
                        if a2 >u 0 then
                            if a4 >u 0 then
                                // cx = clamp(px, ox, ox + w - 1)
                                t0 := px
                                if t0 <s a1 then
                                    t0 := a1
                                end
                                a1 += a2
                                a1 -= 1
                                if t0 >s a1 then
                                    t0 := a1
                                end

                                // cy = clamp(py, oy, oy + h - 1)
                                t1 := py
                                if t1 <s a3 then
                                    t1 := a3
                                end
                                a3 += a4
                                a3 -= 1
                                if t1 >s a3 then
                                    t1 := a3
                                end

                                // dist2 = (cx - px)^2 + (cy - py)^2
                                a1 := t0
                                a1 -= px
                                a1 *= a1
                                a2 := t1
                                a2 -= py
                                a2 *= a2
                                a1 += a2
                                if a1 <u best_d then
                                    best_d := a1
                                    best_x := t0
                                    best_y := t1
                                end
                            end
                        end
                    end
                    outp += pstate.OutputSlot.SIZE
                    a0 += 1
                end
                r0 := best_x
                r1 := best_y
            .done:
            end
            ret
        end

    // process_input_event(evp: *devt.InputEvent) — shared event pipeline for hardware HANDLE_INPUT and REMOTE_INJECT_INPUT
    align 4
    process_input_event:
        do
            let evp @ abi.s2, slotp @ abi.s3, hit_s @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end

            frame save abi.lr, abi.s2, abi.s3, abi.s4, abi.s5, locals(kev: u8[proto.KeyEvent.SIZE], pxx: u64, pxy: u64, lx: u64, ly: u64, hid: u64, mods: u64, kflg: u64, utf_s: u64, snap_m: u64), align 16
                evp := a0
                a0 = mem16[evp + devt.InputEvent.kind]
                    // Instant IRQ wake from DPMS blanking on any hardware key/pointer event
                    addr @t1, pstate.comp
                    t0:32 = mem32[t1 + pstate.CompositorState.dpms_blanked]
                    if t0:32 ~= 0 then
                        if a0 == devt.IN_KEY then
                            invoke lock.wake_from_dpms
                        elseif a0 == devt.IN_POINTER_MOVE then
                            invoke lock.wake_from_dpms
                        elseif a0 == devt.IN_POINTER_BTN then
                            invoke lock.wake_from_dpms
                        end
                        a0 = mem16[evp + devt.InputEvent.kind]
                        addr @t1, pstate.comp
                    end
                    // Track latest modifier mask from hardware
                    t0:32 = mem32[evp + devt.InputEvent.mods]
                    mem32[t1 + pstate.CompositorState.key_mods] = t0:32
                    sc_q:32 = mem32[t1 + pstate.CompositorState.scale_q16]

                    if a0 == devt.IN_OVERFLOW_RESET then
                        // Peek snapshot epoch then ack it cleanly
                        a0 = sc.SYS_DEV_CONTROL
                        movi @a1, pstate.HANDLE_INPUT
                        a2 = devt.DEV_OP_INPUT_SNAPSHOT
                        addr @a3, hw_ovf_buf
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, hw_ovf_buf
                            a4 = mem64[t0 + devt.InputOverflowSnapshot.epoch]
                            a0 = sc.SYS_DEV_CONTROL
                            movi @a1, pstate.HANDLE_INPUT
                            a2 = devt.DEV_OP_INPUT_SNAPSHOT
                            addr @a3, hw_ovf_buf
                            a5 = 0
                            invoke usys.u_syscall5
                            addr @t0, hw_ovf_buf
                            addr @t1, pstate.comp
                            a0:32 = mem32[t0 + devt.InputOverflowSnapshot.btn_mask]
                            mem32[t1 + pstate.CompositorState.btn_mask] = a0:32
                            a0:32 = mem32[t0 + devt.InputOverflowSnapshot.mods]
                            mem32[t1 + pstate.CompositorState.key_mods] = a0:32
                            a0 = 0
                            mem32[t1 + pstate.CompositorState.pending_dead_utf32] = a0:32
                            mem32[t1 + pstate.CompositorState.alttab_active] = a0:32
                            mem32[t1 + pstate.CompositorState.alttab_exiting] = a0:32
                            mem32[t1 + pstate.CompositorState.alttab_anim_q16] = a0:32
                            a0 = anim.PROP_ALTTAB
                            invoke anim.cancel_prop
                            invoke cancel_active_interactions
                        end

                    elseif a0 == devt.IN_POINTER_MOVE then
                        addr @t0, pstate.comp
                        a1 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        a2 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                        mem64[stack + frame.pxx] = a1
                        mem64[stack + frame.pxy] = a2

                        t1 = mem16[evp + devt.InputEvent.flags]
                        t1 &= devt.PTR_F_ABS
                        if t1 ~= 0 then
                            // Scale 0..32767 -> 0..desktop_w-1, 0..desktop_h-1 (identical to screen_w/h on single-monitor)
                            a0:32 = mem32[evp + devt.InputEvent.c]
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.output_count]
                            if t1:32 >u 1 then
                                t1:32 = mem32[t0 + pstate.CompositorState.desktop_w_px]
                            else
                                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                            end
                            if t1 >u 1 then
                                t1 -= 1
                            end
                            a0 *= t1
                            movi @t1, 16383
                            a0 += t1
                            movi @a1, 32767
                            invoke math.divide_unsigned_64
                            mem64[stack + frame.pxx] = r0

                            a0:32 = mem32[evp + devt.InputEvent.d]
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.output_count]
                            if t1:32 >u 1 then
                                t1:32 = mem32[t0 + pstate.CompositorState.desktop_h_px]
                            else
                                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                            end
                            if t1 >u 1 then
                                t1 -= 1
                            end
                            a0 *= t1
                            movi @t1, 16383
                            a0 += t1
                            movi @a1, 32767
                            invoke math.divide_unsigned_64
                            mem64[stack + frame.pxy] = r0
                        end

                        // Apply relative deltas (a = dx, b = dy)
                        a0 = smem32[evp + devt.InputEvent.a]
                        a1 = smem32[evp + devt.InputEvent.b]
                        t0 = mem64[stack + frame.pxx]
                        t0 += a0
                        t1 = mem64[stack + frame.pxy]
                        t1 += a1

                        // Clamp to active output(s) union (single-monitor fast-path when output_count <= 1)
                        a0 := t0
                        a1 := t1
                        invoke clamp_pointer_outputs
                        t0 := r0
                        t1 := r1
                        addr @a2, pstate.comp
                        a3:32 = mem32[a2 + pstate.CompositorState.hw_cursor_active]
                        if a3:32 ~= 0 then
                            mem32[a2 + pstate.CompositorState.pointer_px_x] = t0:32
                            mem32[a2 + pstate.CompositorState.pointer_px_y] = t1:32
                            mem64[stack + frame.pxx] = t0
                            mem64[stack + frame.pxy] = t1
                            a0 := t0
                            a1 := t1
                            a3:32 = mem32[a2 + pstate.CompositorState.dpms_blanked]
                            if a3:32 == 0 then
                                a2 = 1
                            else
                                a2 = 0
                            end
                            invoke pstate.hw_cursor_move
                            addr @a2, pstate.comp
                            t0 = mem64[stack + frame.pxx]
                            t1 = mem64[stack + frame.pxy]
                        else
                            a3 = smem32[a2 + pstate.CompositorState.pointer_px_x]
                            if t0 ~= a3 then
                                a3 = 1
                                mem32[a2 + pstate.CompositorState.cursor_dirty] = a3:32
                            else
                                a3 = smem32[a2 + pstate.CompositorState.pointer_px_y]
                                if t1 ~= a3 then
                                    a3 = 1
                                    mem32[a2 + pstate.CompositorState.cursor_dirty] = a3:32
                                end
                            end
                            mem32[a2 + pstate.CompositorState.pointer_px_x] = t0:32
                            mem32[a2 + pstate.CompositorState.pointer_px_y] = t1:32
                            mem64[stack + frame.pxx] = t0
                            mem64[stack + frame.pxy] = t1
                            a3 = 1
                            mem32[a2 + pstate.CompositorState.needs_compose] = a3:32
                        end

                        // Fail-closed LOCKED mode: route pointer move exclusively to lock screen
                        a3:32 = mem32[a2 + pstate.CompositorState.locked]
                        if a3:32 ~= 0 then
                            a0 = proto.POINTER_MOVE
                            a1 = mem64[stack + frame.pxx]
                            a2 = mem64[stack + frame.pxy]
                            a3 = 0
                            invoke lock.lock_handle_pointer
                            goto .next_ev
                        end

                        a3:32 = mem32[a2 + pstate.CompositorState.grab_mode]
                        if a3:32 ~= pstate.GRAB_NONE then
                            a0 := t0
                            a1 := t1
                            invoke handle_grab_motion
                        else
                            // Hot corner detection (TL|TR<<8|BL<<16|BR<<24; default BL=1 -> Multitasking View, 300ms cooldown)
                            a4:32 = mem32[a2 + pstate.CompositorState.hot_corners]
                            if a4:32 ~= 0 then
                                a0 = 4
                                a1 := sc_q
                                invoke math.scale_q16_min1
                                a5 := r0                    // DPI-scaled 4pt hot-corner hit box
                                addr @a2, pstate.comp
                                a4:32 = mem32[a2 + pstate.CompositorState.hot_corners]
                                t0 = mem64[stack + frame.pxx]
                                t1 = mem64[stack + frame.pxy]
                                a0 = 0                      // matched action (0 = none)
                                a1:32 = mem32[a2 + pstate.CompositorState.screen_w]
                                a3:32 = mem32[a2 + pstate.CompositorState.screen_h]
                                a1 -= a5
                                a3 -= a5
                                if t0 <=s a5 then
                                    if t1 <=s a5 then
                                        a0 := a4
                                        a0 &= 0xFF
                                    elseif t1 >=s a3 then
                                        a0 := a4
                                        a0 >>= 16
                                        a0 &= 0xFF
                                    end
                                elseif t0 >=s a1 then
                                    if t1 <=s a5 then
                                        a0 := a4
                                        a0 >>= 8
                                        a0 &= 0xFF
                                    elseif t1 >=s a3 then
                                        a0 := a4
                                        a0 >>= 24
                                        a0 &= 0xFF
                                    end
                                end
                                if a0 >=u 1 then
                                    if a0 <=u 4 then
                                        mem64[stack + frame.snap_m] = a0
                                        a1:32 = mem32[a2 + pstate.CompositorState.hot_corner_inside]
                                        if a1:32 == 0 then
                                            a1 = 1
                                            mem32[a2 + pstate.CompositorState.hot_corner_inside] = a1:32
                                            invoke usys.u_clock_monotonic
                                            addr @a2, pstate.comp
                                            a1 = mem64[a2 + pstate.CompositorState.hot_corner_last_ns]
                                            a3 := r0
                                            a3 -= a1
                                            movi @a4, HOT_CORNER_COOLDOWN_NS
                                            a5 = 0
                                            if a1 == 0 then
                                                a5 = 1
                                            elseif a3 >=u a4 then
                                                a5 = 1
                                            end
                                            if a5 ~= 0 then
                                                mem64[a2 + pstate.CompositorState.hot_corner_last_ns] = r0
                                                a0 = mem64[stack + frame.snap_m]
                                                if a0 == 1 then
                                                    addr @a0, str_hot_corner
                                                    invoke pstate.log_cstr
                                                    invoke toggle_overview
                                                elseif a0 == 2 then
                                                    t1:32 = mem32[a2 + pstate.CompositorState.has_shell]
                                                    if t1:32 ~= 0 then
                                                        movi @a0, pstate.HANDLE_SHELL
                                                        a1 = proto.SHELL_TOGGLE_LAUNCHER
                                                        a2 = 0
                                                        a3 = 0
                                                        invoke pstate.send_header
                                                    end
                                                elseif a0 == 3 then
                                                    a0 = smem32[a2 + pstate.CompositorState.focused_slot]
                                                    if a0 >=s 0 then
                                                        if a0 <s pstate.MAX_SURFACES then
                                                            hit_s := a0
                                                            invoke pstate.slot_ptr
                                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                            if t0:32 == proto.ROLE_WINDOW then
                                                                a0 := hit_s
                                                                a1 = proto.REQUEST_TOGGLE_MAX
                                                                invoke apply_window_state
                                                            end
                                                        end
                                                    end
                                                else
                                                    a0 = smem32[a2 + pstate.CompositorState.focused_slot]
                                                    if a0 >=s 0 then
                                                        if a0 <s pstate.MAX_SURFACES then
                                                            hit_s := a0
                                                            invoke pstate.slot_ptr
                                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                            if t0:32 == proto.ROLE_WINDOW then
                                                                a0 := hit_s
                                                                a1 = proto.REQUEST_MINIMIZE
                                                                invoke apply_window_state
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    else
                                        a1 = 0
                                        mem32[a2 + pstate.CompositorState.hot_corner_inside] = a1:32
                                    end
                                else
                                    a1 = 0
                                    mem32[a2 + pstate.CompositorState.hot_corner_inside] = a1:32
                                end
                            end

                            // Smooth DPI-scaled dock intellihide (bottom-edge reveal + overlap detection)
                            invoke update_dock_intellihide

                            addr @a2, pstate.comp
                            a3:32 = mem32[a2 + pstate.CompositorState.overview_active]
                            if a3:32 ~= 0 then
                                // Track overview thumbnail drag-to-workspace threshold OR hover changes
                                a0 = smem32[a2 + pstate.CompositorState.overview_drag_slot]
                                if a0 >=s 0 then
                                    a1:32 = mem32[a2 + pstate.CompositorState.overview_dragging]
                                    if a1:32 == 0 then
                                        a3 = mem64[stack + frame.pxx]
                                        t0 = smem32[a2 + pstate.CompositorState.overview_drag_start_x]
                                        a3 -= t0
                                        if a3 <s 0 then
                                            t0 = 0
                                            t0 -= a3
                                            a3 := t0
                                        end
                                        a4 = mem64[stack + frame.pxy]
                                        t0 = smem32[a2 + pstate.CompositorState.overview_drag_start_y]
                                        a4 -= t0
                                        if a4 <s 0 then
                                            t0 = 0
                                            t0 -= a4
                                            a4 := t0
                                        end
                                        if a3 >s 8 then
                                            t1 = 1
                                            mem32[a2 + pstate.CompositorState.overview_dragging] = t1:32
                                        elseif a4 >s 8 then
                                            t1 = 1
                                            mem32[a2 + pstate.CompositorState.overview_dragging] = t1:32
                                        end
                                    end
                                else
                                    hit_s = pstate.SLOT_NONE
                                    a0 = 0
                                    while a0 <u pstate.MAX_SURFACES do
                                        mem64[stack + frame.snap_m] = a0
                                        invoke pstate.slot_ptr
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                        if t1:32 >=u 2 then
                                            t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                            if t1:32 == 0 then
                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.overview_w]
                                                t1:32 = mem32[r0 + pstate.SurfaceSlot.overview_h]
                                                if t0 >u 0 then
                                                    if t1 >u 0 then
                                                        a1:32 = mem32[r0 + pstate.SurfaceSlot.overview_x]
                                                        a2:32 = mem32[r0 + pstate.SurfaceSlot.overview_y]
                                                        a3 = mem64[stack + frame.pxx]
                                                        a4 = mem64[stack + frame.pxy]
                                                        if a3 >=s a1 then
                                                            a1 += t0
                                                            if a3 <s a1 then
                                                                if a4 >=s a2 then
                                                                    a2 += t1
                                                                    if a4 <s a2 then
                                                                        hit_s = mem64[stack + frame.snap_m]
                                                                        break
                                                                    end
                                                                end
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                        a0 = mem64[stack + frame.snap_m]
                                        a0 += 1
                                    end
                                    addr @t0, pstate.comp
                                    a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                                    if a0 ~= hit_s then
                                        mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32
                                        if hit_s >=s 0 then
                                            a1 = smem32[t0 + pstate.CompositorState.overview_hover_slot]
                                            if a1 <s 0 then
                                                a1 = smem32[t0 + pstate.CompositorState.focused_slot]
                                            end
                                            mem32[t0 + pstate.CompositorState.overview_hover_slot] = hit_s:32
                                            if a1 ~= hit_s then
                                                a0 := a1
                                                invoke mark_overview_card_dirty
                                                a0 := hit_s
                                                invoke mark_overview_card_dirty
                                            end
                                        end
                                    end
                                end
                            else
                                // Implicit pointer capture: while a button is held on capture_slot (and no WM grab),
                                // route POINTER_MOVE directly to capture_slot using capture_slot's origin!
                                a0 = smem32[a2 + pstate.CompositorState.capture_slot]
                                if a0 >=s 0 then
                                    if a0 <s pstate.MAX_SURFACES then
                                        hit_s := a0
                                        invoke find_modal_dialog_for_slot
                                        if r0 <s 0 then
                                            a0 := hit_s
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                            t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                            if t0:32 >=u 2 then
                                                if t1:32 == 0 then
                                                    a0 := r0
                                                    a1 = proto.POINTER_MOVE
                                                    a2 = mem64[stack + frame.pxx]
                                                    a3 = mem64[stack + frame.pxy]
                                                    a4 = 0
                                                    a5 = 0
                                                    invoke send_pointer_event
                                                    goto .next_ev
                                                end
                                            end
                                        end
                                    end
                                    addr @a2, pstate.comp
                                    t1 = pstate.SLOT_NONE
                                    mem32[a2 + pstate.CompositorState.capture_slot] = t1:32
                                end

                                // Logical hit test & hover enter/move/leave delivery + invisible 8pt outer resize halo cursor
                                a0 = mem64[stack + frame.pxx]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.lx] = r0
                                a0 = mem64[stack + frame.pxy]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.ly] = r0

                                a0 = mem64[stack + frame.lx]
                                a1 = mem64[stack + frame.ly]
                                invoke hit_test_logical
                                hit_s := r0

                                // Modal isolation (Contract C6): suppress POINTER_ENTER / POINTER_MOVE on parent of active ROLE_DIALOG
                                if hit_s >=s 0 then
                                    a0 := hit_s
                                    invoke find_modal_dialog_for_slot
                                    if r0 >=s 0 then
                                        hit_s = pstate.SLOT_NONE
                                    end
                                end

                                if hit_s <s 0 then
                                    a0 = mem64[stack + frame.lx]
                                    a1 = mem64[stack + frame.ly]
                                    invoke hit_test_resize_halo
                                    if r0 >=s 0 then
                                        a0 := r1
                                        invoke edges_to_cursor
                                        addr @t0, pstate.comp
                                        mem32[t0 + pstate.CompositorState.halo_cursor] = r0:32
                                    else
                                        addr @t0, pstate.comp
                                        t1 = 0
                                        mem32[t0 + pstate.CompositorState.halo_cursor] = t1:32
                                    end
                                else
                                    addr @t0, pstate.comp
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.halo_cursor] = t1:32
                                    // Higher-Z resizable window halo beats a lower-Z ROLE_WINDOW behind it
                                    a0 := hit_s
                                    invoke pstate.slot_ptr
                                    slotp := r0
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                    if t0:32 == proto.ROLE_WINDOW then
                                        a0 = mem64[stack + frame.lx]
                                        a1 = mem64[stack + frame.ly]
                                        invoke hit_test_resize_halo
                                        if r0 >=s 0 then
                                            mem64[stack + frame.snap_m] = r1
                                            a0 := r0
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.z_order]
                                            t1:32 = mem32[slotp + pstate.SurfaceSlot.z_order]
                                            if t0:32 >u t1:32 then
                                                a0 = mem64[stack + frame.snap_m]
                                                invoke edges_to_cursor
                                                addr @t0, pstate.comp
                                                mem32[t0 + pstate.CompositorState.halo_cursor] = r0:32
                                                hit_s = pstate.SLOT_NONE
                                            end
                                        end
                                    end
                                end

                                addr @t0, pstate.comp
                                a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                                if a0 ~= hit_s then
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            invoke pstate.slot_ptr
                                            a0 := r0
                                            a1 = proto.POINTER_LEAVE
                                            a2 = mem64[stack + frame.pxx]
                                            a3 = mem64[stack + frame.pxy]
                                            a4 = 0
                                            a5 = 0
                                            invoke send_pointer_event
                                        end
                                    end
                                    addr @t0, pstate.comp
                                    mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32
                                    if hit_s >=s 0 then
                                        a0 := hit_s
                                        invoke pstate.slot_ptr
                                        a0 := r0
                                        a1 = proto.POINTER_ENTER
                                        a2 = mem64[stack + frame.pxx]
                                        a3 = mem64[stack + frame.pxy]
                                        a4 = 0
                                        a5 = 0
                                        invoke send_pointer_event
                                    end
                                elseif hit_s >=s 0 then
                                    a0 := hit_s
                                    invoke pstate.slot_ptr
                                    a0 := r0
                                    a1 = proto.POINTER_MOVE
                                    a2 = mem64[stack + frame.pxx]
                                    a3 = mem64[stack + frame.pxy]
                                    a4 = 0
                                    a5 = 0
                                    invoke send_pointer_event
                                end
                            end
                        end

                    elseif a0 == devt.IN_POINTER_BTN then
                        // Update authoritative button mask from ev.c
                        addr @t0, pstate.comp
                        a1:32 = mem32[evp + devt.InputEvent.c]
                        mem32[t0 + pstate.CompositorState.btn_mask] = a1:32
                        a2:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                        a3:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                        mem64[stack + frame.pxx] = a2
                        mem64[stack + frame.pxy] = a3

                        // Fail-closed LOCKED mode: route pointer buttons exclusively to lock screen
                        a1:32 = mem32[t0 + pstate.CompositorState.locked]
                        if a1:32 ~= 0 then
                            a1 = mem16[evp + devt.InputEvent.flags]
                            a1 &= devt.KEY_DOWN
                            if a1 ~= 0 then
                                a0 = proto.POINTER_DOWN
                            else
                                a0 = proto.POINTER_UP
                            end
                            a1 = mem64[stack + frame.pxx]
                            a2 = mem64[stack + frame.pxy]
                            a3:32 = mem32[evp + devt.InputEvent.code]
                            invoke lock.lock_handle_pointer
                            goto .next_ev
                        end

                        a1 = mem16[evp + devt.InputEvent.flags]
                        a1 &= devt.KEY_DOWN
                        if a1 ~= 0 then
                            // Button PRESS — any mouse button cancels bare Super tap
                            a2 = 0
                            mem32[t0 + pstate.CompositorState.super_solo] = a2:32

                            // Ignore secondary button presses during an active WM move/resize/drag grab!
                            a2:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                            if a2:32 ~= pstate.GRAB_NONE then
                                goto .next_ev
                            end

                            a2:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                            if a2:32 ~= 0 then
                                a2:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
                                if a2:32 == 0 then
                                    a2 = 1
                                    mem32[t0 + pstate.CompositorState.alttab_exiting] = a2:32
                                    a2:32 = mem32[t0 + pstate.CompositorState.alttab_anim_q16]
                                    a0 = anim.PROP_ALTTAB
                                    a1 = pstate.SLOT_NONE
                                    a3 = 0
                                    movi @a4, anim.ANIM_ALTTAB_NS
                                    invoke anim.start
                                    addr @t0, pstate.comp
                                end
                            end
                            a2:32 = mem32[t0 + pstate.CompositorState.overview_active]
                            if a2:32 ~= 0 then
                                // Restrict Overview clicks/drags to left mouse button (code == 1)
                                a0:32 = mem32[evp + devt.InputEvent.code]
                                if a0:32 == 1 then
                                    a0 = mem64[stack + frame.pxx]
                                    a1 = mem64[stack + frame.pxy]
                                    invoke handle_overview_click
                                end
                            else
                                // Multi-button implicit pointer capture: if already holding a button on capture_slot,
                                // route additional button presses consistently to capture_slot without stealing hover/focus!
                                a0 = smem32[t0 + pstate.CompositorState.capture_slot]
                                if a0 >=s 0 then
                                    if a0 <s pstate.MAX_SURFACES then
                                        hit_s := a0
                                        invoke find_modal_dialog_for_slot
                                        if r0 >=s 0 then
                                            addr @t0, pstate.comp
                                            t1 = pstate.SLOT_NONE
                                            mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                                            a0 := r0
                                            invoke set_focus
                                            goto .next_ev
                                        end
                                        a0 := hit_s
                                        invoke pstate.slot_ptr
                                        slotp := r0
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                        t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                        if t0:32 >=u 2 then
                                            if t1:32 == 0 then
                                                a4:32 = mem32[evp + devt.InputEvent.code]
                                                if a4:32 == 1 then
                                                    addr @t0, pstate.comp
                                                    t1:32 = mem32[t0 + pstate.CompositorState.next_press_serial]
                                                    t1 += 1
                                                    if t1 == 0 then
                                                        t1 = 1
                                                    end
                                                    mem32[t0 + pstate.CompositorState.next_press_serial] = t1:32
                                                    mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32
                                                    a5 := t1
                                                else
                                                    a5 = 0
                                                end
                                                a0 := slotp
                                                a1 = proto.POINTER_DOWN
                                                a2 = mem64[stack + frame.pxx]
                                                a3 = mem64[stack + frame.pxy]
                                                invoke send_pointer_event
                                                goto .next_ev
                                            end
                                        end
                                    end
                                    addr @t0, pstate.comp
                                    t1 = pstate.SLOT_NONE
                                    mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                                end

                                a0 = mem64[stack + frame.pxx]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.lx] = r0
                                a0 = mem64[stack + frame.pxy]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.ly] = r0

                                a0 = mem64[stack + frame.lx]
                                a1 = mem64[stack + frame.ly]
                                invoke hit_test_logical
                                hit_s := r0

                                // Dismiss open popovers if click landed outside them
                                a0 := hit_s
                                invoke dismiss_popovers

                                addr @t0, pstate.comp
                                mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32

                                // Check invisible outer CSD resize halo on left button press
                                // (empty desktop OR higher-Z window halo stacked over another ROLE_WINDOW)
                                a0:32 = mem32[evp + devt.InputEvent.code]
                                if a0:32 == 1 then
                                    a1 = 0
                                    if hit_s <s 0 then
                                        a1 = 1
                                    else
                                        a0 := hit_s
                                        invoke pstate.slot_ptr
                                        slotp := r0
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                        if t0:32 == proto.ROLE_WINDOW then
                                            a1 = 1
                                        end
                                    end
                                    if a1 ~= 0 then
                                        a0 = mem64[stack + frame.lx]
                                        a1 = mem64[stack + frame.ly]
                                        invoke hit_test_resize_halo
                                        if r0 >=s 0 then
                                            mem64[stack + frame.utf_s] = r0
                                            mem64[stack + frame.snap_m] = r1
                                            a1 = 1
                                            if hit_s >=s 0 then
                                                a0 := r0
                                                invoke pstate.slot_ptr
                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.z_order]
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.z_order]
                                                a1 = 0
                                                if t0:32 >u t1:32 then
                                                    a1 = 1
                                                end
                                            end
                                            if a1 ~= 0 then
                                                hit_s = mem64[stack + frame.utf_s]
                                                addr @t0, pstate.comp
                                                t1 = pstate.SLOT_NONE
                                                mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
                                                a0 := hit_s
                                                invoke set_focus
                                                a0 := hit_s
                                                a1 = anim.PROP_WIN_GEOM
                                                invoke anim.cancel_slot_prop
                                                a0 := hit_s
                                                invoke pstate.slot_ptr
                                                slotp := r0
                                                movi @t1, math.SCALE_ONE
                                                mem32[slotp + pstate.SurfaceSlot.geom_anim_q16] = t1:32
                                                t1 = 0
                                                mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                                                mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                                                mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                                                addr @t0, pstate.comp
                                                t1 = pstate.SLOT_NONE
                                                mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                                                t1 = pstate.GRAB_RESIZE
                                                mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                                                mem32[t0 + pstate.CompositorState.grab_slot] = hit_s:32
                                                t1 = mem64[stack + frame.snap_m]
                                                mem32[t0 + pstate.CompositorState.grab_edges] = t1:32
                                                t1 = mem64[stack + frame.pxx]
                                                mem32[t0 + pstate.CompositorState.grab_start_px_x] = t1:32
                                                t1 = mem64[stack + frame.pxy]
                                                mem32[t0 + pstate.CompositorState.grab_start_px_y] = t1:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                                                mem32[t0 + pstate.CompositorState.grab_orig_x] = t1:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                                                mem32[t0 + pstate.CompositorState.grab_orig_y] = t1:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                                mem32[t0 + pstate.CompositorState.grab_orig_w] = t1:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                                mem32[t0 + pstate.CompositorState.grab_orig_h] = t1:32
                                                t1 = 0
                                                mem32[t0 + pstate.CompositorState.halo_cursor] = t1:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                                t1 |= proto.STATE_RESIZING
                                                mem32[slotp + pstate.SurfaceSlot.states] = t1:32
                                                a0 := slotp
                                                invoke pstate.send_configure
                                                goto .next_ev
                                            end
                                        end
                                    end
                                end

                                if hit_s <s 0 then

                                    // Dismiss any focused FLAG_KEY_GRAB panel (Wingull popover / Pelipper context menu) on desktop click
                                    a0 = pstate.SLOT_NONE
                                    invoke dismiss_key_grab_panel
                                    addr @t0, pstate.comp
                                    // Right-click empty desktop wallpaper -> SHELL_DESKTOP_MENU(aux = (x_pt << 16) | y_pt)
                                    a0:32 = mem32[evp + devt.InputEvent.code]
                                    if a0:32 == 2 then
                                        t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                        if t1:32 ~= 0 then
                                            a3 = mem64[stack + frame.lx]
                                            a3 &= 0xFFFF
                                            a3 <<= 16
                                            a2 = mem64[stack + frame.ly]
                                            a2 &= 0xFFFF
                                            a3 |= a2
                                            movi @a0, pstate.HANDLE_SHELL
                                            a1 = proto.SHELL_DESKTOP_MENU
                                            a2 = 0
                                            invoke pstate.send_header
                                        end
                                    end
                                else
                                    // Modal ROLE_DIALOG focus guard: clicking a parent with an open dialog focuses the dialog
                                    a0 := hit_s
                                    invoke find_modal_dialog_for_slot
                                    if r0 >=s 0 then
                                        a0 := r0
                                        invoke set_focus
                                        goto .next_ev
                                    end

                                    a0 := hit_s
                                    invoke pstate.slot_ptr
                                    slotp := r0

                                    // Focus window/dialog/key-grab surface on click (or dismiss another key-grab panel)
                                    // BEFORE setting capture_slot so dismiss_key_grab_panel never clobbers the new capture!
                                    // Contract C1: tag POINTER_DOWN with POINTER_FLAG_ACTIVATING when activating an unfocused window/dialog.
                                    a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                    a1 = 0
                                    a2 = 0
                                    if a0:32 == proto.ROLE_WINDOW then
                                        a1 = 1
                                        a2 = 1
                                    elseif a0:32 == proto.ROLE_DIALOG then
                                        a1 = 1
                                        a2 = 1
                                    else
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                                        a0 &= proto.FLAG_KEY_GRAB
                                        if a0 ~= 0 then
                                            a1 = 1
                                        end
                                    end
                                    t1 = 0
                                    if a2 ~= 0 then
                                        addr @t0, pstate.comp
                                        a3 = smem32[t0 + pstate.CompositorState.focused_slot]
                                        if a3 ~= hit_s then
                                            t1 = proto.POINTER_FLAG_ACTIVATING
                                        end
                                    end
                                    mem64[stack + frame.snap_m] = t1
                                    if a1 ~= 0 then
                                        a0 := hit_s
                                        invoke set_focus
                                    else
                                        // Clicking a non-key-grab panel (e.g. Pelipper) still dismisses another focused FLAG_KEY_GRAB panel!
                                        a0 := hit_s
                                        invoke dismiss_key_grab_panel
                                    end

                                    // Establish implicit pointer capture on hit_s
                                    addr @t0, pstate.comp
                                    mem32[t0 + pstate.CompositorState.capture_slot] = hit_s:32

                                    // Mint authoritative press_serial ONLY on left button (code == 1)
                                    a4:32 = mem32[evp + devt.InputEvent.code]
                                    if a4:32 == 1 then
                                        t1:32 = mem32[t0 + pstate.CompositorState.next_press_serial]
                                        t1 += 1
                                        if t1 == 0 then
                                            t1 = 1
                                        end
                                        mem32[t0 + pstate.CompositorState.next_press_serial] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32
                                    end

                                    t1 = mem64[stack + frame.snap_m]
                                    addr @t0, pstate.pending_ptr_flags
                                    mem32[t0] = t1:32

                                    a0 := slotp
                                    a1 = proto.POINTER_DOWN
                                    a2 = mem64[stack + frame.pxx]
                                    a3 = mem64[stack + frame.pxy]
                                    a4:32 = mem32[evp + devt.InputEvent.code]
                                    if a4:32 == 1 then
                                        a5:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                                    else
                                        a5 = 0
                                    end
                                    invoke send_pointer_event
                                end
                            end
                        else
                            // Button RELEASE
                            addr @t0, pstate.comp
                            a2:32 = mem32[t0 + pstate.CompositorState.overview_active]
                            if a2:32 ~= 0 then
                                // Restrict Overview click/drag release to left mouse button (code == 1)
                                a4:32 = mem32[evp + devt.InputEvent.code]
                                if a4:32 ~= 1 then
                                    goto .next_ev
                                end
                                a3 = smem32[t0 + pstate.CompositorState.overview_drag_slot]
                                if a3 >=s 0 then
                                    a4:32 = mem32[t0 + pstate.CompositorState.overview_dragging]
                                    mem64[stack + frame.snap_m] = a4
                                    t1 = pstate.SLOT_NONE
                                    mem32[t0 + pstate.CompositorState.overview_drag_slot] = t1:32
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.overview_dragging] = t1:32
                                    hit_s := a3
                                    if a4:32 ~= 0 then
                                        // Dragged thumbnail onto workspace card or `+` card -> move window & child ROLE_DIALOGs to target workspace!
                                        a0 = mem64[stack + frame.pxx]
                                        a1 = mem64[stack + frame.pxy]
                                        invoke hit_test_overview_ws
                                        if r0 >=s 0 then
                                            a2 := r0
                                            if a2 == 4 then
                                                addr @t0, pstate.comp
                                                a2:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                                                if a2 <u 4 then
                                                    a1 := a2
                                                    a1 += 1
                                                    mem32[t0 + pstate.CompositorState.workspace_count] = a1:32
                                                else
                                                    a2 = 3
                                                end
                                            end
                                            if hit_s <s pstate.MAX_SURFACES then
                                                mem64[stack + frame.snap_m] = a2
                                                a0 := hit_s
                                                invoke pstate.slot_ptr
                                                a2 = mem64[stack + frame.snap_m]
                                                mem32[r0 + pstate.SurfaceSlot.workspace] = a2:32
                                                // Also move any child ROLE_DIALOGs owned by this window
                                                a3:32 = mem32[r0 + pstate.SurfaceSlot.surface_id]
                                                if a3:32 ~= 0 then
                                                    mem64[stack + frame.lx] = a3
                                                    a0 = 0
                                                    mem64[stack + frame.ly] = a0
                                                    while a0 <u pstate.MAX_SURFACES do
                                                        invoke pstate.slot_ptr
                                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                                        if t0:32 >=u 2 then
                                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                                            if t0:32 == 0 then
                                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                                if t0:32 == proto.ROLE_DIALOG then
                                                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.parent_id]
                                                                    t1 = mem64[stack + frame.lx]
                                                                    if t0:32 == t1:32 then
                                                                        a2 = mem64[stack + frame.snap_m]
                                                                        mem32[r0 + pstate.SurfaceSlot.workspace] = a2:32
                                                                    end
                                                                end
                                                            end
                                                        end
                                                        a0 = mem64[stack + frame.ly]
                                                        a0 += 1
                                                        mem64[stack + frame.ly] = a0
                                                    end
                                                end
                                                // If focused_slot is now on a different workspace than active_workspace, re-focus topmost on active_workspace
                                                addr @t0, pstate.comp
                                                a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                                if a0 >=s 0 then
                                                    if a0 <s pstate.MAX_SURFACES then
                                                        invoke pstate.slot_ptr
                                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                                        addr @t0, pstate.comp
                                                        a1:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                                        if t1:32 ~= a1:32 then
                                                            a0 := a1
                                                            invoke pstate.find_topmost_window
                                                            a0 := r0
                                                            invoke set_focus
                                                        end
                                                    end
                                                end
                                                invoke pstate.broadcast_window_list
                                                invoke pstate.mark_full_repaint
                                            end
                                        else
                                            invoke pstate.mark_full_repaint
                                        end
                                    else
                                        // Plain click on thumbnail -> restore if minimized, focus it (or its modal dialog), and smoothly exit overview!
                                        if hit_s <s pstate.MAX_SURFACES then
                                            a0 := hit_s
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                            t0 &= proto.STATE_MINIMIZED
                                            if t0 ~= 0 then
                                                a0 := hit_s
                                                a1 = proto.REQUEST_RESTORE
                                                invoke apply_window_state
                                            end
                                            a0 := hit_s
                                            invoke find_modal_dialog_for_slot
                                            if r0 >=s 0 then
                                                hit_s := r0
                                            end
                                            a0 := hit_s
                                            invoke set_focus
                                            addr @t0, pstate.comp
                                            t1:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                                            if t1:32 == 0 then
                                                invoke toggle_overview
                                            end
                                        end
                                    end
                                    goto .next_ev
                                end
                            end

                            addr @t0, pstate.comp
                            a2:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                            if a2:32 ~= pstate.GRAB_NONE then
                                // ONLY terminate an active WM grab when the left button is released!
                                a4:32 = mem32[evp + devt.InputEvent.code]
                                if a4:32 ~= 1 then
                                    a4:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                                    a4 &= 1
                                    if a4 ~= 0 then
                                        goto .next_ev
                                    end
                                end
                                a3:32 = mem32[t0 + pstate.CompositorState.grab_slot]
                                t1 = pstate.GRAB_NONE
                                mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                                t1 = pstate.SLOT_NONE
                                mem32[t0 + pstate.CompositorState.grab_slot] = t1:32
                                mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                                t1 = 1
                                mem32[t0 + pstate.CompositorState.needs_compose] = t1:32

                                if a2:32 == pstate.GRAB_DRAG then
                                    if a3 <u pstate.MAX_SURFACES then
                                        a0 := a3
                                        invoke pstate.slot_ptr
                                        t1 = 0
                                        mem32[r0 + pstate.SurfaceSlot.press_serial] = t1:32
                                    end
                                    a0 = mem64[stack + frame.pxx]
                                    a1 = mem64[stack + frame.pxy]
                                    invoke deliver_drag_drop
                                    addr @t0, pstate.comp
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.drag_count] = t1:32
                                    t1 = pstate.SLOT_NONE
                                    mem32[t0 + pstate.CompositorState.drag_hover_slot] = t1:32
                                    a0 = mem64[stack + frame.pxx]
                                    a1 = mem64[stack + frame.pxy]
                                    invoke reconcile_hover
                                    addr @t0, pstate.comp
                                    t1 = 1
                                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                                    invoke pstate.mark_full_repaint
                                elseif a3 <u pstate.MAX_SURFACES then
                                    hit_s := a3
                                    a0 := a3
                                    invoke pstate.slot_ptr
                                    slotp := r0
                                    t1 = 0
                                    mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32
                                    if a2:32 == pstate.GRAB_MOVE then
                                        // Commit edge-snap tile/maximize if pointer released in snap zone!
                                        addr @t0, pstate.comp
                                        a4:32 = mem32[t0 + pstate.CompositorState.snap_preview_mode]
                                        mem64[stack + frame.snap_m] = a4
                                        t1 = pstate.SNAP_NONE
                                        mem32[t0 + pstate.CompositorState.snap_preview_mode] = t1:32
                                        mem32[t0 + pstate.CompositorState.snap_last_zone] = t1:32
                                        t1 = 0
                                        mem32[t0 + pstate.CompositorState.snap_anim_q16] = t1:32
                                        a0 = anim.PROP_SNAP_PREVIEW
                                        invoke anim.cancel_prop
                                        addr @t0, pstate.comp
                                        a4 = mem64[stack + frame.snap_m]
                                        if a4 ~= pstate.SNAP_NONE then
                                            // Snapshot current dragged rect (mid-morph safe) for 145 ms PROP_WIN_GEOM into snap target
                                            t1 = 0
                                            mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                                            mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                                            mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                                            a0 := slotp
                                            invoke snapshot_geom_start
                                            addr @t0, pstate.comp
                                            a4 = mem64[stack + frame.snap_m]

                                            // Save pre-snap geometry for clean restore
                                            a0:32 = mem32[t0 + pstate.CompositorState.grab_orig_x]
                                            mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                                            a0:32 = mem32[t0 + pstate.CompositorState.grab_orig_y]
                                            mem32[slotp + pstate.SurfaceSlot.saved_y] = a0:32
                                            a0:32 = mem32[t0 + pstate.CompositorState.grab_orig_w]
                                            mem32[slotp + pstate.SurfaceSlot.saved_width] = a0:32
                                            a0:32 = mem32[t0 + pstate.CompositorState.grab_orig_h]
                                            mem32[slotp + pstate.SurfaceSlot.saved_height] = a0:32

                                            a0:32 = mem32[t0 + pstate.CompositorState.work_x]
                                            a1:32 = mem32[t0 + pstate.CompositorState.work_y]
                                            a2:32 = mem32[t0 + pstate.CompositorState.work_w]
                                            a3:32 = mem32[t0 + pstate.CompositorState.work_h]
                                            if a4 == pstate.SNAP_LEFT then
                                                a2 >>= 1
                                                mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                                mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                                                mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                                                mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                                a0 = proto.STATE_MAXIMIZED | proto.STATE_TILED_RIGHT
                                                a0 = ~a0
                                                t1 &= a0
                                                t1 |= proto.STATE_TILED_LEFT
                                                mem32[slotp + pstate.SurfaceSlot.states] = t1:32
                                            elseif a4 == pstate.SNAP_RIGHT then
                                                t1 := a2
                                                t1 >>= 1
                                                a0 += t1
                                                a2 -= t1
                                                mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                                mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                                                mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                                                mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                                a0 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT
                                                a0 = ~a0
                                                t1 &= a0
                                                t1 |= proto.STATE_TILED_RIGHT
                                                mem32[slotp + pstate.SurfaceSlot.states] = t1:32
                                            else
                                                mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                                mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                                                mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                                                mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                                a0 = proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                                                a0 = ~a0
                                                t1 &= a0
                                                t1 |= proto.STATE_MAXIMIZED
                                                mem32[slotp + pstate.SurfaceSlot.states] = t1:32
                                            end

                                            a0 = anim.PROP_WIN_GEOM
                                            a1 := hit_s
                                            a2 = 0
                                            movi @a3, math.SCALE_ONE
                                            movi @a4, anim.ANIM_WIN_GEOM_NS
                                            invoke anim.start

                                            a0 := slotp
                                            invoke pstate.send_configure
                                            invoke pstate.mark_full_repaint
                                            invoke pstate.broadcast_window_list

                                            addr @a0, str_snapped_pfx
                                            invoke pstate.log_cstr
                                            a0 := slotp
                                            a0 += pstate.SurfaceSlot.title
                                            a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                            invoke pstate.log_bytes
                                            addr @a0, str_mode_eq
                                            invoke pstate.log_cstr
                                            a0 = mem64[stack + frame.snap_m]
                                            invoke pstate.log_u64_dec
                                            addr @a0, str_nl
                                            invoke pstate.log_cstr
                                        end

                                        // Save updated floating geometry into Spatial Memory
                                        a0 := slotp
                                        invoke pstate.spatial_record_save

                                        // Log `[porygon] moved <title> to X,Y\n`
                                        addr @a0, str_moved_pfx
                                        invoke pstate.log_cstr
                                        a0 := slotp
                                        a0 += pstate.SurfaceSlot.title
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                        invoke pstate.log_bytes
                                        addr @a0, str_moved_to
                                        invoke pstate.log_cstr
                                        a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                        invoke pstate.log_i64_dec
                                        addr @a0, str_comma
                                        invoke pstate.log_cstr
                                        a0 = smem32[slotp + pstate.SurfaceSlot.y]
                                        invoke pstate.log_i64_dec
                                        addr @a0, str_nl
                                        invoke pstate.log_cstr
                                    else
                                        // Clear STATE_RESIZING, enter resize_settle (keeps old buffer unstretched & pinned until MSG_PRESENT) & send final EVENT_CONFIGURED
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                        t1 = proto.STATE_RESIZING
                                        t1 = ~t1
                                        t0 &= t1
                                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                                        t1 = 1
                                        mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                                        addr @t0, pstate.comp
                                        t1:32 = mem32[t0 + pstate.CompositorState.grab_edges]
                                        mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                                        a0 := slotp
                                        invoke pstate.send_configure
                                        a0 := slotp
                                        invoke pstate.spatial_record_save

                                        // Log `[porygon] resized <title> to WxH\n`
                                        addr @a0, str_resized_pfx
                                        invoke pstate.log_cstr
                                        a0 := slotp
                                        a0 += pstate.SurfaceSlot.title
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                        invoke pstate.log_bytes
                                        addr @a0, str_moved_to
                                        invoke pstate.log_cstr
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                        invoke pstate.log_u64_dec
                                        addr @a0, str_x
                                        invoke pstate.log_cstr
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                        invoke pstate.log_u64_dec
                                        addr @a0, str_nl
                                        invoke pstate.log_cstr
                                    end
                                    invoke update_dock_intellihide
                                end
                            else
                                a0 = smem32[t0 + pstate.CompositorState.capture_slot]
                                if a0 <s 0 then
                                    a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                                end
                                if a0 >=s 0 then
                                    if a0 <s pstate.MAX_SURFACES then
                                        hit_s := a0
                                        invoke pstate.slot_ptr
                                        slotp := r0
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                        t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                        if t0:32 >=u 2 then
                                            if t1:32 == 0 then
                                                a4:32 = mem32[evp + devt.InputEvent.code]
                                                if a4:32 == 1 then
                                                    t1 = 0
                                                    mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32
                                                end
                                                // Modal isolation (Contract C6): never leak POINTER_UP into parent of active ROLE_DIALOG
                                                a0 := hit_s
                                                invoke find_modal_dialog_for_slot
                                                if r0 <s 0 then
                                                    a0 := slotp
                                                    a1 = proto.POINTER_UP
                                                    a2 = mem64[stack + frame.pxx]
                                                    a3 = mem64[stack + frame.pxy]
                                                    a4:32 = mem32[evp + devt.InputEvent.code]
                                                    a5 = 0
                                                    invoke send_pointer_event
                                                end
                                            end
                                        end
                                    end
                                end
                                addr @t0, pstate.comp
                                a0:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                                if a0:32 == 0 then
                                    t1 = pstate.SLOT_NONE
                                    mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                                    a0:32 = mem32[t0 + pstate.CompositorState.overview_active]
                                    if a0:32 == 0 then
                                        a0 = mem64[stack + frame.pxx]
                                        a1 := sc_q
                                        invoke math.px_to_pt
                                        mem64[stack + frame.lx] = r0
                                        a0 = mem64[stack + frame.pxy]
                                        a1 := sc_q
                                        invoke math.px_to_pt
                                        mem64[stack + frame.ly] = r0
                                        a0 = mem64[stack + frame.lx]
                                        a1 = mem64[stack + frame.ly]
                                        invoke hit_test_logical
                                        hit_s := r0
                                        if hit_s >=s 0 then
                                            a0 := hit_s
                                            invoke find_modal_dialog_for_slot
                                            if r0 >=s 0 then
                                                hit_s = pstate.SLOT_NONE
                                            end
                                        end
                                        addr @t0, pstate.comp
                                        a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                                        if a0 ~= hit_s then
                                            if a0 >=s 0 then
                                                if a0 <s pstate.MAX_SURFACES then
                                                    invoke pstate.slot_ptr
                                                    a0 := r0
                                                    a1 = proto.POINTER_LEAVE
                                                    a2 = mem64[stack + frame.pxx]
                                                    a3 = mem64[stack + frame.pxy]
                                                    a4 = 0
                                                    a5 = 0
                                                    invoke send_pointer_event
                                                end
                                            end
                                            addr @t0, pstate.comp
                                            mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32
                                            if hit_s >=s 0 then
                                                a0 := hit_s
                                                invoke pstate.slot_ptr
                                                a0 := r0
                                                a1 = proto.POINTER_ENTER
                                                a2 = mem64[stack + frame.pxx]
                                                a3 = mem64[stack + frame.pxy]
                                                a4 = 0
                                                a5 = 0
                                                invoke send_pointer_event
                                            end
                                        end
                                    end
                                end
                            end
                        end

                    elseif a0 == devt.IN_POINTER_WHEEL then
                        addr @t0, pstate.comp
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.locked]
                        if t1:32 ~= 0 then
                            goto .next_ev
                        end
                        t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                        if t1:32 ~= 0 then
                            goto .next_ev
                        end
                        t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                        if t1:32 ~= 0 then
                            goto .next_ev
                        end
                        t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                        if t1:32 ~= pstate.GRAB_NONE then
                            goto .next_ev
                        end
                        a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                // Modal isolation (Contract C6): absorb wheel events over parent of active ROLE_DIALOG
                                hit_s := a0
                                invoke find_modal_dialog_for_slot
                                if r0 >=s 0 then
                                    goto .next_ev
                                end
                                a0 := hit_s
                                invoke pstate.slot_ptr
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                if t0:32 >=u 2 then
                                    if t1:32 == 0 then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                        t1 &= proto.STATE_MINIMIZED
                                        if t1 == 0 then
                                            a4 = 1
                                            t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                            if t1:32 == proto.ROLE_WINDOW then
                                                addr @t0, pstate.comp
                                                a1:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                                t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                                if t1:32 ~= a1:32 then
                                                    a4 = 0
                                                end
                                            elseif t1:32 == proto.ROLE_DIALOG then
                                                addr @t0, pstate.comp
                                                a1:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                                t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                                if t1:32 ~= a1:32 then
                                                    a4 = 0
                                                end
                                            end
                                            if a4 ~= 0 then
                                                a0 := r0
                                                addr @t0, pstate.comp
                                                a1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                                                a2:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                                                a3:32 = mem32[evp + devt.InputEvent.b]
                                                // Default natural scroll (reversed wheel) unless Ctrl is held for zoom
                                                t1:32 = mem32[t0 + pstate.CompositorState.natural_scroll]
                                                if t1:32 ~= 0 then
                                                    t1:32 = mem32[t0 + pstate.CompositorState.key_mods]
                                                    t1 &= devt.MOD_CTRL
                                                    if t1 == 0 then
                                                        t1 = 0
                                                        t1 -= a3
                                                        a3:32 := t1:32
                                                    end
                                                end
                                                invoke send_scroll_event
                                            end
                                        end
                                    end
                                end
                            end
                        end

                    elseif a0 == devt.IN_KEY then
                        a1:32 = mem32[evp + devt.InputEvent.code]
                        a1 &= 0xFFFF
                        mem64[stack + frame.hid] = a1
                        a2:32 = mem32[evp + devt.InputEvent.mods]
                        mem64[stack + frame.mods] = a2
                        a3 = mem16[evp + devt.InputEvent.flags]
                        mem64[stack + frame.kflg] = a3

                        // Fail-closed LOCKED mode: block ALL global hotkeys & desktop delivery; route exclusively to lock screen
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.locked]
                        if t1:32 ~= 0 then
                            a0:32 = mem32[t0 + pstate.CompositorState.active_keymap]
                            a3 = mem64[stack + frame.kflg]
                            movi @t1, devt.KEY_DOWN | devt.KEY_REPEAT
                            a3 &= t1
                            if a3 ~= 0 then
                                a3 := t0
                                a3 += pstate.CompositorState.pending_dead_utf32
                            else
                                a3 = 0
                            end
                            invoke keymap.keymap_translate
                            a1 := r0
                            a0 = mem64[stack + frame.hid]
                            a2 = mem64[stack + frame.mods]
                            a3 = mem64[stack + frame.kflg]
                            invoke lock.lock_handle_key
                            goto .next_ev
                        end

                        // Track bare Super tap: set on LMETA/RMETA press with no other modifiers,
                        // clear on any other key press.
                        t0 := a3
                        t0 &= devt.KEY_DOWN
                        if t0 ~= 0 then
                            if a1 == HID_KEY_LMETA then
                                movi @t0, devt.MOD_SHIFT | devt.MOD_CTRL | devt.MOD_ALT
                                t1 := a2
                                t1 &= t0
                                addr @t0, pstate.comp
                                if t1 == 0 then
                                    t1 = 1
                                else
                                    t1 = 0
                                end
                                mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                            elseif a1 == HID_KEY_RMETA then
                                movi @t0, devt.MOD_SHIFT | devt.MOD_CTRL | devt.MOD_ALT
                                t1 := a2
                                t1 &= t0
                                addr @t0, pstate.comp
                                if t1 == 0 then
                                    t1 = 1
                                else
                                    t1 = 0
                                end
                                mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                            else
                                addr @t0, pstate.comp
                                t1 = 0
                                mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                            end
                        end

                        // Commit Alt+Tab / Super+Tab selection when Alt or Super is released
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
                            if t1:32 == 0 then
                                t0 := a3
                                t0 &= devt.KEY_UP
                                if t0 ~= 0 then
                                    movi @t0, devt.MOD_ALT | devt.MOD_SUPER
                                    t1 := a2
                                    t1 &= t0
                                    if t1 == 0 then
                                        invoke alttab_commit
                                        goto .next_ev
                                    elseif a1 == HID_KEY_LALT then
                                        invoke alttab_commit
                                        goto .next_ev
                                    elseif a1 == HID_KEY_RALT then
                                        invoke alttab_commit
                                        goto .next_ev
                                    elseif a1 == HID_KEY_LMETA then
                                        invoke alttab_commit
                                        goto .next_ev
                                    elseif a1 == HID_KEY_RMETA then
                                        invoke alttab_commit
                                        goto .next_ev
                                    end
                                end
                            end
                        end

                        // Bare Super release -> toggle Applications launcher (SHELL_TOGGLE_LAUNCHER)
                        t0 := a3
                        t0 &= devt.KEY_UP
                        if t0 ~= 0 then
                            t1 = 0
                            if a1 == HID_KEY_LMETA then
                                t1 = 1
                            elseif a1 == HID_KEY_RMETA then
                                t1 = 1
                            end
                            if t1 ~= 0 then
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.super_solo]
                                if t1:32 ~= 0 then
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                                    if t1:32 == 0 then
                                        t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                        if t1:32 ~= 0 then
                                            movi @a0, pstate.HANDLE_SHELL
                                            a1 = proto.SHELL_TOGGLE_LAUNCHER
                                            a2 = 0
                                            a3 = 0
                                            invoke pstate.send_header
                                        end
                                    end
                                    goto .next_ev
                                end
                            end
                        end

                        // Check compositor global hotkeys on KEY_DOWN / KEY_REPEAT
                        movi @t1, devt.KEY_DOWN | devt.KEY_REPEAT
                        t0 := a3
                        t0 &= t1
                        if t0 ~= 0 then
                            // Alt+Tab / Super+Tab window switcher (Shift reverses direction)
                            // Blocked while Multitasking View or an active WM grab is open
                            movi @t0, devt.MOD_ALT | devt.MOD_SUPER
                            t1 := a2
                            t1 &= t0
                            if t1 ~= 0 then
                                if a1 == HID_KEY_TAB then
                                    addr @t0, pstate.comp
                                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                                    if t1:32 == 0 then
                                        t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                                        if t1:32 == pstate.GRAB_NONE then
                                            a0 := a2
                                            a0 &= devt.MOD_SHIFT
                                            invoke alttab_step
                                        end
                                    end
                                    goto .next_ev
                                end
                            end
                        end

                        t0 := a3
                        t0 &= devt.KEY_DOWN
                        if t0 ~= 0 then
                            // Esc cancels active GRAB_DRAG cleanly without delivering EVENT_DROP
                            if a1 == HID_KEY_ESC then
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                                if t1:32 == pstate.GRAB_DRAG then
                                    slotp:32 = mem32[t0 + pstate.CompositorState.grab_slot]
                                    hit_s = smem32[t0 + pstate.CompositorState.drag_hover_slot]
                                    t1 = pstate.GRAB_NONE
                                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                                    t1 = pstate.SLOT_NONE
                                    mem32[t0 + pstate.CompositorState.grab_slot] = t1:32
                                    mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                                    mem32[t0 + pstate.CompositorState.drag_hover_slot] = t1:32
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.drag_kind] = t1:32
                                    mem32[t0 + pstate.CompositorState.drag_payload_len] = t1:32
                                    mem32[t0 + pstate.CompositorState.drag_count] = t1:32
                                    t1 = 1
                                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                                    if hit_s >=s 0 then
                                        if hit_s <s pstate.MAX_SURFACES then
                                            a0 := hit_s
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                            t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                            if t0:32 >=u 2 then
                                                if t1:32 == 0 then
                                                    a0 := r0
                                                    a1 = proto.POINTER_LEAVE
                                                    addr @t0, pstate.comp
                                                    a2 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                                                    a3 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                                                    a4 = 0
                                                    a5 = 0
                                                    invoke send_pointer_event
                                                end
                                            end
                                        end
                                    end
                                    if slotp <u pstate.MAX_SURFACES then
                                        a0 := slotp
                                        invoke pstate.slot_ptr
                                        t1 = 0
                                        mem32[r0 + pstate.SurfaceSlot.press_serial] = t1:32
                                    end
                                    invoke pstate.close_drag_handle
                                    addr @t0, pstate.comp
                                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                                    a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                                    invoke reconcile_hover
                                    invoke pstate.mark_full_repaint
                                    goto .next_ev
                                end
                            end

                            // Alt+F4 -> send EVENT_CLOSE_REQUESTED to closable focused surface (never terminate ROLE_PANEL!)
                            t1 := a2
                            t1 &= devt.MOD_ALT
                            if t1 ~= 0 then
                                if a1 == HID_KEY_F4 then
                                    addr @t0, pstate.comp
                                    a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                            if t0:32 >=u 2 then
                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                                if t0:32 == 0 then
                                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                    if t0:32 == proto.ROLE_PANEL then
                                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.surface_flags]
                                                        t1 &= proto.FLAG_KEY_GRAB
                                                        if t1 ~= 0 then
                                                            a0 = pstate.SLOT_NONE
                                                            invoke dismiss_key_grab_panel
                                                        end
                                                    else
                                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.surface_flags]
                                                        t1 &= proto.FLAG_CLOSABLE
                                                        if t1 ~= 0 then
                                                            a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                                                            a1 = proto.EVENT_CLOSE_REQUESTED
                                                            a2 = 0
                                                            a3 = 0
                                                            invoke pstate.send_header
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                    goto .next_ev
                                end
                            end

                            // Super shortcuts
                            t1 := a2
                            t1 &= devt.MOD_SUPER
                            if t1 ~= 0 then
                                if a1 == HID_KEY_L then
                                    // Super+L -> immediately enter fail-closed LOCKED mode & notify Emerald
                                    addr @t0, pstate.comp
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                                    mem32[t0 + pstate.CompositorState.lock_mode] = t1:32
                                    invoke lock.enter_lock_mode
                                    addr @t0, pstate.comp
                                    t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                    if t1:32 ~= 0 then
                                        movi @a0, pstate.HANDLE_SHELL
                                        a1 = proto.SHELL_LOCK_SESSION
                                        a2 = 0
                                        a3 = 0
                                        invoke pstate.send_header
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_SPACE then
                                    addr @t0, pstate.comp
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                                    // Super+Shift+Space -> cycle active_keymap (checked BEFORE Super+Space!)
                                    t1 := a2
                                    t1 &= devt.MOD_SHIFT
                                    if t1 ~= 0 then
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
                                        goto .next_ev
                                    end
                                    // Super+Space -> SHELL_TOGGLE_LAUNCHER to HANDLE_SHELL (ignored in Multitasking View)
                                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                                    if t1:32 == 0 then
                                        t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                        if t1:32 ~= 0 then
                                            movi @a0, pstate.HANDLE_SHELL
                                            a1 = proto.SHELL_TOGGLE_LAUNCHER
                                            a2 = 0
                                            a3 = 0
                                            invoke pstate.send_header
                                        end
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_S then
                                    // Super+Shift+S -> Full-Screen screenshot; Super+Ctrl+Shift+S -> Focused-Window screenshot
                                    // (checked BEFORE Super+S Multitasking View!)
                                    t1 := a2
                                    t1 &= devt.MOD_SHIFT
                                    if t1 ~= 0 then
                                        addr @t0, pstate.comp
                                        t1 = 0
                                        mem32[t0 + pstate.CompositorState.super_solo] = t1:32
                                        // CRITICAL SECURITY GATE: re-check locked == 0 AND lock_mode == 0
                                        t1:32 = mem32[t0 + pstate.CompositorState.locked]
                                        if t1:32 == 0 then
                                            t1:32 = mem32[t0 + pstate.CompositorState.lock_mode]
                                            if t1:32 == 0 then
                                                t1 := a2
                                                t1 &= devt.MOD_CTRL
                                                if t1 ~= 0 then
                                                    t1 = 2          // focused-window capture
                                                else
                                                    t1 = 1          // full-screen capture
                                                end
                                                mem32[t0 + pstate.CompositorState.screenshot_req] = t1:32
                                            end
                                        end
                                        goto .next_ev
                                    end
                                    invoke toggle_overview
                                    goto .next_ev
                                elseif a1 == HID_KEY_LEFT then
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                    if a0 >u 0 then
                                        a0 -= 1
                                        invoke switch_workspace
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_RIGHT then
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                    a0 += 1
                                    if a0 <u pstate.MAX_WORKSPACES then
                                        invoke switch_workspace
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_UP then
                                    // Super+Up: toggle maximize on focused window
                                    addr @t0, pstate.comp
                                    a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            hit_s := a0
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                            if t0:32 == proto.ROLE_WINDOW then
                                                a0 := hit_s
                                                a1 = proto.REQUEST_TOGGLE_MAX
                                                invoke apply_window_state
                                            end
                                        end
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_DOWN then
                                    // Super+Down: restore if maximized/tiled, else minimize
                                    addr @t0, pstate.comp
                                    a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            hit_s := a0
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                            if t0:32 == proto.ROLE_WINDOW then
                                                t1:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                                movi @a0, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                                                t1 &= a0
                                                a0 := hit_s
                                                if t1 ~= 0 then
                                                    a1 = proto.REQUEST_RESTORE
                                                else
                                                    a1 = proto.REQUEST_MINIMIZE
                                                end
                                                invoke apply_window_state
                                            end
                                        end
                                    end
                                    goto .next_ev
                                elseif a1 >=u HID_KEY_1 then
                                    if a1 <=u HID_KEY_9 then
                                        // Super+1..9 -> SHELL_DOCK_SHORTCUT(0..8) to HANDLE_SHELL
                                        addr @t0, pstate.comp
                                        t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                                        if t1:32 ~= 0 then
                                            a3 := a1
                                            a3 -= HID_KEY_1
                                            movi @a0, pstate.HANDLE_SHELL
                                            a1 = proto.SHELL_DOCK_SHORTCUT
                                            a2 = 0
                                            invoke pstate.send_header
                                        end
                                        goto .next_ev
                                    end
                                end
                            end

                            if a1 == HID_KEY_ESC then
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                                if t1:32 ~= 0 then
                                    t1:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
                                    if t1:32 == 0 then
                                        t1 = 1
                                        mem32[t0 + pstate.CompositorState.alttab_exiting] = t1:32
                                        a2:32 = mem32[t0 + pstate.CompositorState.alttab_anim_q16]
                                        a0 = anim.PROP_ALTTAB
                                        a1 = pstate.SLOT_NONE
                                        a3 = 0
                                        movi @a4, anim.ANIM_ALTTAB_NS
                                        invoke anim.start
                                        goto .next_ev
                                    end
                                end
                                t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                                if t1:32 ~= 0 then
                                    invoke toggle_overview
                                    goto .next_ev
                                end
                                a0 = pstate.SLOT_NONE
                                invoke dismiss_popovers
                            end

                            // Multitasking View keyboard navigation (Left/Right/Up/Down, Enter, Delete)
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                            if t1:32 ~= 0 then
                                if a1 == HID_KEY_LEFT then
                                    a0 = -1
                                    invoke overview_cycle_hover
                                    goto .next_ev
                                elseif a1 == HID_KEY_UP then
                                    a0 = -1
                                    invoke overview_cycle_hover
                                    goto .next_ev
                                elseif a1 == HID_KEY_RIGHT then
                                    a0 = 1
                                    invoke overview_cycle_hover
                                    goto .next_ev
                                elseif a1 == HID_KEY_DOWN then
                                    a0 = 1
                                    invoke overview_cycle_hover
                                    goto .next_ev
                                elseif a1 == HID_KEY_ENTER then
                                    a0 = smem32[t0 + pstate.CompositorState.overview_hover_slot]
                                    if a0 <s 0 then
                                        a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                    end
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            hit_s := a0
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                            if t0:32 >=u 2 then
                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                if t0:32 == proto.ROLE_WINDOW then
                                                    addr @t1, pstate.comp
                                                    a1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                                    t1:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                                    if a1:32 == t1:32 then
                                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                                        t0 &= proto.STATE_MINIMIZED
                                                        if t0 ~= 0 then
                                                            a0 := hit_s
                                                            a1 = proto.REQUEST_RESTORE
                                                            invoke apply_window_state
                                                        end
                                                        a0 := hit_s
                                                        invoke find_modal_dialog_for_slot
                                                        if r0 >=s 0 then
                                                            hit_s := r0
                                                        end
                                                        a0 := hit_s
                                                        invoke set_focus
                                                        addr @t0, pstate.comp
                                                        t1:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                                                        if t1:32 == 0 then
                                                            invoke toggle_overview
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_DELETE then
                                    a0 = smem32[t0 + pstate.CompositorState.overview_hover_slot]
                                    if a0 <s 0 then
                                        a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                    end
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            invoke pstate.slot_ptr
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                            if t0:32 >=u 2 then
                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                if t0:32 == proto.ROLE_WINDOW then
                                                    addr @t1, pstate.comp
                                                    a1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                                    t1:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                                    if a1:32 == t1:32 then
                                                        a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                                                        a1 = proto.EVENT_CLOSE_REQUESTED
                                                        a2 = 0
                                                        a3 = 0
                                                        invoke pstate.send_header
                                                        invoke pstate.mark_full_repaint
                                                    end
                                                end
                                            end
                                        end
                                    end
                                    goto .next_ev
                                end
                            end
                        end

                        // Forward EVENT_KEY to focused surface (if any and not in overview or live Alt+Tab)
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                        a0:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                        if a0:32 ~= 0 then
                            a1:32 = mem32[t0 + pstate.CompositorState.alttab_exiting]
                            if a1:32 ~= 0 then
                                a0 = 0
                            end
                        end
                        t1 |= a0
                        if t1:32 == 0 then
                            a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                            if a0 >=s 0 then
                                if a0 <s pstate.MAX_SURFACES then
                                    invoke pstate.slot_ptr
                                    slotp := r0
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.active_keymap]
                                    a1 = mem64[stack + frame.hid]
                                    a2 = mem64[stack + frame.mods]
                                    a3 = mem64[stack + frame.kflg]
                                    movi @t1, devt.KEY_DOWN | devt.KEY_REPEAT
                                    a3 &= t1
                                    if a3 ~= 0 then
                                        a3 := t0
                                        a3 += pstate.CompositorState.pending_dead_utf32
                                    else
                                        a3 = 0
                                    end
                                    invoke keymap.keymap_translate
                                    mem64[stack + frame.utf_s] = r0

                                    invoke usys.u_clock_monotonic
                                    a5 := r0            // timestamp_ns

                                    addr_stack @t0, frame.kev
                                    t1 = proto.EVENT_KEY
                                    mem16[t0 + proto.Header.kind] = t1
                                    t1 = 0
                                    mem16[t0 + proto.Header.flags] = t1
                                    t1 = proto.KeyEvent.SIZE
                                    mem32[t0 + proto.Header.size] = t1:32
                                    t1 = 0
                                    mem32[t0 + proto.Header.serial] = t1:32
                                    mem32[t0 + proto.Header.aux] = t1:32

                                    t1 = mem64[stack + frame.hid]
                                    mem32[t0 + proto.KeyEvent.hid_code] = t1:32
                                    t1 = mem64[stack + frame.utf_s]
                                    mem32[t0 + proto.KeyEvent.utf32] = t1:32
                                    t1 = mem64[stack + frame.mods]
                                    mem32[t0 + proto.KeyEvent.modifiers] = t1:32
                                    t1 = mem64[stack + frame.kflg]
                                    // Protocol v1 KeyEvent.key_flags: KEY_DOWN / KEY_REPEAT / 0 = up
                                    a3 := t1
                                    a3 &= devt.KEY_UP
                                    if a3 ~= 0 then
                                        t1 = 0
                                    end
                                    mem32[t0 + proto.KeyEvent.key_flags] = t1:32
                                    mem64[t0 + proto.KeyEvent.timestamp_ns] = a5

                                    a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                    addr_stack @a1, frame.kev
                                    a2 = proto.KeyEvent.SIZE
                                    invoke pstate.send_channel_bytes
                                end
                            end
                        end
                    end

                .next_ev:
            end
            ret
        end

    drain_hardware_input:
        do
            let cnt @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.has_input]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
            .read_more:
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_INPUT
                a2 = devt.DEV_OP_INPUT_READ
                addr @a3, hw_ev_buf
                a4 = 16
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                cnt := r0
                if cnt == 0 then
                    goto .done
                end

                // Tickless idle auto-lock: throttled (1s) re-arm on any hardware input when unlocked
                invoke lock.note_hardware_input

                idx = 0
                while idx <u cnt do
                    a0 := idx
                    movi @t0, devt.InputEvent.SIZE
                    a0 *= t0
                    addr @t0, hw_ev_buf
                    a0 += t0
                    invoke process_input_event
                    idx += 1
                end
                goto .read_more
            .done:
            end
            ret
        end

end
