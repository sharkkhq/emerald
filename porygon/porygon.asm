// user/emerald/porygon/porygon.asm — Ruby Pure-CSD Bare-Metal Compositor & Window Manager
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X GEX_KIND_USER, `--no-simd`.
// Spec: docs/spec/14-emerald-architecture.md
//
// Pre-Wired Handle Slots:
//   Slot 0..2: Self Proc / Self VmSpace / Self Job
//   Slot 3:    HANDLE_DISPLAY  (DEV_KIND_DISPLAY)
//   Slot 4:    HANDLE_INPUT    (optional DEV_KIND_INPUT)
//   Slot 5:    HANDLE_SHELL    (optional ChannelEnd for privileged ShellControl)
//   Slot 6:    HANDLE_ASSETS   (optional RO GRD1 pack with wallpapers + core_icons.vpk)
//   Slot 7:    HANDLE_SERIAL   (optional serial log ByteStream)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/str.asm" as str
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "std/gfx/blit.asm" as blit
import "std/display/edid.asm" as edid
import "user/lib/system_calls.asm" as usys
import "user/lib/workers.asm" as workers
import "user/lib/grd1.asm" as grd1
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/vex/vector.asm" as vector
import "user/lib/gfx/font.asm" as font
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/lib/gfx/swapchain_ruby.asm" as swap
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/menu.asm" as gmenu
import "user/lib/emerald/runtime.asm" as rt
import "user/emerald/porygon/state.asm" as pstate
import "user/emerald/porygon/anim.asm" as anim
import "user/emerald/porygon/keymap.asm" as keymap
import "user/emerald/porygon/lock.asm" as lock
import "user/emerald/porygon/compose.asm" as comp
import "user/emerald/porygon/input.asm" as inp

export _start

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract try_modeset
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract init_display
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract init_display_outputs
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract probe_display_edid
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract broadcast_display_info
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 352
    stack_net 0
end

contract init_optional_handles
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract relayout_all_surfaces
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7424
    stack_net 0
end

contract handle_display_resize
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

contract handle_shell_messages
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

contract remote_release_all_buttons
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2304
    stack_net 0
end

contract close_remote_endpoint
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2432
    stack_net 0
end

contract remote_send_scanout_attach
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract remote_check_wait_idle
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract handle_remote_messages
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 3072
    stack_net 0
end

contract close_surface_slot
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract handle_data_offer
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract handle_data_request
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 448
    stack_net 0
end

contract handle_client_messages
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    str_ready_pfx:      byte "[porygon] ready ", 0
    str_x:              byte "x", 0
    str_scale_eq:       byte " scale=", 0
    str_opened_pfx:     byte "[porygon] opened ", 0
    str_closed_pfx:     byte "[porygon] closed ", 0
    str_rej_move:       byte "[porygon] rejected begin_move bad_serial\n", 0
    str_rej_resize:     byte "[porygon] rejected begin_resize bad_serial\n", 0
    str_rej_drag:       byte "[porygon] rejected begin_drag bad_serial\n", 0
    str_appearance_pfx: byte "[porygon] appearance theme=", 0
    str_accent_eq:      byte " accent=", 0
    str_overview_pfx:   byte "[porygon] overview=", 0
    str_prefs_pfx:      byte "[porygon] prefs night_light=", 0
    str_hc_eq:          byte " hot_corners=", 0
    str_ts_eq:          byte " text_scale=", 0
    str_font_updated:   byte "[porygon] font updated\n", 0
    str_resized_pfx:    byte "[porygon] display resized ", 0
    str_edid_pfx:       byte "[porygon] edid model=", 0
    str_mm_eq:          byte " mm=", 0
    str_hz_eq:          byte " hz=", 0
    str_ppi_eq:         byte " ppi=", 0
    str_nl:             byte "\n", 0

    emit codec.rodata
    emit deflate.rodata
    emit png.rodata
    emit edid.rodata
    str_mime_image_png: byte "image/png", 0

    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit pstate.rodata
    emit keymap.rodata
    emit lock.rodata
    emit comp.rodata
    emit inp.rodata
end

// ============================================================================
// Zero-Initialized BSS State
// ============================================================================

