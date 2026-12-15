// user/emerald/wingull/wingull.asm — Wingull Standalone 1:1 Pantheon Top Panel (`wingull.exe`)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X GEX_KIND_USER, 0% Idle CPU Single-Port Loop.
//
// Pre-Wired Handles (from emerald.exe):
//   Slot 0..2: Self Proc / Self VmSpace / Self Job
//   Slot 3:    HANDLE_WINDOW    (ChannelEnd to porygon.exe)
//   Slot 4:    HANDLE_FONTS     (RO VmObj of fonts.glyf)
//   Slot 5:    HANDLE_ICONS     (RO VmObj of icons.vpk / core_icons.vpk)
//   Slot 7:    HANDLE_SHELL_CTL (ChannelEnd to emerald.exe)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/surface.asm" as surf
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vec
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/runtime.asm" as rt
import "user/emerald/common/panel_ui.asm" as ui
import "user/emerald/wingull/wingull_core.asm" as core

export _start

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract send_panel_open
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract dispatch_action
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract paint_and_present
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 4096
    stack_net 0
end

contract arm_clock_timer
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract drain_window_events
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract drain_shell_events
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract poll_power_telemetry
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract poll_resource_telemetry
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

HANDLE_SHELL_CTL = (1 << 16) | 7
HANDLE_TELEMETRY = (1 << 16) | 9

KEY_WINDOW       = 1
KEY_SHELL        = 2
KEY_TIMER        = 3

FONT_CACHE_CAP   = 262144
VEC_SCRATCH_CAP  = 524288
MAX_TELEM_CPUS   = 32
MAX_TELEM_PROCS  = 64
NS_PER_SEC       = 1000000000
ANIM_TICK_NS     = 16666667

struct HostState, layout=c
    port_h:         u64         // +0x00
    has_shell:      u32         // +0x08
    has_fonts:      u32         // +0x0C
    icons_va:       u64         // +0x10
    icons_len:      u64         // +0x18
    config_serial:  u32         // +0x20
    should_exit:    u32         // +0x24
    wait_configure: u32         // +0x28  1 while awaiting EVENT_CONFIGURED after MSG_OPEN resize
    need_zone_sync: u32         // +0x2C  1 when MSG_SET_PANEL_ZONE must fire after next present
    def_fonts_ptr:  u64         // +0x30  initial Slot 4 default fonts pointer (kept forever for fallback)
    def_fonts_len:  u64         // +0x38  initial Slot 4 default fonts byte length
    cur_font_vmo:   u64         // +0x40  active live-swapped custom GLYF RO VmObj handle (0 if default)
    cur_font_va:    u64         // +0x48  mapped RO VA of cur_font_vmo
    cur_font_mlen:  u64         // +0x50  page-aligned mapped length of cur_font_vmo
    expected_w:     u32         // +0x58  expected logical width from latest MSG_OPEN (stale-configure guard)
    expected_h:     u32         // +0x5C  expected logical height from latest MSG_OPEN (stale-configure guard)
    has_telemetry:  u32         // +0x60  1 if optional read-only Slot 9 HANDLE_TELEMETRY is valid
    _pad_telem:     u32         // +0x64  8-byte alignment tail
    cat_vmo:        u64         // +0x68  mapped sealed RO AppCatalog VmObj handle (0 if empty)
    cat_va:         u64         // +0x70  mapped RO VA of cat_vmo
    cat_map_bytes:  u64         // +0x78  page-aligned mapped length of cat_vmo
    menu_vmo:       u64         // +0x80  mapped sealed RO GlobalMenu VmObj handle (> 3840 B), or 0
    menu_va:        u64         // +0x88  mapped RO VA of menu_vmo
    menu_map_bytes: u64         // +0x90  page-aligned mapped length of menu_vmo
end
assert HostState.SIZE == 0x98
assert HostState.ALIGN == 8

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    str_title:  byte "Wingull", 0
    str_app_id: byte "ruby.wingull", 0

    emit codec.rodata
    emit deflate.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vec.rodata
    emit ui.rodata
    emit core.rodata
end

// ============================================================================
// Zero-Initialized BSS State
// ============================================================================