region bss, write, nobits, align=16
    dev_info_buf:   reserve u8[devt.DevInfo.SIZE]
    out_info_buf:   reserve u8[devt.DISP_MAX_OUTPUTS * devt.DisplayOutputInfo.SIZE]
    edid_raw_buf:   reserve u8[256]
    edid_info_buf:  reserve u8[edid.EdidInfo.SIZE]
    edid_mode0_buf: reserve u8[edid.EdidMode.SIZE]
    disp_info_tx:   reserve u8[proto.DisplayInfoMsg.SIZE]
    port_ev_buf:    reserve u8[16 * ipc.PortEvent.SIZE]
    rx_msg_buf:     reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle_buf:  reserve u64

    emit pstate.bss
    emit anim.bss
    emit comp.bss
    emit inp.bss
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // try_modeset(w, h) -> ret0 = 1 ok, 0 failed
    align 4
    try_modeset:
        do
            let w @ abi.s0, h @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                w := a0
                h := a1
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_MODESET_COMMIT
                a3 := w
                a3 <<= 32
                a3 |= h
                a4 = devt.FMT_XRGB8888
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 = 1
                else
                    r0 = 0
                end
            end
            ret
        end

    // init_display() -> ret0 = 1 ok, 0 failed
    align 4
    init_display:
        do
            let w @ abi.s0, h @ abi.s1, fb_bytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                // 1. Query native display info
                a0 = sc.SYS_DEV_QUERY
                movi @a1, pstate.HANDLE_DISPLAY
                addr @a2, dev_info_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 2. Acquire exclusive display lease
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 3. Commit native DevInfo mode, fallback 1024x768 -> 800x600 -> 640x480
                addr @t0, dev_info_buf
                w:32 = mem32[t0 + devt.DevInfo.block_bytes]
                h:32 = mem32[t0 + devt.DevInfo.aux0]
                if w ~= 0 then
                    if h ~= 0 then
                        a0 := w
                        a1 := h
                        invoke try_modeset
                        if r0 ~= 0 then
                            goto .mode_ok
                        end
                    end
                end
                w = 1024
                h = 768
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 ~= 0 then
                    goto .mode_ok
                end
                w = 800
                h = 600
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 ~= 0 then
                    goto .mode_ok
                end
                w = 640
                h = 480
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

            .mode_ok:
                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.screen_w] = w:32
                mem32[t0 + pstate.CompositorState.screen_h] = h:32
                // Auto-Retina 2.0x HiDPI scaling on >= 2400px displays when at default 1.0x scale
                movi @t1, 2400
                if w >=u t1 then
                    a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    movi @t1, math.SCALE_ONE
                    if a0:32 == t1:32 then
                        movi @t1, 2 * math.SCALE_ONE
                        mem32[t0 + pstate.CompositorState.scale_q16] = t1:32
                    end
                end
                t1 := w
                t1 <<= 2
                mem32[t0 + pstate.CompositorState.screen_stride_bytes] = t1:32

                fb_bytes := t1
                fb_bytes *= h
                fb_bytes += 4095
                movi @t1, typ.PAGE_MASK
                fb_bytes &= t1
                mem64[t0 + pstate.CompositorState.scanout_bytes] = fb_bytes
                mem64[t0 + pstate.CompositorState.wallpaper_bytes] = fb_bytes

                // 4. Allocate & map scanout backing VmObj
                a0 := fb_bytes
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.scanout_va] = r0
                mem64[t0 + pstate.CompositorState.scanout_vmo] = r1

                // 5. Import scanout backing into Display endpoint
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                a3 = mem64[t0 + pstate.CompositorState.scanout_vmo]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.scanout_backing_id] = r0

                // 6. Allocate & map wallpaper cache VmObj
                a0 := fb_bytes
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.wallpaper_va] = r0
                mem64[t0 + pstate.CompositorState.wallpaper_vmo] = r1

                r0 = 1
            .done:
            end
            ret
        end

    // init_display_outputs() — initializes OutputSlot[0] from primary scanout and probes DEV_OP_DISPLAY_OUTPUTS
    // for any additional enabled outputs k = 1..output_count-1 (allocates ZERO extra bytes on single-monitor!).
    align 4
    init_display_outputs:
        do
            let k @ abi.s0, cur_x @ abi.s1, max_h @ abi.s2, infop @ abi.s3, outp @ abi.s4, ocnt @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ow: u64, oh: u64, stride: u64, bytes: u64, sva: u64, svmo: u64), align 16
                // 1. Seed OutputSlot[0] from primary scanout & set single-monitor defaults
                addr @t0, pstate.comp
                cur_x:32 = mem32[t0 + pstate.CompositorState.screen_w]
                max_h:32 = mem32[t0 + pstate.CompositorState.screen_h]
                mem32[t0 + pstate.CompositorState.desktop_w_px] = cur_x:32
                mem32[t0 + pstate.CompositorState.desktop_h_px] = max_h:32
                t1 = 1
                mem32[t0 + pstate.CompositorState.output_count] = t1:32

                outp := t0
                outp += pstate.CompositorState.outputs
                t1 = 0
                mem32[outp + pstate.OutputSlot.origin_x_px] = t1:32
                mem32[outp + pstate.OutputSlot.origin_y_px] = t1:32
                mem32[outp + pstate.OutputSlot.width_px] = cur_x:32
                mem32[outp + pstate.OutputSlot.height_px] = max_h:32
                t1:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                mem32[outp + pstate.OutputSlot.stride_bytes] = t1:32
                t1 = 1
                mem32[outp + pstate.OutputSlot.enabled] = t1:32
                t1 = mem64[t0 + pstate.CompositorState.scanout_vmo]
                mem64[outp + pstate.OutputSlot.scanout_vmo] = t1
                t1 = mem64[t0 + pstate.CompositorState.scanout_va]
                mem64[outp + pstate.OutputSlot.scanout_va] = t1
                t1 = mem64[t0 + pstate.CompositorState.scanout_bytes]
                mem64[outp + pstate.OutputSlot.scanout_bytes] = t1
                t1 = mem64[t0 + pstate.CompositorState.scanout_backing_id]
                mem64[outp + pstate.OutputSlot.scanout_backing_id] = t1

                // 2. Query DEV_OP_DISPLAY_OUTPUTS for hardware cursor capability & secondary outputs
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_DISPLAY_OUTPUTS
                addr @a3, out_info_buf
                a4 = devt.DISP_MAX_OUTPUTS
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                ocnt := r0
                if ocnt >=u 1 then
                    addr @infop, out_info_buf
                    t0:32 = mem32[infop + devt.DisplayOutputInfo.flags]
                    t0 &= devt.DISP_OUT_F_HW_CURSOR
                    addr @t1, pstate.comp
                    if t0 ~= 0 then
                        a0 = 1
                        mem32[t1 + pstate.CompositorState.hw_cursor_caps] = a0:32
                        movi @a0, 0xFFFFFFFF
                        mem32[t1 + pstate.CompositorState.hw_cursor_uploaded_kind] = a0:32
                    else
                        a0 = 0
                        mem32[t1 + pstate.CompositorState.hw_cursor_caps] = a0:32
                    end
                end
                if ocnt <=u 1 then
                    goto .done
                end
                if ocnt >u devt.DISP_MAX_OUTPUTS then
                    ocnt = devt.DISP_MAX_OUTPUTS
                end

                // 3. Provision each enabled secondary output k = 1..ocnt-1 horizontally at (cur_x, 0)
                k = 1
                while k <u ocnt do
                    infop := k
                    movi @t0, devt.DisplayOutputInfo.SIZE
                    infop *= t0
                    addr @t0, out_info_buf
                    infop += t0

                    t0:32 = mem32[infop + devt.DisplayOutputInfo.flags]
                    t0 &= devt.OUT_F_ENABLED
                    if t0 == 0 then
                        goto .next_k
                    end

                    a0:32 = mem32[infop + devt.DisplayOutputInfo.width_px]
                    a1:32 = mem32[infop + devt.DisplayOutputInfo.height_px]
                    movi @t0, 640
                    if a0 <u t0 then
                        goto .next_k
                    end
                    movi @t0, 480
                    if a1 <u t0 then
                        goto .next_k
                    end
                    movi @t0, 7680
                    if a0 >u t0 then
                        goto .next_k
                    end
                    movi @t0, 4320
                    if a1 >u t0 then
                        goto .next_k
                    end
                    mem64[stack + frame.ow] = a0
                    mem64[stack + frame.oh] = a1

                    t0 := a0
                    t0 <<= 2
                    mem64[stack + frame.stride] = t0
                    t0 *= a1
                    t0 += 4095
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    mem64[stack + frame.bytes] = t0

                    a0 := t0
                    invoke rt.alloc_rw_vmo
                    if r0 == 0 then
                        goto .next_k
                    end
                    mem64[stack + frame.sva] = r0
                    mem64[stack + frame.svmo] = r1

                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, pstate.HANDLE_DISPLAY
                    a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                    a3 = mem64[stack + frame.svmo]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = mem64[stack + frame.svmo]
                        a1 = mem64[stack + frame.sva]
                        a2 = mem64[stack + frame.bytes]
                        invoke rt.free_vmo
                        goto .next_k
                    end

                    outp := k
                    movi @t0, pstate.OutputSlot.SIZE
                    outp *= t0
                    addr @t0, pstate.comp
                    outp += t0
                    outp += pstate.CompositorState.outputs

                    mem32[outp + pstate.OutputSlot.origin_x_px] = cur_x:32
                    t1 = 0
                    mem32[outp + pstate.OutputSlot.origin_y_px] = t1:32
                    t1 = mem64[stack + frame.ow]
                    mem32[outp + pstate.OutputSlot.width_px] = t1:32
                    t1 = mem64[stack + frame.oh]
                    mem32[outp + pstate.OutputSlot.height_px] = t1:32
                    t1 = mem64[stack + frame.stride]
                    mem32[outp + pstate.OutputSlot.stride_bytes] = t1:32
                    t1 = 1
                    mem32[outp + pstate.OutputSlot.enabled] = t1:32
                    t1 = mem64[stack + frame.svmo]
                    mem64[outp + pstate.OutputSlot.scanout_vmo] = t1
                    t1 = mem64[stack + frame.sva]
                    mem64[outp + pstate.OutputSlot.scanout_va] = t1
                    t1 = mem64[stack + frame.bytes]
                    mem64[outp + pstate.OutputSlot.scanout_bytes] = t1
                    mem64[outp + pstate.OutputSlot.scanout_backing_id] = r0

                    t1 = mem64[stack + frame.ow]
                    cur_x += t1
                    t1 = mem64[stack + frame.oh]
                    if t1 >u max_h then
                        max_h := t1
                    end
                    addr @t0, pstate.comp
                    t1 := k
                    t1 += 1
                    mem32[t0 + pstate.CompositorState.output_count] = t1:32
                    mem32[t0 + pstate.CompositorState.desktop_w_px] = cur_x:32
                    mem32[t0 + pstate.CompositorState.desktop_h_px] = max_h:32

                .next_k:
                    k += 1
                end
            .done:
            end
            ret
        end

    // probe_display_edid() — queries DEV_OP_DISPLAY_EDID, parses via std/display/edid.asm,
    // computes physical PPI & honest auto-Retina scale (unless explicitly overridden), and logs telemetry.
    align 4
    probe_display_edid:
        do
            let pw @ abi.s0, ph @ abi.s1, rmhz @ abi.s2, ppi_v @ abi.s3, mlen @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // Clear prior EDID telemetry
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.edid_flags] = t1:32
                mem32[t0 + pstate.CompositorState.refresh_mhz] = t1:32
                mem32[t0 + pstate.CompositorState.phys_w_mm] = t1:32
                mem32[t0 + pstate.CompositorState.phys_h_mm] = t1:32
                mem32[t0 + pstate.CompositorState.ppi] = t1:32
                mem32[t0 + pstate.CompositorState.model_len] = t1:32
                mem8[t0 + pstate.CompositorState.model] = t1

                // Query raw EDID bytes from Display endpoint
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_DISPLAY_EDID
                addr @a3, edid_raw_buf
                a4 = 256
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .auto_scale
                end
                if r0 <u 128 then
                    goto .auto_scale
                end
                a1 := r0
                if a1 >u 256 then
                    a1 = 256
                end

                // Parse EDID 1.4 / CEA-861 / DisplayID 2.0 via std/display/edid.asm
                addr @a0, edid_raw_buf
                addr @a2, edid_info_buf
                addr @a3, edid_mode0_buf
                a4 = 1
                invoke edid.parse
                if r0 == 0 then
                    goto .auto_scale
                end

                // Extract physical dimensions (mm) and preferred/first mode refresh rate (mHz)
                addr @t0, edid_info_buf
                pw = mem16[t0 + edid.EdidInfo.width_mm]
                ph = mem16[t0 + edid.EdidInfo.height_mm]
                rmhz:32 = mem32[t0 + edid.EdidInfo.pref_mode + edid.EdidMode.refresh_mhz]
                if rmhz == 0 then
                    t1:32 = mem32[t0 + edid.EdidInfo.mode_count]
                    if t1:32 ~= 0 then
                        addr @t1, edid_mode0_buf
                        rmhz:32 = mem32[t1 + edid.EdidMode.refresh_mhz]
                    end
                end

                // Compute honest physical PPI = (screen_w * 254 + phys_w_mm * 5) / (phys_w_mm * 10)
                ppi_v = 0
                if pw >u 0 then
                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                    movi @t1, 254
                    a0 *= t1
                    t1 := pw
                    a2 = 5
                    t1 *= a2
                    a0 += t1
                    a1 := pw
                    a2 = 10
                    a1 *= a2
                    invoke math.divide_unsigned_64
                    ppi_v := r0
                end

                // Copy monitor name (edid.name if non-empty, else 3-letter PNP mfg_id)
                addr @t0, edid_info_buf
                a1 = mem8[t0 + edid.EdidInfo.name]
                if a1 ~= 0 then
                    a0 := t0
                    a0 += edid.EdidInfo.name
                    a2 = 13
                else
                    a0 := t0
                    a0 += edid.EdidInfo.mfg_id
                    a2 = 3
                end
                addr @a1, pstate.comp
                a1 += pstate.CompositorState.model
                mlen = 0
                while mlen <u a2 do
                    t1 = mem8[a0 + mlen]
                    if t1 == 0 then
                        break
                    end
                    mem8[a1 + mlen] = t1
                    mlen += 1
                end
                t1 = 0
                mem8[a1 + mlen] = t1

                // Store parsed telemetry into CompositorState
                addr @t0, pstate.comp
                t1 = proto.DISPLAY_FLAG_HAS_EDID
                mem32[t0 + pstate.CompositorState.edid_flags] = t1:32
                mem32[t0 + pstate.CompositorState.refresh_mhz] = rmhz:32
                mem32[t0 + pstate.CompositorState.phys_w_mm] = pw:32
                mem32[t0 + pstate.CompositorState.phys_h_mm] = ph:32
                mem32[t0 + pstate.CompositorState.ppi] = ppi_v:32
                mem32[t0 + pstate.CompositorState.model_len] = mlen:32

                // Log `[porygon] edid model=<name> mm=<w>x<h> hz=<hz> ppi=<ppi>\n`
                addr @a0, str_edid_pfx
                invoke pstate.log_cstr
                addr @a0, pstate.comp
                a0 += pstate.CompositorState.model
                a1 := mlen
                invoke pstate.log_bytes
                addr @a0, str_mm_eq
                invoke pstate.log_cstr
                a0 := pw
                invoke pstate.log_u64_dec
                addr @a0, str_x
                invoke pstate.log_cstr
                a0 := ph
                invoke pstate.log_u64_dec
                addr @a0, str_hz_eq
                invoke pstate.log_cstr
                if rmhz >u 0 then
                    a0 := rmhz
                    a0 += 500
                    movi @a1, 1000
                    invoke math.divide_unsigned_64
                    a0 := r0
                else
                    a0 = 0
                end
                invoke pstate.log_u64_dec
                addr @a0, str_ppi_eq
                invoke pstate.log_cstr
                a0 := ppi_v
                invoke pstate.log_u64_dec
                addr @a0, str_nl
                invoke pstate.log_cstr

            .auto_scale:
                // Honest physical-DPI auto-Retina scale unless user/Emerald explicitly overrode scale
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.scale_override]
                if t1:32 == 0 then
                    a0:32 = mem32[t0 + pstate.CompositorState.ppi]
                    a1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                    movi @t1, math.SCALE_ONE
                    if a0:32 >=u 170 then
                        movi @t1, 2 * math.SCALE_ONE
                    else
                        movi @a2, 2400
                        if a1:32 >=u a2:32 then
                            movi @t1, 2 * math.SCALE_ONE
                        elseif a0:32 >=u 135 then
                            movi @t1, 98304
                        end
                    end
                    mem32[t0 + pstate.CompositorState.scale_q16] = t1:32
                end
            end
            ret
        end

    // broadcast_display_info() — sends SHELL_DISPLAY_INFO (DisplayInfoMsg) over HANDLE_SHELL to Emerald
    align 4
    broadcast_display_info:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, align 16
                addr @a0, disp_info_tx
                a1 = proto.DisplayInfoMsg.SIZE
                invoke mem.zero

                addr @a0, disp_info_tx
                t1 = proto.SHELL_DISPLAY_INFO
                mem16[a0 + proto.Header.kind] = t1
                t1 = 0
                mem16[a0 + proto.Header.flags] = t1
                t1 = proto.DisplayInfoMsg.SIZE
                mem32[a0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[a0 + proto.Header.serial] = t1:32
                mem32[a0 + proto.Header.aux] = t1:32

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                mem32[a0 + proto.DisplayInfoMsg.width_px] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                mem32[a0 + proto.DisplayInfoMsg.height_px] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.refresh_mhz]
                mem32[a0 + proto.DisplayInfoMsg.refresh_mhz] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.phys_w_mm]
                mem32[a0 + proto.DisplayInfoMsg.phys_w_mm] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.phys_h_mm]
                mem32[a0 + proto.DisplayInfoMsg.phys_h_mm] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.ppi]
                mem32[a0 + proto.DisplayInfoMsg.ppi] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.edid_flags]
                mem32[a0 + proto.DisplayInfoMsg.flags] = t1:32

                a2:32 = mem32[t0 + pstate.CompositorState.model_len]
                if a2:32 >u 31 then
                    a2 = 31
                end
                mem32[a0 + proto.DisplayInfoMsg.model_len] = a2:32
                a0 += proto.DisplayInfoMsg.model
                a1 := t0
                a1 += pstate.CompositorState.model
                invoke mem.copy

                movi @a0, pstate.HANDLE_SHELL
                addr @a1, disp_info_tx
                a2 = proto.DisplayInfoMsg.SIZE
                invoke pstate.send_channel_bytes
            end
            ret
        end

    // init_optional_handles() — probes Serial, Input, Shell, Assets handles & binds to Port
    align 4
    init_optional_handles:
        do
            let ava @ abi.s0, asz @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                // 1. Optional serial ByteStream (Slot 7)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_SERIAL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, pstate.comp
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.has_serial] = t1:32
                    end
                end

                // 2. Create single master Port (cap = 64)
                a0 = sc.SYS_PORT_CREATE
                movi @a1, pstate.HANDLE_SELF_JOB
                a2 = ipc.PORT_MAX_CQ
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, pstate.comp
                    mem64[t0 + pstate.CompositorState.port_h] = r0

                    // Bind HANDLE_DISPLAY for live VirtIO-GPU display hotplug / resize events
                    a1 := r0
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, pstate.HANDLE_DISPLAY
                    a3 = ipc.SIG_READABLE
                    a4 = pstate.KEY_DISPLAY
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // 3. Optional DEV_KIND_INPUT (Slot 4)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_INPUT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_DEVICE then
                        a0 = sc.SYS_DEV_LEASE_ACQUIRE
                        movi @a1, pstate.HANDLE_INPUT
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            a0 = sc.SYS_PORT_BIND
                            addr @t0, pstate.comp
                            a1 = mem64[t0 + pstate.CompositorState.port_h]
                            movi @a2, pstate.HANDLE_INPUT
                            a3 = ipc.SIG_READABLE
                            a4 = pstate.KEY_INPUT
                            a5 = 0
                            invoke usys.u_syscall5
                            addr @t0, pstate.comp
                            t1 = 1
                            mem32[t0 + pstate.CompositorState.has_input] = t1:32
                        end
                    end
                end

                // 4. Optional ShellControl ChannelEnd (Slot 5)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_SHELL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_CHANNEL_END then
                        a0 = sc.SYS_PORT_BIND
                        addr @t0, pstate.comp
                        a1 = mem64[t0 + pstate.CompositorState.port_h]
                        movi @a2, pstate.HANDLE_SHELL
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 = pstate.KEY_SHELL
                        a5 = 0
                        invoke usys.u_syscall5
                        addr @t0, pstate.comp
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.has_shell] = t1:32
                    end
                end

                // 5. Optional Assets GRD1 VmObj (Slot 6) via shared rt.map_ro_asset_vmo
                movi @a0, pstate.HANDLE_ASSETS
                movi @a1, rt.MAGIC_GRD1
                a2 = st.Grd1Header.SIZE
                a3 = 0
                invoke rt.map_ro_asset_vmo
                if r0 ~= 0 then
                    addr @t0, pstate.comp
                    mem64[t0 + pstate.CompositorState.assets_va] = r0
                    mem64[t0 + pstate.CompositorState.assets_bytes] = r1
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.has_assets] = t1:32
                end
            end
            ret
        end

    // relayout_all_surfaces() — recomputes logical screen & work area, repositions panels and windows,
    // broadcasts EVENT_CONFIGURED to all open surfaces, updates cursor if scale changed & marks full repaint.
    align 4
    relayout_all_surfaces:
        do
            let log_w @ abi.s0, log_h @ abi.s1, i @ abi.s2, slotp @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                // 1. Recompute logical screen dimensions & usable work area
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.px_to_pt
                log_w := r0
                if log_w <s 64 then
                    log_w = 64
                end

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.px_to_pt
                log_h := r0
                if log_h <s 64 then
                    log_h = 64
                end

                // 1a. Promote any staged geometry & clear resize_settle BEFORE recompute_work_area
                //     so maximized/tiled ROLE_WINDOWs receive the updated work area!
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.pend_geom_ready]
                            if t0:32 ~= 0 then
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_x]
                                mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_y]
                                mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_w]
                                mem32[slotp + pstate.SurfaceSlot.width] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_h]
                                mem32[slotp + pstate.SurfaceSlot.height] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_excl_zone]
                                mem32[slotp + pstate.SurfaceSlot.exclusive_zone] = t1:32
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.pend_has_sflags]
                                if t0:32 ~= 0 then
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_sflags]
                                    mem32[slotp + pstate.SurfaceSlot.surface_flags] = t1:32
                                end
                                t1 = 0
                                mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                                mem32[slotp + pstate.SurfaceSlot.pend_has_sflags] = t1:32
                            end
                            t1 = 0
                            mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                        end
                    end
                    i += 1
                end

                invoke pstate.recompute_work_area

                // 2. Relayout every open surface (in_use >= 2) and send EVENT_CONFIGURED
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                        if t0:32 == proto.ROLE_PANEL then
                            a4:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                            if a4:32 == proto.ANCHOR_TOP then
                                t1 = 0
                                mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                                mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                                mem32[slotp + pstate.SurfaceSlot.width] = log_w:32
                            elseif a4:32 == proto.ANCHOR_BOTTOM then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                if t0 <u log_w then
                                    t1 := log_w
                                    t1 -= t0
                                    t1 >>= 1
                                else
                                    t1 = 0
                                    mem32[slotp + pstate.SurfaceSlot.width] = log_w:32
                                end
                                mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                t1 := log_h
                                if t1 >u t0 then
                                    t1 -= t0
                                else
                                    t1 = 0
                                end
                                mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                            else
                                // ANCHOR_OVERLAY centered horizontally & vertically
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                t1 := log_w
                                if t1 >u t0 then
                                    t1 -= t0
                                    t1 >>= 1
                                else
                                    t1 = 0
                                end
                                mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                t1 := log_h
                                if t1 >u t0 then
                                    t1 -= t0
                                    t1 >>= 1
                                else
                                    t1 = 0
                                end
                                mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                            end
                        elseif t0:32 == proto.ROLE_WINDOW then
                            a4:32 = mem32[slotp + pstate.SurfaceSlot.states]
                            t0 := a4
                            t0 &= proto.STATE_MAXIMIZED
                            if t0 ~= 0 then
                                addr @t1, pstate.comp
                                a0:32 = mem32[t1 + pstate.CompositorState.work_x]
                                mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                a0:32 = mem32[t1 + pstate.CompositorState.work_y]
                                mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                                a0:32 = mem32[t1 + pstate.CompositorState.work_w]
                                mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                                a0:32 = mem32[t1 + pstate.CompositorState.work_h]
                                mem32[slotp + pstate.SurfaceSlot.height] = a0:32
                            else
                                t0 := a4
                                t0 &= proto.STATE_TILED_LEFT
                                if t0 ~= 0 then
                                    addr @t1, pstate.comp
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_x]
                                    mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_y]
                                    mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_w]
                                    a0 >>= 1
                                    mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_h]
                                    mem32[slotp + pstate.SurfaceSlot.height] = a0:32
                                else
                                    t0 := a4
                                    t0 &= proto.STATE_TILED_RIGHT
                                    if t0 ~= 0 then
                                        addr @t1, pstate.comp
                                        a0:32 = mem32[t1 + pstate.CompositorState.work_x]
                                        a1:32 = mem32[t1 + pstate.CompositorState.work_w]
                                        a2 := a1
                                        a2 >>= 1
                                        a0 += a2
                                        a1 -= a2
                                        mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                        a0:32 = mem32[t1 + pstate.CompositorState.work_y]
                                        mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                                        mem32[slotp + pstate.SurfaceSlot.width] = a1:32
                                        a0:32 = mem32[t1 + pstate.CompositorState.work_h]
                                        mem32[slotp + pstate.SurfaceSlot.height] = a0:32
                                    else
                                        // Normal floating window: Contract C5 reachable titlebar clamp
                                        a0 := slotp
                                        invoke pstate.clamp_window_to_work_area
                                    end
                                end
                            end
                        elseif t0:32 == proto.ROLE_DIALOG then
                            a0 := slotp
                            invoke pstate.clamp_window_to_work_area
                        end

                        a0 := slotp
                        invoke pstate.send_configure
                        end
                    end
                    i += 1
                end

                // 3. Re-render cursor if scale changed & mark full repaint
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a1:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_scale]
                if a0:32 ~= a1:32 then
                    invoke comp.render_cursor_bitmap
                end
                invoke pstate.mark_full_repaint
            end
            ret
        end

    // handle_display_resize() — handles live VirtIO-GPU HANDLE_DISPLAY hotplug resize events
    // Defers cleanly if a scanout present is currently in flight; tears down old scanout & wallpaper
    // before allocating new buffers so Job memory quota never spikes; falls back to (old_w, old_h) on error.
    align 4
    handle_display_resize:
        do
            let new_w @ abi.s0, new_h @ abi.s1, old_w @ abi.s2, old_h @ abi.s3, new_scan_va @ abi.s4, new_scan_vmo @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.present_in_flight]
            if t1:32 ~= 0 then
                t1 = 1
                mem32[t0 + pstate.CompositorState.resize_pending] = t1:32
                ret
            end
            t1 = 0
            mem32[t0 + pstate.CompositorState.resize_pending] = t1:32

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fb_bytes: u64, stride: u64, new_bid: u64, new_wp_va: u64, new_wp_vmo: u64, old_bid: u64, old_svmo: u64, old_sva: u64, old_sbytes: u64, old_wvmo: u64, old_wva: u64, old_wbytes: u64), align 16
                // 1. Query updated native display geometry
                a0 = sc.SYS_DEV_QUERY
                movi @a1, pstate.HANDLE_DISPLAY
                addr @a2, dev_info_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                addr @t0, dev_info_buf
                new_w:32 = mem32[t0 + devt.DevInfo.block_bytes]
                new_h:32 = mem32[t0 + devt.DevInfo.aux0]
                movi @t0, 640
                if new_w <u t0 then
                    goto .done
                end
                movi @t0, 480
                if new_h <u t0 then
                    goto .done
                end
                movi @t0, 7680
                if new_w >u t0 then
                    goto .done
                end
                movi @t0, 4320
                if new_h >u t0 then
                    goto .done
                end

                addr @t0, pstate.comp
                old_w:32 = mem32[t0 + pstate.CompositorState.screen_w]
                old_h:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if new_w:32 == old_w:32 then
                    if new_h:32 == old_h:32 then
                        goto .done
                    end
                end

                // 2. Release only optional/recreatable caches first; keep live scanout + wallpaper intact
                //    until all replacement VMOs & Display backing are allocated (OOM-safe atomic swap!).
                a0 = anim.PROP_WALLPAPER_FADE
                invoke anim.cancel_prop
                addr @t0, pstate.comp
                t1 = 255
                mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = t1:32
                invoke pstate.release_wallpaper_prev
                invoke pstate.release_overview_blur

                // 3. Allocate new scanout VMO, import backing, allocate new wallpaper VMO, and modeset BEFORE freeing old!
                new_scan_va = 0
                new_scan_vmo = 0
                t0 = 0
                mem64[stack + frame.new_bid] = t0
                mem64[stack + frame.new_wp_va] = t0
                mem64[stack + frame.new_wp_vmo] = t0

                t0 := new_w
                t0 <<= 2
                mem64[stack + frame.stride] = t0
                t0 *= new_h
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.fb_bytes] = t0

                a0 = mem64[stack + frame.fb_bytes]
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .mode_failed
                end
                new_scan_va := r0
                new_scan_vmo := r1

                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                a3 := new_scan_vmo
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .mode_failed
                end
                mem64[stack + frame.new_bid] = r0

                a0 = mem64[stack + frame.fb_bytes]
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .mode_failed
                end
                mem64[stack + frame.new_wp_va] = r0
                mem64[stack + frame.new_wp_vmo] = r1

                a0 := new_w
                a1 := new_h
                invoke try_modeset
                if r0 == 0 then
                    goto .mode_failed
                end

                // 4. Atomic swap: stash old handles, commit new display geometry & buffers, then free old!
                addr @t0, pstate.comp
                t1 = mem64[t0 + pstate.CompositorState.scanout_backing_id]
                mem64[stack + frame.old_bid] = t1
                t1 = mem64[t0 + pstate.CompositorState.scanout_vmo]
                mem64[stack + frame.old_svmo] = t1
                t1 = mem64[t0 + pstate.CompositorState.scanout_va]
                mem64[stack + frame.old_sva] = t1
                t1 = mem64[t0 + pstate.CompositorState.scanout_bytes]
                mem64[stack + frame.old_sbytes] = t1
                t1 = mem64[t0 + pstate.CompositorState.wallpaper_vmo]
                mem64[stack + frame.old_wvmo] = t1
                t1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                mem64[stack + frame.old_wva] = t1
                t1 = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
                mem64[stack + frame.old_wbytes] = t1

                t1 = 0
                mem32[t0 + pstate.CompositorState.wallpaper_loaded] = t1:32
                t1 = mem64[stack + frame.new_wp_va]
                mem64[t0 + pstate.CompositorState.wallpaper_va] = t1
                t1 = mem64[stack + frame.new_wp_vmo]
                mem64[t0 + pstate.CompositorState.wallpaper_vmo] = t1
                mem64[t0 + pstate.CompositorState.scanout_va] = new_scan_va
                mem64[t0 + pstate.CompositorState.scanout_vmo] = new_scan_vmo
                t1 = mem64[stack + frame.new_bid]
                mem64[t0 + pstate.CompositorState.scanout_backing_id] = t1
                t1 = mem64[stack + frame.fb_bytes]
                mem64[t0 + pstate.CompositorState.scanout_bytes] = t1
                mem64[t0 + pstate.CompositorState.wallpaper_bytes] = t1
                t1 = mem64[stack + frame.stride]
                mem32[t0 + pstate.CompositorState.screen_stride_bytes] = t1:32
                mem32[t0 + pstate.CompositorState.screen_w] = new_w:32
                mem32[t0 + pstate.CompositorState.screen_h] = new_h:32

                // Release replaced old backing & VMOs now that new scanout is live
                a3 = mem64[stack + frame.old_bid]
                if a3 ~= 0 then
                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, pstate.HANDLE_DISPLAY
                    a2 = devt.DEV_OP_PRESENT_RELEASE_BACKING
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                a0 = mem64[stack + frame.old_svmo]
                a1 = mem64[stack + frame.old_sva]
                a2 = mem64[stack + frame.old_sbytes]
                invoke rt.free_vmo
                a0 = mem64[stack + frame.old_wvmo]
                a1 = mem64[stack + frame.old_wva]
                a2 = mem64[stack + frame.old_wbytes]
                invoke rt.free_vmo

                addr @t0, pstate.comp
                // Keep OutputSlot[0] mirrored with primary scanout geometry & backing
                a0 := t0
                a0 += pstate.CompositorState.outputs
                mem32[a0 + pstate.OutputSlot.width_px] = new_w:32
                mem32[a0 + pstate.OutputSlot.height_px] = new_h:32
                t1 = mem64[stack + frame.stride]
                mem32[a0 + pstate.OutputSlot.stride_bytes] = t1:32
                mem64[a0 + pstate.OutputSlot.scanout_vmo] = new_scan_vmo
                mem64[a0 + pstate.OutputSlot.scanout_va] = new_scan_va
                t1 = mem64[stack + frame.fb_bytes]
                mem64[a0 + pstate.OutputSlot.scanout_bytes] = t1
                t1 = mem64[stack + frame.new_bid]
                mem64[a0 + pstate.OutputSlot.scanout_backing_id] = t1
                // Recompute horizontal virtual desktop layout across ALL outputs so OutputSlot[1..N-1] never overlap
                a2 := new_w                             // cur_x = OutputSlot[0].width_px
                a3 := new_h                             // max_h = OutputSlot[0].height_px
                a4:32 = mem32[t0 + pstate.CompositorState.output_count]
                if a4 >u devt.DISP_MAX_OUTPUTS then
                    a4 = devt.DISP_MAX_OUTPUTS
                end
                a1 = 1
                while a1 <u a4 do
                    a5 := a1
                    movi @t1, pstate.OutputSlot.SIZE
                    a5 *= t1
                    a5 += t0
                    a5 += pstate.CompositorState.outputs
                    t1:32 = mem32[a5 + pstate.OutputSlot.enabled]
                    if t1:32 ~= 0 then
                        mem32[a5 + pstate.OutputSlot.origin_x_px] = a2:32
                        t1 = 0
                        mem32[a5 + pstate.OutputSlot.origin_y_px] = t1:32
                        t1:32 = mem32[a5 + pstate.OutputSlot.width_px]
                        a2 += t1
                        t1:32 = mem32[a5 + pstate.OutputSlot.height_px]
                        if t1:32 >u a3:32 then
                            a3:32 := t1:32
                        end
                    end
                    a1 += 1
                end
                mem32[t0 + pstate.CompositorState.desktop_w_px] = a2:32
                mem32[t0 + pstate.CompositorState.desktop_h_px] = a3:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.cursor_drawn_valid] = t1:32
                mem64[t0 + pstate.CompositorState.last_present_ns] = t1

                a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                if a0 <s 0 then
                    a0 = 0
                end
                a1 := a2
                a1 -= 1
                if a0 >s a1 then
                    a0 := a1
                end
                mem32[t0 + pstate.CompositorState.pointer_px_x] = a0:32

                a0 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                if a0 <s 0 then
                    a0 = 0
                end
                a1 := a3
                a1 -= 1
                if a0 >s a1 then
                    a0 := a1
                end
                mem32[t0 + pstate.CompositorState.pointer_px_y] = a0:32

                // 5. Probe updated EDID, reload active wallpaper, relayout all surfaces, broadcast display info, log resize beacon & force full repaint
                invoke probe_display_edid
                invoke comp.reload_active_wallpaper
                invoke relayout_all_surfaces
                invoke broadcast_display_info

                addr @a0, str_resized_pfx
                invoke pstate.log_cstr
                a0 := new_w
                invoke pstate.log_u64_dec
                addr @a0, str_x
                invoke pstate.log_cstr
                a0 := new_h
                invoke pstate.log_u64_dec
                addr @a0, str_nl
                invoke pstate.log_cstr

                invoke pstate.mark_full_repaint
                invoke remote_send_scanout_attach
                goto .done

            .mode_failed:
                // Clean up only the partially-allocated NEW buffers; live old scanout + wallpaper remain 100% intact!
                a0 = mem64[stack + frame.new_wp_vmo]
                if a0 ~= 0 then
                    a1 = mem64[stack + frame.new_wp_va]
                    a2 = mem64[stack + frame.fb_bytes]
                    invoke rt.free_vmo
                end
                a3 = mem64[stack + frame.new_bid]
                if a3 ~= 0 then
                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, pstate.HANDLE_DISPLAY
                    a2 = devt.DEV_OP_PRESENT_RELEASE_BACKING
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if new_scan_vmo ~= 0 then
                    a0 := new_scan_vmo
                    a1 := new_scan_va
                    a2 = mem64[stack + frame.fb_bytes]
                    invoke rt.free_vmo
                end
            .done:
            end
            ret
        end

    // handle_shell_messages() — drains privileged ShellControl messages from HANDLE_SHELL
    align 4
    handle_shell_messages:
        do
            let blen @ abi.s0, kind @ abi.s1, rxh @ abi.s2, i @ abi.s3, slotp @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(font_hdr: u8[proto.Header.SIZE]), align 16
            .loop:
                movi @a0, pstate.HANDLE_SHELL
                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke window.receive_event
                if r1 ~= err.OK then
                    goto .done
                end
                blen := r0
                addr @t0, rx_handle_buf
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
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
                end

                addr @t0, rx_msg_buf
                kind = mem16[t0 + proto.Header.kind]

                match kind
                when proto.SHELL_ADD_CLIENT then
                    if rxh == 0 then
                        goto .loop
                    end
                    // Allocate free SurfaceSlot; if all occupied, reclaim a closing-ghost slot cleanly
                    i = 0
                    while i <u pstate.MAX_SURFACES do
                        a0 := i
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 == 0 then
                            // Bind new client ChannelEnd to Porygon's single Port FIRST (check ERR_QUOTA!)
                            a0 = sc.SYS_PORT_BIND
                            addr @t0, pstate.comp
                            a1 = mem64[t0 + pstate.CompositorState.port_h]
                            a2 := rxh
                            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                            a4 := i
                            a4 += pstate.KEY_CLIENT_BASE
                            a5 = 0
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                t1 = 1
                                mem32[slotp + pstate.SurfaceSlot.in_use] = t1:32
                                mem64[slotp + pstate.SurfaceSlot.channel] = rxh
                                addr @t0, pstate.comp
                                a0:32 = mem32[t0 + pstate.CompositorState.next_client_group_id]
                                a1 := a0
                                a1 += 1
                                mem32[t0 + pstate.CompositorState.next_client_group_id] = a1:32
                                t0 := i
                                t0 <<= 2
                                addr @t1, pstate.surface_group
                                mem32[t1 + t0] = a0:32
                                a1 = 0
                                addr @t1, pstate.surface_client_created
                                mem32[t1 + t0] = a1:32
                                addr @t1, rx_msg_buf
                                a1:32 = mem32[t1 + proto.Header.aux]
                                a1 &= proto.SHELL_CLIENT_FLAG_PANEL
                                addr @t1, pstate.surface_allow_panel
                                mem32[t1 + t0] = a1:32
                                a1 = 0
                                addr @t1, pstate.surface_menu_len
                                mem32[t1 + t0] = a1:32
                                addr @t1, pstate.surface_menu_gen
                                mem32[t1 + t0] = a1:32
                                addr @t1, pstate.surface_blur_sigma
                                mem16[t1 + i * 2] = a1
                                addr @t1, pstate.surface_blur_sat_q8
                                mem16[t1 + i * 2] = a1
                                addr @t1, pstate.surface_blur_bri_q8
                                mem16[t1 + i * 2] = a1
                                a0 := i
                                invoke pstate.free_backdrop_cache
                                a0 := i
                                invoke pstate.clear_blur_subrect
                                rxh = 0
                            end
                            break
                        end
                        i += 1
                    end
                    if rxh ~= 0 then
                        i = 0
                        while i <u pstate.MAX_SURFACES do
                            a0 := i
                            invoke pstate.slot_ptr
                            slotp := r0
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t0:32 ~= 0 then
                                a0 := i
                                invoke anim.cancel_slot
                                a0 := i
                                invoke pstate.finalize_closing_surface
                                a0 = sc.SYS_PORT_BIND
                                addr @t0, pstate.comp
                                a1 = mem64[t0 + pstate.CompositorState.port_h]
                                a2 := rxh
                                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                                a4 := i
                                a4 += pstate.KEY_CLIENT_BASE
                                a5 = 0
                                invoke usys.u_syscall5
                                if r1 == err.OK then
                                    t1 = 1
                                    mem32[slotp + pstate.SurfaceSlot.in_use] = t1:32
                                    mem64[slotp + pstate.SurfaceSlot.channel] = rxh
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.next_client_group_id]
                                    a1 := a0
                                    a1 += 1
                                    mem32[t0 + pstate.CompositorState.next_client_group_id] = a1:32
                                    t0 := i
                                    t0 <<= 2
                                    addr @t1, pstate.surface_group
                                    mem32[t1 + t0] = a0:32
                                    a1 = 0
                                    addr @t1, pstate.surface_client_created
                                    mem32[t1 + t0] = a1:32
                                    addr @t1, rx_msg_buf
                                    a1:32 = mem32[t1 + proto.Header.aux]
                                    a1 &= proto.SHELL_CLIENT_FLAG_PANEL
                                    addr @t1, pstate.surface_allow_panel
                                    mem32[t1 + t0] = a1:32
                                    a1 = 0
                                    addr @t1, pstate.surface_menu_len
                                    mem32[t1 + t0] = a1:32
                                    addr @t1, pstate.surface_menu_gen
                                    mem32[t1 + t0] = a1:32
                                    addr @t1, pstate.surface_blur_sigma
                                    mem16[t1 + i * 2] = a1
                                    addr @t1, pstate.surface_blur_sat_q8
                                    mem16[t1 + i * 2] = a1
                                    addr @t1, pstate.surface_blur_bri_q8
                                    mem16[t1 + i * 2] = a1
                                    a0 := i
                                    invoke pstate.free_backdrop_cache
                                    a0 := i
                                    invoke pstate.clear_blur_subrect
                                    rxh = 0
                                end
                                break
                            end
                            i += 1
                        end
                    end
                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end

                when proto.SHELL_ACTIVATE_WINDOW then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .shell_after_switch
                    end
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke pstate.find_slot_by_id
                    if r0 >=s 0 then
                        i := r0
                        a0 := i
                        invoke pstate.slot_ptr
                        slotp := r0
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
                            mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
                            movi @t1, math.SCALE_ONE
                            mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32
                            blen = 0
                            while blen <u pstate.MAX_SURFACES do
                                a0 := blen
                                invoke pstate.slot_ptr
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                if t0:32 >=u 2 then
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                    if t0:32 == 0 then
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                        if t0:32 == proto.ROLE_WINDOW then
                                            a0 := r0
                                            invoke pstate.send_configure
                                        end
                                    end
                                end
                                blen += 1
                            end
                            invoke inp.update_dock_intellihide
                        end
                        addr @t0, pstate.comp
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                        t1:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                        if a0:32 ~= t1:32 then
                            invoke inp.switch_workspace
                        end
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        t0 &= proto.STATE_MINIMIZED
                        if t0 ~= 0 then
                            a0 := i
                            a1 = proto.REQUEST_RESTORE
                            invoke inp.apply_window_state
                        end
                        a0 := i
                        invoke inp.find_modal_dialog_for_slot
                        if r0 >=s 0 then
                            i := r0
                        end
                        a0 := i
                        invoke inp.set_focus
                        invoke pstate.mark_full_repaint
                        invoke pstate.broadcast_window_list
                    end

                when proto.SHELL_MINIMIZE_WINDOW then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .shell_after_switch
                    end
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke pstate.find_slot_by_id
                    if r0 >=s 0 then
                        a0 := r0
                        a1 = proto.REQUEST_MINIMIZE
                        invoke inp.apply_window_state
                    end

                when proto.SHELL_CLOSE_WINDOW then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .shell_after_switch
                    end
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke pstate.find_slot_by_id
                    if r0 >=s 0 then
                        a0 := r0
                        invoke pstate.slot_ptr
                        a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                        a1 = proto.EVENT_CLOSE_REQUESTED
                        a2 = 0
                        a3 = 0
                        invoke pstate.send_header
                    end

                when proto.SHELL_SWITCH_WORKSPACE then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .shell_after_switch
                    end
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke inp.switch_workspace

                when proto.SHELL_TOGGLE_OVERVIEW then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .shell_after_switch
                    end
                    invoke inp.toggle_overview
                    addr @a0, str_overview_pfx
                    invoke pstate.log_cstr
                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.overview_active]
                    invoke pstate.log_u64_dec
                    addr @a0, str_nl
                    invoke pstate.log_cstr

                when proto.SHELL_SET_APPEARANCE then
                    if blen >=u proto.AppearanceRequest.SIZE then
                        // Track whether theme or scale changed
                        i = 0               // bit0 = theme changed, bit1 = scale changed
                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.AppearanceRequest.theme]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1 <=u color.THEME_DARK then
                                addr @t1, pstate.comp
                                a2:32 = mem32[t1 + pstate.CompositorState.theme]
                                if a2:32 ~= a1:32 then
                                    mem32[t1 + pstate.CompositorState.theme] = a1:32
                                    i |= 1
                                end
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.AppearanceRequest.accent]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1 <u color.ACCENT_COUNT then
                                addr @t1, pstate.comp
                                a2:32 = mem32[t1 + pstate.CompositorState.accent]
                                if a2:32 ~= a1:32 then
                                    mem32[t1 + pstate.CompositorState.prev_accent] = a2:32
                                    mem32[t1 + pstate.CompositorState.accent] = a1:32
                                    i |= 4
                                end
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.AppearanceRequest.scale_q16]
                        if a1 ~= 0 then
                            movi @t0, 32768
                            if a1 <u t0 then
                                a1 := t0
                            end
                            movi @t0, 262144
                            if a1 >u t0 then
                                a1 := t0
                            end
                            addr @t1, pstate.comp
                            a2 = 1
                            mem32[t1 + pstate.CompositorState.scale_override] = a2:32
                            a2:32 = mem32[t1 + pstate.CompositorState.scale_q16]
                            if a2:32 ~= a1:32 then
                                mem32[t1 + pstate.CompositorState.scale_q16] = a1:32
                                i |= 2
                            end
                        end

                        a2 = 0              // reload_wp flag
                        t0 := i
                        t0 &= 1
                        if t0 ~= 0 then
                            addr @t1, pstate.comp
                            t0:32 = mem32[t1 + pstate.CompositorState.wallpaper_kind]
                            if t0:32 == 0 then
                                a2 = 1
                            elseif t0:32 == 3 then
                                a2 = 1
                            else
                                t0 = mem8[t1 + pstate.CompositorState.dim_wallpaper]
                                if t0 ~= 0 then
                                    a2 = 1
                                end
                            end
                        end
                        t0 := i
                        t0 &= 4
                        if t0 ~= 0 then
                            addr @t1, pstate.comp
                            t0:32 = mem32[t1 + pstate.CompositorState.wallpaper_kind]
                            if t0:32 == 3 then
                                a2 = 1
                            end
                        end
                        if a2 ~= 0 then
                            invoke comp.reload_active_wallpaper
                        end
                        t0 := i
                        t0 &= 4
                        if t0 ~= 0 then
                            a0 = anim.PROP_ACCENT_FADE
                            a1 = pstate.SLOT_NONE
                            a2 = 0
                            movi @a3, math.SCALE_ONE
                            movi @a4, anim.ANIM_ACCENT_FADE_NS
                            invoke anim.start
                        end
                        t0 := i
                        t0 &= 2
                        if t0 ~= 0 then
                            invoke relayout_all_surfaces
                        else
                            // Broadcast EVENT_CONFIGURED to EVERY open non-closing surface (theme/accent update)
                            i = 0
                            while i <u pstate.MAX_SURFACES do
                                a0 := i
                                invoke pstate.slot_ptr
                                slotp := r0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                if t0:32 >=u 2 then
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                    if t0:32 == 0 then
                                        a0 := slotp
                                        invoke pstate.send_configure
                                    end
                                end
                                i += 1
                            end
                        end

                        // Log appearance change beacon
                        addr @a0, str_appearance_pfx
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.theme]
                        invoke pstate.log_u64_dec
                        addr @a0, str_accent_eq
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.accent]
                        invoke pstate.log_u64_dec
                        addr @a0, str_scale_eq
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke pstate.log_u64_dec
                        addr @a0, str_nl
                        invoke pstate.log_cstr

                        invoke pstate.mark_full_repaint
                        invoke pstate.broadcast_window_list
                    end

                when proto.SHELL_SET_WALLPAPER then
                    addr @t0, rx_msg_buf
                    a2 = mem16[t0 + proto.Header.flags]
                    a2 &= 3
                    if a2 >u 2 then
                        a2 = 0
                    end
                    a1:32 = mem32[t0 + proto.Header.aux]
                    if rxh ~= 0 then
                        addr @t1, pstate.comp
                        mem8[t1 + pstate.CompositorState.wallpaper_fit] = a2
                        a0 := rxh
                        a2 = 1              // take_ownership = 1 (retains on success, closes on failure)
                        invoke comp.load_custom_wallpaper
                        rxh = 0
                    else
                        movi @t0, proto.WP_AUX_FIT_ONLY
                        if a1:32 == t0:32 then
                            addr @t1, pstate.comp
                            mem8[t1 + pstate.CompositorState.wallpaper_fit] = a2
                            invoke comp.reload_active_wallpaper
                            invoke pstate.mark_full_repaint
                        else
                            addr @t1, pstate.comp
                            mem8[t1 + pstate.CompositorState.wallpaper_fit] = a2
                            invoke pstate.release_custom_wp_vmo
                            addr @t0, rx_msg_buf
                            a1:32 = mem32[t0 + proto.Header.aux]
                            addr @t1, pstate.comp
                            movi @t0, proto.WP_AUX_SOLID_RGB_MASK
                            a0 := a1
                            a0 &= t0
                            if a0:32 == t0:32 then
                                a0 = 4
                                mem32[t1 + pstate.CompositorState.wallpaper_kind] = a0:32
                                mem32[t1 + pstate.CompositorState.wallpaper_solid_argb] = a1:32
                            elseif a1:32 == proto.WP_AUX_DAY then
                                a0 = 1
                                mem32[t1 + pstate.CompositorState.wallpaper_kind] = a0:32
                            elseif a1:32 == proto.WP_AUX_NIGHT then
                                a0 = 2
                                mem32[t1 + pstate.CompositorState.wallpaper_kind] = a0:32
                            elseif a1:32 == proto.WP_AUX_SOLID_ACCENT then
                                a0 = 3
                                mem32[t1 + pstate.CompositorState.wallpaper_kind] = a0:32
                            else
                                a0 = 0
                                mem32[t1 + pstate.CompositorState.wallpaper_kind] = a0:32
                            end
                            invoke comp.reload_active_wallpaper
                            invoke pstate.mark_full_repaint
                        end
                    end

                when proto.SHELL_SET_FONT then
                    if rxh ~= 0 then
                        a0 := rxh
                        invoke comp.apply_font_vmo
                        if r0 ~= 0 then
                            // Ownership transferred into pstate.comp.custom_font_vmo (retained with DUP|TRANSFER)
                            rxh = 0
                            addr @t0, pstate.comp
                            a1:32 = mem32[t0 + pstate.CompositorState.next_config_serial]
                            t1 := a1
                            t1 += 1
                            mem32[t0 + pstate.CompositorState.next_config_serial] = t1:32

                            addr_stack @t0, frame.font_hdr
                            t1 = proto.EVENT_FONT_CHANGED
                            mem16[t0 + proto.Header.kind] = t1
                            t1 = 0
                            mem16[t0 + proto.Header.flags] = t1
                            t1 = proto.Header.SIZE
                            mem32[t0 + proto.Header.size] = t1:32
                            mem32[t0 + proto.Header.serial] = a1:32
                            t1 = 0
                            mem32[t0 + proto.Header.aux] = t1:32

                            i = 0
                            while i <u pstate.MAX_SURFACES do
                                a0 := i
                                invoke pstate.slot_ptr
                                slotp := r0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                if t0:32 ~= 0 then
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                    if t0:32 == 0 then
                                        a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                        if a0 ~= 0 then
                                            addr_stack @a1, frame.font_hdr
                                            a2 = proto.Header.SIZE
                                            addr @t1, pstate.comp
                                            a3 = mem64[t1 + pstate.CompositorState.custom_font_vmo]
                                            invoke window.send_raw
                                        end
                                    end
                                end
                                i += 1
                            end

                            addr @a0, str_font_updated
                            invoke pstate.log_cstr
                        end
                    end

                when proto.SHELL_SET_PREFS then
                    if blen >=u proto.PrefsRequest.SIZE then
                        i = 0               // bit0 = night_light changed, bit1 = broadcast reduce_motion
                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.PrefsRequest.night_light]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1 >u 100 then
                                a1 = 100
                            end
                            addr @t1, pstate.comp
                            a2:32 = mem32[t1 + pstate.CompositorState.night_light]
                            if a2:32 ~= a1:32 then
                                mem32[t1 + pstate.CompositorState.night_light] = a1:32
                                i |= 1
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.PrefsRequest.hot_corners]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            addr @t1, pstate.comp
                            mem32[t1 + pstate.CompositorState.hot_corners] = a1:32
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.PrefsRequest.dock_intellihide]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            a1 &= 1
                            addr @t1, pstate.comp
                            mem32[t1 + pstate.CompositorState.dock_intellihide] = a1:32
                            invoke inp.update_dock_intellihide
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.PrefsRequest.natural_scroll]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1:32 ~= 0 then
                                a1 = 1
                            else
                                a1 = 0
                            end
                            addr @t1, pstate.comp
                            mem32[t1 + pstate.CompositorState.natural_scroll] = a1:32
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.PrefsRequest.reduce_motion]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1:32 ~= 0 then
                                a1 = 1
                            else
                                a1 = 0
                            end
                            addr @t1, pstate.comp
                            a2:32 = mem32[t1 + pstate.CompositorState.reduce_motion]
                            if a2:32 ~= a1:32 then
                                mem32[t1 + pstate.CompositorState.reduce_motion] = a1:32
                                i |= 2
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.PrefsRequest.text_scale]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1 >u 2 then
                                a1 = 2
                            end
                            addr @t1, pstate.comp
                            a2:32 = mem32[t1 + pstate.CompositorState.text_scale]
                            if a2:32 ~= a1:32 then
                                mem32[t1 + pstate.CompositorState.text_scale] = a1:32
                                i |= 2
                                a2:32 = mem32[t1 + pstate.CompositorState.overview_active]
                                t0:32 = mem32[t1 + pstate.CompositorState.alttab_active]
                                a2 |= t0
                                t0:32 = mem32[t1 + pstate.CompositorState.locked]
                                a2 |= t0
                                if a2:32 ~= 0 then
                                    i |= 1
                                end
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1 = mem16[a0 + proto.Header.flags]
                        t0 := a1
                        t0 &= proto.PREF_FLAG_DIM_VALID
                        if t0 ~= 0 then
                            a1 &= proto.PREF_FLAG_DIM_WALLPAPER
                            addr @t1, pstate.comp
                            a2 = mem8[t1 + pstate.CompositorState.dim_wallpaper]
                            if a2 ~= a1 then
                                mem8[t1 + pstate.CompositorState.dim_wallpaper] = a1
                                t0:32 = mem32[t1 + pstate.CompositorState.theme]
                                if t0:32 == color.THEME_DARK then
                                    invoke comp.reload_active_wallpaper
                                    i |= 1
                                end
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1 = mem16[a0 + proto.Header.flags]
                        t0 := a1
                        t0 &= proto.PREF_FLAG_WINCTRL_VALID
                        if t0 ~= 0 then
                            t0 := a1
                            t0 &= proto.PREF_FLAG_WINCTRL_RIGHT
                            if t0 ~= 0 then
                                a2 = 1
                            else
                                a2 = 0
                            end
                            t0 := a1
                            t0 &= proto.PREF_FLAG_WINCTRL_ORDER_MASK
                            t0 >>= proto.PREF_FLAG_WINCTRL_ORDER_SHIFT
                            if t0 >u 5 then
                                t0 = 0
                            end
                            addr @t1, pstate.comp
                            a1 = mem8[t1 + pstate.CompositorState.win_ctrl_side]
                            a0 = mem8[t1 + pstate.CompositorState.win_ctrl_order]
                            if a1 ~= a2 then
                                mem8[t1 + pstate.CompositorState.win_ctrl_side] = a2
                                mem8[t1 + pstate.CompositorState.win_ctrl_order] = t0
                                i |= 2
                            elseif a0 ~= t0 then
                                mem8[t1 + pstate.CompositorState.win_ctrl_side] = a2
                                mem8[t1 + pstate.CompositorState.win_ctrl_order] = t0
                                i |= 2
                            end
                        end

                        t0 := i
                        t0 &= 1
                        if t0 ~= 0 then
                            invoke pstate.mark_full_repaint
                        end

                        t0 := i
                        t0 &= 2
                        if t0 ~= 0 then
                            // Broadcast EVENT_CONFIGURED to every open surface so clients update CFG_FLAG_* (reduce_motion, text_scale)
                            i = 0
                            while i <u pstate.MAX_SURFACES do
                                a0 := i
                                invoke pstate.slot_ptr
                                slotp := r0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                                if t0:32 >=u 2 then
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                    if t0:32 == 0 then
                                        a0 := slotp
                                        invoke pstate.send_configure
                                    end
                                end
                                i += 1
                            end
                        end

                        addr @a0, str_prefs_pfx
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.night_light]
                        invoke pstate.log_u64_dec
                        addr @a0, str_hc_eq
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.hot_corners]
                        invoke pstate.log_u64_dec
                        addr @a0, str_ts_eq
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.text_scale]
                        invoke pstate.log_u64_dec
                        addr @a0, str_nl
                        invoke pstate.log_cstr
                    end

                when proto.SHELL_LOCK_SESSION then
                    if blen >=u proto.LockSessionRequest.SIZE then
                        addr @a0, rx_msg_buf
                        addr @t0, pstate.comp
                        a1:32 = mem32[a0 + proto.LockSessionRequest.idle_lock_sec]
                        mem32[t0 + pstate.CompositorState.lock_idle_sec] = a1:32
                        a1:32 = mem32[a0 + proto.LockSessionRequest.flags]
                        a1 &= lock.LOCK_FLAG_PASSWORDLESS
                        t1:32 = mem32[t0 + pstate.CompositorState.lock_flags]
                        a2 = lock.LOCK_FLAG_PASSWORDLESS
                        a2 = ~a2
                        t1 &= a2
                        t1 |= a1
                        mem32[t0 + pstate.CompositorState.lock_flags] = t1:32

                        // Copy username (0..31 B)
                        a2 = mem16[a0 + proto.LockSessionRequest.user_len]
                        if a2 >u 31 then
                            a2 = 31
                        end
                        mem32[t0 + pstate.CompositorState.lock_user_len] = a2:32
                        addr @a0, pstate.lock_username
                        a1 = 32
                        invoke mem.zero
                        addr @t0, pstate.comp
                        a2:32 = mem32[t0 + pstate.CompositorState.lock_user_len]
                        if a2 >u 0 then
                            addr @a0, pstate.lock_username
                            addr @a1, rx_msg_buf
                            a1 += proto.LockSessionRequest.username
                            invoke mem.copy
                        end

                        // Copy display_name (0..63 B)
                        addr @a0, rx_msg_buf
                        addr @t0, pstate.comp
                        a2 = mem16[a0 + proto.LockSessionRequest.display_len]
                        if a2 >u 63 then
                            a2 = 63
                        end
                        mem32[t0 + pstate.CompositorState.lock_display_len] = a2:32
                        addr @a0, pstate.lock_display_name
                        a1 = 64
                        invoke mem.zero
                        addr @t0, pstate.comp
                        a2:32 = mem32[t0 + pstate.CompositorState.lock_display_len]
                        if a2 >u 0 then
                            addr @a0, pstate.lock_display_name
                            addr @a1, rx_msg_buf
                            a1 += proto.LockSessionRequest.display_name
                            invoke mem.copy
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.Header.aux]
                        if a1 <=u 1 then
                            addr @t0, pstate.comp
                            mem32[t0 + pstate.CompositorState.lock_mode] = a1:32
                            invoke lock.enter_lock_mode
                        else
                            // mode == 2 (configure_idle_only): arm or disarm idle timer if unlocked
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.locked]
                            if t1:32 == 0 then
                                invoke lock.arm_idle_timer
                            end
                        end
                    end

                when proto.SHELL_UNLOCK_RESULT then
                    addr @a0, rx_msg_buf
                    a1:32 = mem32[a0 + proto.Header.aux]
                    if a1:32 == 0 then
                        invoke lock.exit_lock_mode
                    elseif a1:32 == 2 then
                        i:32 = mem32[a0 + proto.Header.serial]
                        if i >u 0 then
                            invoke usys.u_clock_monotonic
                            a1 := i
                            movi @t1, 1000000
                            a1 *= t1
                            a1 += r0
                            addr @t0, pstate.comp
                            mem64[t0 + pstate.CompositorState.lock_cooldown_until_ns] = a1
                        end
                        addr @a0, lock.str_err_cooldown
                        a1 = 27
                        invoke lock.set_lock_error
                    else
                        addr @a0, lock.str_err_incorrect
                        a1 = 18
                        invoke lock.set_lock_error
                    end

                when proto.SHELL_SET_KEYMAP then
                    addr @a0, rx_msg_buf
                    a1:32 = mem32[a0 + proto.Header.aux]
                    addr @t0, pstate.comp
                    movi @t1, proto.KEYMAP_CYCLE
                    if a1:32 == t1:32 then
                        a1:32 = mem32[t0 + pstate.CompositorState.active_keymap]
                        a1 += 1
                        if a1 >=u proto.KEYMAP_COUNT then
                            a1 = 0
                        end
                        mem32[t0 + pstate.CompositorState.active_keymap] = a1:32
                    elseif a1:32 <u proto.KEYMAP_COUNT then
                        mem32[t0 + pstate.CompositorState.active_keymap] = a1:32
                    end
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        invoke pstate.mark_full_repaint
                    end

                when proto.SHELL_SCREENSHOT_CLIP then
                    // Publish system "image/png" clipboard DataOffer ONLY when unlocked!
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 == 0 then
                        if rxh ~= 0 then
                            addr @a0, rx_msg_buf
                            a1:32 = mem32[a0 + proto.Header.aux]
                            if a1:32 >u 0 then
                                // Verify handle is RO OBJ_VMOBJ with READ|MAP|INSPECT|DUP|TRANSFER and zero WRITE
                                a0 = sc.SYS_HANDLE_INSPECT
                                a1 := rxh
                                a2 = 0
                                a3 = 0
                                a4 = 0
                                a5 = 0
                                invoke usys.u_syscall5
                                if r1 == err.OK then
                                    t0 := r0
                                    t0 &= 0xFFFF
                                    if t0 == typ.OBJ_VMOBJ then
                                        r0 >>= 16
                                        movi @t1, typ.RIGHT_WRITE | typ.RIGHT_EXEC
                                        t0 := r0
                                        t0 &= t1
                                        if t0 == 0 then
                                            movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                                            t0 := r0
                                            t0 &= t1
                                            if t0 == t1 then
                                                invoke pstate.close_clip_sys_vmo
                                                addr @t0, pstate.comp
                                                mem64[t0 + pstate.CompositorState.clip_sys_vmo] = rxh
                                                addr @a0, rx_msg_buf
                                                a1:32 = mem32[a0 + proto.Header.aux]
                                                mem32[t0 + pstate.CompositorState.clip_sys_len] = a1:32
                                                t1 = 0
                                                mem32[t0 + pstate.CompositorState.clipboard_len] = t1:32
                                                rxh = 0                     // consumed!

                                                addr @a0, pstate.clip_offer
                                                movi @a1, pstate.DataOfferSlot.SIZE
                                                invoke mem.zero

                                                addr @t0, pstate.next_offer_id
                                                t1 = mem64[t0]
                                                t1 += 1
                                                mem64[t0] = t1
                                                addr @a0, pstate.clip_offer
                                                mem64[a0 + pstate.DataOfferSlot.offer_id] = t1
                                                movi @t1, pstate.CLIP_SOURCE_SYSTEM
                                                mem32[a0 + pstate.DataOfferSlot.source_slot] = t1:32
                                                t1 = 0
                                                mem32[a0 + pstate.DataOfferSlot.source_surface_id] = t1:32
                                                t1 = pstate.SLOT_NONE
                                                mem32[a0 + pstate.DataOfferSlot.target_slot] = t1:32
                                                t1 = proto.OFFER_CLIPBOARD
                                                mem16[a0 + pstate.DataOfferSlot.offer_kind] = t1
                                                t1 = 1
                                                mem16[a0 + pstate.DataOfferSlot.type_count] = t1
                                                a0 += pstate.DataOfferSlot.types
                                                addr @a1, str_mime_image_png
                                                a2 = 10
                                                invoke mem.copy

                                                // Broadcast EVENT_DATA_OFFER to currently focused surface
                                                addr @t0, pstate.comp
                                                a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                                                if a0 >=s 0 then
                                                    if a0 <s pstate.MAX_SURFACES then
                                                        invoke pstate.slot_ptr
                                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                                        if t0:32 >=u 2 then
                                                            if t1:32 == 0 then
                                                                a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                                                                addr @a1, pstate.clip_offer
                                                                a2 = 0
                                                                a3 = 0
                                                                invoke pstate.send_data_offer_event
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
                when proto.SHELL_SET_REMOTE then
                    invoke close_remote_endpoint
                    if rxh ~= 0 then
                        // Verify handle is an OBJ_CHANNEL_END before binding
                        a0 = sc.SYS_HANDLE_INSPECT
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            t0 := r0
                            t0 &= 0xFFFF
                            if t0 == typ.OBJ_CHANNEL_END then
                                addr @t0, pstate.comp
                                a1 = mem64[t0 + pstate.CompositorState.port_h]
                                a0 = sc.SYS_PORT_BIND
                                a2 := rxh
                                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                                a4 = pstate.KEY_REMOTE
                                a5 = 0
                                invoke usys.u_syscall5
                                if r1 == err.OK then
                                    addr @t0, pstate.comp
                                    mem64[t0 + pstate.CompositorState.remote_h] = rxh
                                    addr @a0, rx_msg_buf
                                    t1:32 = mem32[a0 + proto.Header.aux]
                                    mem32[t0 + pstate.CompositorState.remote_caps] = t1:32
                                    t1 = 2
                                    mem32[t0 + pstate.CompositorState.remote_credits] = t1:32
                                    t1 = 0
                                    mem32[t0 + pstate.CompositorState.remote_accum_valid] = t1:32
                                    mem32[t0 + pstate.CompositorState.remote_btn_mask] = t1:32
                                    mem32[t0 + pstate.CompositorState.remote_wait_idle_active] = t1:32
                                    rxh = 0             // consumed!
                                    a0 = 0
                                    invoke comp.sync_hw_cursor
                                end
                            end
                        end
                    end

                when proto.SHELL_MENU_ACTION then
                    // Wingull -> Emerald -> Porygon: serial = action_id, aux = target_surface_id
                    // Synchronously restore keyboard focus to target_slot BEFORE sending EVENT_MENU_ACTION
                    // so Edit -> Cut/Copy/Paste clipboard requests are guaranteed to pass focused_slot check!
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 == 0 then
                        addr @t0, rx_msg_buf
                        a0:32 = mem32[t0 + proto.Header.aux]
                        invoke pstate.find_slot_by_id
                        if r0 >=s 0 then
                            i := r0
                            a0 := i
                            invoke pstate.slot_ptr
                            slotp := r0
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            if t0:32 ~= proto.ROLE_PANEL then
                                a0 := i
                                invoke inp.set_focus
                                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                a1 = proto.EVENT_MENU_ACTION
                                addr @t0, rx_msg_buf
                                a2:32 = mem32[t0 + proto.Header.serial]
                                a3 = 0
                                invoke pstate.send_header
                            end
                        end
                    end
                end

            .shell_after_switch:
                // Close any unconsumed handle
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

    // remote_release_all_buttons() — releases any mouse buttons currently held by REMOTE_INJECT_INPUT
    align 4
    remote_release_all_buttons:
        do
            let b @ abi.s0, had_any @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.remote_btn_mask]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(ev: u8[devt.InputEvent.SIZE]), align 16
                had_any = 0
                b = 1
                while b <=u 3 do
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_btn_mask]
                    if b == 1 then
                        a1 = 1
                    elseif b == 2 then
                        a1 = 2
                    else
                        a1 = 4
                    end
                    a2 := t1
                    a2 &= a1
                    if a2 ~= 0 then
                        had_any = 1
                        a2 := a1
                        a2 = ~a2
                        t1 &= a2
                        mem32[t0 + pstate.CompositorState.remote_btn_mask] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                        t1 &= a2
                        mem32[t0 + pstate.CompositorState.btn_mask] = t1:32

                        addr_stack @a0, frame.ev
                        a1 = devt.InputEvent.SIZE
                        invoke mem.zero
                        addr_stack @t0, frame.ev
                        a0 = devt.IN_POINTER_BTN
                        mem16[t0 + devt.InputEvent.kind] = a0
                        a0 = 0
                        mem16[t0 + devt.InputEvent.flags] = a0
                        mem32[t0 + devt.InputEvent.code] = b:32
                        addr @a1, pstate.comp
                        a0:32 = mem32[a1 + pstate.CompositorState.btn_mask]
                        mem32[t0 + devt.InputEvent.c] = a0:32
                        a0:32 = mem32[a1 + pstate.CompositorState.key_mods]
                        mem32[t0 + devt.InputEvent.mods] = a0:32

                        addr_stack @a0, frame.ev
                        invoke inp.process_input_event
                    end
                    b += 1
                end
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.remote_btn_mask] = t1:32
                if had_any ~= 0 then
                    invoke inp.cancel_active_interactions
                end
            end
            ret
        end

    // close_remote_endpoint() — releases held remote buttons, closes active remote_h & zeroes remote state
    align 4
    close_remote_endpoint:
        do
            let h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            a1 = mem64[t0 + pstate.CompositorState.remote_h]
            if a1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, align 16
                h := a1
                invoke remote_release_all_buttons
                addr @t0, pstate.comp
                t1 = 0
                mem64[t0 + pstate.CompositorState.remote_h] = t1
                mem32[t0 + pstate.CompositorState.remote_caps] = t1:32
                mem32[t0 + pstate.CompositorState.remote_credits] = t1:32
                mem32[t0 + pstate.CompositorState.remote_accum_valid] = t1:32
                mem32[t0 + pstate.CompositorState.remote_wait_idle_active] = t1:32

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                a0 = 0
                invoke comp.sync_hw_cursor
            end
            ret
        end

    // remote_send_scanout_attach() — sends REMOTE_SCANOUT_ATTACH (with RO VmObj attenuated to READ|MAP|INSPECT)
    // followed by a full-frame REMOTE_FRAME_DAMAGE when remote_h != 0 && (remote_caps & REMOTE_CAP_VIEW) != 0.
    align 4
    remote_send_scanout_attach:
        do
            let dup_vmo @ abi.s0, gen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            a1 = mem64[t0 + pstate.CompositorState.remote_h]
            if a1 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
            t1 &= proto.REMOTE_CAP_VIEW
            if t1 == 0 then
                ret
            end
            a1 = mem64[t0 + pstate.CompositorState.scanout_vmo]
            if a1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(att: u8[proto.RemoteScanoutAttach.SIZE], frect: u8[devt.RectU32.SIZE]), align 16
                // Duplicate scanout_vmo with READ|MAP|INSPECT|TRANSFER so send_channel_bytes_move_rights attenuates to READ|MAP|INSPECT
                a0 = sc.SYS_HANDLE_DUP
                movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                dup_vmo := r0

                addr @t0, pstate.comp
                gen:32 = mem32[t0 + pstate.CompositorState.remote_scanout_gen]
                gen += 1
                mem32[t0 + pstate.CompositorState.remote_scanout_gen] = gen:32

                addr_stack @t1, frame.att
                a0 = proto.REMOTE_SCANOUT_ATTACH
                mem16[t1 + proto.Header.kind] = a0
                a0 = 0
                mem16[t1 + proto.Header.flags] = a0
                a0 = proto.RemoteScanoutAttach.SIZE
                mem32[t1 + proto.Header.size] = a0:32
                mem32[t1 + proto.Header.serial] = gen:32
                a0 = 0
                mem32[t1 + proto.Header.aux] = a0:32
                a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                mem32[t1 + proto.RemoteScanoutAttach.width] = a0:32
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                mem32[t1 + proto.RemoteScanoutAttach.height] = a0:32
                a0:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                mem32[t1 + proto.RemoteScanoutAttach.stride_bytes] = a0:32
                a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem32[t1 + proto.RemoteScanoutAttach.scale_q16] = a0:32
                a0 = proto.PIXEL_XRGB8888
                mem32[t1 + proto.RemoteScanoutAttach.pixel_format] = a0:32
                a0 = 0
                mem32[t1 + proto.RemoteScanoutAttach.flags] = a0:32

                a0 = mem64[t0 + pstate.CompositorState.remote_h]
                addr_stack @a1, frame.att
                a2 = proto.RemoteScanoutAttach.SIZE
                a3 := dup_vmo
                movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                invoke pstate.send_channel_bytes_move_rights
                if r0 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := dup_vmo
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .done
                end

                // Follow with a full-frame REMOTE_FRAME_DAMAGE
                addr @t0, pstate.comp
                addr_stack @t1, frame.frect
                a0 = 0
                mem32[t1 + devt.RectU32.x] = a0:32
                mem32[t1 + devt.RectU32.y] = a0:32
                a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                mem32[t1 + devt.RectU32.w] = a0:32
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                mem32[t1 + devt.RectU32.h] = a0:32

                addr_stack @a0, frame.frect
                a1 = 1
                a2 = proto.REMOTE_DMG_FULL_FRAME
                invoke comp.send_remote_frame_damage
            .done:
            end
            ret
        end

    // remote_check_wait_idle() — completes pending REMOTE_WAIT_IDLE_REQ as soon as needs_compose == 0 && anim_active == 0
    align 4
    remote_check_wait_idle:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.remote_wait_idle_active]
            if t1:32 == 0 then
                ret
            end
            a0 = mem64[t0 + pstate.CompositorState.remote_h]
            if a0 == 0 then
                t1 = 0
                mem32[t0 + pstate.CompositorState.remote_wait_idle_active] = t1:32
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.needs_compose]
            if t1:32 ~= 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.anim_active]
            if t1:32 ~= 0 then
                ret
            end

            frame save abi.lr, align 16
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.remote_wait_idle_active] = t1:32
                a0 = mem64[t0 + pstate.CompositorState.remote_h]
                a1 = proto.REMOTE_WAIT_IDLE_RESP
                a2 = mem64[t0 + pstate.CompositorState.present_seq]
                a3 = 1
                invoke pstate.send_header
            end
            ret
        end

    // handle_remote_messages() — drains HANDLE_REMOTE control & input messages from remote.exe
    align 4
    handle_remote_messages:
        do
            let blen @ abi.s0, kind @ abi.s1, rxh @ abi.s2, i @ abi.s3, slotp @ abi.s4, wcnt @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: u8[devt.InputEvent.SIZE], ht: u8[proto.RemoteHitTestResp.SIZE], xpt: u64, ypt: u64, tmp_a: u64), align 16
            .loop:
                addr @t0, pstate.comp
                a0 = mem64[t0 + pstate.CompositorState.remote_h]
                if a0 == 0 then
                    goto .done
                end
                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke window.receive_event
                if r1 ~= err.OK then
                    movi @t0, err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        invoke close_remote_endpoint
                    end
                    goto .done
                end
                blen := r0
                addr @t0, rx_handle_buf
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    goto .drop_h
                end

                addr @t0, rx_msg_buf
                kind = mem16[t0 + proto.Header.kind]

                match kind
                when proto.REMOTE_HELLO then
                    invoke remote_send_scanout_attach

                when proto.REMOTE_FRAME_ACK then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_credits]
                    if t1:32 <u 2 then
                        t1 += 1
                        mem32[t0 + pstate.CompositorState.remote_credits] = t1:32
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_accum_valid]
                    if t1:32 ~= 0 then
                        invoke comp.flush_remote_damage_accum
                    end

                when proto.REMOTE_INJECT_INPUT then
                    if blen <u proto.RemoteInputMsg.SIZE then
                        goto .drop_h
                    end
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                    t1 &= proto.REMOTE_CAP_INPUT
                    if t1 == 0 then
                        goto .drop_h
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                        t1 &= proto.REMOTE_CAP_UNLOCK
                        if t1 == 0 then
                            goto .drop_h
                        end
                    end

                    invoke lock.note_hardware_input
                    invoke lock.wake_from_dpms

                    addr @slotp, rx_msg_buf
                    i = mem8[slotp + proto.RemoteInputMsg.kind]

                    if i == proto.REMOTE_IN_RELEASE_ALL then
                        invoke remote_release_all_buttons
                        addr @t0, pstate.comp
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.key_mods] = t1:32
                        goto .drop_h
                    end

                    addr_stack @a0, frame.ev
                    a1 = devt.InputEvent.SIZE
                    invoke mem.zero

                    if i == proto.REMOTE_IN_ABS_PTR then
                        a0 = smem32[slotp + proto.RemoteInputMsg.x_or_dx]
                        if a0 <s 0 then
                            a0 = 0
                        end
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.scale_q16
                        mem64[stack + frame.xpt] = r0

                        a0 = smem32[slotp + proto.RemoteInputMsg.y_or_dy]
                        if a0 <s 0 then
                            a0 = 0
                        end
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.scale_q16
                        mem64[stack + frame.ypt] = r0

                        addr @t1, pstate.comp
                        a0 = mem64[stack + frame.xpt]
                        a2 = smem32[t1 + pstate.CompositorState.pointer_px_x]
                        a0 -= a2
                        a1 = mem64[stack + frame.ypt]
                        a2 = smem32[t1 + pstate.CompositorState.pointer_px_y]
                        a1 -= a2

                        addr_stack @t0, frame.ev
                        a2 = devt.IN_POINTER_MOVE
                        mem16[t0 + devt.InputEvent.kind] = a2
                        a2 = 0
                        mem16[t0 + devt.InputEvent.flags] = a2
                        mem32[t0 + devt.InputEvent.a] = a0:32
                        mem32[t0 + devt.InputEvent.b] = a1:32
                        a2:32 = mem32[t1 + pstate.CompositorState.key_mods]
                        mem32[t0 + devt.InputEvent.mods] = a2:32
                        addr_stack @a0, frame.ev
                        invoke inp.process_input_event

                    elseif i == proto.REMOTE_IN_REL_PTR then
                        addr @t1, pstate.comp
                        addr_stack @t0, frame.ev
                        a2 = devt.IN_POINTER_MOVE
                        mem16[t0 + devt.InputEvent.kind] = a2
                        a2 = 0
                        mem16[t0 + devt.InputEvent.flags] = a2
                        a0:32 = mem32[slotp + proto.RemoteInputMsg.x_or_dx]
                        a1:32 = mem32[slotp + proto.RemoteInputMsg.y_or_dy]
                        mem32[t0 + devt.InputEvent.a] = a0:32
                        mem32[t0 + devt.InputEvent.b] = a1:32
                        a2:32 = mem32[t1 + pstate.CompositorState.key_mods]
                        mem32[t0 + devt.InputEvent.mods] = a2:32
                        addr_stack @a0, frame.ev
                        invoke inp.process_input_event

                    elseif i == proto.REMOTE_IN_BTN then
                        a0 = mem8[slotp + proto.RemoteInputMsg.button_or_mods]
                        if a0 >=u 1 then
                            if a0 <=u 3 then
                                a1 = mem16[slotp + proto.RemoteInputMsg.keycode]
                                if a0 == 1 then
                                    a3 = 1
                                elseif a0 == 2 then
                                    a3 = 2
                                else
                                    a3 = 4
                                end
                                addr @t1, pstate.comp
                                a4:32 = mem32[t1 + pstate.CompositorState.remote_btn_mask]
                                a5:32 = mem32[t1 + pstate.CompositorState.btn_mask]
                                if a1 ~= 0 then
                                    a4 |= a3
                                    a5 |= a3
                                    a1 = devt.KEY_DOWN
                                else
                                    a3 = ~a3
                                    a4 &= a3
                                    a5 &= a3
                                    a1 = 0
                                end
                                mem32[t1 + pstate.CompositorState.remote_btn_mask] = a4:32
                                mem32[t1 + pstate.CompositorState.btn_mask] = a5:32

                                addr_stack @t0, frame.ev
                                a2 = devt.IN_POINTER_BTN
                                mem16[t0 + devt.InputEvent.kind] = a2
                                mem16[t0 + devt.InputEvent.flags] = a1
                                mem32[t0 + devt.InputEvent.code] = a0:32
                                mem32[t0 + devt.InputEvent.c] = a5:32
                                a2:32 = mem32[t1 + pstate.CompositorState.key_mods]
                                mem32[t0 + devt.InputEvent.mods] = a2:32
                                addr_stack @a0, frame.ev
                                invoke inp.process_input_event
                            end
                        end

                    elseif i == proto.REMOTE_IN_SCROLL then
                        addr @t1, pstate.comp
                        addr_stack @t0, frame.ev
                        a2 = devt.IN_POINTER_WHEEL
                        mem16[t0 + devt.InputEvent.kind] = a2
                        a2 = 0
                        mem16[t0 + devt.InputEvent.flags] = a2
                        a0:32 = mem32[slotp + proto.RemoteInputMsg.x_or_dx]
                        a1:32 = mem32[slotp + proto.RemoteInputMsg.y_or_dy]
                        mem32[t0 + devt.InputEvent.a] = a0:32
                        mem32[t0 + devt.InputEvent.b] = a1:32
                        a2:32 = mem32[t1 + pstate.CompositorState.key_mods]
                        mem32[t0 + devt.InputEvent.mods] = a2:32
                        addr_stack @a0, frame.ev
                        invoke inp.process_input_event

                    elseif i == proto.REMOTE_IN_KEY then
                        addr_stack @t0, frame.ev
                        a2 = devt.IN_KEY
                        mem16[t0 + devt.InputEvent.kind] = a2
                        a0 = mem16[slotp + proto.RemoteInputMsg.keycode]
                        mem32[t0 + devt.InputEvent.code] = a0:32
                        a1 = mem8[slotp + proto.RemoteInputMsg.button_or_mods]
                        mem32[t0 + devt.InputEvent.mods] = a1:32
                        a3:32 = mem32[slotp + proto.RemoteInputMsg.x_or_dx]
                        a4 = 0
                        t1 := a3
                        t1 &= 1
                        if t1 ~= 0 then
                            a4 |= devt.KEY_DOWN
                        end
                        t1 := a3
                        t1 &= (2 | devt.KEY_REPEAT)
                        if t1 ~= 0 then
                            a4 |= devt.KEY_REPEAT
                        end
                        mem16[t0 + devt.InputEvent.flags] = a4
                        addr_stack @a0, frame.ev
                        invoke inp.process_input_event
                    end

                when proto.REMOTE_STATE_SNAPSHOT_REQ then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                    t1 &= proto.REMOTE_CAP_INSPECT
                    if t1 == 0 then
                        goto .drop_h
                    end

                    addr @a0, pstate.clip_tx_buf
                    a1 = proto.RemoteSnapshotHeader.SIZE
                    invoke mem.zero

                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    invoke math.px_to_pt
                    mem64[stack + frame.xpt] = r0

                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    invoke math.px_to_pt
                    mem64[stack + frame.ypt] = r0

                    addr @t0, pstate.comp
                    addr @a5, pstate.clip_tx_buf
                    t1 = proto.REMOTE_STATE_SNAPSHOT_RESP
                    mem16[a5 + proto.Header.kind] = t1
                    addr @a0, rx_msg_buf
                    t1:32 = mem32[a0 + proto.Header.serial]
                    mem32[a5 + proto.Header.serial] = t1:32
                    t1 = mem64[stack + frame.xpt]
                    mem32[a5 + proto.RemoteSnapshotHeader.logical_w] = t1:32
                    t1 = mem64[stack + frame.ypt]
                    mem32[a5 + proto.RemoteSnapshotHeader.logical_h] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                    mem32[a5 + proto.RemoteSnapshotHeader.native_w] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                    mem32[a5 + proto.RemoteSnapshotHeader.native_h] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    mem32[a5 + proto.RemoteSnapshotHeader.scale_q16] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                    mem32[a5 + proto.RemoteSnapshotHeader.active_workspace] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                    mem32[a5 + proto.RemoteSnapshotHeader.workspace_count] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]
                    if t1:32 >=u pstate.CURSOR_KIND_COUNT then
                        t1 = proto.CURSOR_DEFAULT
                    end
                    mem32[a5 + proto.RemoteSnapshotHeader.cursor_kind] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.theme]
                    mem32[a5 + proto.RemoteSnapshotHeader.theme] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.accent]
                    mem32[a5 + proto.RemoteSnapshotHeader.accent] = t1:32

                    a4 = 0
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        a4 |= proto.REMOTE_SNAP_LOCKED
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                    if t1:32 ~= 0 then
                        a4 |= proto.REMOTE_SNAP_OVERVIEW
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.dpms_blanked]
                    if t1:32 ~= 0 then
                        a4 |= proto.REMOTE_SNAP_DPMS
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.anim_active]
                    if t1:32 ~= 0 then
                        a4 |= proto.REMOTE_SNAP_ANIM_ACTIVE
                    end
                    mem32[a5 + proto.RemoteSnapshotHeader.flags] = a4:32
                    t1 = mem64[t0 + pstate.CompositorState.present_seq]
                    mem32[a5 + proto.RemoteSnapshotHeader.frame_seq] = t1:32

                    // Redact windows & focus/capture/hover IDs when locked without REMOTE_CAP_UNLOCK
                    wcnt = 0
                    a3 = 0
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                        t1 &= proto.REMOTE_CAP_UNLOCK
                        if t1 == 0 then
                            a3 = 1
                        end
                    end

                    if a3 == 0 then
                        // Populate focused_id, capture_id, hover_id
                        a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.surface_id]
                                addr @a5, pstate.clip_tx_buf
                                mem32[a5 + proto.RemoteSnapshotHeader.focused_id] = t1:32
                            end
                        end
                        addr @t0, pstate.comp
                        a0 = smem32[t0 + pstate.CompositorState.capture_slot]
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.surface_id]
                                addr @a5, pstate.clip_tx_buf
                                mem32[a5 + proto.RemoteSnapshotHeader.capture_id] = t1:32
                            end
                        end
                        addr @t0, pstate.comp
                        a0 = smem32[t0 + pstate.CompositorState.hover_slot]
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.surface_id]
                                addr @a5, pstate.clip_tx_buf
                                mem32[a5 + proto.RemoteSnapshotHeader.hover_id] = t1:32
                            end
                        end

                        // Populate RemoteWindowEntry[0..wcnt) for all live surfaces (<= 32)
                        i = 0
                        while i <u pstate.MAX_SURFACES do
                            if wcnt >=u proto.REMOTE_MAX_WINDOWS then
                                break
                            end
                            a0 := i
                            invoke pstate.slot_ptr
                            slotp := r0
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                            if t0:32 >=u 2 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                                if t0:32 == 0 then
                                    a0 := wcnt
                                    movi @t1, proto.RemoteWindowEntry.SIZE
                                    a0 *= t1
                                    addr @t0, pstate.clip_tx_buf
                                    a0 += t0
                                    a0 += proto.RemoteSnapshotHeader.SIZE
                                    mem64[stack + frame.tmp_a] = a0
                                    a1 = proto.RemoteWindowEntry.SIZE
                                    invoke mem.zero

                                    a4 = mem64[stack + frame.tmp_a]
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                                    mem32[a4 + proto.RemoteWindowEntry.surface_id] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                    mem32[a4 + proto.RemoteWindowEntry.role] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                                    mem32[a4 + proto.RemoteWindowEntry.workspace] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                    mem32[a4 + proto.RemoteWindowEntry.states] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                                    mem32[a4 + proto.RemoteWindowEntry.surface_flags] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.z_order]
                                    mem32[a4 + proto.RemoteWindowEntry.z_order] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                                    mem32[a4 + proto.RemoteWindowEntry.x_pt] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                                    mem32[a4 + proto.RemoteWindowEntry.y_pt] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                    mem32[a4 + proto.RemoteWindowEntry.w_pt] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                    mem32[a4 + proto.RemoteWindowEntry.h_pt] = t1:32

                                    a2:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                    if a2 >u 31 then
                                        a2 = 31
                                    end
                                    mem16[a4 + proto.RemoteWindowEntry.title_len] = a2
                                    if a2 >u 0 then
                                        a0 := a4
                                        a0 += proto.RemoteWindowEntry.title
                                        a1 := slotp
                                        a1 += pstate.SurfaceSlot.title
                                        invoke mem.copy
                                    end

                                    a4 = mem64[stack + frame.tmp_a]
                                    a2:32 = mem32[slotp + pstate.SurfaceSlot.app_id_len]
                                    if a2 >u 31 then
                                        a2 = 31
                                    end
                                    mem16[a4 + proto.RemoteWindowEntry.app_id_len] = a2
                                    if a2 >u 0 then
                                        a0 := a4
                                        a0 += proto.RemoteWindowEntry.app_id
                                        a1 := slotp
                                        a1 += pstate.SurfaceSlot.app_id
                                        invoke mem.copy
                                    end

                                    wcnt += 1
                                end
                            end
                            i += 1
                        end
                    end

                    addr @a5, pstate.clip_tx_buf
                    mem32[a5 + proto.RemoteSnapshotHeader.window_count] = wcnt:32
                    a2 := wcnt
                    movi @t1, proto.RemoteWindowEntry.SIZE
                    a2 *= t1
                    a2 += proto.RemoteSnapshotHeader.SIZE
                    mem32[a5 + proto.Header.size] = a2:32

                    addr @t0, pstate.comp
                    a0 = mem64[t0 + pstate.CompositorState.remote_h]
                    addr @a1, pstate.clip_tx_buf
                    invoke pstate.send_channel_bytes

                when proto.REMOTE_HIT_TEST_REQ then
                    if blen <u proto.RemoteHitTestReq.SIZE then
                        goto .drop_h
                    end
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                    t1 &= proto.REMOTE_CAP_INSPECT
                    if t1 == 0 then
                        goto .drop_h
                    end

                    addr_stack @a0, frame.ht
                    a1 = proto.RemoteHitTestResp.SIZE
                    invoke mem.zero
                    addr_stack @a5, frame.ht
                    t1 = proto.REMOTE_HIT_TEST_RESP
                    mem16[a5 + proto.Header.kind] = t1
                    t1 = proto.RemoteHitTestResp.SIZE
                    mem32[a5 + proto.Header.size] = t1:32
                    addr @a0, rx_msg_buf
                    t1:32 = mem32[a0 + proto.Header.serial]
                    mem32[a5 + proto.Header.serial] = t1:32

                    // Redact when locked without REMOTE_CAP_UNLOCK
                    a3 = 0
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                        t1 &= proto.REMOTE_CAP_UNLOCK
                        if t1 == 0 then
                            a3 = 1
                        end
                    end

                    if a3 == 0 then
                        addr @a0, rx_msg_buf
                        a1 = smem32[a0 + proto.RemoteHitTestReq.x_pt]
                        a2 = smem32[a0 + proto.RemoteHitTestReq.y_pt]
                        mem64[stack + frame.xpt] = a1
                        mem64[stack + frame.ypt] = a2

                        a0 := a1
                        a1 := a2
                        invoke inp.hit_test_logical
                        i := r0
                        if i >=s 0 then
                            a0 := i
                            invoke pstate.slot_ptr
                            slotp := r0
                            // Higher-Z resizable window halo beats a lower-Z ROLE_WINDOW behind it
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            if t1:32 == proto.ROLE_WINDOW then
                                a0 = mem64[stack + frame.xpt]
                                a1 = mem64[stack + frame.ypt]
                                invoke inp.hit_test_resize_halo
                                if r0 >=s 0 then
                                    mem64[stack + frame.tmp_a] = r1
                                    a0 := r0
                                    invoke pstate.slot_ptr
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.z_order]
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.z_order]
                                    if t0:32 >u t1:32 then
                                        slotp := r0
                                        addr_stack @a5, frame.ht
                                        t1 = mem64[stack + frame.tmp_a]
                                        mem32[a5 + proto.RemoteHitTestResp.halo_edges] = t1:32
                                    end
                                end
                            end
                            addr_stack @a5, frame.ht
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                            mem32[a5 + proto.RemoteHitTestResp.surface_id] = t1:32
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            mem32[a5 + proto.RemoteHitTestResp.role] = t1:32
                            a0 = mem64[stack + frame.xpt]
                            t1 = smem32[slotp + pstate.SurfaceSlot.x]
                            a0 -= t1
                            a0 <<= 8
                            mem32[a5 + proto.RemoteHitTestResp.local_x_q8] = a0:32
                            a0 = mem64[stack + frame.ypt]
                            t1 = smem32[slotp + pstate.SurfaceSlot.y]
                            a0 -= t1
                            a0 <<= 8
                            mem32[a5 + proto.RemoteHitTestResp.local_y_q8] = a0:32
                        else
                            a0 = mem64[stack + frame.xpt]
                            a1 = mem64[stack + frame.ypt]
                            invoke inp.hit_test_resize_halo
                            if r0 >=s 0 then
                                mem64[stack + frame.tmp_a] = r1
                                a0 := r0
                                invoke pstate.slot_ptr
                                slotp := r0
                                addr_stack @a5, frame.ht
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                                mem32[a5 + proto.RemoteHitTestResp.surface_id] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                mem32[a5 + proto.RemoteHitTestResp.role] = t1:32
                                t1 = mem64[stack + frame.tmp_a]
                                mem32[a5 + proto.RemoteHitTestResp.halo_edges] = t1:32
                                a0 = mem64[stack + frame.xpt]
                                t1 = smem32[slotp + pstate.SurfaceSlot.x]
                                a0 -= t1
                                a0 <<= 8
                                mem32[a5 + proto.RemoteHitTestResp.local_x_q8] = a0:32
                                a0 = mem64[stack + frame.ypt]
                                t1 = smem32[slotp + pstate.SurfaceSlot.y]
                                a0 -= t1
                                a0 <<= 8
                                mem32[a5 + proto.RemoteHitTestResp.local_y_q8] = a0:32
                            end
                        end
                    end

                    addr @t0, pstate.comp
                    a0 = mem64[t0 + pstate.CompositorState.remote_h]
                    addr_stack @a1, frame.ht
                    a2 = proto.RemoteHitTestResp.SIZE
                    invoke pstate.send_channel_bytes

                when proto.REMOTE_CLIPBOARD_SET then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_h
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                    t1 &= proto.REMOTE_CAP_CLIPBOARD
                    if t1 == 0 then
                        goto .drop_h
                    end
                    addr @a0, pstate.clip_offer
                    a1 = 0
                    mem64[a0 + pstate.DataOfferSlot.offer_id] = a1
                    invoke pstate.close_clip_sys_vmo
                    addr @t0, pstate.comp
                    addr @a5, rx_msg_buf
                    a2 := blen
                    a2 -= proto.Header.SIZE
                    a1:32 = mem32[a5 + proto.Header.aux]
                    if a1 <u a2 then
                        a2 := a1
                    end
                    movi @t1, pstate.CLIPBOARD_MAX_BYTES
                    if a2 >u t1 then
                        a2 := t1
                    end
                    mem32[t0 + pstate.CompositorState.clipboard_len] = a2:32
                    addr @a0, pstate.clipboard_buf
                    a1 := a5
                    a1 += proto.Header.SIZE
                    invoke mem.copy

                when proto.REMOTE_CLIPBOARD_GET then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_h
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                    t1 &= proto.REMOTE_CAP_CLIPBOARD
                    if t1 == 0 then
                        goto .drop_h
                    end
                    a2:32 = mem32[t0 + pstate.CompositorState.clipboard_len]
                    movi @t1, pstate.CLIPBOARD_MAX_BYTES
                    if a2 >u t1 then
                        a2 := t1
                    end
                    addr @a0, pstate.clip_tx_buf
                    t1 = proto.REMOTE_CLIPBOARD_DATA
                    mem16[a0 + proto.Header.kind] = t1
                    t1 = 0
                    mem16[a0 + proto.Header.flags] = t1
                    t0 := a2
                    t0 += proto.Header.SIZE
                    mem32[a0 + proto.Header.size] = t0:32
                    addr @a1, rx_msg_buf
                    t1:32 = mem32[a1 + proto.Header.serial]
                    mem32[a0 + proto.Header.serial] = t1:32
                    mem32[a0 + proto.Header.aux] = a2:32
                    a0 += proto.Header.SIZE
                    addr @a1, pstate.clipboard_buf
                    invoke mem.copy
                    addr @a1, pstate.clip_tx_buf
                    a2:32 = mem32[a1 + proto.Header.size]
                    addr @t0, pstate.comp
                    a0 = mem64[t0 + pstate.CompositorState.remote_h]
                    invoke pstate.send_channel_bytes

                when proto.REMOTE_WAIT_IDLE_REQ then
                    addr @t0, pstate.comp
                    a1:32 = mem32[t0 + pstate.CompositorState.needs_compose]
                    a2:32 = mem32[t0 + pstate.CompositorState.anim_active]
                    if a1:32 == 0 then
                        if a2:32 == 0 then
                            a0 = mem64[t0 + pstate.CompositorState.remote_h]
                            a1 = proto.REMOTE_WAIT_IDLE_RESP
                            a2 = mem64[t0 + pstate.CompositorState.present_seq]
                            a3 = 1
                            invoke pstate.send_header
                            goto .drop_h
                        end
                    end
                    addr @a0, rx_msg_buf
                    t1:32 = mem32[a0 + proto.Header.serial]
                    mem32[t0 + pstate.CompositorState.remote_wait_idle_serial] = t1:32
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.remote_wait_idle_active] = t1:32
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

    // close_surface_slot(slot_idx) — starts 105 ms PROP_WIN_CLOSE fade-out on visible mapped
    // ROLE_WINDOW/ROLE_DIALOG/ROLE_POPOVER (when reduce_motion == 0), else immediate cleanup_surface.
    // Always detaches client interaction, focuses next topmost window (animating focus shadow) &
    // broadcasts updated window list immediately!
    align 4
    close_surface_slot:
        do
            let sidx @ abi.s0, slotp @ abi.s1, cur_open @ abi.s2, new_foc @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u pstate.MAX_SURFACES then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                sidx := a0
                invoke pstate.slot_ptr
                slotp := r0

                // Determine eligibility for 105 ms closing fade-out
                a2 = 0
                addr @t0, pstate.comp
                t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                if t1 == sidx then
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.pending_dead_utf32] = t1:32
                end
                t1:32 = mem32[t0 + pstate.CompositorState.reduce_motion]
                if t1:32 == 0 then
                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                    if t1:32 == 0 then
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t1:32 >=u 2 then
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t1:32 == 0 then
                                t1 = mem64[slotp + pstate.SurfaceSlot.act_va]
                                if t1 ~= 0 then
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.has_presented]
                                    if t1:32 ~= 0 then
                                        t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                        t1 &= proto.STATE_MINIMIZED
                                        if t1 == 0 then
                                            cur_open:32 = mem32[slotp + pstate.SurfaceSlot.open_anim_q16]
                                            if cur_open:32 >u 0 then
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                                if t1:32 == proto.ROLE_POPOVER then
                                                    a2 = 1
                                                elseif t1:32 == proto.ROLE_WINDOW then
                                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                                                    a3:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                                    if t1:32 == a3:32 then
                                                        a2 = 1
                                                    end
                                                elseif t1:32 == proto.ROLE_DIALOG then
                                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                                                    a3:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                                    if t1:32 == a3:32 then
                                                        a2 = 1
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

                if a2 ~= 0 then
                    a0 := sidx
                    invoke anim.cancel_slot

                    // If closing mid-geometry-morph, dirty the bounding union of geom_start_* and live rect
                    // and reset geom_anim_q16 = SCALE_ONE so no ghost fragments remain!
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                    movi @t1, math.SCALE_ONE
                    if t0:32 <u t1:32 then
                        mem32[slotp + pstate.SurfaceSlot.geom_anim_q16] = t1:32
                        a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_x]
                        a1 = smem32[slotp + pstate.SurfaceSlot.geom_start_y]
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_w]
                        a3:32 = mem32[slotp + pstate.SurfaceSlot.geom_start_h]
                        a2 += a0
                        a3 += a1

                        t0 = smem32[slotp + pstate.SurfaceSlot.x]
                        if t0 <s a0 then
                            a0 := t0
                        end
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        t0 += t1
                        if t0 >s a2 then
                            a2 := t0
                        end

                        t0 = smem32[slotp + pstate.SurfaceSlot.y]
                        if t0 <s a1 then
                            a1 := t0
                        end
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        t0 += t1
                        if t0 >s a3 then
                            a3 := t0
                        end

                        a2 -= a0
                        a3 -= a1
                        a4 = pstate.SHADOW_MARGIN_PT
                        invoke pstate.add_dirty_logical
                    end

                    a0 := sidx
                    invoke pstate.detach_closing_surface
                    new_foc := r0

                    // Animate focus shadow onto newly auto-focused window (if any)
                    if new_foc >=s 0 then
                        if new_foc <s pstate.MAX_SURFACES then
                            a0 := new_foc
                            invoke pstate.slot_ptr
                            a2:32 = mem32[r0 + pstate.SurfaceSlot.shadow_focus_q16]
                            movi @t0, math.SCALE_ONE
                            if a2:32 ~= t0:32 then
                                a0 = anim.PROP_SHADOW_FOCUS
                                a1 := new_foc
                                movi @a3, math.SCALE_ONE
                                movi @a4, anim.ANIM_SHADOW_FOCUS_NS
                                invoke anim.start
                            end
                        end
                    end

                    // Start 105 ms close fade-out (finalizes VMO + slot on completion)
                    a0 = anim.PROP_WIN_CLOSE
                    a1 := sidx
                    a2 := cur_open
                    a3 = 0
                    movi @a4, anim.ANIM_WIN_CLOSE_NS
                    invoke anim.start
                else
                    a0 := sidx
                    invoke anim.cancel_slot
                    a0 := sidx
                    invoke pstate.cleanup_surface
                    new_foc := r0

                    if new_foc >=s 0 then
                        if new_foc <s pstate.MAX_SURFACES then
                            a0 := new_foc
                            invoke pstate.slot_ptr
                            a2:32 = mem32[r0 + pstate.SurfaceSlot.shadow_focus_q16]
                            movi @t0, math.SCALE_ONE
                            if a2:32 ~= t0:32 then
                                a0 = anim.PROP_SHADOW_FOCUS
                                a1 := new_foc
                                movi @a3, math.SCALE_ONE
                                movi @a4, anim.ANIM_SHADOW_FOCUS_NS
                                invoke anim.start
                            end
                        end
                    end
                end
                invoke inp.update_dock_intellihide
            end
            ret
        end

    // handle_data_offer(sidx: i32, slotp: *SurfaceSlot, req_ptr: *const DataOfferRequest, blen: u64)
    // Validates MIME types & security gates (focus for clipboard, press_serial + btn_mask for drag)
    // and registers a lazy typed DataOffer with zero payload bytes copied through Porygon.
    align 4
    handle_data_offer:
        do
            let sidx @ abi.s0, slotp @ abi.s1, reqp @ abi.s2, tcnt @ abi.s3, dst_off @ abi.s4, okind @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            if a3 <u proto.DataOfferRequest.SIZE then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                sidx := a0
                slotp := a1
                reqp := a2

                tcnt:32 = mem32[reqp + proto.DataOfferRequest.type_count]
                if tcnt == 0 then
                    goto .done
                end
                if tcnt >u proto.MAX_OFFER_TYPES then
                    goto .done
                end

                // Validate all type_count MIME strings: non-empty, printable ASCII (0x21..0x7E), NUL-terminated within 32 B
                a0 = 0
                while a0 <u tcnt do
                    a1 := a0
                    a1 <<= 5
                    a1 += proto.DataOfferRequest.types
                    a1 += reqp
                    a2 = 0
                    while a2 <u proto.MIME_TYPE_MAX do
                        t0 = mem8[a1 + a2]
                        if t0 == 0 then
                            if a2 == 0 then
                                goto .done
                            end
                            break
                        end
                        if t0 <u 0x21 then
                            goto .done
                        end
                        if t0 >u 0x7E then
                            goto .done
                        end
                        if a2 == (proto.MIME_TYPE_MAX - 1) then
                            goto .done
                        end
                        a2 += 1
                    end
                    a0 += 1
                end

                okind:32 = mem32[reqp + proto.Header.aux]
                if okind == proto.OFFER_CLIPBOARD then
                    addr @t0, pstate.comp
                    t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                    if t1 ~= sidx then
                        goto .done
                    end
                    // Clear legacy clipboard & any previous system screenshot VmObj
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.clipboard_len] = t1:32
                    invoke pstate.close_clip_sys_vmo
                    addr @dst_off, pstate.clip_offer
                elseif okind == proto.OFFER_DRAG then
                    a0:32 = mem32[reqp + proto.Header.serial]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                    a2 &= 1
                    a3:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if a0 == 0 then
                        goto .bad_drag
                    end
                    if a0:32 ~= a1:32 then
                        goto .bad_drag
                    end
                    if a2 == 0 then
                        goto .bad_drag
                    end
                    if a3 ~= pstate.GRAB_NONE then
                        goto .bad_drag
                    end
                    invoke pstate.close_drag_handle
                    addr @dst_off, pstate.active_drag_offer
                else
                    goto .done
                end

                // Populate DataOfferSlot cleanly
                a0 := dst_off
                movi @a1, pstate.DataOfferSlot.SIZE
                invoke mem.zero

                addr @t0, pstate.next_offer_id
                t1 = mem64[t0]
                t1 += 1
                mem64[t0] = t1
                mem64[dst_off + pstate.DataOfferSlot.offer_id] = t1

                mem32[dst_off + pstate.DataOfferSlot.source_slot] = sidx:32
                t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                mem32[dst_off + pstate.DataOfferSlot.source_surface_id] = t1:32
                t1 = pstate.SLOT_NONE
                mem32[dst_off + pstate.DataOfferSlot.target_slot] = t1:32
                mem16[dst_off + pstate.DataOfferSlot.offer_kind] = okind
                mem16[dst_off + pstate.DataOfferSlot.type_count] = tcnt

                // Copy sanitized NUL-padded MIME strings into DataOfferSlot.types
                a0 = 0
                while a0 <u tcnt do
                    a1 := a0
                    a1 <<= 5
                    a2 := reqp
                    a2 += proto.DataOfferRequest.types
                    a2 += a1
                    a3 := dst_off
                    a3 += pstate.DataOfferSlot.types
                    a3 += a1
                    a4 = 0
                    while a4 <u (proto.MIME_TYPE_MAX - 1) do
                        t0 = mem8[a2 + a4]
                        if t0 == 0 then
                            break
                        end
                        mem8[a3 + a4] = t0
                        a4 += 1
                    end
                    a0 += 1
                end

                if okind == proto.OFFER_DRAG then
                    addr @t0, pstate.comp
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                    t1 = pstate.GRAB_DRAG
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.grab_slot] = sidx:32
                    t1:32 = mem32[reqp + proto.Header.serial]
                    mem32[t0 + pstate.CompositorState.grab_serial] = t1:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.drag_kind] = t1:32
                    mem32[t0 + pstate.CompositorState.drag_payload_len] = t1:32
                    t1:32 = mem32[reqp + proto.DataOfferRequest.reserved]
                    if t1:32 == 0 then
                        t1 = 1
                    elseif t1:32 >u 999 then
                        t1 = 999
                    end
                    mem32[t0 + pstate.CompositorState.drag_count] = t1:32
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.drag_hover_slot] = t1:32
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32

                    a0 := slotp
                    a1 = proto.POINTER_CANCEL
                    a2 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a3 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a4 = 0
                    a5 = 0
                    invoke inp.send_pointer_event
                end
                goto .done

            .bad_drag:
                addr @a0, str_rej_drag
                invoke pstate.log_cstr
            .done:
            end
            ret
        end

    // handle_data_request(sidx: i32, slotp: *SurfaceSlot, req_ptr: *const DataRequest, blen: u64, rxh: u64) -> ret0 (1 if rxh moved, 0 if caller must close rxh)
    // Validates handle kind/rights, offer authority, TTL, request budget, MIME match, and live source,
    // then forwards EVENT_DATA_SEND + moved attenuated tx_end directly to source_slot.
    align 4
    handle_data_request:
        do
            let sidx @ abi.s0, slotp @ abi.s1, reqp @ abi.s2, rxh_v @ abi.s3, offp @ abi.s4, is_drop @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a3 <u proto.DataRequest.SIZE then
                r0 = 0
                ret
            end
            if a4 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: u8[proto.DataSendEvent.SIZE], req_oid: u64, match_off: u64), align 16
                sidx := a0
                slotp := a1
                reqp := a2
                rxh_v := a4

                // Re-verify fail-closed unlocked state
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    goto .fail
                end

                // Inspect attached handle: MUST be OBJ_CHANNEL_END with RIGHT_WRITE
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := rxh_v
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                t0 := r0
                t0 &= 0xFFFF
                if t0 ~= typ.OBJ_CHANNEL_END then
                    goto .fail
                end
                r0 >>= 16
                r0 &= typ.RIGHT_WRITE
                if r0 == 0 then
                    goto .fail
                end

                a0 = mem64[reqp + proto.DataRequest.offer_id]
                if a0 == 0 then
                    goto .fail
                end
                mem64[stack + frame.req_oid] = a0

                // Validate requested MIME string is non-empty and NUL-terminated within 32 B
                t0 = mem8[reqp + proto.DataRequest.mime_type]
                if t0 == 0 then
                    goto .fail
                end
                t0 = mem8[reqp + proto.DataRequest.mime_type + proto.MIME_TYPE_MAX - 1]
                if t0 ~= 0 then
                    goto .fail
                end

                // Look up offer_id in clip_offer (focus-gated) or delivered_offers[0..7] (target + TTL + budget)
                offp = 0
                is_drop = 0
                addr @t0, pstate.clip_offer
                t1 = mem64[t0 + pstate.DataOfferSlot.offer_id]
                if t1 == a0 then
                    addr @t0, pstate.comp
                    t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                    if t1 ~= sidx then
                        goto .fail
                    end
                    // 1-second clipboard request rate cap
                    invoke usys.u_clock_monotonic
                    addr @t0, pstate.clip_req_window_ns
                    a1 = mem64[t0]
                    a2 := r0
                    a2 -= a1
                    movi @a3, pstate.NS_PER_SEC
                    if a1 == 0 then
                        mem64[t0] = r0
                        addr @t1, pstate.clip_req_count
                        a4 = 0
                        mem32[t1] = a4:32
                    elseif a2 >=u a3 then
                        mem64[t0] = r0
                        addr @t1, pstate.clip_req_count
                        a4 = 0
                        mem32[t1] = a4:32
                    end
                    addr @t1, pstate.clip_req_count
                    a4:32 = mem32[t1]
                    if a4 >=u pstate.CLIP_REQS_PER_SEC_MAX then
                        goto .fail
                    end
                    addr @offp, pstate.clip_offer
                else
                    a1 = 0
                    addr @a2, pstate.delivered_offers
                    while a1 <u pstate.MAX_DELIVERED_OFFERS do
                        t0 = mem64[a2 + pstate.DataOfferSlot.offer_id]
                        if t0 == a0 then
                            t0 = smem32[a2 + pstate.DataOfferSlot.target_slot]
                            if t0 ~= sidx then
                                goto .fail
                            end
                            t0:32 = mem32[a2 + pstate.DataOfferSlot.target_surface_id]
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                            if t0:32 ~= t1:32 then
                                goto .fail
                            end
                            t0 = mem16[a2 + pstate.DataOfferSlot.remaining_reqs]
                            if t0 == 0 then
                                goto .fail
                            end
                            offp := a2
                            invoke usys.u_clock_monotonic
                            t0 = mem64[offp + pstate.DataOfferSlot.deadline_ns]
                            if r0 >u t0 then
                                goto .fail
                            end
                            is_drop = 1
                            break
                        end
                        a2 += pstate.DataOfferSlot.SIZE
                        a1 += 1
                    end
                end
                if offp == 0 then
                    goto .fail
                end

                // Verify requested mime_type matches one of offp.types[0..type_count-1]
                a0 = mem16[offp + pstate.DataOfferSlot.type_count]
                if a0 == 0 then
                    goto .fail
                end
                if a0 >u proto.MAX_OFFER_TYPES then
                    goto .fail
                end
                a1 = 0
                while a1 <u a0 do
                    a2 := a1
                    a2 <<= 5
                    a2 += pstate.DataOfferSlot.types
                    a2 += offp
                    a3 := reqp
                    a3 += proto.DataRequest.mime_type
                    a4 = 0
                    a5 = 1
                    while a4 <u proto.MIME_TYPE_MAX do
                        t0 = mem8[a2 + a4]
                        t1 = mem8[a3 + a4]
                        if t0 ~= t1 then
                            a5 = 0
                            break
                        end
                        if t0 == 0 then
                            break
                        end
                        a4 += 1
                    end
                    if a5 ~= 0 then
                        mem64[stack + frame.match_off] = a2
                        goto .mime_ok
                    end
                    a1 += 1
                end
                goto .fail

            .mime_ok:
                // Compositor-owned system clipboard VmObj (e.g. screenshot "image/png")
                a0 = smem32[offp + pstate.DataOfferSlot.source_slot]
                movi @t0, pstate.CLIP_SOURCE_SYSTEM
                if a0:32 == t0:32 then
                    addr @t0, pstate.comp
                    a1 = mem64[t0 + pstate.CompositorState.clip_sys_vmo]
                    a2:32 = mem32[t0 + pstate.CompositorState.clip_sys_len]
                    if a1 == 0 then
                        goto .fail
                    end
                    if a2 == 0 then
                        goto .fail
                    end
                    // Dup clip_sys_vmo with READ|MAP|INSPECT|TRANSFER so send_channel_bytes_move_rights can move & attenuate it
                    a0 = sc.SYS_HANDLE_DUP
                    movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .fail
                    end
                    slotp := r0                         // hold dup'd RO VmObj handle

                    addr_stack @t0, frame.ev
                    t1 = proto.MSG_DATA_PAYLOAD
                    mem16[t0 + proto.Header.kind] = t1
                    t1 = 0
                    mem16[t0 + proto.Header.flags] = t1
                    t1 = proto.DataPayloadHeader.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    t1 = 0
                    mem32[t0 + proto.Header.serial] = t1:32
                    t1 = proto.DATA_MODE_VMO_RO
                    mem32[t0 + proto.Header.aux] = t1:32
                    addr @a0, pstate.comp
                    t1:32 = mem32[a0 + pstate.CompositorState.clip_sys_len]
                    mem64[t0 + proto.DataPayloadHeader.total_bytes] = t1

                    a0 := rxh_v
                    addr_stack @a1, frame.ev
                    a2 = proto.DataPayloadHeader.SIZE
                    a3 := slotp
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    invoke pstate.send_channel_bytes_move_rights
                    if r0 ~= err.OK then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := slotp
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        goto .fail
                    end

                    // Update clipboard rate counter & close requester tx_end
                    addr @t0, pstate.clip_req_count
                    t1:32 = mem32[t0]
                    t1 += 1
                    mem32[t0] = t1:32

                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := rxh_v
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    r0 = 1
                    goto .done
                end

                // Verify source_slot is still alive and matches source_surface_id
                if a0 <s 0 then
                    goto .fail
                end
                if a0 >=s pstate.MAX_SURFACES then
                    goto .fail
                end
                invoke pstate.slot_ptr
                t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                if t0:32 <u 2 then
                    goto .fail
                end
                t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                if t0:32 ~= 0 then
                    goto .fail
                end
                t0:32 = mem32[r0 + pstate.SurfaceSlot.surface_id]
                t1:32 = mem32[offp + pstate.DataOfferSlot.source_surface_id]
                if t0:32 ~= t1:32 then
                    goto .fail
                end
                slotp = mem64[r0 + pstate.SurfaceSlot.channel]
                if slotp == 0 then
                    goto .fail
                end

                // Build EVENT_DATA_SEND and move attenuated tx_end (RIGHT_WRITE | RIGHT_TRANSFER) to source_slot
                addr_stack @a0, frame.ev
                a1 = proto.DataSendEvent.SIZE
                invoke mem.zero

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_DATA_SEND
                mem16[t0 + proto.Header.kind] = t1
                t1 = proto.DataSendEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = mem16[offp + pstate.DataOfferSlot.offer_kind]
                mem32[t0 + proto.Header.aux] = t1:32
                t1 = mem64[stack + frame.req_oid]
                mem64[t0 + proto.DataSendEvent.offer_id] = t1

                a0 := t0
                a0 += proto.DataSendEvent.mime_type
                a1 = mem64[stack + frame.match_off]
                a2 = proto.MIME_TYPE_MAX
                invoke mem.copy

                a0 := slotp
                addr_stack @a1, frame.ev
                a2 = proto.DataSendEvent.SIZE
                a3 := rxh_v
                movi @a4, typ.RIGHT_WRITE | typ.RIGHT_TRANSFER
                invoke pstate.send_channel_bytes_move_rights
                if r0 ~= err.OK then
                    goto .fail
                end

                // Update per-offer / rate budget on successful forward
                if is_drop ~= 0 then
                    t0 = mem16[offp + pstate.DataOfferSlot.remaining_reqs]
                    if t0 >u 0 then
                        t0 -= 1
                        mem16[offp + pstate.DataOfferSlot.remaining_reqs] = t0
                    end
                else
                    addr @t0, pstate.clip_req_count
                    t1:32 = mem32[t0]
                    t1 += 1
                    mem32[t0] = t1:32
                end
                r0 = 1
                goto .done

            .fail:
                r0 = 0
            .done:
            end
            ret
        end

    // handle_client_messages(slot_idx) — drains Emerald Protocol v1 messages from client channel
    align 4
    handle_client_messages:
        do
            let sidx @ abi.s0, slotp @ abi.s1, blen @ abi.s2, kind @ abi.s3, rxh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u pstate.MAX_SURFACES then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(old_vmo: u64, old_va: u64, old_mb: u64, map_b: u64, pool_chg: u64, dmg_i: u64, dmg_cnt: u64, surf_px_x: u64, surf_px_y: u64, sp_rect: u32[4]), align 16
                sidx := a0
                invoke pstate.slot_ptr
                slotp := r0

            .loop:
                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                if t0:32 == 0 then
                    goto .done
                end
                t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                if t0:32 ~= 0 then
                    goto .done
                end
                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                if a0 == 0 then
                    goto .done
                end

                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    // Peer closed or channel error -> animate close or clean up immediately with zero leaks!
                    a0 := sidx
                    invoke close_surface_slot
                    goto .done
                end

                blen := r0
                addr @t0, rx_handle_buf
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    goto .drop_rx_h
                end

                addr @a5, rx_msg_buf
                kind = mem16[a5 + proto.Header.kind]

                // ---- MSG_OPEN ----
                match kind
                when proto.MSG_OPEN then
                    if blen <u proto.OpenRequest.SIZE then
                        goto .drop_rx_h
                    end

                    // Atomic staged re-open for already-presented ROLE_PANEL:
                    // never overwrite live x/y/width/height/exclusive_zone/open_anim/shadow_focus/cursor_kind before MSG_PRESENT!
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if a0:32 >=u 2 then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.has_presented]
                        if a0:32 ~= 0 then
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            if a0:32 == proto.ROLE_PANEL then
                                a1:32 = mem32[a5 + proto.OpenRequest.role]
                                if a1:32 == proto.ROLE_PANEL then
                                    movi @t0, 16384
                                    a2:32 = mem32[a5 + proto.OpenRequest.width]
                                    if a2 <u 64 then
                                        a2 = 400
                                    elseif a2 >u t0 then
                                        a2 := t0
                                    end
                                    a3:32 = mem32[a5 + proto.OpenRequest.height]
                                    if a3 <u 24 then
                                        a3 = 300
                                    elseif a3 >u t0 then
                                        a3 := t0
                                    end
                                    mem64[stack + frame.old_va] = a2            // req_w
                                    mem64[stack + frame.old_mb] = a3            // req_h

                                    // Update CSS backdrop-blur sigma (bits 0..7), sat_q8 (bits 8..19) & bri_q8 (bits 20..31) on staged ROLE_PANEL re-open & mark cache dirty
                                    a1:32 = mem32[a5 + proto.Header.aux]
                                    a0 := a1
                                    a0 &= 0xFF
                                    if a0 >u 48 then
                                        a0 = 48
                                    end
                                    addr @t0, pstate.surface_blur_sigma
                                    mem16[t0 + sidx * 2] = a0
                                    a0 := a1
                                    a0 >>= 8
                                    a0 &= 0xFFF
                                    if a0 >u 1024 then
                                        a0 = 1024
                                    end
                                    addr @t0, pstate.surface_blur_sat_q8
                                    mem16[t0 + sidx * 2] = a0
                                    a1 >>= 20
                                    a1 &= 0xFFF
                                    if a1 >u 1024 then
                                        a1 = 1024
                                    end
                                    addr @t0, pstate.surface_blur_bri_q8
                                    mem16[t0 + sidx * 2] = a1
                                    a0 := sidx
                                    invoke pstate.backdrop_cache_ptr
                                    if r0 ~= 0 then
                                        t1 = 1
                                        mem32[r0 + pstate.SurfaceBackdropCache.dirty] = t1:32
                                    end
                                    addr @a5, rx_msg_buf
                                    a0:32 = mem32[a5 + proto.OpenRequest.exclusive_zone]
                                    mem32[slotp + pstate.SurfaceSlot.pend_excl_zone] = a0:32
                                    a0:32 = mem32[a5 + proto.OpenRequest.surface_flags]
                                    mem32[slotp + pstate.SurfaceSlot.pend_sflags] = a0:32
                                    t1 = 1
                                    mem32[slotp + pstate.SurfaceSlot.pend_has_sflags] = t1:32
                                    mem64[stack + frame.dmg_i] = a0             // req_sflags
                                    a0:32 = mem32[a5 + proto.OpenRequest.anchor]
                                    mem64[stack + frame.dmg_cnt] = a0           // req_anchor

                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                    invoke math.px_to_pt
                                    mem64[stack + frame.old_vmo] = r0           // screen_log_w
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                    invoke math.px_to_pt
                                    a3 := r0                                    // screen_log_h
                                    a2 = mem64[stack + frame.old_vmo]           // screen_log_w
                                    a0 = mem64[stack + frame.old_va]            // req_w
                                    a1 = mem64[stack + frame.old_mb]            // req_h
                                    a4 = mem64[stack + frame.dmg_cnt]           // req_anchor

                                    if a4:32 == proto.ANCHOR_TOP then
                                        t1 = 0
                                        mem32[slotp + pstate.SurfaceSlot.pend_x] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_y] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_w] = a2:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_h] = a1:32
                                    elseif a4:32 == proto.ANCHOR_BOTTOM then
                                        if a0 <u a2 then
                                            t1 := a2
                                            t1 -= a0
                                            t1 >>= 1
                                        else
                                            t1 = 0
                                            a0 := a2
                                        end
                                        mem32[slotp + pstate.SurfaceSlot.pend_x] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_w] = a0:32
                                        t1 := a3
                                        if t1 >u a1 then
                                            t1 -= a1
                                        else
                                            t1 = 0
                                        end
                                        mem32[slotp + pstate.SurfaceSlot.pend_y] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_h] = a1:32
                                    else
                                        t1 := a2
                                        if t1 >u a0 then
                                            t1 -= a0
                                            t1 >>= 1
                                        else
                                            t1 = 0
                                        end
                                        mem32[slotp + pstate.SurfaceSlot.pend_x] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_w] = a0:32
                                        t1 := a3
                                        if t1 >u a1 then
                                            t1 -= a1
                                            t1 >>= 1
                                        else
                                            t1 = 0
                                        end
                                        mem32[slotp + pstate.SurfaceSlot.pend_y] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_h] = a1:32
                                    end

                                    t1 = 1
                                    mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32

                                    // Update FLAG_KEY_GRAB bit immediately on live surface_flags for input/dismiss handling
                                    // while keeping all other flags staged until MSG_PRESENT.
                                    a0 = mem64[stack + frame.dmg_i]             // req_sflags
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                                    t1 = proto.FLAG_KEY_GRAB
                                    t1 = ~t1
                                    t0 &= t1
                                    a1 := a0
                                    a1 &= proto.FLAG_KEY_GRAB
                                    t0 |= a1
                                    mem32[slotp + pstate.SurfaceSlot.surface_flags] = t0:32

                                    // Update focus for FLAG_KEY_GRAB & emit exactly ONE EVENT_CONFIGURED (never duplicate!)
                                    t1 = 0
                                    mem64[stack + frame.pool_chg] = t1          // sent_cfg = 0
                                    addr @t0, pstate.comp
                                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                                    if t1:32 == 0 then
                                        if a1 ~= 0 then
                                            t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                                            if t1 ~= sidx then
                                                t1 = 1
                                                mem64[stack + frame.pool_chg] = t1
                                            end
                                            a0 := sidx
                                            invoke inp.set_focus
                                        else
                                            t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                                            if t1 == sidx then
                                                a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                                invoke pstate.find_topmost_window
                                                a0 := r0
                                                invoke inp.set_focus
                                                t1 = 1
                                                mem64[stack + frame.pool_chg] = t1
                                            end
                                        end
                                    end
                                    t1 = mem64[stack + frame.pool_chg]
                                    if t1 == 0 then
                                        a0 := slotp
                                        invoke pstate.send_configure
                                    end
                                    goto .drop_rx_h
                                end
                            end
                        end
                    end

                    a2:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if a2:32 <u 2 then
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.next_surface_id]
                        a1 := a0
                        a1 += 1
                        mem32[t0 + pstate.CompositorState.next_surface_id] = a1:32
                        mem32[slotp + pstate.SurfaceSlot.surface_id] = a0:32
                        a0 := sidx
                        invoke pstate.init_swap_slot
                        addr @a5, rx_msg_buf
                    end

                    a1:32 = mem32[a5 + proto.OpenRequest.role]
                    if a1 == 0 then
                        a1 = proto.ROLE_WINDOW
                    end
                    // Security invariant: ONLY trusted panels (SHELL_CLIENT_FLAG_PANEL on SHELL_ADD_CLIENT)
                    // may open ROLE_PANEL or grab global keyboard focus (FLAG_KEY_GRAB).
                    // Non-panel clients (primary OR secondary MSG_CREATE_WINDOW) can NEVER impersonate
                    // ROLE_PANEL, set FLAG_KEY_GRAB, or attach a modal ROLE_DIALOG to another client group!
                    t0 := sidx
                    t0 <<= 2
                    addr @t1, pstate.surface_allow_panel
                    t1:32 = mem32[t1 + t0]
                    if t1:32 == 0 then
                        if a1 == proto.ROLE_PANEL then
                            a1 = proto.ROLE_WINDOW
                        end
                    end
                    mem32[slotp + pstate.SurfaceSlot.role] = a1:32
                    a2:32 = mem32[a5 + proto.OpenRequest.anchor]
                    mem32[slotp + pstate.SurfaceSlot.anchor] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.exclusive_zone]
                    mem32[slotp + pstate.SurfaceSlot.exclusive_zone] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.corner_radius]
                    if a2 == 0 then
                        if a1 == proto.ROLE_WINDOW then
                            a2 = 6
                        end
                    end
                    mem32[slotp + pstate.SurfaceSlot.corner_radius] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.surface_flags]
                    if t1:32 == 0 then
                        t0 = proto.FLAG_KEY_GRAB
                        t0 = ~t0
                        a2 &= t0
                    end
                    mem32[slotp + pstate.SurfaceSlot.surface_flags] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.parent_id]
                    if t1:32 == 0 then
                        if a2:32 ~= 0 then
                            a0 := a2
                            invoke pstate.find_slot_by_id
                            addr @a5, rx_msg_buf
                            if r0 >=s 0 then
                                t0 := r0
                                t0 <<= 2
                                addr @t1, pstate.surface_group
                                a0:32 = mem32[t1 + t0]
                                t0 := sidx
                                t0 <<= 2
                                a3:32 = mem32[t1 + t0]
                                if a0:32 == a3:32 then
                                    a2:32 = mem32[a5 + proto.OpenRequest.parent_id]
                                else
                                    a2 = 0
                                end
                            else
                                a2 = 0
                            end
                        end
                    end
                    mem32[slotp + pstate.SurfaceSlot.parent_id] = a2:32

                    // Requested CSS backdrop-blur sigma in pt (bits 0..7; 0 = default, clamped <= 48),
                    // optional linear12 saturation sat_q8 (bits 8..19; 0 = identity 256, clamped <= 1024),
                    // and optional linear12 brightness bri_q8 (bits 20..31; 0 = identity 256, clamped <= 1024)
                    a3:32 = mem32[a5 + proto.Header.aux]
                    a2 := a3
                    a2 &= 0xFF
                    if a2 >u 48 then
                        a2 = 48
                    end
                    addr @t0, pstate.surface_blur_sigma
                    mem16[t0 + sidx * 2] = a2
                    a2 := a3
                    a2 >>= 8
                    a2 &= 0xFFF
                    if a2 >u 1024 then
                        a2 = 1024
                    end
                    addr @t0, pstate.surface_blur_sat_q8
                    mem16[t0 + sidx * 2] = a2
                    a3 >>= 20
                    a3 &= 0xFFF
                    if a3 >u 1024 then
                        a3 = 1024
                    end
                    addr @t0, pstate.surface_blur_bri_q8
                    mem16[t0 + sidx * 2] = a3

                    // Free cached backdrop VMO if FLAG_BACKDROP_BLUR was cleared, else mark dirty for new sigma/geometry
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                    t0 &= proto.FLAG_BACKDROP_BLUR
                    if t0 == 0 then
                        a0 := sidx
                        invoke pstate.free_backdrop_cache
                        a0 := sidx
                        invoke pstate.clear_blur_subrect
                    else
                        a0 := sidx
                        invoke pstate.backdrop_cache_ptr
                        if r0 ~= 0 then
                            t1 = 1
                            mem32[r0 + pstate.SurfaceBackdropCache.dirty] = t1:32
                        end
                    end
                    addr @a5, rx_msg_buf

                    movi @t0, 16384
                    a2:32 = mem32[a5 + proto.OpenRequest.min_width]
                    if a2 <u 64 then
                        a2 = 120
                    elseif a2 >u t0 then
                        a2 := t0
                    end
                    mem32[slotp + pstate.SurfaceSlot.min_width] = a2:32
                    a3:32 = mem32[a5 + proto.OpenRequest.min_height]
                    if a3 <u 48 then
                        a3 = 80
                    elseif a3 >u t0 then
                        a3 := t0
                    end
                    mem32[slotp + pstate.SurfaceSlot.min_height] = a3:32

                    a2:32 = mem32[a5 + proto.OpenRequest.width]
                    if a2 <u 64 then
                        a2 = 400
                    elseif a2 >u t0 then
                        a2 := t0
                    end
                    a3:32 = mem32[a5 + proto.OpenRequest.height]
                    if a3 <u 24 then
                        a3 = 300
                    elseif a3 >u t0 then
                        a3 := t0
                    end
                    mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                    mem32[slotp + pstate.SurfaceSlot.saved_width] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.saved_height] = a3:32

                    // Copy bounded title & app_id
                    a2:32 = mem32[a5 + proto.OpenRequest.title_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem32[slotp + pstate.SurfaceSlot.title_len] = a2:32
                    a0 := slotp
                    a0 += pstate.SurfaceSlot.title
                    a1 := a5
                    a1 += proto.OpenRequest.title
                    invoke mem.copy
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                    a1 := slotp
                    a1 += pstate.SurfaceSlot.title
                    t1 = 0
                    mem8[a1 + a2] = t1

                    addr @a5, rx_msg_buf
                    a2:32 = mem32[a5 + proto.OpenRequest.app_id_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem32[slotp + pstate.SurfaceSlot.app_id_len] = a2:32
                    a0 := slotp
                    a0 += pstate.SurfaceSlot.app_id
                    a1 := a5
                    a1 += proto.OpenRequest.app_id
                    invoke mem.copy
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.app_id_len]
                    a1 := slotp
                    a1 += pstate.SurfaceSlot.app_id
                    t1 = 0
                    mem8[a1 + a2] = t1

                    // Assign workspace, Z order, panel visibility & mark open (in_use = 2)
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                    mem32[slotp + pstate.SurfaceSlot.workspace] = a2:32
                    a2:32 = mem32[t0 + pstate.CompositorState.next_z_order]
                    a2 += 1
                    mem32[t0 + pstate.CompositorState.next_z_order] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.z_order] = a2:32
                    a2 = 1
                    mem32[slotp + pstate.SurfaceSlot.panel_visible] = a2:32
                    a2 = proto.CURSOR_DEFAULT
                    mem32[slotp + pstate.SurfaceSlot.cursor_kind] = a2:32
                    movi @a2, math.SCALE_ONE
                    mem32[slotp + pstate.SurfaceSlot.open_anim_q16] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.geom_anim_q16] = a2:32
                    a2 = 0
                    mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.closing] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.pend_has_sflags] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = a2:32
                    a2 = 2
                    mem32[slotp + pstate.SurfaceSlot.in_use] = a2:32

                    // Initial placement by role
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                    if a1:32 == proto.ROLE_PANEL then
                        invoke pstate.recompute_work_area
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        mem64[stack + frame.old_vmo] = r0       // screen_log_w
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        a3 := r0                                // screen_log_h
                        a2 = mem64[stack + frame.old_vmo]       // screen_log_w

                        a4:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                        if a4:32 == proto.ANCHOR_TOP then
                            t1 = 0
                            mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                        elseif a4:32 == proto.ANCHOR_BOTTOM then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            if t0 <u a2 then
                                t1 := a2
                                t1 -= t0
                                t1 >>= 1
                            else
                                t1 = 0
                                mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                            end
                            mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            t1 := a3
                            if t1 >u t0 then
                                t1 -= t0
                            else
                                t1 = 0
                            end
                            mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                        else
                            // ANCHOR_OVERLAY centered
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            t1 := a2
                            if t1 >u t0 then
                                t1 -= t0
                                t1 >>= 1
                            else
                                t1 = 0
                            end
                            mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            t1 := a3
                            if t1 >u t0 then
                                t1 -= t0
                                t1 >>= 1
                            else
                                t1 = 0
                            end
                            mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                        end
                    elseif a1:32 == proto.ROLE_POPOVER then
                        // Anchor relative to parent_id + (anchor, exclusive_zone), then clamp/flip inside [0..log_scr)
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.parent_id]
                        if a0 ~= 0 then
                            invoke pstate.find_slot_by_id
                            if r0 >=s 0 then
                                a0 := r0
                                invoke pstate.slot_ptr
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.x]
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.y]
                            else
                                t0 = 0
                                t1 = 0
                            end
                        else
                            t0 = 0
                            t1 = 0
                        end
                        t0 = sext32(t0)
                        t1 = sext32(t1)
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                        a3:32 = mem32[slotp + pstate.SurfaceSlot.exclusive_zone]
                        a2 += t0
                        a3 += t1
                        mem64[stack + frame.old_vmo] = a2       // raw popover x
                        mem64[stack + frame.old_va] = a3        // raw popover y

                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        mem64[stack + frame.old_mb] = r0        // log_scr_w
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        a3 := r0                                // log_scr_h
                        a2 = mem64[stack + frame.old_mb]        // log_scr_w

                        // Clamp/flip X inside [0, log_scr_w - width]
                        a0 = mem64[stack + frame.old_vmo]
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        t1 := a0
                        t1 += t0
                        if t1 >s a2 then
                            a0 := a2
                            a0 -= t0
                        end
                        if a0 <s 0 then
                            a0 = 0
                        end
                        mem32[slotp + pstate.SurfaceSlot.x] = a0:32

                        // Flip upward if overflowing bottom, then clamp inside [0, log_scr_h - height]
                        a1 = mem64[stack + frame.old_va]
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        t1 := a1
                        t1 += t0
                        if t1 >s a3 then
                            if a1 >=s t0 then
                                a1 -= t0
                            else
                                a1 := a3
                                a1 -= t0
                            end
                        end
                        if a1 <s 0 then
                            a1 = 0
                        end
                        mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                    elseif a1:32 == proto.ROLE_DIALOG then
                        // Compute bottom dock clearance (DOCK_CLEARANCE_PT if an ANCHOR_BOTTOM panel exists)
                        invoke pstate.dock_clearance_pt
                        mem64[stack + frame.old_vmo] = r0   // dock_clear
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        a2 = mem64[stack + frame.old_vmo]
                        if r0 >u a2 then
                            r0 -= a2
                        end
                        mem64[stack + frame.old_va] = r0    // max_bottom = log_scr_h - dock_clear

                        // ROLE_DIALOG: center over parent_id (or work area if parentless) & inherit parent workspace
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.parent_id]
                        a4 = 0
                        if a0 ~= 0 then
                            invoke pstate.find_slot_by_id
                            if r0 >=s 0 then
                                a0 := r0
                                invoke pstate.slot_ptr
                                a4 := r0
                            end
                        end
                        if a4 ~= 0 then
                            t0:32 = mem32[a4 + pstate.SurfaceSlot.workspace]
                            mem32[slotp + pstate.SurfaceSlot.workspace] = t0:32
                            a0 = smem32[a4 + pstate.SurfaceSlot.x]
                            a1 = smem32[a4 + pstate.SurfaceSlot.y]
                            a2:32 = mem32[a4 + pstate.SurfaceSlot.width]
                            a3:32 = mem32[a4 + pstate.SurfaceSlot.height]
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            a2 -= t0
                            a2 >>>= 1
                            a0 += a2
                            a3 -= t1
                            a3 >>>= 1
                            a1 += a3
                        else
                            addr @t0, pstate.comp
                            a0:32 = mem32[t0 + pstate.CompositorState.work_x]
                            a1:32 = mem32[t0 + pstate.CompositorState.work_y]
                            a2:32 = mem32[t0 + pstate.CompositorState.work_w]
                            a3 = mem64[stack + frame.old_va]
                            if a3 >s a1 then
                                a3 -= a1
                            else
                                a3:32 = mem32[t0 + pstate.CompositorState.work_h]
                            end
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            if a2 >u t0 then
                                a2 -= t0
                                a2 >>= 1
                                a0 += a2
                            end
                            if a3 >u t1 then
                                a3 -= t1
                                a3 >>= 1
                                a1 += a3
                            end
                        end
                        // Clamp inside work area with bottom dock clearance
                        addr @a4, pstate.comp
                        a2:32 = mem32[a4 + pstate.CompositorState.work_x]
                        a3:32 = mem32[a4 + pstate.CompositorState.work_w]
                        a3 += a2
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        t1 := a0
                        t1 += t0
                        if t1 >s a3 then
                            a0 := a3
                            a0 -= t0
                        end
                        if a0 <s a2 then
                            a0 := a2
                        end
                        a3 = mem64[stack + frame.old_va]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        t0 := a1
                        t0 += t1
                        if t0 >s a3 then
                            a1 := a3
                            a1 -= t1
                        end
                        a2:32 = mem32[a4 + pstate.CompositorState.work_y]
                        a2 += 4
                        if a1 <s a2 then
                            a1 := a2
                        end
                        mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                        mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                        a0 := slotp
                        invoke pstate.clamp_window_to_work_area
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                        mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                        mem32[slotp + pstate.SurfaceSlot.saved_y] = a1:32
                    else
                        // ROLE_WINDOW: reserve bottom dock clearance (DOCK_CLEARANCE_PT when ANCHOR_BOTTOM panel exists)
                        invoke pstate.dock_clearance_pt
                        mem64[stack + frame.old_vmo] = r0   // dock_clear
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        a2 = mem64[stack + frame.old_vmo]
                        if r0 >u a2 then
                            r0 -= a2
                        end
                        mem64[stack + frame.old_va] = r0    // max_bottom = log_scr_h - dock_clear

                        // Clamp resizable ROLE_WINDOW initial size to fit above Pelipper dock & within screen width
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                        t0 &= proto.FLAG_RESIZABLE
                        if t0 ~= 0 then
                            addr @t0, pstate.comp
                            a2:32 = mem32[t0 + pstate.CompositorState.work_w]
                            a3 = mem64[stack + frame.old_va]
                            a1:32 = mem32[t0 + pstate.CompositorState.work_y]
                            a1 += 4
                            if a3 >s a1 then
                                a3 -= a1
                            else
                                a3:32 = mem32[t0 + pstate.CompositorState.work_h]
                            end
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            if t0 >u a2 then
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.min_width]
                                if a2 <u t1 then
                                    a2 := t1
                                end
                                mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                                mem32[slotp + pstate.SurfaceSlot.saved_width] = a2:32
                            end
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            if t0 >u a3 then
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.min_height]
                                if a3 <u t1 then
                                    a3 := t1
                                end
                                mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                                mem32[slotp + pstate.SurfaceSlot.saved_height] = a3:32
                            end
                        end

                        // Placement priority: 1) FLAG_RESTORE_POS hint, 2) Spatial Memory + same-origin cascade, 3) centered work-area cascade
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                        t0 &= proto.FLAG_RESTORE_POS
                        if t0 ~= 0 then
                            a0 = smem32[slotp + pstate.SurfaceSlot.anchor]
                            a1 = smem32[slotp + pstate.SurfaceSlot.exclusive_zone]
                            mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                            mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                            a0 := slotp
                            invoke pstate.clamp_window_to_work_area
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                            a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                            mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                            mem32[slotp + pstate.SurfaceSlot.saved_y] = a1:32
                        else
                            a0 := slotp
                            addr_stack @a1, frame.sp_rect
                            invoke pstate.spatial_record_lookup
                            if r0 ~= 0 then
                                // Restore size for resizable windows (clamped to [min..work_area])
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                                t0 &= proto.FLAG_RESIZABLE
                                if t0 ~= 0 then
                                    addr_stack @t1, frame.sp_rect
                                    a2:32 = mem32[t1 + 8]
                                    a3:32 = mem32[t1 + 12]
                                    addr @t0, pstate.comp
                                    a4:32 = mem32[t0 + pstate.CompositorState.work_w]
                                    if a2 >u a4 then
                                        a2 := a4
                                    end
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.min_width]
                                    if a2 <u t1 then
                                        a2 := t1
                                    end
                                    a4 = mem64[stack + frame.old_va]
                                    a1:32 = mem32[t0 + pstate.CompositorState.work_y]
                                    a1 += 4
                                    if a4 >s a1 then
                                        a4 -= a1
                                    else
                                        a4:32 = mem32[t0 + pstate.CompositorState.work_h]
                                    end
                                    if a3 >u a4 then
                                        a3 := a4
                                    end
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.min_height]
                                    if a3 <u t1 then
                                        a3 := t1
                                    end
                                    mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                                    mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                                    mem32[slotp + pstate.SurfaceSlot.saved_width] = a2:32
                                    mem32[slotp + pstate.SurfaceSlot.saved_height] = a3:32
                                end

                                // Restore (x, y) with (+24, +24) cascade if another live window occupies the same origin
                                addr_stack @t1, frame.sp_rect
                                a0 = smem32[t1 + 0]
                                a1 = smem32[t1 + 4]
                                mem64[stack + frame.surf_px_x] = a0
                                mem64[stack + frame.surf_px_y] = a1
                                t0 = 0
                                mem64[stack + frame.dmg_cnt] = t0       // cascade pass counter (0..7)
                                while t0 <u 8 do
                                    t1 = 0
                                    mem64[stack + frame.pool_chg] = t1  // collision = 0
                                    a2 = 0
                                    while a2 <u pstate.MAX_SURFACES do
                                        if a2 ~= sidx then
                                            mem64[stack + frame.dmg_i] = a2
                                            a0 := a2
                                            invoke pstate.slot_ptr
                                            a2 = mem64[stack + frame.dmg_i]
                                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                            if t0:32 >=u 2 then
                                                t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                                if t0:32 == 0 then
                                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                                    if t0:32 == proto.ROLE_WINDOW then
                                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                                        t1:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                                                        if t0:32 == t1:32 then
                                                            a3 = smem32[r0 + pstate.SurfaceSlot.x]
                                                            a4 = mem64[stack + frame.surf_px_x]
                                                            a3 -= a4
                                                            if a3 <s 0 then
                                                                a3 = -a3
                                                            end
                                                            if a3 <s 12 then
                                                                a3 = smem32[r0 + pstate.SurfaceSlot.y]
                                                                a4 = mem64[stack + frame.surf_px_y]
                                                                a3 -= a4
                                                                if a3 <s 0 then
                                                                    a3 = -a3
                                                                end
                                                                if a3 <s 12 then
                                                                    t1 = 1
                                                                    mem64[stack + frame.pool_chg] = t1
                                                                end
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                        a2 += 1
                                    end
                                    t1 = mem64[stack + frame.pool_chg]
                                    if t1 == 0 then
                                        t0 = 8
                                    else
                                        a0 = mem64[stack + frame.surf_px_x]
                                        a0 += 24
                                        mem64[stack + frame.surf_px_x] = a0
                                        a1 = mem64[stack + frame.surf_px_y]
                                        a1 += 24
                                        mem64[stack + frame.surf_px_y] = a1
                                        t0 = mem64[stack + frame.dmg_cnt]
                                        t0 += 1
                                        mem64[stack + frame.dmg_cnt] = t0
                                    end
                                end
                                a0 = mem64[stack + frame.surf_px_x]
                                a1 = mem64[stack + frame.surf_px_y]
                                mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                                a0 := slotp
                                invoke pstate.clamp_window_to_work_area
                                a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                                a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                                mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                                mem32[slotp + pstate.SurfaceSlot.saved_y] = a1:32
                            else
                                // Center in work area (above dock clearance) with gentle cascade
                                addr @t0, pstate.comp
                                a0:32 = mem32[t0 + pstate.CompositorState.work_x]
                                a1:32 = mem32[t0 + pstate.CompositorState.work_y]
                                a2:32 = mem32[t0 + pstate.CompositorState.work_w]
                                a3 = mem64[stack + frame.old_va]
                                if a3 >s a1 then
                                    a3 -= a1
                                else
                                    a3:32 = mem32[t0 + pstate.CompositorState.work_h]
                                end
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                if a2 >u t0 then
                                    a2 -= t0
                                    a2 >>= 1
                                    a0 += a2
                                end
                                if a3 >u t1 then
                                    a3 -= t1
                                    a3 >>= 1
                                    a1 += a3
                                end
                                // Slight cascade for multiple windows ((surface_id - 1) & 3) * 24
                                a4:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                                a4 -= 1
                                a4 &= 3
                                t0 = 24
                                a4 *= t0
                                a0 += a4
                                a1 += a4

                                // Clamp so window bottom NEVER overlaps Pelipper dock & top stays below Wingull!
                                addr @a4, pstate.comp
                                a2:32 = mem32[a4 + pstate.CompositorState.work_x]
                                a3:32 = mem32[a4 + pstate.CompositorState.work_w]
                                a3 += a2
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                t1 := a0
                                t1 += t0
                                if t1 >s a3 then
                                    a0 := a3
                                    a0 -= t0
                                end
                                if a0 <s a2 then
                                    a0 := a2
                                end
                                a3 = mem64[stack + frame.old_va]
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                t0 := a1
                                t0 += t1
                                if t0 >s a3 then
                                    a1 := a3
                                    a1 -= t1
                                end
                                t0 = mem64[stack + frame.old_vmo]
                                if t0 ~= 0 then
                                    a2:32 = mem32[a4 + pstate.CompositorState.work_y]
                                    a2 += 4
                                    if a1 <s a2 then
                                        a1 := a2
                                    end
                                else
                                    a2:32 = mem32[a4 + pstate.CompositorState.work_y]
                                    if a1 <s a2 then
                                        a1 := a2
                                    end
                                end
                                mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                                a0 := slotp
                                invoke pstate.clamp_window_to_work_area
                                a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                                a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                                mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                                mem32[slotp + pstate.SurfaceSlot.saved_y] = a1:32
                            end
                        end
                    end

                    // Log `[porygon] opened <title>\n`
                    addr @a0, str_opened_pfx
                    invoke pstate.log_cstr
                    a0 := slotp
                    a0 += pstate.SurfaceSlot.title
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                    invoke pstate.log_bytes
                    addr @a0, str_nl
                    invoke pstate.log_cstr

                    // Focus windows/dialogs/key-grab surfaces; send initial EVENT_CONFIGURED
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                    a2 = 0
                    if a1:32 == proto.ROLE_WINDOW then
                        a2 = 1
                    elseif a1:32 == proto.ROLE_DIALOG then
                        a2 = 1
                    else
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                        a1 &= proto.FLAG_KEY_GRAB
                        if a1 ~= 0 then
                            a2 = 1
                        end
                    end
                    t1 = 0
                    mem64[stack + frame.pool_chg] = t1          // sent_cfg = 0
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 == 0 then
                        if a2 ~= 0 then
                            // Opened focused: initialize elevation shadow at focused full strength
                            movi @t1, math.SCALE_ONE
                            mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16] = t1:32
                            t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                            if t1 ~= sidx then
                                t1 = 1
                                mem64[stack + frame.pool_chg] = t1
                            end
                            a0 := sidx
                            invoke inp.set_focus
                        else
                            // Panel / popover released FLAG_KEY_GRAB: return focus to topmost window
                            t1:32 = mem32[t0 + pstate.CompositorState.focused_slot]
                            if t1:32 == sidx:32 then
                                a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                invoke pstate.find_topmost_window
                                a0 := r0
                                invoke inp.set_focus
                                t1 = 1
                                mem64[stack + frame.pool_chg] = t1
                            end
                        end
                    end
                    t1 = mem64[stack + frame.pool_chg]
                    if t1 == 0 then
                        a0 := slotp
                        invoke pstate.send_configure
                    end
                    invoke pstate.broadcast_window_list

                // ---- MSG_ATTACH_BUFFERS ----
                when proto.MSG_ATTACH_BUFFERS then
                    if blen <u proto.AttachBuffersRequest.SIZE then
                        goto .drop_rx_h
                    end
                    if rxh == 0 then
                        goto .loop
                    end
                    a0:32 = mem32[a5 + proto.AttachBuffersRequest.width]
                    a1:32 = mem32[a5 + proto.AttachBuffersRequest.height]
                    a2:32 = mem32[a5 + proto.AttachBuffersRequest.stride_bytes]
                    a3:32 = mem32[a5 + proto.AttachBuffersRequest.buffer_count]
                    a4:32 = mem32[a5 + proto.AttachBuffersRequest.pixel_format]

                    if a0 == 0 then
                        goto .drop_rx_h
                    end
                    if a1 == 0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 7680
                    if a0 >u t0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 4320
                    if a1 >u t0 then
                        goto .drop_rx_h
                    end
                    t0 := a0
                    t0 <<= 2
                    if a2 <u t0 then
                        goto .drop_rx_h
                    end
                    if a3 == 0 then
                        goto .drop_rx_h
                    end
                    if a3 >u 2 then
                        goto .drop_rx_h
                    end
                    if a4 >u proto.PIXEL_ARGB8888_PREMUL then
                        goto .drop_rx_h
                    end

                    // Compute required VMO mapping size & validate slot_stride
                    t0 := a1
                    t0 *= a2                    // frame_bytes = height * stride_bytes
                    t1 = mem64[a5 + proto.AttachBuffersRequest.slot_stride]
                    if a3 == 2 then
                        if t1 <u t0 then
                            goto .drop_rx_h
                        end
                        t0 += t1                // total_bytes = slot_stride + frame_bytes
                    end
                    t0 += 4095
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    mem64[stack + frame.map_b] = t0

                    // Map transferred RO VmObj into Porygon's VmSpace (validates kernel VMO size!)
                    movi @a0, pstate.HANDLE_SELF_SPACE
                    a1 = 0
                    a2 := rxh
                    a3 = 0
                    a4 := t0
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .drop_rx_h
                    end

                    // Replace any unpromoted pending VMO safely
                    t0 = mem64[slotp + pstate.SurfaceSlot.pend_vmo]
                    if t0 ~= 0 then
                        mem64[stack + frame.old_va] = r0
                        a0 := t0
                        a1 = mem64[slotp + pstate.SurfaceSlot.pend_va]
                        a2 = mem64[slotp + pstate.SurfaceSlot.pend_map_bytes]
                        invoke pstate.unmap_and_close_vmo
                        r0 = mem64[stack + frame.old_va]
                    end

                    // Stage into pending slot (promoted atomically on next MSG_PRESENT)
                    addr @a5, rx_msg_buf
                    mem64[slotp + pstate.SurfaceSlot.pend_vmo] = rxh
                    mem64[slotp + pstate.SurfaceSlot.pend_va] = r0
                    t0 = mem64[stack + frame.map_b]
                    mem64[slotp + pstate.SurfaceSlot.pend_map_bytes] = t0
                    t0 = mem64[a5 + proto.AttachBuffersRequest.slot_stride]
                    mem64[slotp + pstate.SurfaceSlot.pend_slot_stride] = t0
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.width]
                    mem32[slotp + pstate.SurfaceSlot.pend_width] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.height]
                    mem32[slotp + pstate.SurfaceSlot.pend_height] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.stride_bytes]
                    mem32[slotp + pstate.SurfaceSlot.pend_stride_bytes] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.buffer_count]
                    mem32[slotp + pstate.SurfaceSlot.pend_buf_count] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.pixel_format]
                    mem32[slotp + pstate.SurfaceSlot.pend_pixel_fmt] = t0:32
                    t0 = 1
                    mem32[slotp + pstate.SurfaceSlot.pend_ready] = t0:32
                    a0 := sidx
                    invoke pstate.swap_slot_ptr
                    t0 = proto.PRESENT_MODE_VSYNC
                    mem8[r0 + pstate.SurfaceSwapSlot.pend_present_mode] = t0
                    t0 = 0
                    mem8[r0 + pstate.SurfaceSwapSlot.pend_swap_flags] = t0
                    rxh = 0                     // ownership transferred to pend_vmo!

                // ---- MSG_ATTACH_SWAPCHAIN (v1 additive 2..4 slot 3D VSync/Mailbox & underlay subsurface) ----
                when proto.MSG_ATTACH_SWAPCHAIN then
                    if blen <u proto.AttachSwapchainRequest.SIZE then
                        goto .drop_rx_h
                    end
                    if rxh == 0 then
                        goto .loop
                    end
                    a0:32 = mem32[a5 + proto.AttachSwapchainRequest.width]
                    a1:32 = mem32[a5 + proto.AttachSwapchainRequest.height]
                    a2:32 = mem32[a5 + proto.AttachSwapchainRequest.stride_bytes]
                    a3:32 = mem32[a5 + proto.AttachSwapchainRequest.slot_count]
                    a4:32 = mem32[a5 + proto.AttachSwapchainRequest.pixel_format]

                    if a0 == 0 then
                        goto .drop_rx_h
                    end
                    if a1 == 0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 7680
                    if a0 >u t0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 4320
                    if a1 >u t0 then
                        goto .drop_rx_h
                    end
                    if a3 <u 2 then
                        goto .drop_rx_h
                    end
                    if a3 >u proto.SWAP_MAX_SLOTS then
                        goto .drop_rx_h
                    end
                    if a4 >u proto.PIXEL_RGBA16F then
                        goto .drop_rx_h
                    end
                    t0:32 = mem32[a5 + proto.AttachSwapchainRequest.present_mode]
                    if t0:32 >u proto.PRESENT_MODE_MAILBOX then
                        goto .drop_rx_h
                    end
                    // Reject negative viewport origin or oversized viewport dimensions (> 8K)
                    t0 = smem32[a5 + proto.AttachSwapchainRequest.viewport_x]
                    if t0 <s 0 then
                        goto .drop_rx_h
                    end
                    t0 = smem32[a5 + proto.AttachSwapchainRequest.viewport_y]
                    if t0 <s 0 then
                        goto .drop_rx_h
                    end
                    t0:32 = mem32[a5 + proto.AttachSwapchainRequest.viewport_w]
                    movi @t1, 7680
                    if t0:32 >u t1:32 then
                        goto .drop_rx_h
                    end
                    t0:32 = mem32[a5 + proto.AttachSwapchainRequest.viewport_h]
                    movi @t1, 4320
                    if t0:32 >u t1:32 then
                        goto .drop_rx_h
                    end

                    // Adversarial overflow-checked u64 bounds: bpp = 8 for PIXEL_RGBA16F else 4
                    if a4:32 == proto.PIXEL_RGBA16F then
                        t0 := a0
                        t0 <<= 3                // width * 8
                        t1 := a2
                        t1 &= 7
                    else
                        t0 := a0
                        t0 <<= 2                // width * 4
                        t1 := a2
                        t1 &= 3
                    end
                    if t1 ~= 0 then
                        goto .drop_rx_h
                    end
                    if a2 <u t0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 131072            // 128 KiB/row ceiling (prevents stride*height overflow)
                    if a2 >u t0 then
                        goto .drop_rx_h
                    end

                    t0 := a1
                    t0 *= a2                    // frame_bytes = height * stride_bytes (exact u64)
                    t1 = mem64[a5 + proto.AttachSwapchainRequest.slot_stride]
                    if t1 <u t0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 0x40000000        // 1 GiB/slot ceiling (4 * 1 GiB fits cleanly in u64)
                    if t1 >u t0 then
                        goto .drop_rx_h
                    end
                    t0 := t1
                    t0 *= a3                    // total_bytes = slot_stride * slot_count
                    if t0 <u t1 then
                        goto .drop_rx_h
                    end
                    t1 := t0
                    t0 += 4095
                    if t0 <u t1 then
                        goto .drop_rx_h
                    end
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    if t0 == 0 then
                        goto .drop_rx_h
                    end
                    mem64[stack + frame.map_b] = t0

                    // Map transferred RO VmObj zero-copy into Porygon's VmSpace (kernel validates VMO size >= map_b!)
                    movi @a0, pstate.HANDLE_SELF_SPACE
                    a1 = 0
                    a2 := rxh
                    a3 = 0
                    a4 := t0
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .drop_rx_h
                    end
                    mem64[stack + frame.old_va] = r0    // save new mapped VA across helper calls

                    addr @a5, rx_msg_buf
                    t0:32 = mem32[a5 + proto.AttachSwapchainRequest.swap_flags]
                    t0 &= proto.SWAP_FLAG_SUBSURFACE_3D
                    if t0 ~= 0 then
                        // Route to underlay 3D subsurface (SWAP_FLAG_SUBSURFACE_3D)
                        a0 := sidx
                        invoke pstate.swap_slot_ptr
                        a4 := r0
                        mem64[stack + frame.old_vmo] = a4   // swp
                        a0 = mem64[a4 + pstate.SurfaceSwapSlot.sub_vmo]
                        if a0 ~= 0 then
                            a1 = mem64[a4 + pstate.SurfaceSwapSlot.sub_va]
                            a2 = mem64[a4 + pstate.SurfaceSwapSlot.sub_map_bytes]
                            invoke pstate.unmap_and_close_vmo
                        end
                        a4 = mem64[stack + frame.old_vmo]   // swp
                        addr @a5, rx_msg_buf
                        mem64[a4 + pstate.SurfaceSwapSlot.sub_vmo] = rxh
                        t0 = mem64[stack + frame.old_va]
                        mem64[a4 + pstate.SurfaceSwapSlot.sub_va] = t0
                        t0 = mem64[stack + frame.map_b]
                        mem64[a4 + pstate.SurfaceSwapSlot.sub_map_bytes] = t0
                        t0 = mem64[a5 + proto.AttachSwapchainRequest.slot_stride]
                        mem64[a4 + pstate.SurfaceSwapSlot.sub_slot_stride] = t0
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.width]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_width] = t0:32
                        t1:32 = mem32[a5 + proto.AttachSwapchainRequest.height]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_height] = t1:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.stride_bytes]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_stride_bytes] = a0:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.slot_count]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_buf_count] = a0:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.pixel_format]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_pixel_fmt] = a0:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.present_mode]
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_present_mode] = a0
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.swap_flags]
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_swap_flags] = a0
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.viewport_x]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_vp_x] = a0:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.viewport_y]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_vp_y] = a0:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.viewport_w]
                        if a0:32 == 0 then
                            a0:32 := t0:32
                        end
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_vp_w] = a0:32
                        a0:32 = mem32[a5 + proto.AttachSwapchainRequest.viewport_h]
                        if a0:32 == 0 then
                            a0:32 := t1:32
                        end
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_vp_h] = a0:32
                        t0 = 0xFF
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_front_slot] = t0
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_queued_slot] = t0
                        t0 = 1
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_active] = t0
                        t0 = 0
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_pending_notify] = t0
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask] = t0:32
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_act_slot_idx] = t0:32
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_has_presented] = t0:32
                        rxh = 0                 // ownership transferred to sub_vmo!
                    else
                        // Stage into main surface pending pool (promoted atomically on next MSG_PRESENT)
                        t0 = mem64[slotp + pstate.SurfaceSlot.pend_vmo]
                        if t0 ~= 0 then
                            a0 := t0
                            a1 = mem64[slotp + pstate.SurfaceSlot.pend_va]
                            a2 = mem64[slotp + pstate.SurfaceSlot.pend_map_bytes]
                            invoke pstate.unmap_and_close_vmo
                        end
                        addr @a5, rx_msg_buf
                        mem64[slotp + pstate.SurfaceSlot.pend_vmo] = rxh
                        t0 = mem64[stack + frame.old_va]
                        mem64[slotp + pstate.SurfaceSlot.pend_va] = t0
                        t0 = mem64[stack + frame.map_b]
                        mem64[slotp + pstate.SurfaceSlot.pend_map_bytes] = t0
                        t0 = mem64[a5 + proto.AttachSwapchainRequest.slot_stride]
                        mem64[slotp + pstate.SurfaceSlot.pend_slot_stride] = t0
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.width]
                        mem32[slotp + pstate.SurfaceSlot.pend_width] = t0:32
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.height]
                        mem32[slotp + pstate.SurfaceSlot.pend_height] = t0:32
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.stride_bytes]
                        mem32[slotp + pstate.SurfaceSlot.pend_stride_bytes] = t0:32
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.slot_count]
                        mem32[slotp + pstate.SurfaceSlot.pend_buf_count] = t0:32
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.pixel_format]
                        mem32[slotp + pstate.SurfaceSlot.pend_pixel_fmt] = t0:32
                        t0 = 1
                        mem32[slotp + pstate.SurfaceSlot.pend_ready] = t0:32

                        a0 := sidx
                        invoke pstate.swap_slot_ptr
                        addr @a5, rx_msg_buf
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.present_mode]
                        mem8[r0 + pstate.SurfaceSwapSlot.pend_present_mode] = t0
                        t0:32 = mem32[a5 + proto.AttachSwapchainRequest.swap_flags]
                        mem8[r0 + pstate.SurfaceSwapSlot.pend_swap_flags] = t0
                        rxh = 0                 // ownership transferred to pend_vmo!
                    end

                // ---- MSG_PRESENT ----
                when proto.MSG_PRESENT then
                    if blen <u proto.PresentRequest.SIZE then
                        goto .drop_rx_h
                    end

                    // Check PRESENT_FLAG_SUBSURFACE_3D (bit 31 of header.aux) for underlay 3D subsurface present
                    t0:32 = mem32[a5 + proto.Header.aux]
                    movi @t1, proto.PRESENT_FLAG_SUBSURFACE_3D
                    t0 &= t1
                    if t0 ~= 0 then
                        a0 := sidx
                        invoke pstate.swap_slot_ptr
                        a4 := r0
                        mem64[stack + frame.old_vmo] = a4       // swp
                        t0 = mem8[a4 + pstate.SurfaceSwapSlot.sub_active]
                        if t0 == 0 then
                            goto .drop_rx_h
                        end
                        t0 = mem64[a4 + pstate.SurfaceSwapSlot.sub_va]
                        if t0 == 0 then
                            goto .drop_rx_h
                        end
                        addr @a5, rx_msg_buf
                        a0:32 = mem32[a5 + proto.PresentRequest.slot]
                        a1:32 = mem32[a4 + pstate.SurfaceSwapSlot.sub_buf_count]
                        if a0:32 >=u a1:32 then
                            goto .drop_rx_h
                        end
                        mem64[stack + frame.dmg_i] = a0         // save req_slot

                        // Tear-free Mailbox replacement on underlay 3D subsurface:
                        // Immediately release any superseded uncomposited queued slot (zero VSync stall!).
                        // On ERR_AGAIN (r0 != 0), fold slot bit back into sub_release_mask for retry on next compose!
                        t0 = mem8[a4 + pstate.SurfaceSwapSlot.sub_present_mode]
                        if t0 == proto.PRESENT_MODE_MAILBOX then
                            a1 = smem8[a4 + pstate.SurfaceSwapSlot.sub_queued_slot]
                            a2 = smem8[a4 + pstate.SurfaceSwapSlot.sub_front_slot]
                            if a1 >=s 0 then
                                if a1 ~= a2 then
                                    if a1 ~= a0 then
                                        mem64[stack + frame.old_va] = a1        // save superseded slot across call
                                        a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                        a2 := a1
                                        a1:32 = mem32[a5 + proto.Header.serial]
                                        a3 = proto.SWAP_FLAG_SUBSURFACE_3D
                                        invoke pstate.send_buffer_released
                                        if r0 ~= 0 then
                                            a1 = mem64[stack + frame.old_va]
                                            if a1 <u 32 then
                                                a0 = 1
                                                invoke math.shift_left_var_64
                                                a4 = mem64[stack + frame.old_vmo]
                                                t1:32 = mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask]
                                                t1 |= r0
                                                mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32
                                            end
                                        end
                                    end
                                end
                            end
                            // Clear req_slot bit from sub_release_mask if present
                            a0 = mem64[stack + frame.dmg_i]
                            if a0:32 <u 32 then
                                a1 := a0
                                a0 = 1
                                invoke math.shift_left_var_64
                                r0 = ~r0
                                a4 = mem64[stack + frame.old_vmo]
                                t1:32 = mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask]
                                t1 &= r0
                                mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32
                            end
                        else
                            // VSync subsurface: accumulate retired slot into sub_release_mask (never front)
                            t0:32 = mem32[a4 + pstate.SurfaceSwapSlot.sub_has_presented]
                            if t0:32 ~= 0 then
                                a1:32 = mem32[a4 + pstate.SurfaceSwapSlot.sub_act_slot_idx]
                                if a1:32 ~= a0:32 then
                                    if a1:32 <u 32 then
                                        a0 = 1
                                        invoke math.shift_left_var_64
                                        a4 = mem64[stack + frame.old_vmo]
                                        t1:32 = mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask]
                                        t1 |= r0
                                        mem32[a4 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32
                                    end
                                end
                            end
                        end

                        a4 = mem64[stack + frame.old_vmo]
                        a0 = mem64[stack + frame.dmg_i]
                        addr @a5, rx_msg_buf
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_queued_slot] = a0
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_act_slot_idx] = a0:32
                        t0:32 = mem32[a5 + proto.Header.serial]
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_last_serial] = t0:32
                        t0 = 1
                        mem32[a4 + pstate.SurfaceSwapSlot.sub_has_presented] = t0:32
                        mem8[a4 + pstate.SurfaceSwapSlot.sub_pending_notify] = t0

                        // Fail-closed LOCKED mode: silently ack without screen damage
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.locked]
                        if t1:32 ~= 0 then
                            invoke comp.flush_client_frame_events
                            goto .drop_rx_h
                        end
                        // Dirty parent window viewport region on screen
                        goto .dirty_full_surf
                    end

                    t0 = 0
                    mem64[stack + frame.pool_chg] = t0

                    // Atomically promote pending pool -> active pool, then free OLD active pool!
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.pend_ready]
                    if t0:32 ~= 0 then
                        // If shrinking during STATE_RESIZING or resize_settle, dirty old anchored buffer extent first
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.resize_settle]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        t1 &= proto.STATE_RESIZING
                        t0 |= t1
                        if t0 ~= 0 then
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                            if a0:32 >u 0 then
                                addr @t0, pstate.comp
                                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                invoke math.px_to_pt
                                r0 += 1
                                mem64[stack + frame.surf_px_x] = r0         // old_act_w_pt
                                a0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                                addr @t0, pstate.comp
                                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                                invoke math.px_to_pt
                                r0 += 1
                                mem64[stack + frame.surf_px_y] = r0         // old_act_h_pt

                                t0:32 = mem32[slotp + pstate.SurfaceSlot.resize_settle]
                                if t0:32 ~= 0 then
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.resize_settle_edges]
                                else
                                    addr @t0, pstate.comp
                                    t1:32 = mem32[t0 + pstate.CompositorState.grab_edges]
                                end

                                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                a1 = smem32[slotp + pstate.SurfaceSlot.y]
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                t0 = mem64[stack + frame.surf_px_x]
                                if t0 >s a2 then
                                    a4 := t1
                                    a4 &= proto.EDGE_LEFT
                                    if a4 ~= 0 then
                                        a0 += a2
                                        a0 -= t0
                                    end
                                    a2 := t0
                                end
                                t0 = mem64[stack + frame.surf_px_y]
                                if t0 >s a3 then
                                    a4 := t1
                                    a4 &= proto.EDGE_TOP
                                    if a4 ~= 0 then
                                        a1 += a3
                                        a1 -= t0
                                    end
                                    a3 := t0
                                end
                                a4 = pstate.SHADOW_MARGIN_PT
                                invoke pstate.add_dirty_logical
                            end
                        end

                        t1 = mem64[slotp + pstate.SurfaceSlot.act_vmo]
                        mem64[stack + frame.old_vmo] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.act_va]
                        mem64[stack + frame.old_va] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.act_map_bytes]
                        mem64[stack + frame.old_mb] = t1

                        // Promote pending -> active
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_vmo]
                        mem64[slotp + pstate.SurfaceSlot.act_vmo] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_va]
                        mem64[slotp + pstate.SurfaceSlot.act_va] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_map_bytes]
                        mem64[slotp + pstate.SurfaceSlot.act_map_bytes] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_slot_stride]
                        mem64[slotp + pstate.SurfaceSlot.act_slot_stride] = t1
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_width]
                        mem32[slotp + pstate.SurfaceSlot.act_width] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_height]
                        mem32[slotp + pstate.SurfaceSlot.act_height] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_stride_bytes]
                        mem32[slotp + pstate.SurfaceSlot.act_stride_bytes] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_buf_count]
                        mem32[slotp + pstate.SurfaceSlot.act_buf_count] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_pixel_fmt]
                        mem32[slotp + pstate.SurfaceSlot.act_pixel_fmt] = t1:32

                        t1 = 0
                        mem64[slotp + pstate.SurfaceSlot.pend_vmo] = t1
                        mem64[slotp + pstate.SurfaceSlot.pend_va] = t1
                        mem64[slotp + pstate.SurfaceSlot.pend_map_bytes] = t1
                        mem32[slotp + pstate.SurfaceSlot.pend_ready] = t1:32

                        // Promote staged swapchain present_mode & swap_flags atomically
                        a0 := sidx
                        invoke pstate.swap_slot_ptr
                        t1 = mem8[r0 + pstate.SurfaceSwapSlot.pend_present_mode]
                        mem8[r0 + pstate.SurfaceSwapSlot.act_present_mode] = t1
                        t1 = mem8[r0 + pstate.SurfaceSwapSlot.pend_swap_flags]
                        mem8[r0 + pstate.SurfaceSwapSlot.act_swap_flags] = t1
                        t1 = 0xFF
                        mem8[r0 + pstate.SurfaceSwapSlot.front_slot_idx] = t1
                        mem8[r0 + pstate.SurfaceSwapSlot.queued_slot_idx] = t1

                        // Now safely unmap & close the old active VMO
                        a0 = mem64[stack + frame.old_vmo]
                        a1 = mem64[stack + frame.old_va]
                        a2 = mem64[stack + frame.old_mb]
                        invoke pstate.unmap_and_close_vmo

                        t1 = 1
                        mem64[stack + frame.pool_chg] = t1
                    end

                    t0 = mem64[slotp + pstate.SurfaceSlot.act_va]
                    if t0 == 0 then
                        goto .drop_rx_h
                    end
                    addr @a5, rx_msg_buf
                    a0:32 = mem32[a5 + proto.PresentRequest.slot]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.act_buf_count]
                    if a0:32 >=u a1:32 then
                        goto .drop_rx_h
                    end
                    mem64[stack + frame.dmg_i] = a0             // save req_slot safely across helper calls

                    // Track retired buffer slots cleanly for VSync (1..4 slots) AND tear-free Mailbox!
                    a0 := sidx
                    invoke pstate.swap_slot_ptr
                    a4 := r0
                    mem64[stack + frame.old_vmo] = a4           // save swp across calls
                    t0 = mem8[a4 + pstate.SurfaceSwapSlot.act_present_mode]
                    if t0 == proto.PRESENT_MODE_MAILBOX then
                        // Tear-free Mailbox replacement: if an uncomposited queued_slot_idx exists
                        // and is NOT front_slot_idx and NOT req_slot, immediately send EVENT_BUFFER_RELEASED!
                        // On ERR_AGAIN (r0 != 0), fold slot bit back into release_mask for retry on next compose!
                        // Never release front_slot_idx until AFTER composition finishes!
                        a0 = mem64[stack + frame.dmg_i]         // req_slot
                        a1 = smem8[a4 + pstate.SurfaceSwapSlot.queued_slot_idx]
                        a2 = smem8[a4 + pstate.SurfaceSwapSlot.front_slot_idx]
                        if a1 >=s 0 then
                            if a1 ~= a2 then
                                if a1 ~= a0 then
                                    mem64[stack + frame.old_va] = a1        // save superseded slot across call
                                    addr @a5, rx_msg_buf
                                    a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                    a2 := a1
                                    a1:32 = mem32[a5 + proto.Header.serial]
                                    a3 = 0
                                    invoke pstate.send_buffer_released
                                    if r0 ~= 0 then
                                        a1 = mem64[stack + frame.old_va]
                                        if a1 <u 32 then
                                            a0 = 1
                                            invoke math.shift_left_var_64
                                            t1:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                                            t1 |= r0
                                            mem32[slotp + pstate.SurfaceSlot.release_mask] = t1:32
                                        end
                                    end
                                end
                            end
                        end
                        a4 = mem64[stack + frame.old_vmo]
                        a0 = mem64[stack + frame.dmg_i]
                        mem8[a4 + pstate.SurfaceSwapSlot.queued_slot_idx] = a0
                        // Clear req_slot bit from release_mask if present
                        if a0:32 <u 32 then
                            a1 := a0
                            a0 = 1
                            invoke math.shift_left_var_64
                            r0 = ~r0
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                            t1 &= r0
                            mem32[slotp + pstate.SurfaceSlot.release_mask] = t1:32
                        end
                    else
                        a0 = mem64[stack + frame.dmg_i]
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.act_buf_count]
                        mem8[a4 + pstate.SurfaceSwapSlot.queued_slot_idx] = a0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.has_presented]
                        t1 = mem64[stack + frame.pool_chg]
                        if t0:32 == 0 then
                            t0 = 0
                            mem32[slotp + pstate.SurfaceSlot.release_mask] = t0:32
                            if a1:32 >=u 2 then
                                t0 := a0
                                t0 ^= 1
                            end
                        elseif t1 ~= 0 then
                            t0 = 0
                            mem32[slotp + pstate.SurfaceSlot.release_mask] = t0:32
                            if a1:32 >=u 2 then
                                t0 := a0
                                t0 ^= 1
                            end
                        else
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                            a2:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                            if t0:32 ~= a0:32 then
                                if t0:32 <u 32 then
                                    a0 = 1
                                    a1 := t0
                                    invoke math.shift_left_var_64
                                    a2 |= r0
                                end
                            end
                            a1 = mem64[stack + frame.dmg_i]
                            if a1:32 <u 32 then
                                a0 = 1
                                invoke math.shift_left_var_64
                                r0 = ~r0
                                a2 &= r0
                            end
                            mem32[slotp + pstate.SurfaceSlot.release_mask] = a2:32
                        end
                        mem32[slotp + pstate.SurfaceSlot.prev_slot_idx] = t0:32
                    end

                    // Atomic staged geometry promotion (panel resize / MSG_SET_SIZE) synchronized with matching MSG_PRESENT!
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.pend_geom_ready]
                    if t0:32 ~= 0 then
                        // Always verify active buffer dimensions match staged pend_w x pend_h (even if pool_chg == 1)
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_w]
                        invoke math.scale_q16_min1
                        mem64[stack + frame.old_vmo] = r0
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_h]
                        invoke math.scale_q16_min1
                        a1 := r0
                        a0 = mem64[stack + frame.old_vmo]
                        t1 = 0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                        if t0:32 == a0:32 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                            if t0:32 == a1:32 then
                                t1 = 1
                            end
                        end
                        if t1 ~= 0 then
                            // 1. Mark OLD surface rect dirty first so shrinking panels/popovers restore background cleanly (skip when locked!)
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.locked]
                            if t1:32 == 0 then
                                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                a1 = smem32[slotp + pstate.SurfaceSlot.y]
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
                            end

                            // 2. Promote staged geometry & flags atomically
                            t0 = 0
                            mem64[stack + frame.old_va] = t0            // excl_chg = 0
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            if a0:32 == proto.ROLE_PANEL then
                                a1:32 = mem32[slotp + pstate.SurfaceSlot.exclusive_zone]
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.pend_excl_zone]
                                if a1:32 ~= a2:32 then
                                    t0 = 1
                                    mem64[stack + frame.old_va] = t0
                                end
                                mem32[slotp + pstate.SurfaceSlot.exclusive_zone] = a2:32
                            end
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_x]
                            mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_y]
                            mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_w]
                            mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_h]
                            mem32[slotp + pstate.SurfaceSlot.height] = a0:32
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.pend_has_sflags]
                            if a0:32 ~= 0 then
                                a1:32 = mem32[slotp + pstate.SurfaceSlot.pend_sflags]
                                mem32[slotp + pstate.SurfaceSlot.surface_flags] = a1:32
                                t0 = 0
                                mem32[slotp + pstate.SurfaceSlot.pend_has_sflags] = t0:32
                            end
                            // Free backdrop cache if FLAG_BACKDROP_BLUR was cleared, else mark own cache dirty for new geometry
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                            t0 &= proto.FLAG_BACKDROP_BLUR
                            if t0 == 0 then
                                a0 := sidx
                                invoke pstate.free_backdrop_cache
                                a0 := sidx
                                invoke pstate.clear_blur_subrect
                            else
                                a0 := sidx
                                invoke pstate.backdrop_cache_ptr
                                if r0 ~= 0 then
                                    t1 = 1
                                    mem32[r0 + pstate.SurfaceBackdropCache.dirty] = t1:32
                                end
                            end
                            t0 = 0
                            mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t0:32

                            t0 = mem64[stack + frame.old_va]
                            if t0 ~= 0 then
                                invoke pstate.recompute_work_area
                            end
                            t1 = 1
                            mem64[stack + frame.pool_chg] = t1          // force .dirty_full_surf for NEW rect!
                        end
                    end

                    // Clear resize_settle once client presents a matching buffer after GRAB_RESIZE mouse-up
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.resize_settle]
                    if t0:32 ~= 0 then
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        invoke math.scale_q16_min1
                        mem64[stack + frame.old_vmo] = r0
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        invoke math.scale_q16_min1
                        a1 := r0
                        a0 = mem64[stack + frame.old_vmo]
                        t1 = 0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                        if t0:32 == a0:32 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                            if t0:32 == a1:32 then
                                t1 = 1
                            end
                        end
                        if t1 ~= 0 then
                            t0 = 0
                            mem32[slotp + pstate.SurfaceSlot.resize_settle] = t0:32
                            mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t0:32
                            t1 = 1
                            mem64[stack + frame.pool_chg] = t1
                        end
                    end

                    a0 = mem64[stack + frame.dmg_i]
                    addr @a5, rx_msg_buf
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.has_presented]
                    if t0:32 == 0 then
                        t1 = 1
                        mem64[stack + frame.pool_chg] = t1
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.locked]
                        if t1:32 ~= 0 then
                            movi @t1, math.SCALE_ONE
                            mem32[slotp + pstate.SurfaceSlot.open_anim_q16] = t1:32
                        else
                            // Crisp open scale + fade animation on first frame (130 ms window, 110 ms dialog/popover)
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            a4 = 0
                            if t1:32 == proto.ROLE_WINDOW then
                                movi @a4, anim.ANIM_WIN_OPEN_NS
                            elseif t1:32 == proto.ROLE_DIALOG then
                                movi @a4, anim.ANIM_DIALOG_OPEN_NS
                            elseif t1:32 == proto.ROLE_POPOVER then
                                movi @a4, anim.ANIM_DIALOG_OPEN_NS
                            end
                            if a4 ~= 0 then
                                a0 = anim.PROP_WIN_OPEN
                                a1 := sidx
                                movi @a2, 4096
                                movi @a3, math.SCALE_ONE
                                invoke anim.start
                                a0 = mem64[stack + frame.dmg_i]
                                addr @a5, rx_msg_buf
                            end
                        end
                    end
                    mem32[slotp + pstate.SurfaceSlot.act_slot_idx] = a0:32
                    a0:32 = mem32[a5 + proto.Header.serial]
                    mem32[slotp + pstate.SurfaceSlot.last_frame_serial] = a0:32
                    t0 = 1
                    mem32[slotp + pstate.SurfaceSlot.has_presented] = t0:32
                    mem32[slotp + pstate.SurfaceSlot.pending_notify] = t0:32

                    // Fail-closed LOCKED mode: silently ack frame without marking screen damage!
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        invoke comp.flush_client_frame_events
                        goto .drop_rx_h
                    end

                    // Multitasking View localized damage: route ROLE_WINDOW presents to overview thumbnail
                    // and skip hidden Pelipper (ANCHOR_BOTTOM) damage while overview is active.
                    t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                    if t1:32 ~= 0 then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                        if a0:32 == proto.ROLE_WINDOW then
                            a1:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                            a2:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                            if a1:32 == a2:32 then
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                                a3:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                                if a2:32 >u 0 then
                                    if a3:32 >u 0 then
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.overview_x]
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.overview_y]
                                        invoke pstate.add_dirty_px
                                        goto .drop_rx_h
                                    end
                                end
                            end
                            invoke comp.flush_client_frame_events
                            goto .drop_rx_h
                        elseif a0:32 == proto.ROLE_PANEL then
                            a1:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                            if a1:32 == proto.ANCHOR_BOTTOM then
                                a2:32 = mem32[t0 + pstate.CompositorState.overview_exiting]
                                if a2:32 == 0 then
                                    invoke comp.flush_client_frame_events
                                    goto .drop_rx_h
                                end
                            end
                        end
                    end

                    // Record inline DamageRect[0..16] or full surface dirty rect
                    a1:32 = mem32[a5 + proto.PresentRequest.damage_count]
                    mem64[stack + frame.dmg_cnt] = a1
                    t0 = mem64[stack + frame.pool_chg]
                    if t0 ~= 0 then
                        goto .dirty_full_surf
                    end
                    if a1 == 0 then
                        goto .dirty_full_surf
                    end
                    if a1 >u proto.MAX_DAMAGE_RECTS then
                        goto .dirty_full_surf
                    end
                    t0 := a1
                    t0 <<= 4
                    t0 += proto.PresentRequest.SIZE
                    if blen <u t0 then
                        goto .dirty_full_surf
                    end

                    // Compute surface physical origin for translating buffer-local DamageRects
                    addr @t0, pstate.comp
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    a0 = smem32[slotp + pstate.SurfaceSlot.x]
                    invoke math.scale_q16
                    mem64[stack + frame.surf_px_x] = r0

                    addr @t0, pstate.comp
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    a0 = smem32[slotp + pstate.SurfaceSlot.y]
                    invoke math.scale_q16
                    mem64[stack + frame.surf_px_y] = r0

                    t0 = 0
                    mem64[stack + frame.dmg_i] = t0
                    t1 = mem64[stack + frame.dmg_cnt]
                    while t0 <u t1 do
                        a4 := t0
                        a4 <<= 4
                        a4 += proto.PresentRequest.SIZE
                        addr @t1, rx_msg_buf
                        a4 += t1
                        a0:32 = mem32[a4 + proto.DamageRect.x]
                        t1 = mem64[stack + frame.surf_px_x]
                        a0 += t1
                        a1:32 = mem32[a4 + proto.DamageRect.y]
                        t1 = mem64[stack + frame.surf_px_y]
                        a1 += t1
                        a2:32 = mem32[a4 + proto.DamageRect.width]
                        a3:32 = mem32[a4 + proto.DamageRect.height]
                        mem64[stack + frame.old_vmo] = a0
                        mem64[stack + frame.old_va] = a1
                        t1 := a0
                        t1 += a2
                        mem64[stack + frame.old_mb] = t1
                        t1 := a1
                        t1 += a3
                        mem64[stack + frame.pool_chg] = t1
                        invoke pstate.add_dirty_px
                        // Invalidate ONLY blurred backdrops strictly ABOVE sidx (NEVER invalidates sidx itself!)
                        a0 := sidx
                        a1 = mem64[stack + frame.old_vmo]
                        a2 = mem64[stack + frame.old_va]
                        a3 = mem64[stack + frame.old_mb]
                        a4 = mem64[stack + frame.pool_chg]
                        invoke pstate.invalidate_backdrops_above
                        t0 = mem64[stack + frame.dmg_i]
                        t0 += 1
                        mem64[stack + frame.dmg_i] = t0
                        t1 = mem64[stack + frame.dmg_cnt]
                    end
                    goto .drop_rx_h

                .dirty_full_surf:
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

                // ---- MSG_SET_TITLE ----
                when proto.MSG_SET_TITLE then
                    if blen >=u proto.TitleRequest.SIZE then
                        a2:32 = mem32[a5 + proto.TitleRequest.title_len]
                        if a2 >u 47 then
                            a2 = 47
                        end
                        mem32[slotp + pstate.SurfaceSlot.title_len] = a2:32
                        a0 := slotp
                        a0 += pstate.SurfaceSlot.title
                        a1 := a5
                        a1 += proto.TitleRequest.title
                        invoke mem.copy
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                        a0 := slotp
                        a0 += pstate.SurfaceSlot.title
                        t0 = 0
                        mem8[a0 + a2] = t0
                        invoke pstate.broadcast_window_list
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.active_app_slot]
                        if t1:32 == sidx:32 then
                            a0 = 1
                            invoke pstate.broadcast_active_menu
                        end
                    end

                // ---- MSG_BEGIN_MOVE (strictly validated against live press_serial!) ----
                when proto.MSG_BEGIN_MOVE then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .bad_move
                    end
                    a0:32 = mem32[a5 + proto.Header.serial]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                    a2:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                    a2 &= 1
                    a3:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if a0 == 0 then
                        goto .bad_move
                    end
                    if a0:32 ~= a1:32 then
                        goto .bad_move
                    end
                    if a2 == 0 then
                        goto .bad_move
                    end
                    if a3 ~= pstate.GRAB_NONE then
                        goto .bad_move
                    end

                    // If maximized/tiled, restore saved size & anchor horizontally centered under pointer X
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    a3 := a2
                    movi @t1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    a3 &= t1
                    if a3 ~= 0 then
                        a0 := sidx
                        a1 = proto.REQUEST_RESTORE
                        invoke inp.apply_window_state

                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        mem64[stack + frame.old_vmo] = r0       // ptr_lx

                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        a1 := r0                                // ptr_ly
                        a0 = mem64[stack + frame.old_vmo]       // ptr_lx

                        t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        t1 := t0
                        t1 >>= 1
                        a0 -= t1                                // new_x = ptr_lx - saved_w / 2

                        addr @a4, pstate.comp
                        a2:32 = mem32[a4 + pstate.CompositorState.work_x]
                        a3:32 = mem32[a4 + pstate.CompositorState.work_w]
                        a3 += a2
                        a3 -= t0
                        if a0 >s a3 then
                            a0 := a3
                        end
                        if a0 <s a2 then
                            a0 := a2
                        end

                        a1 -= 18                                // keep pointer centered on HeaderBar
                        a2:32 = mem32[a4 + pstate.CompositorState.work_y]
                        if a1 <s a2 then
                            a1 := a2
                        end

                        mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                        mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                        mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                        mem32[slotp + pstate.SurfaceSlot.saved_y] = a1:32
                    end

                    // Cancel any active geometry morph so drag tracks pointer 1:1
                    a0 := sidx
                    a1 = anim.PROP_WIN_GEOM
                    invoke anim.cancel_slot_prop
                    movi @t1, math.SCALE_ONE
                    mem32[slotp + pstate.SurfaceSlot.geom_anim_q16] = t1:32
                    t1 = 0
                    mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                    a0 = anim.PROP_SNAP_PREVIEW
                    invoke anim.cancel_prop

                    invoke inp.cancel_active_interactions
                    addr @t0, pstate.comp
                    t1 = pstate.GRAB_MOVE
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.grab_slot] = sidx:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.grab_edges] = t1:32
                    addr @a5, rx_msg_buf
                    t1:32 = mem32[a5 + proto.Header.serial]
                    mem32[t0 + pstate.CompositorState.grab_serial] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                    mem32[t0 + pstate.CompositorState.grab_start_px_x] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                    mem32[t0 + pstate.CompositorState.grab_start_px_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    mem32[t0 + pstate.CompositorState.grab_orig_x] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    mem32[t0 + pstate.CompositorState.grab_orig_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    mem32[t0 + pstate.CompositorState.grab_orig_w] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    mem32[t0 + pstate.CompositorState.grab_orig_h] = t1:32
                    t1 = pstate.SNAP_NONE
                    mem32[t0 + pstate.CompositorState.snap_preview_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.snap_last_zone] = t1:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.snap_anim_q16] = t1:32
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    goto .drop_rx_h

                .bad_move:
                    addr @a0, str_rej_move
                    invoke pstate.log_cstr

                // ---- MSG_BEGIN_RESIZE (strictly validated against live press_serial & 8-edge mask!) ----
                when proto.MSG_BEGIN_RESIZE then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .bad_resize
                    end
                    a0:32 = mem32[a5 + proto.Header.serial]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                    a4:32 = mem32[a5 + proto.Header.aux]
                    a4 &= 0x0F
                    a2:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                    a2 &= 1
                    a3:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if a0 == 0 then
                        goto .bad_resize
                    end
                    if a0:32 ~= a1:32 then
                        goto .bad_resize
                    end
                    if a2 == 0 then
                        goto .bad_resize
                    end
                    if a3 ~= pstate.GRAB_NONE then
                        goto .bad_resize
                    end
                    if a4 == 0 then
                        goto .bad_resize
                    end
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                    t1 &= proto.FLAG_RESIZABLE
                    if t1 == 0 then
                        goto .bad_resize
                    end

                    // Cancel any active geometry morph before live edge resize
                    mem64[stack + frame.old_vmo] = a0
                    mem64[stack + frame.old_va] = a4
                    a0 := sidx
                    a1 = anim.PROP_WIN_GEOM
                    invoke anim.cancel_slot_prop
                    movi @t1, math.SCALE_ONE
                    mem32[slotp + pstate.SurfaceSlot.geom_anim_q16] = t1:32
                    t1 = 0
                    mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                    mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                    invoke inp.cancel_active_interactions
                    a0 = mem64[stack + frame.old_vmo]
                    a4 = mem64[stack + frame.old_va]
                    addr @t0, pstate.comp

                    t1 = pstate.GRAB_RESIZE
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.grab_slot] = sidx:32
                    mem32[t0 + pstate.CompositorState.grab_edges] = a4:32
                    mem32[t0 + pstate.CompositorState.grab_serial] = a0:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                    mem32[t0 + pstate.CompositorState.grab_start_px_x] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                    mem32[t0 + pstate.CompositorState.grab_start_px_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    mem32[t0 + pstate.CompositorState.grab_orig_x] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    mem32[t0 + pstate.CompositorState.grab_orig_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    mem32[t0 + pstate.CompositorState.grab_orig_w] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    mem32[t0 + pstate.CompositorState.grab_orig_h] = t1:32

                    // Clear MAXIMIZED/TILED_* (matching MSG_BEGIN_MOVE & hit_test_resize_halo) and emit EVENT_CONFIGURED
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    a0 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    a0 = ~a0
                    t1 &= a0
                    t1 |= proto.STATE_RESIZING
                    mem32[slotp + pstate.SurfaceSlot.states] = t1:32
                    a0 := slotp
                    invoke pstate.send_configure
                    addr @t0, pstate.comp
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    goto .drop_rx_h

                .bad_resize:
                    addr @a0, str_rej_resize
                    invoke pstate.log_cstr

                // ---- MSG_BEGIN_DRAG (strictly serial-validated inter-process Drag-and-Drop!) ----
                when proto.MSG_BEGIN_DRAG then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .bad_drag
                    end
                    if blen <u proto.DragRequest.SIZE then
                        goto .bad_drag
                    end
                    a0:32 = mem32[a5 + proto.Header.serial]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                    a2 &= 1
                    a3:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if a0 == 0 then
                        goto .bad_drag
                    end
                    if a0:32 ~= a1:32 then
                        goto .bad_drag
                    end
                    if a2 == 0 then
                        goto .bad_drag
                    end
                    if a3 ~= pstate.GRAB_NONE then
                        goto .bad_drag
                    end

                    // Refuse non-RO handles if an optional handle was attached
                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_INSPECT
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .bad_drag
                        end
                        t0 := r0
                        t0 &= 0xFFFF
                        if t0 ~= typ.OBJ_VMOBJ then
                            goto .bad_drag
                        end
                        r0 >>= 16
                        movi @t1, typ.RIGHT_WRITE | typ.RIGHT_EXEC | typ.RIGHT_CONTROL
                        r0 &= t1
                        if r0 ~= 0 then
                            goto .bad_drag
                        end
                    end

                    // Clamp payload_len <= 255 and reject embedded NUL bytes
                    addr @a5, rx_msg_buf
                    a2:32 = mem32[a5 + proto.DragRequest.payload_len]
                    if a2 >u proto.MAX_DRAG_PAYLOAD then
                        a2 = proto.MAX_DRAG_PAYLOAD
                    end
                    a1 := a5
                    a1 += proto.DragRequest.payload
                    a0 = 0
                    while a0 <u a2 do
                        t1 = mem8[a1 + a0]
                        if t1 == 0 then
                            goto .bad_drag
                        end
                        a0 += 1
                    end

                    invoke pstate.close_drag_handle
                    addr @t0, pstate.comp
                    addr @a5, rx_msg_buf
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
                    t1 = pstate.GRAB_DRAG
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.grab_slot] = sidx:32
                    t1:32 = mem32[a5 + proto.Header.serial]
                    mem32[t0 + pstate.CompositorState.grab_serial] = t1:32
                    t1:32 = mem32[a5 + proto.Header.aux]
                    if t1:32 == 0 then
                        t1 = 1
                    elseif t1:32 >u 999 then
                        t1 = 999
                    end
                    mem32[t0 + pstate.CompositorState.drag_count] = t1:32
                    t1 = pstate.SLOT_NONE
                    mem32[t0 + pstate.CompositorState.drag_hover_slot] = t1:32
                    t1:32 = mem32[a5 + proto.DragRequest.kind]
                    mem32[t0 + pstate.CompositorState.drag_kind] = t1:32
                    a2:32 = mem32[a5 + proto.DragRequest.payload_len]
                    if a2 >u proto.MAX_DRAG_PAYLOAD then
                        a2 = proto.MAX_DRAG_PAYLOAD
                    end
                    mem32[t0 + pstate.CompositorState.drag_payload_len] = a2:32
                    addr @a0, pstate.drag_payload
                    a1 := a5
                    a1 += proto.DragRequest.payload
                    invoke mem.copy
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.drag_payload_len]
                    addr @a3, pstate.drag_payload
                    t1 = 0
                    mem8[a3 + a2] = t1

                    mem64[t0 + pstate.CompositorState.drag_handle] = rxh
                    rxh = 0                     // ownership moved to drag_handle!
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32

                    // Notify source surface with POINTER_CANCEL so it releases pressed widget state
                    a0 := slotp
                    a1 = proto.POINTER_CANCEL
                    a2 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a3 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a4 = 0
                    a5 = 0
                    invoke inp.send_pointer_event
                    goto .drop_rx_h

                .bad_drag:
                    addr @a0, str_rej_drag
                    invoke pstate.log_cstr

                // ---- MSG_SET_CURSOR ----
                when proto.MSG_SET_CURSOR then
                    a0:32 = mem32[a5 + proto.Header.aux]
                    if a0 >=u pstate.CURSOR_KIND_COUNT then
                        a0 = proto.CURSOR_DEFAULT
                    end
                    mem32[slotp + pstate.SurfaceSlot.cursor_kind] = a0:32
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 ~= 0 then
                        invoke pstate.resolve_effective_cursor
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]
                        if r0:32 ~= t1:32 then
                            a0 := r0
                            invoke comp.ensure_cursor_rendered
                        end
                    else
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    end

                // ---- MSG_CLIPBOARD_SET (strictly focus-gated & blocked when locked!) ----
                when proto.MSG_CLIPBOARD_SET then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_rx_h
                    end
                    t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                    if t1 == sidx then
                        // Clear active lazy clipboard offer & any system screenshot VmObj
                        addr @a0, pstate.clip_offer
                        a1 = 0
                        mem64[a0 + pstate.DataOfferSlot.offer_id] = a1
                        invoke pstate.close_clip_sys_vmo
                        addr @t0, pstate.comp
                        addr @a5, rx_msg_buf

                        a2 := blen
                        a2 -= proto.Header.SIZE
                        a1:32 = mem32[a5 + proto.Header.aux]
                        if a1 <u a2 then
                            a2 := a1
                        end
                        movi @t1, pstate.CLIPBOARD_MAX_BYTES
                        if a2 >u t1 then
                            a2 := t1
                        end
                        mem32[t0 + pstate.CompositorState.clipboard_len] = a2:32
                        addr @a0, pstate.clipboard_buf
                        a1 := a5
                        a1 += proto.Header.SIZE
                        invoke mem.copy
                    end

                // ---- MSG_CLIPBOARD_GET (strictly focus-gated & blocked when locked!) ----
                when proto.MSG_CLIPBOARD_GET then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_rx_h
                    end
                    t1 = smem32[t0 + pstate.CompositorState.focused_slot]
                    if t1 == sidx then
                        addr @a1, pstate.clip_offer
                        t1 = mem64[a1 + pstate.DataOfferSlot.offer_id]
                        if t1 ~= 0 then
                            a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                            a2 = 0
                            a3 = 0
                            invoke pstate.send_data_offer_event
                        else
                            a2:32 = mem32[t0 + pstate.CompositorState.clipboard_len]
                            movi @t1, pstate.CLIPBOARD_MAX_BYTES
                            if a2 >u t1 then
                                a2 := t1
                            end
                            addr @a0, pstate.clip_tx_buf
                            t1 = proto.EVENT_CLIPBOARD_DATA
                            mem16[a0 + proto.Header.kind] = t1
                            t1 = 0
                            mem16[a0 + proto.Header.flags] = t1
                            t0 := a2
                            t0 += proto.Header.SIZE
                            mem32[a0 + proto.Header.size] = t0:32
                            mem32[a0 + proto.Header.serial] = t1:32
                            mem32[a0 + proto.Header.aux] = a2:32

                            a0 += proto.Header.SIZE
                            addr @a1, pstate.clipboard_buf
                            invoke mem.copy
                            addr @a1, pstate.clip_tx_buf
                            a2:32 = mem32[a1 + proto.Header.size]
                            a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                            invoke pstate.send_channel_bytes
                        end
                    end

                // ---- MSG_DATA_OFFER (Unified lazy typed Clipboard / Drag-and-Drop offer; blocked when locked!) ----
                when proto.MSG_DATA_OFFER then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_rx_h
                    end
                    a0 := sidx
                    a1 := slotp
                    a2 := a5
                    a3 := blen
                    invoke handle_data_offer

                // ---- MSG_DATA_REQUEST (Peer-to-peer transfer broker; blocked when locked!) ----
                when proto.MSG_DATA_REQUEST then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_rx_h
                    end
                    a0 := sidx
                    a1 := slotp
                    a2 := a5
                    a3 := blen
                    a4 := rxh
                    invoke handle_data_request
                    if r0 ~= 0 then
                        rxh = 0
                    end

                // ---- MSG_REQUEST_STATE (blocked when locked!) ----
                when proto.MSG_REQUEST_STATE then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        goto .drop_rx_h
                    end
                    a0 := sidx
                    a1:32 = mem32[a5 + proto.Header.aux]
                    invoke inp.apply_window_state

                // ---- MSG_SET_PANEL_ZONE ----
                when proto.MSG_SET_PANEL_ZONE then
                    a0:32 = mem32[a5 + proto.Header.aux]
                    a1 := a0
                    a1 &= 0xFFFF
                    mem32[slotp + pstate.SurfaceSlot.exclusive_zone] = a1:32
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.pend_geom_ready]
                    if t0:32 ~= 0 then
                        mem32[slotp + pstate.SurfaceSlot.pend_excl_zone] = a1:32
                    end
                    a0 >>= 16
                    a0 &= 1
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                    if t0:32 == proto.ROLE_PANEL then
                        if t1:32 == proto.ANCHOR_BOTTOM then
                            // Delegate ANCHOR_BOTTOM visibility to unified update_dock_intellihide so pointer hover
                            // and context-menu collapse never fight over PROP_DOCK_SLIDE!
                            t0 = 1
                            mem32[slotp + pstate.SurfaceSlot.panel_visible] = t0:32
                            addr @t1, pstate.comp
                            t0:32 = mem32[t1 + pstate.CompositorState.dock_intellihide]
                            if t0:32 == 0 then
                                a0 = anim.PROP_DOCK_SLIDE
                                invoke anim.cancel_prop
                                addr @t1, pstate.comp
                                t0 = 0
                                mem32[t1 + pstate.CompositorState.dock_slide_px] = t0:32
                                mem32[t1 + pstate.CompositorState.dock_slide_target] = t0:32
                            else
                                invoke inp.update_dock_intellihide
                            end
                        else
                            mem32[slotp + pstate.SurfaceSlot.panel_visible] = a0:32
                        end
                    else
                        mem32[slotp + pstate.SurfaceSlot.panel_visible] = a0:32
                    end
                    invoke pstate.recompute_work_area
                    invoke pstate.mark_full_repaint

                // ---- MSG_SET_SIZE (programmatic ROLE_WINDOW resize: aux = (w_pt << 16) | h_pt) ----
                when proto.MSG_SET_SIZE then
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if a0:32 >=u 2 then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                        if a0:32 == proto.ROLE_WINDOW then
                            a0:32 = mem32[a5 + proto.Header.aux]
                            a1 := a0
                            a1 >>= 16
                            a1 &= 0xFFFF
                            a2 := a0
                            a2 &= 0xFFFF
                            movi @t0, 16384
                            if a1 >u t0 then
                                a1 := t0
                            end
                            if a2 >u t0 then
                                a2 := t0
                            end
                            if a1 >u 0 then
                                if a2 >u 0 then
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.min_width]
                                    if t0 <u 64 then
                                        t0 = 64
                                    end
                                    if a1 <u t0 then
                                        a1 := t0
                                    end
                                    addr @a4, pstate.comp
                                    t1:32 = mem32[a4 + pstate.CompositorState.work_w]
                                    if t1 >u 0 then
                                        if a1 >u t1 then
                                            a1 := t1
                                        end
                                    end

                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.min_height]
                                    if t0 <u 64 then
                                        t0 = 64
                                    end
                                    if a2 <u t0 then
                                        a2 := t0
                                    end
                                    t1:32 = mem32[a4 + pstate.CompositorState.work_h]
                                    if t1 >u 0 then
                                        if a2 >u t1 then
                                            a2 := t1
                                        end
                                    end

                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                    t1 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                                    a0 := t0
                                    a0 &= t1
                                    mem64[stack + frame.dmg_cnt] = a0           // remember if maximized/tiled cleared
                                    t1 = ~t1
                                    t0 &= t1
                                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                                    mem32[slotp + pstate.SurfaceSlot.saved_width] = a1:32
                                    mem32[slotp + pstate.SurfaceSlot.saved_height] = a2:32

                                    a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                    a3:32 = mem32[a4 + pstate.CompositorState.work_x]
                                    t0:32 = mem32[a4 + pstate.CompositorState.work_w]
                                    t0 += a3
                                    t1 := a0
                                    t1 += a1
                                    if t1 >s t0 then
                                        a0 := t0
                                        a0 -= a1
                                    end
                                    if a0 <s a3 then
                                        a0 := a3
                                    end
                                    mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                                    mem64[stack + frame.old_vmo] = a0           // target nx

                                    a0 = smem32[slotp + pstate.SurfaceSlot.y]
                                    a3:32 = mem32[a4 + pstate.CompositorState.work_y]
                                    t0:32 = mem32[a4 + pstate.CompositorState.work_h]
                                    t0 += a3
                                    t1 := a0
                                    t1 += a2
                                    if t1 >s t0 then
                                        a0 := t0
                                        a0 -= a2
                                    end
                                    if a0 <s a3 then
                                        a0 := a3
                                    end
                                    mem32[slotp + pstate.SurfaceSlot.saved_y] = a0:32
                                    mem64[stack + frame.old_va] = a0            // target ny

                                    // Already-presented window: stage geometry atomically until matching MSG_PRESENT (zero 1-frame stretch!)
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.has_presented]
                                    if t0:32 ~= 0 then
                                        a0 = mem64[stack + frame.old_vmo]
                                        mem32[slotp + pstate.SurfaceSlot.pend_x] = a0:32
                                        a0 = mem64[stack + frame.old_va]
                                        mem32[slotp + pstate.SurfaceSlot.pend_y] = a0:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_w] = a1:32
                                        mem32[slotp + pstate.SurfaceSlot.pend_h] = a2:32
                                        t1 = 0
                                        mem32[slotp + pstate.SurfaceSlot.pend_has_sflags] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.resize_settle] = t1:32
                                        mem32[slotp + pstate.SurfaceSlot.resize_settle_edges] = t1:32
                                        t1 = 1
                                        mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                                        a0 := slotp
                                        invoke pstate.send_configure
                                    else
                                        a0 = mem64[stack + frame.old_vmo]
                                        mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                        a0 = mem64[stack + frame.old_va]
                                        mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                                        mem32[slotp + pstate.SurfaceSlot.width] = a1:32
                                        mem32[slotp + pstate.SurfaceSlot.height] = a2:32
                                        t1 = 0
                                        mem32[slotp + pstate.SurfaceSlot.pend_geom_ready] = t1:32
                                        a0 := slotp
                                        invoke pstate.send_configure
                                    end
                                    t0 = mem64[stack + frame.dmg_cnt]
                                    if t0 ~= 0 then
                                        invoke pstate.broadcast_window_list
                                    end
                                end
                            end
                        end
                    end

                // ---- MSG_CREATE_WINDOW (Same-process multi-window via moved ChannelEnd) ----
                when proto.MSG_CREATE_WINDOW then
                    if rxh ~= 0 then
                        // Zero-trust: verify moved handle is OBJ_CHANNEL_END with READ|WRITE|WAIT
                        a0 = sc.SYS_HANDLE_INSPECT
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            t0 := r0
                            t0 &= 0xFFFF
                            if t0 == typ.OBJ_CHANNEL_END then
                                t0 := r0
                                t0 >>= 16
                                t1 = typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT
                                t0 &= t1
                                if t0 == t1 then
                                    // Count free slots; keep 2 slots reserved for SHELL_ADD_CLIENT (panel respawn safety)
                                    a2 = 0
                                    a3 = 0
                                    a4 = pstate.MAX_SURFACES
                                    while a3 <u pstate.MAX_SURFACES do
                                        a0 := a3
                                        invoke pstate.slot_ptr
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                                        if t0:32 == 0 then
                                            a2 += 1
                                            if a4 == pstate.MAX_SURFACES then
                                                a4 := a3
                                            end
                                        end
                                        a3 += 1
                                    end
                                    if a2 >u 2 then
                                        if a4 <u pstate.MAX_SURFACES then
                                            // Bind peer ChannelEnd to Porygon's Port FIRST (rollback cleanly on ERR_QUOTA)
                                            a0 = sc.SYS_PORT_BIND
                                            addr @t0, pstate.comp
                                            a1 = mem64[t0 + pstate.CompositorState.port_h]
                                            a2 := rxh
                                            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                                            a5 = 0
                                            // preserve a4 (new slot index) across syscall via frame.old_vmo
                                            mem64[stack + frame.old_vmo] = a4
                                            a4 += pstate.KEY_CLIENT_BASE
                                            invoke usys.u_syscall5
                                            if r1 == err.OK then
                                                a4 = mem64[stack + frame.old_vmo]
                                                a0 := a4
                                                invoke pstate.slot_ptr
                                                t1 = 1
                                                mem32[r0 + pstate.SurfaceSlot.in_use] = t1:32
                                                mem64[r0 + pstate.SurfaceSlot.channel] = rxh
                                                // Inherit caller's client_group_id & mark client_created = 1
                                                t0 := sidx
                                                t0 <<= 2
                                                addr @t1, pstate.surface_group
                                                a0:32 = mem32[t1 + t0]
                                                t0 := a4
                                                t0 <<= 2
                                                mem32[t1 + t0] = a0:32
                                                a1 = 1
                                                addr @t1, pstate.surface_client_created
                                                mem32[t1 + t0] = a1:32
                                                a1 = 0
                                                addr @t1, pstate.surface_allow_panel
                                                mem32[t1 + t0] = a1:32
                                                addr @t1, pstate.surface_menu_len
                                                mem32[t1 + t0] = a1:32
                                                addr @t1, pstate.surface_menu_gen
                                                mem32[t1 + t0] = a1:32
                                                addr @t1, pstate.surface_blur_sigma
                                                mem16[t1 + a4 * 2] = a1
                                                addr @t1, pstate.surface_blur_sat_q8
                                                mem16[t1 + a4 * 2] = a1
                                                addr @t1, pstate.surface_blur_bri_q8
                                                mem16[t1 + a4 * 2] = a1
                                                a0 := a4
                                                invoke pstate.clear_blur_subrect
                                                a0 := a4
                                                invoke pstate.free_backdrop_cache
                                                rxh = 0
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end

                // ---- MSG_SET_MENU (TOCTOU-proof copy-first global menu registration) ----
                when proto.MSG_SET_MENU then
                    a2:32 = mem32[a5 + proto.Header.aux]
                    if a2 == 0 then
                        // Clear this surface's custom menu
                        t0 := sidx
                        t0 <<= 2
                        t1 = 0
                        addr @a0, pstate.surface_menu_len
                        mem32[a0 + t0] = t1:32
                        addr @a0, pstate.surface_menu_gen
                        mem32[a0 + t0] = t1:32
                        addr @a0, pstate.comp
                        a1 = smem32[a0 + pstate.CompositorState.active_app_slot]
                        if a1 >=s 0 then
                            if a1 <s pstate.MAX_SURFACES then
                                addr @a3, pstate.surface_group
                                t1:32 = mem32[a3 + t0]
                                a1 <<= 2
                                a2:32 = mem32[a3 + a1]
                                if t1:32 == a2:32 then
                                    a0 = 1
                                    invoke pstate.broadcast_active_menu
                                end
                            end
                        end
                    else
                        movi @t0, proto.GLOBAL_MENU_MAX_BYTES
                        if a2 >=u proto.GlobalMenuHeader.SIZE then
                            if a2 <=u t0 then
                                mem64[stack + frame.old_vmo] = a2
                                invoke pstate.ensure_menu_store
                                if r0 ~= 0 then
                                    // Compute destination private menu slot: menu_store_va + sidx * GLOBAL_MENU_MAX_BYTES
                                    t0 := sidx
                                    movi @t1, proto.GLOBAL_MENU_MAX_BYTES
                                    t0 *= t1
                                    r0 += t0
                                    mem64[stack + frame.old_va] = r0
                                    // Invalidate previous menu len before overwriting slot bytes
                                    t0 := sidx
                                    t0 <<= 2
                                    t1 = 0
                                    addr @a0, pstate.surface_menu_len
                                    mem32[a0 + t0] = t1:32
                                    addr @a0, pstate.surface_menu_gen
                                    mem32[a0 + t0] = t1:32

                                    a2 = mem64[stack + frame.old_vmo]
                                    t1 = 0
                                    mem64[stack + frame.dmg_cnt] = t1
                                    if rxh == 0 then
                                        // Inline fast path
                                        t0 := a2
                                        t0 += proto.Header.SIZE
                                        if blen >=u t0 then
                                            a0 = mem64[stack + frame.old_va]
                                            addr @a1, rx_msg_buf
                                            a1 += proto.Header.SIZE
                                            invoke mem.copy
                                            t1 = 1
                                            mem64[stack + frame.dmg_cnt] = t1
                                        end
                                    else
                                        // Large menu via moved RO VmObj: inspect, map RO, copy into private store, unmap immediately!
                                        a0 = sc.SYS_HANDLE_INSPECT
                                        a1 := rxh
                                        a2 = 0
                                        a3 = 0
                                        a4 = 0
                                        a5 = 0
                                        invoke usys.u_syscall5
                                        if r1 == err.OK then
                                            t0 := r0
                                            t0 &= 0xFFFF
                                            if t0 == typ.OBJ_VMOBJ then
                                                t0 := r0
                                                t0 >>= 16
                                                t1 = typ.RIGHT_READ | typ.RIGHT_MAP
                                                t0 &= t1
                                                if t0 == t1 then
                                                    a4 = mem64[stack + frame.old_vmo]
                                                    a4 += 4095
                                                    a4 &= ~4095
                                                    mem64[stack + frame.old_mb] = a4
                                                    movi @a0, pstate.HANDLE_SELF_SPACE
                                                    a1 = 0
                                                    a2 := rxh
                                                    a3 = 0
                                                    a5 = mm.VM_PROT_READ
                                                    invoke usys.u_sys_vm_map
                                                    if r1 == err.OK then
                                                        mem64[stack + frame.map_b] = r0
                                                        a0 = mem64[stack + frame.old_va]
                                                        a1 := r0
                                                        a2 = mem64[stack + frame.old_vmo]
                                                        invoke mem.copy
                                                        a0 = sc.SYS_VM_UNMAP
                                                        movi @a1, pstate.HANDLE_SELF_SPACE
                                                        a2 = mem64[stack + frame.map_b]
                                                        a3 = mem64[stack + frame.old_mb]
                                                        a4 = 0
                                                        a5 = 0
                                                        invoke usys.u_syscall5
                                                        t1 = 1
                                                        mem64[stack + frame.dmg_cnt] = t1
                                                    end
                                                end
                                            end
                                        end
                                    end

                                    // Validate private immutable copy in menu_store (zero TOCTOU!)
                                    t1 = mem64[stack + frame.dmg_cnt]
                                    if t1 ~= 0 then
                                        a0 = mem64[stack + frame.old_va]
                                        a1 = mem64[stack + frame.old_vmo]
                                        invoke gmenu.validate
                                        if r0 ~= 0 then
                                            addr @a0, pstate.comp
                                            a1:32 = mem32[a0 + pstate.CompositorState.next_menu_gen]
                                            a1 += 1
                                            if a1 == 0 then
                                                a1 = 1
                                            end
                                            mem32[a0 + pstate.CompositorState.next_menu_gen] = a1:32
                                            t0 := sidx
                                            t0 <<= 2
                                            a2 = mem64[stack + frame.old_vmo]
                                            addr @a3, pstate.surface_menu_len
                                            mem32[a3 + t0] = a2:32
                                            addr @a3, pstate.surface_menu_gen
                                            mem32[a3 + t0] = a1:32
                                        end
                                    end

                                    // If active_app_slot belongs to our client group, push live update to Wingull
                                    addr @a0, pstate.comp
                                    a1 = smem32[a0 + pstate.CompositorState.active_app_slot]
                                    if a1 >=s 0 then
                                        if a1 <s pstate.MAX_SURFACES then
                                            t0 := sidx
                                            t0 <<= 2
                                            addr @a3, pstate.surface_group
                                            t1:32 = mem32[a3 + t0]
                                            a1 <<= 2
                                            a2:32 = mem32[a3 + a1]
                                            if t1:32 == a2:32 then
                                                a0 = 1
                                                invoke pstate.broadcast_active_menu
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end

                // ---- MSG_SET_BLUR_SUBRECT (Secondary frosted glass rect for ROLE_PANEL popovers/menus) ----
                when proto.MSG_SET_BLUR_SUBRECT then
                    if blen >=u proto.BlurSubrectRequest.SIZE then
                        a0 := sidx
                        invoke pstate.blur_subrect_ptr
                        if r0 ~= 0 then
                            // Dirty old subrect bounds if previously active
                            a5 := r0
                            mem64[stack + frame.old_va] = a5
                            a2:32 = mem32[a5 + pstate.BlurSubrect.w_pt]
                            a3:32 = mem32[a5 + pstate.BlurSubrect.h_pt]
                            if a2:32 ~= 0 then
                                if a3:32 ~= 0 then
                                    a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                    t0 = smem32[a5 + pstate.BlurSubrect.x_pt]
                                    a0 += t0
                                    a1 = smem32[slotp + pstate.SurfaceSlot.y]
                                    t1 = smem32[a5 + pstate.BlurSubrect.y_pt]
                                    a1 += t1
                                    a4 = 4
                                    invoke pstate.add_dirty_logical
                                end
                            end

                            // Clamp and store new subrect fields
                            addr @a5, rx_msg_buf
                            a0 = smem32[a5 + proto.BlurSubrectRequest.x_pt]
                            a1 = smem32[a5 + proto.BlurSubrectRequest.y_pt]
                            a2:32 = mem32[a5 + proto.BlurSubrectRequest.w_pt]
                            a3:32 = mem32[a5 + proto.BlurSubrectRequest.h_pt]
                            a4:32 = mem32[a5 + proto.BlurSubrectRequest.radius_pt]
                            t1:32 = mem32[a5 + proto.BlurSubrectRequest.sigma_pt]

                            movi @t0, 16384
                            if a2 >u t0 then
                                a2 := t0
                            end
                            if a3 >u t0 then
                                a3 := t0
                            end
                            if a4 >u 256 then
                                a4 = 256
                            end
                            // Unpack sigma_pt (bits 0..7, <= 48), sat_q8 (bits 8..19, <= 1024), bri_q8 (bits 20..31, <= 1024)
                            a5 := t1
                            t0 := a5
                            t0 &= 0xFF
                            if t0 >u 48 then
                                t0 = 48
                            end
                            t1 := a5
                            t1 >>= 8
                            t1 &= 0xFFF
                            if t1 >u 1024 then
                                t1 = 1024
                            end
                            t1 <<= 8
                            t0 |= t1
                            a5 >>= 20
                            a5 &= 0xFFF
                            if a5 >u 1024 then
                                a5 = 1024
                            end
                            a5 <<= 20
                            t1 := t0
                            t1 |= a5
                            if a2:32 == 0 then
                                a3 = 0
                            elseif a3:32 == 0 then
                                a2 = 0
                            end

                            a5 = mem64[stack + frame.old_va]
                            mem32[a5 + pstate.BlurSubrect.x_pt] = a0:32
                            mem32[a5 + pstate.BlurSubrect.y_pt] = a1:32
                            mem32[a5 + pstate.BlurSubrect.w_pt] = a2:32
                            mem32[a5 + pstate.BlurSubrect.h_pt] = a3:32
                            mem32[a5 + pstate.BlurSubrect.radius_pt] = a4:32
                            mem32[a5 + pstate.BlurSubrect.sigma_pt] = t1:32

                            // Dirty new subrect bounds if active
                            if a2:32 ~= 0 then
                                if a3:32 ~= 0 then
                                    t0 = smem32[slotp + pstate.SurfaceSlot.x]
                                    a0 += t0
                                    t1 = smem32[slotp + pstate.SurfaceSlot.y]
                                    a1 += t1
                                    a4 = 4
                                    invoke pstate.add_dirty_logical
                                end
                            end
                        end
                    end

                // ---- MSG_CLOSE ----
                when proto.MSG_CLOSE then
                    addr @a0, str_closed_pfx
                    invoke pstate.log_cstr
                    a0 := slotp
                    a0 += pstate.SurfaceSlot.title
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                    invoke pstate.log_bytes
                    addr @a0, str_nl
                    invoke pstate.log_cstr

                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        rxh = 0
                    end
                    a0 := sidx
                    invoke close_surface_slot
                    goto .done
                end

            .drop_rx_h:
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

    // ---- Entry Point ----
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_i @ abi.s1, ev_p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize default compositor state
            addr @t0, pstate.comp
            t1 = color.THEME_LIGHT
            mem32[t0 + pstate.CompositorState.theme] = t1:32
            t1 = color.ACCENT_BLUE
            mem32[t0 + pstate.CompositorState.accent] = t1:32
            movi @t1, math.SCALE_ONE
            mem32[t0 + pstate.CompositorState.scale_q16] = t1:32
            t1 = pstate.DEFAULT_WORKSPACES
            mem32[t0 + pstate.CompositorState.workspace_count] = t1:32
            t1 = 1
            mem32[t0 + pstate.CompositorState.next_surface_id] = t1:32
            mem32[t0 + pstate.CompositorState.next_config_serial] = t1:32
            mem32[t0 + pstate.CompositorState.next_z_order] = t1:32
            mem32[t0 + pstate.CompositorState.next_press_serial] = t1:32
            mem32[t0 + pstate.CompositorState.next_client_group_id] = t1:32
            mem32[t0 + pstate.CompositorState.next_menu_gen] = t1:32
            t1 = pstate.SLOT_NONE
            mem32[t0 + pstate.CompositorState.focused_slot] = t1:32
            mem32[t0 + pstate.CompositorState.active_app_slot] = t1:32
            mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
            mem32[t0 + pstate.CompositorState.capture_slot] = t1:32
            mem32[t0 + pstate.CompositorState.grab_slot] = t1:32
            mem32[t0 + pstate.CompositorState.overview_hover_slot] = t1:32
            mem32[t0 + pstate.CompositorState.overview_drag_slot] = t1:32
            mem32[t0 + pstate.CompositorState.drag_hover_slot] = t1:32
            movi @t1, 0xFFFFFFFF
            mem32[t0 + pstate.CompositorState.rendered_cursor_kind] = t1:32
            movi @t1, math.SCALE_ONE
            mem32[t0 + pstate.CompositorState.overview_anim_q16] = t1:32
            mem32[t0 + pstate.CompositorState.accent_fade_q16] = t1:32
            t1 = color.ACCENT_BLUE
            mem32[t0 + pstate.CompositorState.prev_accent] = t1:32
            t1 = 0
            mem32[t0 + pstate.CompositorState.natural_scroll] = t1:32
            mem32[t0 + pstate.CompositorState.reduce_motion] = t1:32
            mem32[t0 + pstate.CompositorState.wallpaper_loaded] = t1:32
            t1 = 255
            mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = t1:32
            movi @t1, pstate.HOT_CORNER_DEFAULT
            mem32[t0 + pstate.CompositorState.hot_corners] = t1:32
            t1 = lock.LOCK_FLAG_PASSWORDLESS
            mem32[t0 + pstate.CompositorState.lock_flags] = t1:32

            // 2. Probe optional handles, create master Port, init worker pool & init FontService from fonts.glyf
            invoke init_optional_handles
            invoke pstate.init_workers
            invoke comp.init_font_service

            // 3. Bring up display scanout + backing VMOs, probe multi-monitor outputs & hardware EDID
            invoke init_display
            if r0 == 0 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            invoke init_display_outputs
            invoke probe_display_edid

            // Center initial pointer & compute initial work area
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
            t1 >>= 1
            mem32[t0 + pstate.CompositorState.pointer_px_x] = t1:32
            t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
            t1 >>= 1
            mem32[t0 + pstate.CompositorState.pointer_px_y] = t1:32
            invoke pstate.recompute_work_area

            // 4. Decode wallpaper & render VEX v1 vector cursor
            invoke comp.load_wallpaper_for_theme
            invoke comp.render_cursor_bitmap

            // 5. Initial full composition & present
            invoke pstate.mark_full_repaint
            invoke comp.compose_and_present

            // 6. Emit ready beacon: `[porygon] ready WxH scale=65536\n`
            addr @a0, str_ready_pfx
            invoke pstate.log_cstr
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
            invoke pstate.log_u64_dec
            addr @a0, str_x
            invoke pstate.log_cstr
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
            invoke pstate.log_u64_dec
            addr @a0, str_scale_eq
            invoke pstate.log_cstr
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
            invoke pstate.log_u64_dec
            addr @a0, str_nl
            invoke pstate.log_cstr

            // Broadcast initial live display telemetry to Emerald
            invoke broadcast_display_info

            // 7. 0% Idle CPU Single-Port Event Loop
        .event_loop:
            a0 = sc.SYS_PORT_WAIT
            addr @t0, pstate.comp
            a1 = mem64[t0 + pstate.CompositorState.port_h]
            addr @a2, port_ev_buf
            a3 = 16
            a4 = 0                      // infinite timeout: 0% idle CPU!
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .event_loop
            end

            ev_cnt := r0
            ev_i = 0
            while ev_i <u ev_cnt do
                ev_p := ev_i
                ev_p <<= 6              // PortEvent.SIZE == 64
                addr @t0, port_ev_buf
                ev_p += t0

                a0 = mem64[ev_p + ipc.PortEvent.user_key]
                a1 = mem16[ev_p + ipc.PortEvent.kind]

                if a0 == pstate.KEY_SHELL then
                    invoke handle_shell_messages
                elseif a0 == pstate.KEY_INPUT then
                    invoke inp.drain_hardware_input
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 ~= 0 then
                        invoke pstate.resolve_effective_cursor
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]
                        if r0:32 ~= t1:32 then
                            a0 := r0
                            invoke comp.ensure_cursor_rendered
                        end
                    end
                elseif a0 == pstate.KEY_PRESENT then
                    if a1 == ipc.PORT_EV_BUF_RELEASE then
                        addr @t0, pstate.comp
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.present_in_flight] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.resize_pending]
                        if t1:32 ~= 0 then
                            invoke handle_display_resize
                        end
                    end
                elseif a0 == pstate.KEY_DISPLAY then
                    invoke handle_display_resize
                elseif a0 == pstate.KEY_RETRY_TIMER then
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.retry_timer_armed] = t1:32
                elseif a0 == pstate.KEY_PACE_TIMER then
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.pace_timer_armed] = t1:32
                elseif a0 == pstate.KEY_ANIM_TIMER then
                    invoke anim.tick
                elseif a0 == pstate.KEY_CURSOR_ANIM_TIMER then
                    a0 = mem64[ev_p + ipc.PortEvent.req_id]
                    a1 = smem32[ev_p + ipc.PortEvent.status]
                    invoke comp.tick_cursor_animation
                elseif a0 == pstate.KEY_IDLE_LOCK_TIMER then
                    a0 = mem64[ev_p + ipc.PortEvent.req_id]
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 == 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.lock_idle_sec]
                        if t1:32 ~= 0 then
                            t1 = mem64[t0 + pstate.CompositorState.lock_idle_timer_id]
                            if t1 ~= 0 then
                                if a0 == t1 then
                                    t1 = 0
                                    mem64[t0 + pstate.CompositorState.lock_idle_timer_id] = t1
                                    mem32[t0 + pstate.CompositorState.lock_mode] = t1:32
                                    invoke lock.enter_lock_mode
                                end
                            end
                        end
                    end
                elseif a0 == pstate.KEY_DPMS_TIMER then
                    a0 = mem64[ev_p + ipc.PortEvent.req_id]
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        t1 = mem64[t0 + pstate.CompositorState.dpms_timer_h]
                        if t1 ~= 0 then
                            if a0 == t1 then
                                t1 = 0
                                mem64[t0 + pstate.CompositorState.dpms_timer_h] = t1
                                t1 = 1
                                mem32[t0 + pstate.CompositorState.dpms_blanked] = t1:32
                                a0 = sc.SYS_DEV_CONTROL
                                movi @a1, pstate.HANDLE_DISPLAY
                                a2 = devt.DEV_OP_DISPLAY_DPMS
                                movi @a3, lock.DPMS_ALL_OFF
                                a4 = 0
                                a5 = 0
                                invoke usys.u_syscall5
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                                if t1:32 ~= 0 then
                                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                                    a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                                    a2 = 0
                                    invoke pstate.hw_cursor_move
                                end
                            end
                        end
                    end
                elseif a0 == pstate.KEY_REMOTE then
                    invoke handle_remote_messages
                elseif a0 >=u pstate.KEY_CLIENT_BASE then
                    a0 -= pstate.KEY_CLIENT_BASE
                    if a0 <u pstate.MAX_SURFACES then
                        invoke handle_client_messages
                    end
                elseif a0 >=u pstate.KEY_PRESENT_SEC then
                    a2 := a0
                    a2 -= pstate.KEY_PRESENT_SEC
                    if a2 <u devt.DISP_MAX_OUTPUTS then
                        if a1 == ipc.PORT_EV_BUF_RELEASE then
                            movi @t0, pstate.OutputSlot.SIZE
                            a2 *= t0
                            addr @t0, pstate.comp
                            a2 += t0
                            a2 += pstate.CompositorState.outputs
                            t1 = 0
                            mem32[a2 + pstate.OutputSlot.in_flight] = t1:32
                        end
                    end
                end
                ev_i += 1
            end

            // Service any lock-gated clean screenshot hotkey request before scanout present
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.screenshot_req]
            if a0:32 ~= 0 then
                t1 = 0
                mem32[t0 + pstate.CompositorState.screenshot_req] = t1:32
                if a0:32 == 2 then
                    a0 = 1
                else
                    a0 = 0
                end
                invoke comp.capture_screenshot
            end

            // Compose & submit 2-credit scanout if any damage accumulated and scanout slot is free
            invoke comp.compose_and_present
            invoke remote_check_wait_idle
            goto .event_loop
        end

    emit mem.text
    emit str.text
    emit usys.text
    emit workers.text
    emit grd1.text
    emit codec.text
    emit deflate.text
    emit png.text
    emit qoi.text
    emit blit.text
    emit edid.text
    emit math.text
    emit motion.text
    emit color.text
    emit surface.text
    emit effects.text
    emit vector.text
    emit font.text
    emit jpeg.text
    emit swap.text
    emit window.text
    emit gmenu.text
    emit rt.text
    emit pstate.text
    emit anim.text
    emit keymap.text
    emit lock.text
    emit comp.text
    emit inp.text
end