region bss, write, nobits, align=16
    hst:          reserve u8[HostState.SIZE]
    pool:         reserve u8[rt.SurfacePool.SIZE]
    anim_timer:   reserve u8[rt.AnimTimer.SIZE]
    pstate:       reserve u8[core.PanelState.SIZE]
    act_buf:      reserve u8[core.Action.SIZE]
    ren_env:      reserve u8[ui.RenderEnv.SIZE]
    blit_surf:    reserve u8[blit.BlitSurface.SIZE]
    font_svc:     reserve u8[font.Service.SIZE]
    open_req:     reserve u8[proto.OpenRequest.SIZE]
    sub_req:      reserve u8[proto.BlurSubrectRequest.SIZE]
    last_sub_req: reserve u8[proto.BlurSubrectRequest.SIZE]
    last_blur_aux: reserve u32
    prefs_req:    reserve u8[proto.PrefsRequest.SIZE]
    pin_req:      reserve u8[proto.LaunchRequest.SIZE]
    pwr_buf:        reserve u8[devt.PowerTelemetry.SIZE]
    sys_telem_buf:  reserve u8[devt.SysTelemetry.SIZE]
    cpu_telem_buf:  reserve u8[MAX_TELEM_CPUS * devt.CpuTelemetry.SIZE]
    proc_telem_buf: reserve u8[MAX_TELEM_PROCS * devt.ProcTelemetry.SIZE]
    rx_buf:         reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle:    reserve u64
    port_evs:     reserve u8[8 * ipc.PortEvent.SIZE]
    font_cache:   reserve u8[FONT_CACHE_CAP]
    vec_scratch:  reserve u8[VEC_SCRATCH_CAP]
    icon_cache:   reserve u8[ui.IconCache.SIZE]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // send_panel_open(height_pt, key_grab) — opens or resizes Wingull's ANCHOR_TOP panel
    align 4
    send_panel_open:
        do
            let h_pt @ abi.s0, kgrab @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                h_pt:32 := a0:32
                kgrab:32 := a1:32

                addr @a0, open_req
                a1 = proto.OpenRequest.SIZE
                invoke mem.zero

                addr @t0, open_req
                t1 = proto.ROLE_PANEL
                mem32[t0 + proto.OpenRequest.role] = t1:32
                t1 = proto.ANCHOR_TOP
                mem32[t0 + proto.OpenRequest.anchor] = t1:32
                t1 = core.BAR_HEIGHT_PT
                mem32[t0 + proto.OpenRequest.exclusive_zone] = t1:32
                t1 = 0
                mem32[t0 + proto.OpenRequest.corner_radius] = t1:32
                addr @a2, pstate
                t1:32 = mem32[a2 + core.PanelState.width_pt]
                if t1:32 <u 320 then
                    t1 = 1024
                end
                mem32[t0 + proto.OpenRequest.width] = t1:32
                mem32[t0 + proto.OpenRequest.height] = h_pt:32
                addr @a2, hst
                mem32[a2 + HostState.expected_w] = t1:32
                mem32[a2 + HostState.expected_h] = h_pt:32
                t1 = 320
                mem32[t0 + proto.OpenRequest.min_width] = t1:32
                t1 = core.BAR_HEIGHT_PT
                mem32[t0 + proto.OpenRequest.min_height] = t1:32

                movi @t1, proto.FLAG_PREMUL_ALPHA | proto.FLAG_NO_SHADOW | proto.FLAG_BACKDROP_BLUR
                if kgrab ~= 0 then
                    t1 |= proto.FLAG_KEY_GRAB
                end
                mem32[t0 + proto.OpenRequest.surface_flags] = t1:32
                addr @a0, pstate
                invoke core.bar_blur_aux
                addr @t0, open_req
                mem32[t0 + proto.Header.aux] = r0:32
                addr @t1, last_blur_aux
                mem32[t1] = r0:32

                // Copy "Wingull" (7 bytes)
                t1 = 7
                mem32[t0 + proto.OpenRequest.title_len] = t1:32
                a0 := t0
                a0 += proto.OpenRequest.title
                addr @a1, str_title
                a2 = 7
                invoke mem.copy

                // Copy "ruby.wingull" (12 bytes)
                addr @t0, open_req
                t1 = 12
                mem32[t0 + proto.OpenRequest.app_id_len] = t1:32
                a0 := t0
                a0 += proto.OpenRequest.app_id
                addr @a1, str_app_id
                a2 = 12
                invoke mem.copy

                movi @a0, proto.HANDLE_WINDOW
                addr @a1, open_req
                invoke window.open

                // Pre-size backing pool immediately when already configured (zero flicker / stall!)
                // Porygon promotes staged ROLE_PANEL geometry atomically on MSG_PRESENT and dirties
                // both old and new rects, so no full-screen MSG_SET_PANEL_ZONE repaint is needed.
                addr @t0, pool
                t1 = mem64[t0 + rt.SurfacePool.vmo_va]
                if t1 ~= 0 then
                    addr @t0, pstate
                    a0:32 = mem32[t0 + core.PanelState.width_pt]
                    a1:32 = mem32[t0 + core.PanelState.scale_q16]
                    invoke math.scale_q16_min1
                    kgrab := r0             // reuse kgrab reg for native_w
                    a0 := h_pt
                    addr @t0, pstate
                    a1:32 = mem32[t0 + core.PanelState.scale_q16]
                    invoke math.scale_q16_min1
                    a3 := r0
                    addr @a0, pool
                    movi @a1, proto.HANDLE_WINDOW
                    a2 := kgrab
                    a4 = 320
                    a5 = 28
                    invoke rt.ensure_pool_size
                    addr @t0, hst
                    t1 = 0
                    mem32[t0 + HostState.wait_configure] = t1:32
                    addr @t0, pstate
                    mem32[t0 + core.PanelState.height_pt] = h_pt:32
                    t1 = 1
                    mem32[t0 + core.PanelState.dirty] = t1:32
                else
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.wait_configure] = t1:32
                end
            end
            ret
        end

    // dispatch_action(act_ptr) — executes side effects returned by core.on_pointer / core.on_key
    align 4
    dispatch_action:
        do
            let ap @ abi.s0, kind @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                ap := a0
                kind:32 = mem32[ap + core.Action.kind]
                match kind
                when core.ACTION_RESIZE_PANEL then
                    a0:32 = mem32[ap + core.Action.panel_h]
                    a1:32 = mem32[ap + core.Action.key_grab]
                    invoke send_panel_open

                when core.ACTION_LAUNCH_APP then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 := ap
                        a1 += core.Action.path
                        a2:32 = mem32[ap + core.Action.path_len]
                        invoke window.send_launch_app
                    end

                when core.ACTION_SET_APPEARANCE then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1:32 = mem32[ap + core.Action.theme]
                        a2:32 = mem32[ap + core.Action.accent]
                        a3:32 = mem32[ap + core.Action.scale_q16]
                        invoke window.send_appearance
                    end

                when core.ACTION_TOGGLE_OVERVIEW then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_TOGGLE_OVERVIEW
                        a2 = 0
                        a3 = 0
                        invoke window.send_header
                    end

                when core.ACTION_SET_PREFS then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        addr @t0, prefs_req
                        t1:32 = mem32[ap + core.Action.night_light]
                        mem32[t0 + proto.PrefsRequest.night_light] = t1:32
                        movi @t1, 0xFFFFFFFF
                        mem32[t0 + proto.PrefsRequest.hot_corners] = t1:32
                        mem32[t0 + proto.PrefsRequest.dock_intellihide] = t1:32
                        mem32[t0 + proto.PrefsRequest.onboarding_done] = t1:32
                        mem32[t0 + proto.PrefsRequest.dock_icon_size] = t1:32
                        mem32[t0 + proto.PrefsRequest.natural_scroll] = t1:32
                        mem32[t0 + proto.PrefsRequest.reduce_motion] = t1:32
                        t1:32 = mem32[ap + core.Action.text_scale]
                        mem32[t0 + proto.PrefsRequest.text_scale] = t1:32
                        t1:32 = mem32[ap + core.Action.clock_24h]
                        mem32[t0 + proto.PrefsRequest.clock_24h] = t1:32
                        t1:32 = mem32[ap + core.Action.dnd_enabled]
                        mem32[t0 + proto.PrefsRequest.dnd_enabled] = t1:32
                        movi @a0, HANDLE_SHELL_CTL
                        addr @a1, prefs_req
                        invoke window.send_prefs
                    end

                when core.ACTION_POWER_OFF then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_POWER_OFF
                        a2 = 0
                        a3 = 0
                        invoke window.send_header
                    end

                when core.ACTION_REBOOT then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_REBOOT
                        a2 = 0
                        a3 = 0
                        invoke window.send_header
                    end

                when core.ACTION_LOCK_SESSION then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_LOCK_SESSION
                        a2 = 0
                        a3 = 0
                        invoke window.send_header
                    end

                when core.ACTION_LOG_OUT then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_LOG_OUT
                        a2 = 0
                        a3 = 0
                        invoke window.send_header
                    end

                when core.ACTION_CYCLE_KEYMAP then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_SET_KEYMAP
                        a2 = 0
                        movi @a3, proto.KEYMAP_CYCLE
                        invoke window.send_header
                    end

                when core.ACTION_SET_AUDIO then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        a3:32 = mem32[ap + core.Action.audio_muted]
                        a3 &= 1
                        a3 <<= 8
                        t1:32 = mem32[ap + core.Action.audio_vol]
                        t1 &= 0xFF
                        a3 |= t1
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_AUDIO_SET
                        a2 = 0
                        invoke window.send_header
                    end

                when core.ACTION_PIN_APP then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        addr @a0, pin_req
                        a1 = proto.LaunchRequest.SIZE
                        invoke mem.zero
                        addr @t0, pin_req
                        t1 = proto.SHELL_PIN_APP
                        mem16[t0 + proto.Header.kind] = t1
                        t1 = proto.LaunchRequest.SIZE
                        mem32[t0 + proto.Header.size] = t1:32
                        a2:32 = mem32[ap + core.Action.path_len]
                        if a2:32 >u 63 then
                            a2 = 63
                        end
                        mem32[t0 + proto.LaunchRequest.path_len] = a2:32
                        if a2:32 ~= 0 then
                            a0 := t0
                            a0 += proto.LaunchRequest.path
                            a1 := ap
                            a1 += core.Action.path
                            invoke mem.copy
                        end
                        movi @a0, HANDLE_SHELL_CTL
                        addr @a1, pin_req
                        a2 = proto.LaunchRequest.SIZE
                        a3 = 0
                        invoke window.send_raw
                    end

                when core.ACTION_MENU_ACTION then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_MENU_ACTION
                        a2:32 = mem32[ap + core.Action.menu_action_id]
                        a3:32 = mem32[ap + core.Action.target_surface_id]
                        invoke window.send_header
                    end

                when core.ACTION_CLOSE_WINDOW then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_CLOSE_WINDOW
                        a2 = 0
                        a3:32 = mem32[ap + core.Action.target_surface_id]
                        invoke window.send_header
                    end

                when core.ACTION_MINIMIZE_WINDOW then
                    a0 = core.BAR_HEIGHT_PT
                    a1 = 0
                    invoke send_panel_open
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_MINIMIZE_WINDOW
                        a2 = 0
                        a3:32 = mem32[ap + core.Action.target_surface_id]
                        invoke window.send_header
                    end
                end
            end
            ret
        end

    // paint_and_present() — renders current Wingull frame into back slot and presents to Porygon
    align 4
    paint_and_present:
        do
            let slot @ abi.s0, pix @ abi.s1, nw @ abi.s2, nh @ abi.s3, now_ns @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // 1-frame-in-flight pacing: wait for EVENT_FRAME_SHOWN (with 100 ms watchdog) before touching pixels
                invoke usys.u_clock_monotonic
                now_ns := r0
                addr @a0, pool
                a1 := now_ns
                invoke rt.pool_can_present
                if r0:32 == 0 then
                    goto .done
                end

                // Acquire opposite back slot without mutating cur_slot (never overwrite Porygon's live front slot!)
                addr @a0, pool
                invoke rt.pool_acquire_back_slot
                slot:32 := r0:32
                pix := r1
                if pix == 0 then
                    goto .done
                end

                addr @t0, pool
                nw:32 = mem32[t0 + rt.SurfacePool.native_w]
                nh:32 = mem32[t0 + rt.SurfacePool.native_h]

                addr @a0, blit_surf
                a1 := pix
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.surface_init

                addr @t0, ren_env
                addr @t1, blit_surf
                mem64[t0 + ui.RenderEnv.surface] = t1
                addr @a0, hst
                a1:32 = mem32[a0 + HostState.has_fonts]
                if a1:32 ~= 0 then
                    addr @t1, font_svc
                else
                    t1 = 0
                end
                mem64[t0 + ui.RenderEnv.fonts] = t1
                t1 = mem64[a0 + HostState.icons_va]
                mem64[t0 + ui.RenderEnv.icons_pack] = t1
                t1 = mem64[a0 + HostState.icons_len]
                mem64[t0 + ui.RenderEnv.icons_len] = t1
                addr @t1, vec_scratch
                mem64[t0 + ui.RenderEnv.scratch] = t1
                movi @t1, VEC_SCRATCH_CAP
                mem64[t0 + ui.RenderEnv.scratch_len] = t1
                addr @t1, icon_cache
                mem64[t0 + ui.RenderEnv.icon_cache] = t1

                addr @a0, pstate
                addr @a1, ren_env
                invoke core.render

                // Sync secondary frosted-glass blur sub-rect for active popover/menu before presenting
                addr @a0, pstate
                addr @a1, sub_req
                invoke core.active_popover_blur_rect
                addr @t0, sub_req
                addr @t1, last_sub_req
                a2 = 0
                a0:32 = mem32[t0 + proto.BlurSubrectRequest.x_pt]
                a1:32 = mem32[t1 + proto.BlurSubrectRequest.x_pt]
                if a0:32 ~= a1:32 then
                    a2 = 1
                end
                a0:32 = mem32[t0 + proto.BlurSubrectRequest.y_pt]
                a1:32 = mem32[t1 + proto.BlurSubrectRequest.y_pt]
                if a0:32 ~= a1:32 then
                    a2 = 1
                end
                a0:32 = mem32[t0 + proto.BlurSubrectRequest.w_pt]
                a1:32 = mem32[t1 + proto.BlurSubrectRequest.w_pt]
                if a0:32 ~= a1:32 then
                    a2 = 1
                end
                a0:32 = mem32[t0 + proto.BlurSubrectRequest.h_pt]
                a1:32 = mem32[t1 + proto.BlurSubrectRequest.h_pt]
                if a0:32 ~= a1:32 then
                    a2 = 1
                end
                a0:32 = mem32[t0 + proto.BlurSubrectRequest.radius_pt]
                a1:32 = mem32[t1 + proto.BlurSubrectRequest.radius_pt]
                if a0:32 ~= a1:32 then
                    a2 = 1
                end
                a0:32 = mem32[t0 + proto.BlurSubrectRequest.sigma_pt]
                a1:32 = mem32[t1 + proto.BlurSubrectRequest.sigma_pt]
                if a0:32 ~= a1:32 then
                    a2 = 1
                end
                if a2 ~= 0 then
                    a0 := t1
                    a1 := t0
                    a2 = proto.BlurSubrectRequest.SIZE
                    invoke mem.copy
                    addr @a1, sub_req
                    t0 = proto.MSG_SET_BLUR_SUBRECT
                    mem16[a1 + proto.Header.kind] = t0
                    t0 = proto.VERSION
                    mem16[a1 + proto.Header.flags] = t0
                    t0 = proto.BlurSubrectRequest.SIZE
                    mem32[a1 + proto.Header.size] = t0:32
                    t0 = 0
                    mem32[a1 + proto.Header.serial] = t0:32
                    mem32[a1 + proto.Header.aux] = t0:32
                    movi @a0, proto.HANDLE_WINDOW
                    a2 = proto.BlurSubrectRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                addr @a0, pool
                movi @a1, proto.HANDLE_WINDOW
                a2 := slot
                addr @t1, hst
                a3:32 = mem32[t1 + HostState.config_serial]
                a4 = 0
                a5 = 0
                invoke rt.pool_present
                if r0 == err.OK then
                    addr @t0, pstate
                    t1 = 0
                    mem32[t0 + core.PanelState.dirty] = t1:32

                    // Only send MSG_SET_PANEL_ZONE if exclusive zone or visibility explicitly changed
                    addr @t0, hst
                    t1:32 = mem32[t0 + HostState.need_zone_sync]
                    if t1:32 ~= 0 then
                        t1 = 0
                        mem32[t0 + HostState.need_zone_sync] = t1:32
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.MSG_SET_PANEL_ZONE
                        a2 = 0
                        movi @a3, (1 << 16) | core.BAR_HEIGHT_PT
                        invoke window.send_header
                    end
                else
                    addr @t0, pstate
                    t1 = 1
                    mem32[t0 + core.PanelState.dirty] = t1:32
                end
            .done:
            end
            ret
        end

    // arm_clock_timer() — syncs AnimTimer via rt.anim_timer_sync (60 Hz while animating, minute-aligned idle sleep)
    align 4
    arm_clock_timer:
        do
            let now_ns @ abi.s0, delay_ns @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @a0, pstate
                invoke core.is_animating
                if r0 ~= 0 then
                    invoke usys.u_clock_monotonic
                    now_ns := r0
                    movi @delay_ns, ANIM_TICK_NS
                else
                    // Fast path: already armed for idle clock sleep, no toast active, and Resources popover closed -> 0 syscalls!
                    addr @t0, anim_timer
                    t1:32 = mem32[t0 + rt.AnimTimer.armed]
                    if t1:32 ~= 0 then
                        addr @t0, pstate
                        t1:32 = mem32[t0 + core.PanelState.toast_active]
                        if t1:32 == 0 then
                            t1:32 = mem32[t0 + core.PanelState.popover]
                            if t1:32 ~= core.POPOVER_RESOURCES then
                                goto .done
                            end
                        end
                    end
                    invoke usys.u_clock_monotonic
                    now_ns := r0
                    invoke usys.u_clock_realtime
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            a0 := r0
                        else
                            a0 := now_ns
                        end
                    else
                        a0 := now_ns
                    end
                    movi @a1, NS_PER_SEC
                    invoke math.divide_unsigned_64
                    a2 := r0
                    addr @a0, pstate
                    a1 := now_ns
                    invoke core.next_timer_delay_ns
                    delay_ns := r0
                end

                addr @a0, anim_timer
                addr @t0, hst
                a1 = mem64[t0 + HostState.port_h]
                a2 = KEY_TIMER
                a3 := now_ns
                a4 := delay_ns
                invoke rt.anim_timer_sync
            .done:
            end
            ret
        end

    // drain_window_events()
    align 4
    drain_window_events:
        do
            let blen @ abi.s0, kind @ abi.s1, rxh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(new_va: u64, new_mlen: u64), align 16
                invoke usys.u_clock_monotonic
                addr @t0, pstate
                mem64[t0 + core.PanelState.last_mono_ns] = r0
            .loop:
                movi @a0, proto.HANDLE_WINDOW
                addr @a1, rx_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.should_exit] = t1:32
                    goto .done
                end
                blen := r0

                addr @t0, rx_handle
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    goto .drop_h
                end

                addr @t0, rx_buf
                kind = mem16[t0 + proto.Header.kind]

                match kind
                when proto.EVENT_CONFIGURED then
                    if blen >=u proto.ConfigureEvent.SIZE then
                        a1:32 = mem32[t0 + proto.Header.serial]
                        addr @t1, hst
                        mem32[t1 + HostState.config_serial] = a1:32
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.ack_configure

                        // Ignore stale pre-resize popover height if pool already matches our latest MSG_OPEN
                        addr @t0, hst
                        a0:32 = mem32[t0 + HostState.expected_w]
                        a1:32 = mem32[t0 + HostState.expected_h]
                        if a1:32 ~= 0 then
                            addr @t1, rx_buf
                            a3:32 = mem32[t1 + proto.ConfigureEvent.height]
                            if a3:32 == a1:32 then
                                t1 = 0
                                mem32[t0 + HostState.expected_w] = t1:32
                                mem32[t0 + HostState.expected_h] = t1:32
                                goto .cfg_apply
                            end
                            addr @t0, pool
                            t1 = mem64[t0 + rt.SurfacePool.vmo_va]
                            if t1 ~= 0 then
                                if a0:32 ~= 0 then
                                    mem64[stack + frame.new_va] = a0
                                    mem64[stack + frame.new_mlen] = a1
                                    addr @t0, pstate
                                    a1:32 = mem32[t0 + core.PanelState.scale_q16]
                                    invoke math.scale_q16_min1
                                    addr @t0, pool
                                    t1:32 = mem32[t0 + rt.SurfacePool.native_w]
                                    if r0:32 == t1:32 then
                                        a0 = mem64[stack + frame.new_mlen]
                                        addr @t0, pstate
                                        a1:32 = mem32[t0 + core.PanelState.scale_q16]
                                        invoke math.scale_q16_min1
                                        addr @t0, pool
                                        t1:32 = mem32[t0 + rt.SurfacePool.native_h]
                                        if r0:32 == t1:32 then
                                            // Stale pre-resize height: keep expected_h while still applying
                                            // ev.width (if screen/scale changed), theme, accent, scale_q16, flags
                                            addr @t0, rx_buf
                                            a0 = mem64[stack + frame.new_mlen]
                                            mem32[t0 + proto.ConfigureEvent.height] = a0:32
                                            a2:32 = mem32[t0 + proto.ConfigureEvent.width]
                                            if a2:32 ~= 0 then
                                                addr @t1, hst
                                                mem32[t1 + HostState.expected_w] = a2:32
                                            end
                                            a1:32 = mem32[t0 + proto.ConfigureEvent.scale_q16]
                                            if a1:32 == 0 then
                                                addr @t1, pstate
                                                a1:32 = mem32[t1 + core.PanelState.scale_q16]
                                            end
                                            invoke math.scale_q16_min1
                                            addr @t0, rx_buf
                                            mem32[t0 + proto.ConfigureEvent.native_height] = r0:32
                                            goto .cfg_apply
                                        end
                                    end
                                end
                            end
                            addr @t0, hst
                            t1 = 0
                            mem32[t0 + HostState.expected_w] = t1:32
                            mem32[t0 + HostState.expected_h] = t1:32
                        end

                    .cfg_apply:
                        addr @a0, pstate
                        addr @a1, rx_buf
                        invoke core.on_configure
                        addr @a0, pstate
                        addr @a1, font_svc
                        invoke core.update_menu_bar_layout

                        addr @t0, rx_buf
                        addr @a0, pool
                        movi @a1, proto.HANDLE_WINDOW
                        a2:32 = mem32[t0 + proto.ConfigureEvent.native_width]
                        a3:32 = mem32[t0 + proto.ConfigureEvent.native_height]
                        a4 = 320
                        a5 = 28
                        invoke rt.ensure_pool_size
                        addr @t0, hst
                        t1 = 0
                        mem32[t0 + HostState.wait_configure] = t1:32

                        // Re-sync MSG_OPEN vibrancy aux whenever Light <-> Dark theme flips
                        addr @a0, pstate
                        invoke core.bar_blur_aux
                        addr @t0, last_blur_aux
                        t1:32 = mem32[t0]
                        if r0:32 ~= t1:32 then
                            addr @t0, pstate
                            a0:32 = mem32[t0 + core.PanelState.height_pt]
                            a1 = 0
                            t1:32 = mem32[t0 + core.PanelState.popover]
                            if t1:32 ~= core.POPOVER_NONE then
                                a1 = 1
                            end
                            invoke send_panel_open
                        end
                    end

                when proto.EVENT_POINTER then
                    if blen >=u proto.PointerEvent.SIZE then
                        addr @a0, pstate
                        a1:32 = mem32[t0 + proto.PointerEvent.kind]
                        a2:32 = mem32[t0 + proto.PointerEvent.x_q8]
                        a3:32 = mem32[t0 + proto.PointerEvent.y_q8]
                        if a1:32 == proto.POINTER_SCROLL then
                            a4:32 = mem32[t0 + proto.PointerEvent.scroll_y]
                        else
                            a4:32 = mem32[t0 + proto.PointerEvent.button]
                        end
                        addr @a5, act_buf
                        invoke core.on_pointer
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                    end

                when proto.EVENT_FOCUS then
                    a1:32 = mem32[t0 + proto.Header.aux]
                    if a1:32 == 0 then
                        addr @a0, pstate
                        addr @a1, act_buf
                        invoke core.on_dismiss
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                    end

                when proto.EVENT_KEY then
                    if blen >=u proto.KeyEvent.SIZE then
                        addr @a0, pstate
                        a1:32 = mem32[t0 + proto.KeyEvent.hid_code]
                        a2:32 = mem32[t0 + proto.KeyEvent.utf32]
                        a3:32 = mem32[t0 + proto.KeyEvent.modifiers]
                        a4:32 = mem32[t0 + proto.KeyEvent.key_flags]
                        addr @a5, act_buf
                        invoke core.on_key
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                    end

                when proto.EVENT_FRAME_SHOWN then
                    addr @t0, rx_buf
                    a1:32 = mem32[t0 + proto.Header.serial]
                    addr @a0, pool
                    invoke rt.pool_on_frame_shown_serial

                when proto.EVENT_BUFFER_RELEASED then
                    addr @a0, pool
                    invoke rt.retire_old_pool

                when proto.EVENT_FONT_CHANGED then
                    if rxh ~= 0 then
                        t0 = 0
                        mem64[stack + frame.new_va] = t0
                        mem64[stack + frame.new_mlen] = t0
                        a0 := rxh
                        movi @a1, rt.MAGIC_GLYF
                        a2 = 48
                        a3 = 1
                        addr_stack @a4, frame.new_va
                        addr_stack @a5, frame.new_mlen
                        invoke rt.map_ro_vmo_ex
                        if r0 ~= 0 then
                            if r1 ~= 0 then
                                a2 := r1
                                a1 := r0
                                addr @a0, font_svc
                                addr @a3, font_cache
                                movi @a4, FONT_CACHE_CAP
                                invoke font.init
                                if r0 == font.OK then
                                    // Attach permanent Slot 4 default font as zero-tofu fallback
                                    addr @t0, hst
                                    a1 = mem64[t0 + HostState.def_fonts_ptr]
                                    a2 = mem64[t0 + HostState.def_fonts_len]
                                    if a1 ~= 0 then
                                        if a2 ~= 0 then
                                            addr @a0, font_svc
                                            invoke font.set_fallback
                                        end
                                    end
                                    // Unmap & close previous custom font VMO (if any)
                                    addr @t0, hst
                                    a0 = mem64[t0 + HostState.cur_font_vmo]
                                    a1 = mem64[t0 + HostState.cur_font_va]
                                    a2 = mem64[t0 + HostState.cur_font_mlen]
                                    invoke rt.free_vmo
                                    // Commit new active custom font VMO & trigger full redraw
                                    addr @t0, hst
                                    mem64[t0 + HostState.cur_font_vmo] = rxh
                                    t1 = mem64[stack + frame.new_va]
                                    mem64[t0 + HostState.cur_font_va] = t1
                                    t1 = mem64[stack + frame.new_mlen]
                                    mem64[t0 + HostState.cur_font_mlen] = t1
                                    t1 = 1
                                    mem32[t0 + HostState.has_fonts] = t1:32
                                    rxh = 0
                                    addr @t0, pstate
                                    mem32[t0 + core.PanelState.dirty] = t1:32
                                else
                                    a0 = 0
                                    a1 = mem64[stack + frame.new_va]
                                    a2 = mem64[stack + frame.new_mlen]
                                    invoke rt.free_vmo
                                end
                            else
                                a0 = 0
                                a1 = mem64[stack + frame.new_va]
                                a2 = mem64[stack + frame.new_mlen]
                                invoke rt.free_vmo
                            end
                        end
                    end

                when proto.EVENT_CLOSE_REQUESTED then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.should_exit] = t1:32
                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    goto .done
                end

            .drop_h:
                if rxh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := rxh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                goto .loop
            .done:
            end
            ret
        end

    // drain_shell_events()
    align 4
    drain_shell_events:
        do
            let blen @ abi.s0, kind @ abi.s1, rxh @ abi.s2, ecnt @ abi.s3, cbytes @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                invoke usys.u_clock_monotonic
                addr @t0, pstate
                mem64[t0 + core.PanelState.last_mono_ns] = r0
            .loop:
                addr @t0, rx_handle
                t1 = 0
                mem64[t0] = t1
                movi @a0, HANDLE_SHELL_CTL
                addr @a1, rx_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle
                invoke window.receive_event
                if r1 ~= err.OK then
                    t0 = err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        addr @t0, hst
                        t1 = 0
                        mem32[t0 + HostState.has_shell] = t1:32
                        a1 = mem64[t0 + HostState.port_h]
                        a0 = sc.SYS_PORT_BIND
                        movi @a2, HANDLE_SHELL_CTL
                        a3 = 0
                        a4 = KEY_SHELL
                        a5 = ipc.PORT_BIND_UNBIND
                        invoke usys.u_syscall5
                    end
                    goto .done
                end
                blen := r0
                addr @t0, rx_handle
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    goto .drop_h
                end
                addr @t0, rx_buf
                kind = mem16[t0 + proto.Header.kind]
                match kind
                when proto.SHELL_WINDOW_LIST then
                    if blen >=u proto.WindowListHeader.SIZE then
                        addr @a0, pstate
                        addr @a1, rx_buf
                        invoke core.on_window_list
                    end
                when proto.SHELL_APP_CATALOG then
                    if blen >=u proto.AppCatalogHeader.SIZE then
                        ecnt:32 = mem32[t0 + proto.AppCatalogHeader.entry_count]
                        cbytes:32 = mem32[t0 + proto.Header.aux]
                        addr @t1, hst
                        a0 = mem64[t1 + HostState.cat_vmo]
                        a1 = mem64[t1 + HostState.cat_va]
                        a2 = mem64[t1 + HostState.cat_map_bytes]
                        a3 = 0
                        mem64[t1 + HostState.cat_vmo] = a3
                        mem64[t1 + HostState.cat_va] = a3
                        mem64[t1 + HostState.cat_map_bytes] = a3
                        addr @t1, pstate
                        mem64[t1 + core.PanelState.catalog_entries] = a3
                        mem32[t1 + core.PanelState.catalog_count] = a3:32
                        if a0 ~= 0 then
                            invoke rt.free_vmo
                        end

                        if ecnt >u 0 then
                            if rxh ~= 0 then
                                t0 := ecnt
                                movi @t1, proto.AppCatalogEntry.SIZE
                                t0 *= t1
                                if cbytes >=u t0 then
                                    a4 := cbytes
                                    a4 += 4095
                                    a4 &= ~4095
                                    cbytes := a4
                                    movi @a0, proto.HANDLE_SELF_SPACE
                                    a1 = 0
                                    a2 := rxh
                                    a3 = 0
                                    a5 = mm.VM_PROT_READ
                                    invoke usys.u_sys_vm_map
                                    if r1 == err.OK then
                                        addr @t1, hst
                                        mem64[t1 + HostState.cat_vmo] = rxh
                                        mem64[t1 + HostState.cat_va] = r0
                                        mem64[t1 + HostState.cat_map_bytes] = cbytes
                                        rxh = 0
                                        addr @a0, pstate
                                        a1 := r0
                                        a2 := ecnt
                                        invoke core.on_app_catalog
                                        goto .drop_h
                                    end
                                end
                            end
                        end
                        addr @a0, pstate
                        a1 = 0
                        a2 = 0
                        invoke core.on_app_catalog
                    end
                when proto.SHELL_ACTIVE_MENU then
                    if blen >=u proto.ActiveMenuHeader.SIZE then
                        cbytes:32 = mem32[t0 + proto.Header.aux]
                        addr @t1, hst
                        a0 = mem64[t1 + HostState.menu_vmo]
                        a1 = mem64[t1 + HostState.menu_va]
                        a2 = mem64[t1 + HostState.menu_map_bytes]
                        a3 = 0
                        mem64[t1 + HostState.menu_vmo] = a3
                        mem64[t1 + HostState.menu_va] = a3
                        mem64[t1 + HostState.menu_map_bytes] = a3
                        addr @t1, pstate
                        mem64[t1 + core.PanelState.menu_data_ptr] = a3
                        mem32[t1 + core.PanelState.menu_data_len] = a3:32
                        if a0 ~= 0 then
                            invoke rt.free_vmo
                        end

                        if cbytes >u 0 then
                            if rxh ~= 0 then
                                movi @t1, proto.GLOBAL_MENU_MAX_BYTES
                                if cbytes <=u t1 then
                                    a4 := cbytes
                                    a4 += 4095
                                    a4 &= ~4095
                                    ecnt := a4
                                    movi @a0, proto.HANDLE_SELF_SPACE
                                    a1 = 0
                                    a2 := rxh
                                    a3 = 0
                                    a5 = mm.VM_PROT_READ
                                    invoke usys.u_sys_vm_map
                                    if r1 == err.OK then
                                        addr @t1, hst
                                        mem64[t1 + HostState.menu_vmo] = rxh
                                        mem64[t1 + HostState.menu_va] = r0
                                        mem64[t1 + HostState.menu_map_bytes] = ecnt
                                        rxh = 0
                                        addr @a0, pstate
                                        addr @a1, rx_buf
                                        a2 := r0
                                        a3 := cbytes
                                        a4 = 0
                                        addr @a5, font_svc
                                        invoke core.on_active_menu
                                        goto .drop_h
                                    end
                                end
                            else
                                movi @t0, proto.GLOBAL_MENU_INLINE_MAX
                                if cbytes <=u t0 then
                                    t1 := cbytes
                                    t1 += proto.ActiveMenuHeader.SIZE
                                    if t1 <=u blen then
                                        addr @a0, pstate
                                        addr @a1, rx_buf
                                        addr @a2, rx_buf
                                        a2 += proto.ActiveMenuHeader.SIZE
                                        a3 := cbytes
                                        a4 = 1
                                        addr @a5, font_svc
                                        invoke core.on_active_menu
                                        goto .drop_h
                                    end
                                end
                            end
                        end
                        addr @a0, pstate
                        addr @a1, rx_buf
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        addr @a5, font_svc
                        invoke core.on_active_menu
                    end
                when proto.SHELL_SET_PREFS then
                    if blen >=u proto.PrefsRequest.SIZE then
                        addr @a0, pstate
                        addr @a1, rx_buf
                        a2 := blen
                        invoke core.on_prefs
                        addr @a0, pstate
                        addr @a1, font_svc
                        invoke core.update_menu_bar_layout
                    end
                when proto.SHELL_SET_KEYMAP then
                    addr @a0, pstate
                    a1:32 = mem32[t0 + proto.Header.aux]
                    invoke core.on_keymap
                when proto.SHELL_AUDIO_STATE then
                    a3:32 = mem32[t0 + proto.Header.aux]
                    a1 := a3
                    a1 >>= 16
                    a1 &= 1
                    a2 := a3
                    a2 >>= 8
                    a2 &= 1
                    a3 &= 0xFF
                    addr @a0, pstate
                    invoke core.on_audio_state
                when proto.SHELL_NOTIFY then
                    if blen >=u proto.NotifyMessage.SIZE then
                        invoke usys.u_clock_monotonic
                        a3 := r0
                        addr @a0, pstate
                        addr @a1, rx_buf
                        a2 := blen
                        addr @a4, act_buf
                        invoke core.on_notify
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                    end
                when proto.SHELL_DESKTOP_MENU then
                    a1:32 = mem32[t0 + proto.Header.aux]
                    a2 := a1
                    a2 &= 0xFFFF
                    a1 >>= 16
                    a1 &= 0xFFFF
                    addr @a0, pstate
                    addr @a3, act_buf
                    invoke core.on_desktop_menu
                    if r0 ~= core.ACTION_NONE then
                        addr @a0, act_buf
                        invoke dispatch_action
                    end
                when proto.SHELL_TOGGLE_LAUNCHER then
                    addr @a0, pstate
                    addr @a1, act_buf
                    invoke core.toggle_launcher
                    if r0 ~= core.ACTION_NONE then
                        addr @a0, act_buf
                        invoke dispatch_action
                    end
                end
            .drop_h:
                if rxh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := rxh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                goto .loop
            .done:
            end
            ret
        end

    // poll_power_telemetry() — queries read-only DEV_OP_TELEM_POWER on optional Slot 9 HANDLE_TELEMETRY
    align 4
    poll_power_telemetry:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, hst
            t1:32 = mem32[t0 + HostState.has_telemetry]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, HANDLE_TELEMETRY
                a2 = devt.DEV_OP_TELEM_POWER
                addr @a3, pwr_buf
                a4 = devt.PowerTelemetry.SIZE
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 >=u devt.PowerTelemetry.SIZE then
                        addr @t0, pwr_buf
                        addr @a0, pstate
                        a1:32 = mem32[t0 + devt.PowerTelemetry.flags]
                        a2:32 = mem32[t0 + devt.PowerTelemetry.capacity_pct]
                        invoke core.on_power_telemetry
                    end
                end
            end
            ret
        end

    // poll_resource_telemetry() — queries read-only DEV_OP_TELEM_SYSTEM/CPUS/PROCS ONLY while POPOVER_RESOURCES is open
    align 4
    poll_resource_telemetry:
        do
            let cpu_cnt @ abi.s0, proc_cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, hst
            t1:32 = mem32[t0 + HostState.has_telemetry]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                // 1. System-wide telemetry (uptime, RAM, procs/threads)
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, HANDLE_TELEMETRY
                a2 = devt.DEV_OP_TELEM_SYSTEM
                addr @a3, sys_telem_buf
                a4 = devt.SysTelemetry.SIZE
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 <u devt.SysTelemetry.SIZE then
                    goto .done
                end

                // 2. Per-CPU telemetry (up to 32 logical cores)
                cpu_cnt = 0
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, HANDLE_TELEMETRY
                a2 = devt.DEV_OP_TELEM_CPUS
                addr @a3, cpu_telem_buf
                a4 = MAX_TELEM_CPUS
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 >u MAX_TELEM_CPUS then
                        r0 = MAX_TELEM_CPUS
                    end
                    cpu_cnt := r0
                end

                // 3. Process telemetry (up to 64 live processes)
                proc_cnt = 0
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, HANDLE_TELEMETRY
                a2 = devt.DEV_OP_TELEM_PROCS
                addr @a3, proc_telem_buf
                a4 = MAX_TELEM_PROCS
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 >u MAX_TELEM_PROCS then
                        r0 = MAX_TELEM_PROCS
                    end
                    proc_cnt := r0
                end

                addr @a0, pstate
                addr @a1, sys_telem_buf
                addr @a2, cpu_telem_buf
                a3 := cpu_cnt
                addr @a4, proc_telem_buf
                a5 := proc_cnt
                invoke core.on_telemetry_sample
            .done:
            end
            ret
        end

    // ========================================================================
    // Entry Point
    // ========================================================================
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_i @ abi.s1, ev_p @ abi.s2, mono_ns @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize core Wingull state, AnimTimer & initial live wall-clock RTC
            addr @a0, anim_timer
            invoke rt.anim_timer_init
            addr @a0, pstate
            invoke core.init
            invoke usys.u_clock_monotonic
            mono_ns := r0
            invoke usys.u_clock_realtime
            if r1 ~= err.OK then
                r0 = 0
            end
            a2 := r0
            addr @a0, pstate
            a1 := mono_ns
            addr @a3, act_buf
            invoke core.on_clock_tick

            // 2. Map shared RO fonts.glyf (Slot 4) & initialize FontService
            movi @a0, proto.HANDLE_FONTS
            movi @a1, rt.MAGIC_GLYF
            a2 = 64
            a3 = 0
            invoke rt.map_ro_asset_vmo
            if r0 ~= 0 then
                ev_cnt := r0
                ev_i := r1
                a2 := ev_i
                a1 := ev_cnt
                addr @a0, font_svc
                addr @a3, font_cache
                movi @a4, FONT_CACHE_CAP
                invoke font.init_trusted
                if r0 == font.OK then
                    addr @t0, hst
                    mem64[t0 + HostState.def_fonts_ptr] = ev_cnt
                    mem64[t0 + HostState.def_fonts_len] = ev_i
                    t1 = 1
                    mem32[t0 + HostState.has_fonts] = t1:32
                end
            end

            // 3. Map shared RO icons.vpk (Slot 5)
            movi @a0, proto.HANDLE_ICONS
            movi @a1, rt.MAGIC_VPK2
            a2 = 64
            a3 = 0
            invoke rt.map_ro_asset_vmo
            if r0 ~= 0 then
                addr @t0, hst
                mem64[t0 + HostState.icons_va] = r0
                mem64[t0 + HostState.icons_len] = r1
            end

            // 4. Create single master Port & bind HANDLE_WINDOW + optional HANDLE_SHELL_CTL
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 32
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            addr @t0, hst
            mem64[t0 + HostState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            // Probe optional Slot 7 (HANDLE_SHELL_CTL)
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_SHELL_CTL
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_CHANNEL_END then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.has_shell] = t1:32
                    a0 = sc.SYS_PORT_BIND
                    a1 = mem64[t0 + HostState.port_h]
                    movi @a2, HANDLE_SHELL_CTL
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_SHELL
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end

            // Probe optional Slot 9 (HANDLE_TELEMETRY — read-only DEV_KIND_TELEMETRY for AML-free battery)
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_TELEMETRY
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_DEVICE then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.has_telemetry] = t1:32
                    addr @t0, pstate
                    mem32[t0 + core.PanelState.has_telemetry] = t1:32
                    invoke poll_power_telemetry
                end
            end

            // 5. Open 28pt ANCHOR_TOP panel with Porygon & arm 1-second clock timer
            a0 = core.BAR_HEIGHT_PT
            a1 = 0
            invoke send_panel_open
            invoke arm_clock_timer

            // 6. 0%-Idle-CPU Single-Port Event Loop
        .event_loop:
            addr @t0, hst
            t1:32 = mem32[t0 + HostState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_clean
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + HostState.port_h]
            addr @a2, port_evs
            a3 = 8
            a4 = 0                  // infinite wait: 0% idle CPU!
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .event_loop
            end

            ev_cnt := r0
            ev_i = 0
            while ev_i <u ev_cnt do
                ev_p := ev_i
                ev_p <<= 6          // PortEvent.SIZE == 64
                addr @t0, port_evs
                ev_p += t0
                a0 = mem64[ev_p + ipc.PortEvent.user_key]
                if a0 == KEY_WINDOW then
                    invoke drain_window_events
                elseif a0 == KEY_SHELL then
                    invoke drain_shell_events
                elseif a0 == KEY_TIMER then
                    addr @a0, anim_timer
                    a1 = mem64[ev_p + ipc.PortEvent.req_id]
                    invoke rt.anim_timer_on_fired
                    if r0:32 ~= 0 then
                        invoke usys.u_clock_monotonic
                        mono_ns := r0
                        invoke usys.u_clock_realtime
                        if r1 ~= err.OK then
                            r0 = 0
                        end
                        a2 := r0
                        addr @a0, pstate
                        a1 := mono_ns
                        addr @a3, act_buf
                        invoke core.on_clock_tick
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                        invoke poll_power_telemetry
                        addr @t0, pstate
                        t1:32 = mem32[t0 + core.PanelState.popover]
                        if t1:32 == core.POPOVER_RESOURCES then
                            addr @a0, pstate
                            invoke core.is_animating
                            if r0 == 0 then
                                invoke poll_resource_telemetry
                            end
                        end
                    end
                end
                ev_i += 1
            end

            // Flush on-demand O(1) /Applications/ catalog refresh when user opens Apps or Ω panel
            addr @t0, pstate
            t1:32 = mem32[t0 + core.PanelState.want_catalog_refresh]
            if t1:32 ~= 0 then
                a0 = 0
                mem32[t0 + core.PanelState.want_catalog_refresh] = a0:32
                addr @t0, hst
                t1:32 = mem32[t0 + HostState.has_shell]
                if t1:32 ~= 0 then
                    movi @a0, HANDLE_SHELL_CTL
                    a1 = proto.SHELL_REFRESH_CATALOG
                    a2 = 0
                    a3 = 0
                    invoke window.send_header
                end
            end

            // Immediate Frame 0 baseline sample when Live System Resources popover opens
            addr @t0, pstate
            t1:32 = mem32[t0 + core.PanelState.want_telem_poll]
            if t1:32 ~= 0 then
                a0 = 0
                mem32[t0 + core.PanelState.want_telem_poll] = a0:32
                invoke poll_resource_telemetry
            end

            addr @t0, hst
            t1:32 = mem32[t0 + HostState.wait_configure]
            if t1:32 == 0 then
                addr @t0, pstate
                t1:32 = mem32[t0 + core.PanelState.dirty]
                if t1:32 ~= 0 then
                    invoke paint_and_present
                end
            end
            addr @t0, hst
            t1:32 = mem32[t0 + HostState.should_exit]
            if t1:32 == 0 then
                invoke arm_clock_timer
            end
            goto .event_loop

        .exit_clean:
            movi @a0, proto.HANDLE_WINDOW
            invoke window.close
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

    emit mem.text
    emit usys.text
    emit codec.text
    emit deflate.text
    emit png.text
    emit blit.text
    emit math.text
    emit color.text
    emit motion.text
    emit surf.text
    emit effects.text
    emit font.text
    emit vec.text
    emit window.text
    emit rt.text
    emit ui.text
    emit core.text
end
