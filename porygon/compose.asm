// user/emerald/porygon/compose.asm — Porygon Wallpaper Loader, VEX Vector Cursor, Composition & 2-Credit Scanout
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/gfx/blit.asm" as blit
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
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
import "user/lib/emerald/runtime.asm" as rt
import "user/emerald/porygon/state.asm" as pstate
import "user/emerald/porygon/anim.asm" as anim
import "user/emerald/porygon/lock.asm" as lock

// ============================================================================
// Constants
// ============================================================================

BLUR_SCRATCH_PX          = 8192       // 32 KiB scratch row (covers up to 8K displays)
CURSOR_SCRATCH_BYTES     = 524288     // 512 KiB temporary VMO for VEX cursor rasterization
CURSOR_CACHE_SLOTS       = 8          // Up to 8 cached static cursor sprites at live scale_q16
CURSOR_ANIM_MAX_FRAMES   = 32         // Maximum pre-rasterized frames per animated cursor
CURSOR_ANIM_DEFAULT_MS   = 40         // Default frame delay (ms) if VEX omits delay
CURSOR_ANIM_MIN_MS       = 16         // Lower bound on animation timer interval (ms)
NS_PER_MS                = 1000000    // Nanoseconds per millisecond
RETRY_DELAY_NS           = 8000000    // 8 ms retry timer on ERR_AGAIN backpressure
PACE_MIN_INTERVAL_NS     = 14000000   // 14 ms minimum interval between scanout submits (~60 Hz)
PACE_TARGET_NS           = 16000000   // 16 ms target cadence for one-shot KEY_PACE_TIMER
WALLPAPER_MAX_DIM        = 4096       // Maximum supported bitmap wallpaper dimension (W or H)
WALLPAPER_VEX_HEADROOM   = 2097152    // 2 MiB parser/rasterizer headroom beyond VEX stage buffer

struct AnimCursorCache, layout=c
    vmo:            u64                                 // +0x00 RW VmObj handle (0 if none)
    va:             u64                                 // +0x08 mapped VA
    bytes:          u64                                 // +0x10 allocated page-aligned VMO byte size
    start_ns:       u64                                 // +0x18 monotonic start ns when animation began
    kind:           u32                                 // +0x20 CURSOR_* (0xFFFFFFFF = none)
    scale_q16:      u32                                 // +0x24 scale_q16 for which cache is valid
    cpx:            u32                                 // +0x28 rendered frame width/height in px
    frame_count:    u32                                 // +0x2C 0..CURSOR_ANIM_MAX_FRAMES
    frame_idx:      u32                                 // +0x30 current active frame index
    total_ms:       u32                                 // +0x34 sum of frame_delays[0..frame_count) in ms
    hx_px:          i32                                 // +0x38 scaled hotspot X in physical px
    hy_px:          i32                                 // +0x3C scaled hotspot Y in physical px
    frame_delays:   u32[CURSOR_ANIM_MAX_FRAMES]         // +0x40 per-frame delay in ms (128 B)
end
assert AnimCursorCache.SIZE == 0xC0
assert AnimCursorCache.ALIGN == 8

PLAN_ITEM_SURFACE      = 0
PLAN_ITEM_SNAP_PREVIEW = 1
PLAN_ITEM_MODAL_SCRIM  = 2
FRAME_PLAN_MAX         = pstate.MAX_SURFACES * 2 + 4

struct FramePlanItem, layout=c
    kind:     u32                                       // +0x00 PLAN_ITEM_*
    slot_idx: u32                                       // +0x04 surface slot index (SURFACE / MODAL_SCRIM)
end
assert FramePlanItem.SIZE == 8
assert FramePlanItem.ALIGN == 4

struct FramePlan, layout=c
    count:     u32                                      // +0x00 total items in items[0..count)
    pass0_end: u32                                      // +0x04 index where Pass 0 ends (for opaque occlusion)
    split_idx: u32                                      // +0x08 first FLAG_BACKDROP_BLUR item intersecting dirty rect (or count)
    rx:        i32                                      // +0x0C dirty rect X
    ry:        i32                                      // +0x10 dirty rect Y
    rw:        u32                                      // +0x14 dirty rect W
    rh:        u32                                      // +0x18 dirty rect H
    _pad:      u32                                      // +0x1C
    items:     u8[FRAME_PLAN_MAX * FramePlanItem.SIZE]  // +0x20 flattened Z-sorted frame items
end
assert FramePlan.items == 0x20
assert FramePlan.ALIGN == 4

struct OverviewPlan, layout=c
    rx:        i32                                      // +0x00 dirty rect X
    ry:        i32                                      // +0x04 dirty rect Y
    rw:        u32                                      // +0x08 dirty rect W
    rh:        u32                                      // +0x0C dirty rect H
    sw:        u32                                      // +0x10 screen_w
    sh:        u32                                      // +0x14 screen_h
    sc_q:      u32                                      // +0x18 scale_q16
    acc_c:     u32                                      // +0x1C active accent SHADE_500
    win_cnt:   u32                                      // +0x20 window count in z_order_list[0..win_cnt)
    hover_s:   i32                                      // +0x24 hovered/focused slot index (or SLOT_NONE)
    cached_ok: u32                                      // +0x28 1 if overview_blur_va valid for band-split
    _pad:      u32                                      // +0x2C
end
assert OverviewPlan.SIZE == 0x30
assert OverviewPlan.ALIGN == 4

struct OvScrimCtx, layout=c
    pixels: u64                                         // +0x00 overview_blur_va
    sw:     u32                                         // +0x08 screen_w
    sh:     u32                                         // +0x0C screen_h
end
assert OvScrimCtx.SIZE == 16
assert OvScrimCtx.ALIGN == 8

// Extended 3D swapchain blit spec for RGBA8888 / BGRA8888 / RGBA16F (48 bytes, align 8)
struct SwapBlitSpec, layout=c
    src_pixels:       u64                               // +0x00 *const u8 source slot base
    src_width:        u32                               // +0x08 source width (px)
    src_height:       u32                               // +0x0C source height (px)
    src_stride_bytes: u32                               // +0x10 source row stride (bytes)
    pixel_fmt:        u32                               // +0x14 proto.PIXEL_RGBA8888 / BGRA8888 / RGBA16F
    dst_x:            i32                               // +0x18 destination left (px)
    dst_y:            i32                               // +0x1C destination top (px)
    dst_width:        i32                               // +0x20 destination width (px)
    dst_height:       i32                               // +0x24 destination height (px)
    alpha_u8:         u32                               // +0x28 global alpha (0..255)
    _pad:             u32                               // +0x2C 0
end
assert SwapBlitSpec.SIZE == 48
assert SwapBlitSpec.ALIGN == 8

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract grd1_find
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 224
    stack_net 0
end

contract blit_rgba_cover_to_wallpaper
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract blit_rgba_centered_to_wallpaper
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract blit_rgba_to_wallpaper_fit
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract decode_png_to_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract decode_qoi_to_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract decode_bmp_to_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract decode_vex_to_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 6528
    stack_net 0
end

contract decode_jpeg_to_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract decode_image_to_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 6528
    stack_net 0
end

contract solid_accent_argb
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

contract fill_solid_wallpaper
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract apply_wallpaper_dim
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract fill_fallback_wallpaper
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract snapshot_wallpaper_for_fade
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract load_solid_wallpaper
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract load_builtin_wallpaper
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract load_wallpaper_for_theme
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract load_custom_wallpaper
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract reload_active_wallpaper
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7232
    stack_net 0
end

contract cursor_meta_lookup
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract cursor_hotspot_pt
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract draw_fallback_cursor
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract compute_vex_hotspot_px
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract arm_cursor_anim_timer
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract update_cursor_animation_state
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract sync_hw_cursor
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract ensure_cursor_rendered
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract tick_cursor_animation
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7424
    stack_net 0
end

contract render_cursor_bitmap
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7296
    stack_net 0
end

contract init_font_service
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract apply_font_vmo
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract draw_label_centered
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2560
    stack_net 0
end

contract draw_snap_preview
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract draw_alttab_overlay
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 3840
    stack_net 0
end

contract draw_drag_ghost
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 3072
    stack_net 0
end

contract blur_rounded_rect
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract ensure_backdrop_cache
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract compute_surface_blur_box
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract surface_backdrop_needs_rebuild
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract draw_cached_surface_backdrop
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1664
    stack_net 0
end

contract absorb_dirty_region
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract expand_blur_panel_dirty
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract coalesce_dirty_rects
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract prepare_night_light_luts
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract night_light_band_cb
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract apply_night_light_rect
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract ov_scrim_cb
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract draw_modal_scrim
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract build_frame_plan
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract render_plan_range
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2176
    stack_net 0
end

contract desktop_band_cb
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 2432
    stack_net 0
end

contract prepare_overview_phase1
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 9216
    stack_net 0
end

contract overview_draw_cards_in_band
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1792
    stack_net 0
end

contract overview_band_cb
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 2048
    stack_net 0
end

contract render_overview_phase3
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 3840
    stack_net 0
end

contract restore_wallpaper_rect
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract blit_swapchain_surface
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract composite_surface_slot
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2048
    stack_net 0
end

contract composite_overview
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 10240
    stack_net 0
end

contract composite_dirty_rect
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 11264
    stack_net 0
end

contract flush_client_frame_events
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract present_secondary_outputs
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 2560
    stack_net 0
end

contract remote_accum_rect
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract send_remote_frame_damage
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract flush_remote_damage_accum
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract compose_and_present
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 12288
    stack_net 0
end

contract capture_screenshot
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 12288
    stack_net 0
end

// ============================================================================
// Read-Only Strings & BSS Scratch Buffers
// ============================================================================

region rodata, align=8
    name_wp_light_qoi:    byte "default_light.qoi", 0
    name_wp_dark_qoi:     byte "default_dark.qoi", 0
    name_wp_light:        byte "default_light.png", 0
    name_wp_dark:         byte "default_dark.png", 0
    name_full_icons_vpk:  byte "icons.vpk", 0
    name_icons_vpk:       byte "core_icons.vpk", 0
    name_fonts_glyf:      byte "fonts.glyf", 0

    name_cur_default:       byte "cursor-default", 0
    name_cur_pointer:       byte "cursor-pointer", 0
    name_cur_text:          byte "cursor-text", 0
    name_cur_move:          byte "cursor-move", 0
    name_cur_ew:            byte "cursor-ew-resize", 0
    name_cur_ns:            byte "cursor-ns-resize", 0
    name_cur_nwse:          byte "cursor-nwse-resize", 0
    name_cur_nesw:          byte "cursor-nesw-resize", 0
    name_cur_grab:          byte "cursor-grab", 0
    name_cur_grabbing:      byte "cursor-grabbing", 0
    name_cur_crosshair:     byte "cursor-crosshair", 0
    name_cur_copy:          byte "cursor-copy", 0
    name_cur_not_allowed:   byte "cursor-not-allowed", 0
    name_cur_wait:          byte "cursor-wait", 0
    name_cur_progress:      byte "cursor-progress", 0
    name_cur_help:          byte "cursor-help", 0
    name_cur_alias:         byte "cursor-alias", 0
    name_cur_cell:          byte "cursor-cell", 0
    name_cur_context_menu:  byte "cursor-context-menu", 0
    name_cur_no_drop:       byte "cursor-no-drop", 0
    name_cur_all_scroll:    byte "cursor-all-scroll", 0
    name_cur_vertical_text: byte "cursor-vertical-text", 0
    name_cur_zoom_in:       byte "cursor-zoom-in", 0
    name_cur_zoom_out:      byte "cursor-zoom-out", 0

    // Fallback logical 24pt hotspot (hx, hy) pairs for CURSOR_DEFAULT (0) .. CURSOR_ZOOM_OUT (23)
    // Used only if a VEX cursor omits `hotspot` metadata or fails inspection.
    cursor_hot_tbl:
        byte  7,  4     // 0:  CURSOR_DEFAULT
        byte  9,  5     // 1:  CURSOR_POINTER
        byte 11, 10     // 2:  CURSOR_TEXT
        byte  7,  4     // 3:  CURSOR_MOVE
        byte 12, 12     // 4:  CURSOR_EW_RESIZE
        byte 12, 11     // 5:  CURSOR_NS_RESIZE
        byte 12, 11     // 6:  CURSOR_NWSE_RESIZE
        byte 12, 11     // 7:  CURSOR_NESW_RESIZE
        byte 12,  7     // 8:  CURSOR_GRAB
        byte  9,  9     // 9:  CURSOR_GRABBING
        byte 12, 11     // 10: CURSOR_CROSSHAIR
        byte  9,  9     // 11: CURSOR_COPY
        byte  7,  4     // 12: CURSOR_NOT_ALLOWED
        byte 12, 10     // 13: CURSOR_WAIT
        byte  7,  4     // 14: CURSOR_PROGRESS
        byte  7,  4     // 15: CURSOR_HELP
        byte  9,  9     // 16: CURSOR_ALIAS
        byte 12, 11     // 17: CURSOR_CELL
        byte  7,  4     // 18: CURSOR_CONTEXT_MENU
        byte  9,  9     // 19: CURSOR_NO_DROP
        byte 12, 11     // 20: CURSOR_ALL_SCROLL
        byte 11, 11     // 21: CURSOR_VERTICAL_TEXT
        byte 10, 10     // 22: CURSOR_ZOOM_IN
        byte 10, 10     // 23: CURSOR_ZOOM_OUT

    str_cur_log_pfx:      byte "[porygon] cursor=", 0
    str_cur_nl:           byte "\n", 0
end

region bss, nobits, align=16
    cursor_cache_kinds:    reserve u32[CURSOR_CACHE_SLOTS]
    cursor_cache_rendered: reserve u8[CURSOR_CACHE_SLOTS]
    cursor_cache_next:     reserve u32
    cursor_cache_hx_px:    reserve i32[CURSOR_CACHE_SLOTS]
    cursor_cache_hy_px:    reserve i32[CURSOR_CACHE_SLOTS]
    cursor_cache_pixels:   reserve u32[CURSOR_CACHE_SLOTS * pstate.CURSOR_MAX_PX * pstate.CURSOR_MAX_PX]
    hw_cursor_pack_buf:    reserve u32[64 * 64]
    anim_cur:              reserve u8[AnimCursorCache.SIZE]
    blur_scratch:         reserve u32[BLUR_SCRATCH_PX]
    z_order_list:         reserve u32[pstate.MAX_SURFACES]
    present_rects:        reserve u8[(pstate.MAX_DIRTY_RECTS + 4) * devt.RectU32.SIZE]
    present_req:          reserve u8[devt.PresentReq.SIZE]
    present_sqe:          reserve u8[ipc.IoSubmitEntry.SIZE]
    sec_damage_rect:      reserve u8[devt.RectU32.SIZE]
    out_off_x_px:         reserve i32
    out_off_y_px:         reserve i32
    porygon_font_svc:     reserve u8[font.Service.SIZE]
    porygon_font_cache:   reserve u8[font.MIN_CACHE_BYTES]
    frame_plan:           reserve u8[FramePlan.SIZE]
    ov_plan:              reserve u8[OverviewPlan.SIZE]
end

// ============================================================================
// Executable Implementation
// ============================================================================

region text, align=16

    // grd1_find(name_cstr) -> (ret0=data_ptr, ret1=data_size) or (0, 0) via shared user/lib/grd1.asm
    align 4
    grd1_find:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.has_assets]
            if t1:32 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            t1 = mem64[t0 + pstate.CompositorState.assets_va]
            if t1 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            frame save abi.lr, locals(out_p: u64, out_l: u64), align 16
                a2 := a0
                a3 = 0
                while a3 <u 32 do
                    t0 = mem8[a2 + a3]
                    if t0 == 0 then
                        break
                    end
                    a3 += 1
                end
                addr @t0, pstate.comp
                a0 = mem64[t0 + pstate.CompositorState.assets_va]
                a1 = mem64[t0 + pstate.CompositorState.assets_bytes]
                addr_stack @a4, frame.out_p
                addr_stack @a5, frame.out_l
                invoke grd1.find
                if r0 ~= 0 then
                    r0 = mem64[stack + frame.out_p]
                    r1 = mem64[stack + frame.out_l]
                else
                    r0 = 0
                    r1 = 0
                end
            end
            ret
        end

    // init_font_service() — initializes FontService from fonts.glyf inside HANDLE_ASSETS (graceful no-op if absent)
    align 4
    init_font_service:
        do
            let fptr @ abi.s0, flen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, pstate.comp
                addr @t1, porygon_font_svc
                mem64[t0 + pstate.CompositorState.lock_font_svc_ptr] = t1
                addr @t1, blur_scratch
                mem64[t0 + pstate.CompositorState.lock_blur_scratch_ptr] = t1

                addr @a0, name_fonts_glyf
                invoke grd1_find
                if r0 ~= 0 then
                    if r1 >u 0 then
                        fptr := r0
                        flen := r1
                        a2 := flen
                        a1 := fptr
                        addr @a0, porygon_font_svc
                        addr @a3, porygon_font_cache
                        movi @a4, font.MIN_CACHE_BYTES
                        invoke font.init_trusted
                        if r0 == font.OK then
                            addr @t0, pstate.comp
                            mem64[t0 + pstate.CompositorState.default_font_ptr] = fptr
                            mem64[t0 + pstate.CompositorState.default_font_len] = flen
                            t1 = 1
                            mem32[t0 + pstate.CompositorState.font_ready] = t1:32
                        end
                    end
                end
            end
            ret
        end

    // apply_font_vmo(new_vmo) -> ret0 = 1 ok (takes ownership of new_vmo), 0 fail (caller retains/closes new_vmo)
    // Strictly atomic: validates & initializes new GLYF v2 pack before unmapping/closing previous custom font VMO.
    align 4
    apply_font_vmo:
        do
            let new_h @ abi.s0, dptr @ abi.s1, dlen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(map_va: u64, map_len: u64), align 16
                new_h := a0
                t0 = 0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0

                a0 := new_h
                movi @a1, rt.MAGIC_GLYF
                a2 = 48
                a3 = 1
                addr_stack @a4, frame.map_va
                addr_stack @a5, frame.map_len
                invoke rt.map_ro_vmo_ex
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                if r1 == 0 then
                    a0 = 0
                    a1 = mem64[stack + frame.map_va]
                    a2 = mem64[stack + frame.map_len]
                    invoke rt.free_vmo
                    r0 = 0
                    goto .done
                end
                dptr := r0
                dlen := r1

                // Atomic font.init: leaves existing porygon_font_svc untouched on any failure
                addr @a0, porygon_font_svc
                a1 := dptr
                a2 := dlen
                addr @a3, porygon_font_cache
                movi @a4, font.MIN_CACHE_BYTES
                invoke font.init
                if r0 ~= font.OK then
                    a0 = 0
                    a1 = mem64[stack + frame.map_va]
                    a2 = mem64[stack + frame.map_len]
                    invoke rt.free_vmo
                    r0 = 0
                    goto .done
                end

                // Attach permanent bundled default font pack as zero-tofu fallback
                addr @t0, pstate.comp
                a1 = mem64[t0 + pstate.CompositorState.default_font_ptr]
                a2 = mem64[t0 + pstate.CompositorState.default_font_len]
                if a1 ~= 0 then
                    if a2 ~= 0 then
                        addr @a0, porygon_font_svc
                        invoke font.set_fallback
                    end
                end

                // Unmap & close previous custom font VMO (if any)
                addr @t0, pstate.comp
                a0 = mem64[t0 + pstate.CompositorState.custom_font_vmo]
                a1 = mem64[t0 + pstate.CompositorState.custom_font_va]
                a2 = mem64[t0 + pstate.CompositorState.custom_font_map_len]
                invoke pstate.unmap_and_close_vmo

                // Commit new active custom font VMO & trigger full display repaint
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.custom_font_vmo] = new_h
                t1 = mem64[stack + frame.map_va]
                mem64[t0 + pstate.CompositorState.custom_font_va] = t1
                t1 = mem64[stack + frame.map_len]
                mem64[t0 + pstate.CompositorState.custom_font_map_len] = t1
                t1 = 1
                mem32[t0 + pstate.CompositorState.font_ready] = t1:32
                invoke pstate.mark_full_repaint

                r0 = 1
            .done:
            end
            ret
        end

    // draw_label_centered(dst_s, cx_px, cy_px, text_ptr, text_len, fg_argb)
    // Renders UTF-8 text centered at (cx_px, cy_px) in Inter SemiBold 12pt (DPI-scaled); no-op if font not loaded.
    align 4
    draw_label_centered:
        do
            let dst_s @ abi.s0, cen_x @ abi.s1, cen_y @ abi.s2, tptr @ abi.s3, tlen @ abi.s4, fg @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.font_ready]
            if t1:32 == 0 then
                ret
            end
            if a3 == 0 then
                ret
            end
            if a4 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(params: u8[font.DrawParams.SIZE], metrics: u8[font.LineMetrics.SIZE], ppem_q6: u64), align 16
                dst_s := a0
                cen_x = sext32(a1)
                cen_y = sext32(a2)
                tptr := a3
                tlen := a4
                fg:32 := a5:32

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                a1:32 = mem32[t0 + pstate.CompositorState.text_scale]
                invoke math.text_scale_q16
                a1 := r0
                a0 = 12
                invoke math.pt_to_ppem_q6
                mem64[stack + frame.ppem_q6] = r0

                addr_stack @a1, frame.params
                t0 = font.FACE_SANS_SEMIBOLD
                mem32[a1 + font.DrawParams.face] = t0:32
                mem32[a1 + font.DrawParams.ppem_q6] = r0:32
                t0 = 0
                mem32[a1 + font.DrawParams.x_q6] = t0:32
                mem32[a1 + font.DrawParams.base_y] = t0:32
                mem32[a1 + font.DrawParams.fg_argb] = fg:32
                mem32[a1 + font.DrawParams.flags] = t0:32
                mem32[a1 + font.DrawParams.cell_w] = t0:32
                mem32[a1 + font.DrawParams._pad] = t0:32

                addr @a0, porygon_font_svc
                a2 := tptr
                a3 := tlen
                invoke font.measure_text
                // x_q6 = (cen_x << 6) - (width_q6 >>> 1)
                t0 = sext32(r0)
                t0 >>>= 1
                t1 := cen_x
                t1 <<= 6
                t1 -= t0
                addr_stack @a1, frame.params
                mem32[a1 + font.DrawParams.x_q6] = t1:32

                addr @a0, porygon_font_svc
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

                addr @a0, porygon_font_svc
                a1 := dst_s
                a3 := tptr
                a4 := tlen
                invoke font.draw_text
            end
            ret
        end

    // draw_drag_ghost(dst_s: *blit.BlitSurface)
    // Renders tactile single-item card (drag_count <= 1) or fanned 3-card print stack + @accent-500 count pill (drag_count >= 2).
    align 4
    draw_drag_ghost:
        do
            let dst_s @ abi.s0, sc_q @ abi.s1, org_x @ abi.s2, org_y @ abi.s3, acc_c @ abi.s4, dcnt @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(box: u8[surface.RoundedBoxSpec.SIZE], txt: u8[8], is_dark: u64, c1_x: u64, c1_y: u64, c1_w: u64, c1_h: u64, rad5: u64, rad3: u64, pill_w: u64, pill_h: u64, pill_cx: u64, pill_cy: u64, ring_px: u64, txt_len: u64), align 16
                dst_s := a0

                addr @t0, pstate.comp
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                dcnt:32 = mem32[t0 + pstate.CompositorState.drag_count]
                a0:32 = mem32[t0 + pstate.CompositorState.theme]
                if a0:32 == color.THEME_DARK then
                    t1 = 1
                else
                    t1 = 0
                end
                mem64[stack + frame.is_dark] = t1

                // Resolve live accent_500 shade
                a0:32 = mem32[t0 + pstate.CompositorState.prev_accent]
                a1:32 = mem32[t0 + pstate.CompositorState.accent]
                a2 = color.SHADE_500
                a3:32 = mem32[t0 + pstate.CompositorState.accent_fade_q16]
                invoke color.lerp_accent_shade
                acc_c := r0

                // Anchor cleanly at (pointer_px_x + scale(14), pointer_px_y + scale(14))
                a0 = 14
                a1 := sc_q
                invoke math.scale_q16
                addr @t0, pstate.comp
                org_x = smem32[t0 + pstate.CompositorState.pointer_px_x]
                org_x += r0
                org_y = smem32[t0 + pstate.CompositorState.pointer_px_y]
                org_y += r0

                a0 = 5
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.rad5] = r0

                a0 = 3
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.rad3] = r0

                if dcnt >=u 2 then
                    // ---- Fanned Print Stack (2+ items) ----
                    // Compute Card 3 & Card 2 shared size (44x36pt scaled)
                    a0 = 44
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_w] = r0
                    a0 = 36
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_h] = r0

                    // Card 3 (back, if drag_count >= 3): offset (+7, -2) pt, warm paper #E4E6EC 75% alpha
                    if dcnt >=u 3 then
                        a0 = 7
                        a1 := sc_q
                        invoke math.scale_q16
                        t0 := org_x
                        t0 += r0
                        mem64[stack + frame.c1_x] = t0
                        a0 = 2
                        a1 := sc_q
                        invoke math.scale_q16
                        t0 := org_y
                        t0 -= r0
                        mem64[stack + frame.c1_y] = t0

                        addr_stack @a3, frame.box
                        t0 = mem64[stack + frame.c1_x]
                        mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                        t0 = mem64[stack + frame.c1_y]
                        mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                        t0 = mem64[stack + frame.c1_w]
                        mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                        t0 = mem64[stack + frame.c1_h]
                        mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                        t0 = mem64[stack + frame.rad5]
                        mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                        t0 = 0
                        mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                        t0 = mem64[stack + frame.is_dark]
                        if t0 ~= 0 then
                            movi @t1, 0xBF2B2E36
                        else
                            movi @t1, 0xBFE4E6EC
                        end
                        mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                        mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                        movi @t1, 0x40000000
                        mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                        movi @t1, 0x18FFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                        a0 := dst_s
                        a1 := a3
                        invoke surface.draw_bordered_box
                    end

                    // Card 2 (middle, drag_count >= 2): offset (-5, +2) pt, #F1F2F6 86% alpha
                    a0 = 5
                    a1 := sc_q
                    invoke math.scale_q16
                    t0 := org_x
                    t0 -= r0
                    mem64[stack + frame.c1_x] = t0
                    a0 = 2
                    a1 := sc_q
                    invoke math.scale_q16
                    t0 := org_y
                    t0 += r0
                    mem64[stack + frame.c1_y] = t0

                    addr_stack @a3, frame.box
                    t0 = mem64[stack + frame.c1_x]
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 = mem64[stack + frame.c1_y]
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = mem64[stack + frame.c1_w]
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.c1_h]
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad5]
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 = mem64[stack + frame.is_dark]
                    if t0 ~= 0 then
                        movi @t1, 0xDB32353E
                    else
                        movi @t1, 0xDBF1F2F6
                    end
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                    movi @t1, 0x48000000
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                    movi @t1, 0x22FFFFFF
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Card 1 (front): 46x38pt at (0, +4) pt with soft downward shadow
                    a0 = 4
                    a1 := sc_q
                    invoke math.scale_q16
                    t0 := org_y
                    t0 += r0
                    mem64[stack + frame.c1_x] = org_x
                    mem64[stack + frame.c1_y] = t0
                    a0 = 46
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_w] = r0
                    a0 = 38
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_h] = r0

                    // Soft downward shadow (outer + inner)
                    a0 = 2
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.ring_px] = r0
                    addr_stack @a3, frame.box
                    t0 = mem64[stack + frame.c1_x]
                    t0 -= r0
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 = mem64[stack + frame.c1_y]
                    t0 += r0
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = mem64[stack + frame.c1_w]
                    t0 += r0
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.c1_h]
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad5]
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t1, 0x22000000
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Card 1 matte body (#FFFFFF Light / #3A3D45 Dark) + 1px crisp keyline
                    addr_stack @a3, frame.box
                    t0 = mem64[stack + frame.c1_x]
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 = mem64[stack + frame.c1_y]
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = mem64[stack + frame.c1_w]
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.c1_h]
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad5]
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 = mem64[stack + frame.is_dark]
                    if t0 ~= 0 then
                        movi @t1, 0xFA3A3D45
                        mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                        mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                        movi @t1, 0x5C000000
                        mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                        movi @t1, 0x28FFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    else
                        movi @t1, 0xFAFFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                        mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                        movi @t1, 0x48000000
                        mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                        movi @t1, 0x40FFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    end
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Inner subtle photo/file accent preview rect (inset 4pt inside Card 1)
                    a0 = 4
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a3, frame.box
                    t0 = mem64[stack + frame.c1_x]
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 = mem64[stack + frame.c1_y]
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t1 := r0
                    t1 <<= 1
                    t0 = mem64[stack + frame.c1_w]
                    t0 -= t1
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.c1_h]
                    t0 -= t1
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad3]
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 := acc_c
                    movi @t1, 0x00FFFFFF
                    t0 &= t1
                    a0 := t0
                    movi @t1, 0x30000000
                    t0 |= t1
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t0:32
                    movi @t1, 0x54000000
                    a0 |= t1
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = a0:32
                    movi @t1, 0x26000000
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                    movi @t1, 0x24FFFFFF
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Format drag_count ("2".."99" or "99+") and pick pill width (min 20pt)
                    addr_stack @t0, frame.txt
                    if dcnt >=u 100 then
                        t1 = 0x39
                        mem8[t0 + 0] = t1
                        mem8[t0 + 1] = t1
                        t1 = 0x2B
                        mem8[t0 + 2] = t1
                        t1 = 3
                        mem64[stack + frame.txt_len] = t1
                        a0 = 30
                    elseif dcnt >=u 10 then
                        a1 = 0
                        a2 := dcnt
                        while a2 >=u 10 do
                            a2 -= 10
                            a1 += 1
                        end
                        a1 += 0x30
                        a2 += 0x30
                        mem8[t0 + 0] = a1
                        mem8[t0 + 1] = a2
                        t1 = 2
                        mem64[stack + frame.txt_len] = t1
                        a0 = 24
                    else
                        a1 := dcnt
                        a1 += 0x30
                        mem8[t0 + 0] = a1
                        t1 = 1
                        mem64[stack + frame.txt_len] = t1
                        a0 = 20
                    end
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.pill_w] = r0

                    a0 = 20
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.pill_h] = r0

                    // Pill center at top-right corner of Card 1
                    a0 = 2
                    a1 := sc_q
                    invoke math.scale_q16
                    t0 = mem64[stack + frame.c1_x]
                    t1 = mem64[stack + frame.c1_w]
                    t0 += t1
                    t0 -= r0
                    mem64[stack + frame.pill_cx] = t0
                    t0 = mem64[stack + frame.c1_y]
                    mem64[stack + frame.pill_cy] = t0

                    // 1.5pt (~2pt scaled) #FFFFFF outer ring capsule
                    a0 = 2
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.ring_px] = r0

                    addr_stack @a3, frame.box
                    t0 = mem64[stack + frame.pill_w]
                    t1 := t0
                    t1 >>= 1
                    a0 = mem64[stack + frame.pill_cx]
                    a0 -= t1
                    a0 -= r0
                    mem32[a3 + surface.RoundedBoxSpec.x] = a0:32
                    t0 = mem64[stack + frame.pill_h]
                    t1 := t0
                    t1 >>= 1
                    a0 = mem64[stack + frame.pill_cy]
                    a0 -= t1
                    a0 -= r0
                    mem32[a3 + surface.RoundedBoxSpec.y] = a0:32
                    t1 := r0
                    t1 <<= 1
                    t0 = mem64[stack + frame.pill_w]
                    t0 += t1
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.pill_h]
                    t0 += t1
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 >>= 1
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t1, 0xFFFFFFFF
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                    movi @t1, 0x38000000
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Inner @accent-500 capsule
                    addr_stack @a3, frame.box
                    t0 = mem64[stack + frame.pill_w]
                    t1 := t0
                    t1 >>= 1
                    a0 = mem64[stack + frame.pill_cx]
                    a0 -= t1
                    mem32[a3 + surface.RoundedBoxSpec.x] = a0:32
                    t0 = mem64[stack + frame.pill_h]
                    t1 := t0
                    t1 >>= 1
                    a0 = mem64[stack + frame.pill_cy]
                    a0 -= t1
                    mem32[a3 + surface.RoundedBoxSpec.y] = a0:32
                    t0 = mem64[stack + frame.pill_w]
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.pill_h]
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 >>= 1
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 := acc_c
                    movi @t1, 0x00FFFFFF
                    t0 &= t1
                    movi @t1, 0xFF000000
                    t0 |= t1
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t0:32
                    movi @t1, 0x28FFFFFF
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Bold white count centered inside pill via Porygon's FontService
                    a0 := dst_s
                    a1 = mem64[stack + frame.pill_cx]
                    a2 = mem64[stack + frame.pill_cy]
                    addr_stack @a3, frame.txt
                    a4 = mem64[stack + frame.txt_len]
                    movi @a5, 0xFFFFFFFF
                    invoke draw_label_centered
                else
                    // ---- Single-Item Framed Drag Card (40x30pt) ----
                    a0 = 40
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_w] = r0
                    a0 = 30
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_h] = r0

                    // Soft downward shadow
                    a0 = 2
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    addr_stack @a3, frame.box
                    t0 := org_x
                    t0 -= r0
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 := org_y
                    t0 += r0
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = mem64[stack + frame.c1_w]
                    t0 += r0
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.c1_h]
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad5]
                    t0 += r0
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t1, 0x22000000
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Crisp matte card body
                    addr_stack @a3, frame.box
                    mem32[a3 + surface.RoundedBoxSpec.x] = org_x:32
                    mem32[a3 + surface.RoundedBoxSpec.y] = org_y:32
                    t0 = mem64[stack + frame.c1_w]
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.c1_h]
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad5]
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 = mem64[stack + frame.is_dark]
                    if t0 ~= 0 then
                        movi @t1, 0xFA3A3D45
                        mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                        mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                        movi @t1, 0x5C000000
                        mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                        movi @t1, 0x28FFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    else
                        movi @t1, 0xFAFFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                        mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                        movi @t1, 0x48000000
                        mem32[a3 + surface.RoundedBoxSpec.border_color] = t1:32
                        movi @t1, 0x40FFFFFF
                        mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t1:32
                    end
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Live @accent-500 indicator bar (32x5pt at +4,+4pt)
                    a0 = 4
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_x] = r0
                    a0 = 5
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.pill_h] = r0
                    a0 = 2
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.ring_px] = r0

                    addr_stack @a3, frame.box
                    t1 = mem64[stack + frame.c1_x]
                    t0 := org_x
                    t0 += t1
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 := org_y
                    t0 += t1
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t1 <<= 1
                    t0 = mem64[stack + frame.c1_w]
                    t0 -= t1
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.pill_h]
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.ring_px]
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 := acc_c
                    movi @t1, 0x00FFFFFF
                    t0 &= t1
                    movi @t1, 0xFF000000
                    t0 |= t1
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box

                    // Subtle content preview lines inside card
                    a0 = 13
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.c1_y] = r0
                    a0 = 24
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.pill_w] = r0
                    a0 = 4
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    mem64[stack + frame.pill_h] = r0

                    addr_stack @a3, frame.box
                    t0 := org_x
                    t1 = mem64[stack + frame.c1_x]
                    t0 += t1
                    mem32[a3 + surface.RoundedBoxSpec.x] = t0:32
                    t0 := org_y
                    t1 = mem64[stack + frame.c1_y]
                    t0 += t1
                    mem32[a3 + surface.RoundedBoxSpec.y] = t0:32
                    t0 = mem64[stack + frame.pill_w]
                    mem32[a3 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = mem64[stack + frame.pill_h]
                    mem32[a3 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = mem64[stack + frame.ring_px]
                    mem32[a3 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec._pad] = t0:32
                    t0 = mem64[stack + frame.is_dark]
                    if t0 ~= 0 then
                        movi @t1, 0x34FFFFFF
                    else
                        movi @t1, 0x28000000
                    end
                    mem32[a3 + surface.RoundedBoxSpec.fill_top] = t1:32
                    mem32[a3 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                    t0 = 0
                    mem32[a3 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a3 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    a1 := a3
                    invoke surface.draw_bordered_box
                end
            end
            ret
        end

    // blit_rgba_cover_to_wallpaper(rgba_va: *const u8, img_w: u64, img_h: u64)
    // Aspect-preserving Cover/Zoom center-crop + 2x2 integer bilinear RGBA8 -> ARGB8888,
    // with a zero-softening fast 1:1 path when img_w == screen_w && img_h == screen_h.
    align 4
    blit_rgba_cover_to_wallpaper:
        do
            let rgba_va @ abi.s0, img_w @ abi.s1, img_h @ abi.s2, scr_w @ abi.s3, scr_h @ abi.s4, wp_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            if a2 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(start_x: i64, start_y: i64, step_q16: u64, img_w_m1: u64, img_h_m1: u64, img_w_m1_q16: i64, img_h_m1_q16: i64, dst_y: u64, dst_x: u64, acc_y: i64, acc_x: i64, row0: u64, row1: u64, dst_row: u64, fy: u64, ify: u64), align 16
                rgba_va := a0
                img_w := a1
                img_h := a2

                addr @t0, pstate.comp
                scr_w:32 = mem32[t0 + pstate.CompositorState.screen_w]
                scr_h:32 = mem32[t0 + pstate.CompositorState.screen_h]
                wp_va = mem64[t0 + pstate.CompositorState.wallpaper_va]
                if wp_va == 0 then
                    goto .done
                end
                if scr_w == 0 then
                    goto .done
                end
                if scr_h == 0 then
                    goto .done
                end

                // Fast exact 1:1 path when source matches display dimensions (zero bilinear softening)
                if img_w == scr_w then
                    if img_h == scr_h then
                        a2 := scr_w
                        a2 *= scr_h
                        a2 <<= 2
                        a3 = 0
                        movi @a4, 0x0000FF00
                        movi @a5, 0xFF000000
                        while a3 <u a2 do
                            t0:32 = mem32[rgba_va + a3]
                            a0 := t0
                            a0 &= 0xFF
                            a0 <<= 16               // R << 16
                            a1 := t0
                            a1 &= a4                // G << 8
                            a0 |= a1
                            t0 >>= 16
                            t0 &= 0xFF              // B
                            a0 |= t0
                            a0 |= a5                // 0xFFRRGGBB
                            mem32[wp_va + a3] = a0:32
                            a3 += 4
                        end
                        goto .done
                    end
                end

                // Precompute clamped source bounds (img_w - 1, img_h - 1, and Q16.16 equivalents)
                t0 := img_w
                t0 -= 1
                mem64[stack + frame.img_w_m1] = t0
                t0 <<= 16
                mem64[stack + frame.img_w_m1_q16] = t0

                t0 := img_h
                t0 -= 1
                mem64[stack + frame.img_h_m1] = t0
                t0 <<= 16
                mem64[stack + frame.img_h_m1_q16] = t0

                // Compare img_w * scr_h vs scr_w * img_h for aspect-preserving Cover crop
                a2 := img_w
                a2 *= scr_h                         // img_w * scr_h
                a4 := scr_w
                a4 *= img_h                         // scr_w * img_h
                if a2 >u a4 then
                    // Source wider than screen (e.g. 16:9 on 4:3): keep full height, center-crop width
                    a0 := img_h
                    a0 <<= 16
                    a1 := scr_h
                    invoke math.divide_unsigned_64
                    mem64[stack + frame.step_q16] = r0

                    t0 := r0
                    t0 *= scr_w
                    t1 := img_w
                    t1 <<= 16
                    if t1 >u t0 then
                        t1 -= t0
                        t1 >>= 1
                    else
                        t1 = 0
                    end
                    // Pixel-center alignment: half_off = (step >> 1) - 32768 (signed i64)
                    a0 := r0
                    a0 >>= 1
                    movi @a1, 32768
                    a0 -= a1
                    t1 += a0
                    mem64[stack + frame.start_x] = t1
                    mem64[stack + frame.start_y] = a0
                else
                    // Source taller or equal aspect (e.g. 16:9 on 16:9 or 4:3 on 16:9):
                    // keep full width, center-crop height
                    a0 := img_w
                    a0 <<= 16
                    a1 := scr_w
                    invoke math.divide_unsigned_64
                    mem64[stack + frame.step_q16] = r0

                    t0 := r0
                    t0 *= scr_h
                    t1 := img_h
                    t1 <<= 16
                    if t1 >u t0 then
                        t1 -= t0
                        t1 >>= 1
                    else
                        t1 = 0
                    end
                    // Pixel-center alignment: half_off = (step >> 1) - 32768 (signed i64)
                    a0 := r0
                    a0 >>= 1
                    movi @a1, 32768
                    a0 -= a1
                    mem64[stack + frame.start_x] = a0
                    t1 += a0
                    mem64[stack + frame.start_y] = t1
                end

                t0 = mem64[stack + frame.start_y]
                mem64[stack + frame.acc_y] = t0
                t0 = 0
                mem64[stack + frame.dst_y] = t0
                while t0 <u scr_h do
                    // Clamp acc_y (signed i64) to [0, (img_h - 1) << 16]
                    a0 = mem64[stack + frame.acc_y]
                    if a0 <s 0 then
                        a0 = 0
                    end
                    a2 = mem64[stack + frame.img_h_m1_q16]
                    if a0 >s a2 then
                        a0 := a2
                    end

                    a1 := a0
                    a1 >>= 16                       // sy
                    a3 := a1
                    a3 += 1
                    a2 = mem64[stack + frame.img_h_m1]
                    if a3 >u a2 then
                        a3 := a2                    // sy1 = min(sy + 1, img_h - 1)
                    end
                    a0 >>= 8
                    a0 &= 0xFF
                    mem64[stack + frame.fy] = a0
                    a4 = 256
                    a4 -= a0
                    mem64[stack + frame.ify] = a4

                    // row0 = rgba_va + sy * img_w * 4, row1 = rgba_va + sy1 * img_w * 4
                    a1 *= img_w
                    a1 <<= 2
                    a1 += rgba_va
                    mem64[stack + frame.row0] = a1
                    a3 *= img_w
                    a3 <<= 2
                    a3 += rgba_va
                    mem64[stack + frame.row1] = a3

                    // dst_row = wp_va + dst_y * scr_w * 4
                    a4 = mem64[stack + frame.dst_y]
                    a4 *= scr_w
                    a4 <<= 2
                    a4 += wp_va
                    mem64[stack + frame.dst_row] = a4

                    a5 = mem64[stack + frame.start_x]   // acc_x (signed i64)
                    a2 = 0                              // dst_x
                    mem64[stack + frame.dst_x] = a2
                    while a2 <u scr_w do
                        mem64[stack + frame.acc_x] = a5

                        // Clamp acc_x (signed i64) to [0, (img_w - 1) << 16]
                        a0 := a5
                        if a0 <s 0 then
                            a0 = 0
                        end
                        a1 = mem64[stack + frame.img_w_m1_q16]
                        if a0 >s a1 then
                            a0 := a1
                        end

                        t0 := a0
                        t0 >>= 16                       // sx
                        t1 := t0
                        t1 += 1
                        a1 = mem64[stack + frame.img_w_m1]
                        if t1 >u a1 then
                            t1 := a1                    // sx1 = min(sx + 1, img_w - 1)
                        end
                        t0 <<= 2                        // off0 = sx * 4
                        t1 <<= 2                        // off1 = sx1 * 4

                        a3 := a0
                        a3 >>= 8
                        a3 &= 0xFF                      // fx
                        a4 = 256
                        a4 -= a3                        // ifx

                        // ---- Red channel (byte 0) ----
                        a0 = mem64[stack + frame.row0]
                        a1:32 = mem32[a0 + t0]
                        a1 &= 0xFF
                        a1 *= a4
                        a5:32 = mem32[a0 + t1]
                        a5 &= 0xFF
                        a5 *= a3
                        a1 += a5
                        a1 += 128
                        a1 >>= 8                        // r_top
                        a5 = mem64[stack + frame.ify]
                        a1 *= a5

                        a0 = mem64[stack + frame.row1]
                        a5:32 = mem32[a0 + t0]
                        a5 &= 0xFF
                        a5 *= a4
                        a2:32 = mem32[a0 + t1]
                        a2 &= 0xFF
                        a2 *= a3
                        a5 += a2
                        a5 += 128
                        a5 >>= 8                        // r_bot
                        a2 = mem64[stack + frame.fy]
                        a5 *= a2
                        a1 += a5
                        a1 += 128
                        a1 >>= 8
                        a1 <<= 16
                        movi @a2, 0xFF000000
                        a1 |= a2                        // packed = 0xFFRR0000

                        // ---- Green channel (byte 1) ----
                        a0 = mem64[stack + frame.row0]
                        a2:32 = mem32[a0 + t0]
                        a2 >>= 8
                        a2 &= 0xFF
                        a2 *= a4
                        a5:32 = mem32[a0 + t1]
                        a5 >>= 8
                        a5 &= 0xFF
                        a5 *= a3
                        a2 += a5
                        a2 += 128
                        a2 >>= 8                        // g_top
                        a5 = mem64[stack + frame.ify]
                        a2 *= a5

                        a0 = mem64[stack + frame.row1]
                        a5:32 = mem32[a0 + t0]
                        a5 >>= 8
                        a5 &= 0xFF
                        a5 *= a4
                        a0:32 = mem32[a0 + t1]
                        a0 >>= 8
                        a0 &= 0xFF
                        a0 *= a3
                        a5 += a0
                        a5 += 128
                        a5 >>= 8                        // g_bot
                        a0 = mem64[stack + frame.fy]
                        a5 *= a0
                        a2 += a5
                        a2 += 128
                        a2 >>= 8
                        a2 <<= 8
                        a1 |= a2                        // packed |= GG00

                        // ---- Blue channel (byte 2) ----
                        a0 = mem64[stack + frame.row0]
                        a2:32 = mem32[a0 + t0]
                        a2 >>= 16
                        a2 &= 0xFF
                        a2 *= a4
                        a5:32 = mem32[a0 + t1]
                        a5 >>= 16
                        a5 &= 0xFF
                        a5 *= a3
                        a2 += a5
                        a2 += 128
                        a2 >>= 8                        // b_top
                        a5 = mem64[stack + frame.ify]
                        a2 *= a5

                        a0 = mem64[stack + frame.row1]
                        a5:32 = mem32[a0 + t0]
                        a5 >>= 16
                        a5 &= 0xFF
                        a5 *= a4
                        a0:32 = mem32[a0 + t1]
                        a0 >>= 16
                        a0 &= 0xFF
                        a0 *= a3
                        a5 += a0
                        a5 += 128
                        a5 >>= 8                        // b_bot
                        a0 = mem64[stack + frame.fy]
                        a5 *= a0
                        a2 += a5
                        a2 += 128
                        a2 >>= 8
                        a1 |= a2                        // packed = 0xFFRRGGBB

                        a0 = mem64[stack + frame.dst_row]
                        a2 = mem64[stack + frame.dst_x]
                        mem32[a0 + a2 * 4] = a1:32

                        a5 = mem64[stack + frame.acc_x]
                        a0 = mem64[stack + frame.step_q16]
                        a5 += a0
                        a2 += 1
                        mem64[stack + frame.dst_x] = a2
                    end

                    t0 = mem64[stack + frame.acc_y]
                    t1 = mem64[stack + frame.step_q16]
                    t0 += t1
                    mem64[stack + frame.acc_y] = t0
                    t0 = mem64[stack + frame.dst_y]
                    t0 += 1
                    mem64[stack + frame.dst_y] = t0
                end

            .done:
            end
            ret
        end

    // blit_rgba_centered_to_wallpaper(rgba_va: *const u8, img_w: u64, img_h: u64)
    // Fills wallpaper_va with a clean theme matte and blits the image centered at 1:1 native pixels
    // (safely clipping both source and destination if img_w > screen_w or img_h > screen_h).
    align 4
    blit_rgba_centered_to_wallpaper:
        do
            let rgba_va @ abi.s0, img_w @ abi.s1, img_h @ abi.s2, scr_w @ abi.s3, scr_h @ abi.s4, wp_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            if a2 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u8[blit.BlitSurface.SIZE], src_x0: u64, src_y0: u64, dst_x0: u64, dst_y0: u64, copy_w: u64, copy_h: u64, y: u64), align 16
                rgba_va := a0
                img_w := a1
                img_h := a2

                addr @t0, pstate.comp
                scr_w:32 = mem32[t0 + pstate.CompositorState.screen_w]
                scr_h:32 = mem32[t0 + pstate.CompositorState.screen_h]
                wp_va = mem64[t0 + pstate.CompositorState.wallpaper_va]
                if wp_va == 0 then
                    goto .done
                end
                if scr_w == 0 then
                    goto .done
                end
                if scr_h == 0 then
                    goto .done
                end

                // Fill clean theme matte backdrop
                addr_stack @a0, frame.surf
                a1 := wp_va
                a2 := scr_w
                a3 := scr_h
                a4 := scr_w
                invoke blit.surface_init

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.theme]
                if t1:32 == color.THEME_DARK then
                    movi @a5, 0xFF141820
                else
                    movi @a5, 0xFFE4E8EF
                end
                addr_stack @a0, frame.surf
                a1 = 0
                a2 = 0
                a3 := scr_w
                a4 := scr_h
                invoke blit.fill_rect

                // Compute X centering / clipping
                if img_w >=u scr_w then
                    t0 := img_w
                    t0 -= scr_w
                    t0 >>= 1
                    mem64[stack + frame.src_x0] = t0
                    t1 = 0
                    mem64[stack + frame.dst_x0] = t1
                    mem64[stack + frame.copy_w] = scr_w
                else
                    t1 = 0
                    mem64[stack + frame.src_x0] = t1
                    t0 := scr_w
                    t0 -= img_w
                    t0 >>= 1
                    mem64[stack + frame.dst_x0] = t0
                    mem64[stack + frame.copy_w] = img_w
                end

                // Compute Y centering / clipping
                if img_h >=u scr_h then
                    t0 := img_h
                    t0 -= scr_h
                    t0 >>= 1
                    mem64[stack + frame.src_y0] = t0
                    t1 = 0
                    mem64[stack + frame.dst_y0] = t1
                    mem64[stack + frame.copy_h] = scr_h
                else
                    t1 = 0
                    mem64[stack + frame.src_y0] = t1
                    t0 := scr_h
                    t0 -= img_h
                    t0 >>= 1
                    mem64[stack + frame.dst_y0] = t0
                    mem64[stack + frame.copy_h] = img_h
                end

                t0 = 0
                mem64[stack + frame.y] = t0
                movi @a4, 0x0000FF00
                movi @a5, 0xFF000000
                t1 = mem64[stack + frame.copy_h]
                while t0 <u t1 do
                    // src_row = rgba_va + ((src_y0 + y) * img_w + src_x0) * 4
                    a2 = mem64[stack + frame.src_y0]
                    a2 += t0
                    a2 *= img_w
                    t1 = mem64[stack + frame.src_x0]
                    a2 += t1
                    a2 <<= 2
                    a2 += rgba_va

                    // dst_row = wp_va + ((dst_y0 + y) * scr_w + dst_x0) * 4
                    a3 = mem64[stack + frame.dst_y0]
                    a3 += t0
                    a3 *= scr_w
                    t1 = mem64[stack + frame.dst_x0]
                    a3 += t1
                    a3 <<= 2
                    a3 += wp_va

                    t1 = mem64[stack + frame.copy_w]
                    t1 <<= 2
                    t0 = 0
                    while t0 <u t1 do
                        a0:32 = mem32[a2 + t0]
                        a1 := a0
                        a1 &= 0xFF
                        a1 <<= 16               // R << 16
                        a0 &= a4                // G << 8
                        a1 |= a0
                        a0:32 = mem32[a2 + t0]
                        a0 >>= 16
                        a0 &= 0xFF              // B
                        a1 |= a0
                        a1 |= a5                // 0xFFRRGGBB
                        mem32[a3 + t0] = a1:32
                        t0 += 4
                    end

                    t0 = mem64[stack + frame.y]
                    t0 += 1
                    mem64[stack + frame.y] = t0
                    t1 = mem64[stack + frame.copy_h]
                end
            .done:
            end
            ret
        end

    // blit_rgba_to_wallpaper_fit(rgba_va: *const u8, img_w: u64, img_h: u64)
    // Dispatches to Centered (1:1) or Cover/Zoom based on comp.wallpaper_fit.
    align 4
    blit_rgba_to_wallpaper_fit:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1 = mem8[t0 + pstate.CompositorState.wallpaper_fit]
            if t1 == proto.WP_FIT_CENTERED then
                tail_invoke blit_rgba_centered_to_wallpaper
            end
            tail_invoke blit_rgba_cover_to_wallpaper
        end

    // decode_png_to_wallpaper(png_ptr, png_len) -> ret0 = 1 ok, 0 failed
    align 4
    decode_png_to_wallpaper:
        do
            let png_p @ abi.s0, png_l @ abi.s1, rgba_vmo @ abi.s2, rgba_va @ abi.s3, scr_vmo @ abi.s4, scr_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u 33 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rgba_sz: u64, scr_sz: u64, ok: u64, pinfo: u8[png.PngInfo.SIZE + 4], pscr: u8[png.PngScratch.SIZE]), align 16
                png_p := a0
                png_l := a1
                rgba_vmo = 0
                rgba_va = 0
                scr_vmo = 0
                scr_va = 0
                t0 = 0
                mem64[stack + frame.rgba_sz] = t0
                mem64[stack + frame.scr_sz] = t0
                mem64[stack + frame.ok] = t0

                // Verify PNG signature bytes 0..3 == 0x89 'P' 'N' 'G'
                t0 = mem8[png_p + 0]
                if t0 ~= 0x89 then
                    goto .cleanup
                end
                t0 = mem8[png_p + 1]
                if t0 ~= 'P' then
                    goto .cleanup
                end
                t0 = mem8[png_p + 2]
                if t0 ~= 'N' then
                    goto .cleanup
                end
                t0 = mem8[png_p + 3]
                if t0 ~= 'G' then
                    goto .cleanup
                end

                // Parse big-endian IHDR width (off 16) and height (off 20)
                t0 = mem8[png_p + 16]
                t0 <<= 24
                t1 = mem8[png_p + 17]
                t1 <<= 16
                t0 |= t1
                t1 = mem8[png_p + 18]
                t1 <<= 8
                t0 |= t1
                t1 = mem8[png_p + 19]
                t0 |= t1

                a0 = mem8[png_p + 20]
                a0 <<= 24
                t1 = mem8[png_p + 21]
                t1 <<= 16
                a0 |= t1
                t1 = mem8[png_p + 22]
                t1 <<= 8
                a0 |= t1
                t1 = mem8[png_p + 23]
                a0 |= t1

                if t0 == 0 then
                    goto .cleanup
                end
                if a0 == 0 then
                    goto .cleanup
                end
                movi @t1, png.PNG_MAX_DIM
                if t0 >u t1 then
                    goto .cleanup
                end
                if a0 >u t1 then
                    goto .cleanup
                end

                // rgba_sz = align_up(w * h * 4, 4096)
                t1 := t0
                t1 *= a0
                t1 <<= 2
                t1 += 4095
                movi @a1, typ.PAGE_MASK
                t1 &= a1
                mem64[stack + frame.rgba_sz] = t1

                // scr_sz = align_up(9216 + h * (1 + w * bpp) + png_len + 65536, 4096)
                // Use exact bpp for 8-bit PNGs (e.g. color_type 2 RGB saves 25% scratch RAM on 2880x1620 wallpapers)
                a1 = 4
                t1 = mem8[png_p + 24]           // IHDR bit_depth
                if t1 == 8 then
                    t1 = mem8[png_p + 25]       // IHDR color_type
                    if t1 == 2 then
                        a1 = 3                  // RGB
                    elseif t1 == 0 then
                        a1 = 1                  // Grayscale
                    elseif t1 == 3 then
                        a1 = 1                  // Indexed
                    elseif t1 == 4 then
                        a1 = 2                  // Grayscale+Alpha
                    end
                end
                a1 *= t0                        // w * bpp
                a1 += 1
                a1 *= a0                        // h * (1 + w * bpp)
                movi @t0, 75776
                a1 += t0
                a1 += png_l
                a1 += 4095
                movi @t0, typ.PAGE_MASK
                a1 &= t0
                mem64[stack + frame.scr_sz] = a1

                // Allocate temporary RGBA VmObj & map RW
                a0 = mem64[stack + frame.rgba_sz]
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                rgba_va := r0
                rgba_vmo := r1

                // Allocate temporary PNG scratch VmObj & map RW
                a0 = mem64[stack + frame.scr_sz]
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                scr_va := r0
                scr_vmo := r1

                // Populate PngScratch and decode PNG into rgba_va
                addr_stack @t0, frame.pscr
                mem64[t0 + png.PngScratch.buf] = scr_va
                t1 = mem64[stack + frame.scr_sz]
                mem64[t0 + png.PngScratch.cap] = t1

                a0 := png_p
                a1 := png_l
                a2 := rgba_va
                a3 = mem64[stack + frame.rgba_sz]
                addr_stack @a4, frame.pinfo
                addr_stack @a5, frame.pscr
                invoke png.decode
                if r0 == 0 then
                    goto .cleanup
                end

                addr_stack @t0, frame.pinfo
                a1:32 = mem32[t0 + png.PngInfo.width]
                a2:32 = mem32[t0 + png.PngInfo.height]
                if a1 == 0 then
                    goto .cleanup
                end
                if a2 == 0 then
                    goto .cleanup
                end
                t1 := a1
                t1 *= a2
                t1 <<= 2
                t0 = mem64[stack + frame.rgba_sz]
                if t1 >u t0 then
                    goto .cleanup
                end

                a0 := rgba_va
                invoke blit_rgba_to_wallpaper_fit

                t0 = 1
                mem64[stack + frame.ok] = t0

            .cleanup:
                a0 := scr_vmo
                a1 := scr_va
                a2 = mem64[stack + frame.scr_sz]
                invoke pstate.unmap_and_close_vmo

                a0 := rgba_vmo
                a1 := rgba_va
                a2 = mem64[stack + frame.rgba_sz]
                invoke pstate.unmap_and_close_vmo

                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // decode_qoi_to_wallpaper(qoi_ptr, qoi_len) -> ret0 = 1 ok, 0 failed
    align 4
    decode_qoi_to_wallpaper:
        do
            let qoi_p @ abi.s0, qoi_l @ abi.s1, rgba_vmo @ abi.s2, rgba_va @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u 22 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(rgba_sz: u64, img_w: u64, img_h: u64, ok: u64, qinfo: u8[qoi.QoiInfo.SIZE + 4]), align 16
                qoi_p := a0
                qoi_l := a1
                rgba_vmo = 0
                rgba_va = 0
                t0 = 0
                mem64[stack + frame.rgba_sz] = t0
                mem64[stack + frame.ok] = t0

                a0 := qoi_p
                a1 := qoi_l
                addr_stack @a2, frame.qinfo
                invoke qoi.decode_header
                if r0 == 0 then
                    goto .cleanup
                end

                addr_stack @t0, frame.qinfo
                a0:32 = mem32[t0 + qoi.QoiInfo.width]
                a1:32 = mem32[t0 + qoi.QoiInfo.height]
                if a0 == 0 then
                    goto .cleanup
                end
                if a1 == 0 then
                    goto .cleanup
                end
                movi @t1, WALLPAPER_MAX_DIM
                if a0 >u t1 then
                    goto .cleanup
                end
                if a1 >u t1 then
                    goto .cleanup
                end
                mem64[stack + frame.img_w] = a0
                mem64[stack + frame.img_h] = a1

                // rgba_sz = align_up(w * h * 4, 4096)
                t0 := a0
                t0 *= a1
                t0 <<= 2
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.rgba_sz] = t0

                a0 := t0
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                rgba_va := r0
                rgba_vmo := r1

                a0 := qoi_p
                a1 := qoi_l
                a2 := rgba_va
                a3 = mem64[stack + frame.rgba_sz]
                addr_stack @a4, frame.qinfo
                invoke qoi.decode_rgba8
                if r0 == 0 then
                    goto .cleanup
                end

                a0 := rgba_va
                a1 = mem64[stack + frame.img_w]
                a2 = mem64[stack + frame.img_h]
                invoke blit_rgba_to_wallpaper_fit

                t0 = 1
                mem64[stack + frame.ok] = t0

            .cleanup:
                a0 := rgba_vmo
                a1 := rgba_va
                a2 = mem64[stack + frame.rgba_sz]
                invoke pstate.unmap_and_close_vmo

                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // decode_bmp_to_wallpaper(bmp_ptr, bmp_len) -> ret0 = 1 ok, 0 failed
    // Supports uncompressed BI_RGB (0), 24-bit BGR and 32-bit BGRA, bottom-up (h > 0) and top-down (h < 0).
    align 4
    decode_bmp_to_wallpaper:
        do
            let src @ abi.s0, slen @ abi.s1, rgba_vmo @ abi.s2, rgba_va @ abi.s3, img_w @ abi.s4, img_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u 54 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rgba_sz: u64, pix_off: u64, bpp: u64, top_down: u64, row_bytes: u64, dst_y: u64, ok: u64), align 16
                src := a0
                slen := a1
                rgba_vmo = 0
                rgba_va = 0
                t0 = 0
                mem64[stack + frame.rgba_sz] = t0
                mem64[stack + frame.ok] = t0

                // Verify 'B' 'M' signature
                t0 = mem8[src + 0]
                if t0 ~= 'B' then
                    goto .cleanup
                end
                t0 = mem8[src + 1]
                if t0 ~= 'M' then
                    goto .cleanup
                end

                // bfOffBits (+10: u32) must be >= 54 and <= slen
                a0 := src
                a1 = 10
                invoke math.read_le32_u
                if r0 <u 54 then
                    goto .cleanup
                end
                if r0 >u slen then
                    goto .cleanup
                end
                mem64[stack + frame.pix_off] = r0

                // biSize (+14: u32) must be >= 40 and fit before bfOffBits
                a0 := src
                a1 = 14
                invoke math.read_le32_u
                if r0 <u 40 then
                    goto .cleanup
                end
                t0 = mem64[stack + frame.pix_off]
                t0 -= 14
                if r0 >u t0 then
                    goto .cleanup
                end

                // biWidth (+18: i32) must be in [1, WALLPAPER_MAX_DIM]
                a0 := src
                a1 = 18
                invoke math.read_le32_u
                t0 = sext32(r0)
                if t0 <=s 0 then
                    goto .cleanup
                end
                movi @t1, WALLPAPER_MAX_DIM
                if t0 >u t1 then
                    goto .cleanup
                end
                img_w := t0

                // biHeight (+22: i32): > 0 bottom-up, < 0 top-down; |h| in [1, WALLPAPER_MAX_DIM]
                a0 := src
                a1 = 22
                invoke math.read_le32_u
                t0 = sext32(r0)
                if t0 == 0 then
                    goto .cleanup
                end
                if t0 <s 0 then
                    t1 = 1
                    mem64[stack + frame.top_down] = t1
                    t1 = 0
                    t1 -= t0
                    t0 := t1
                else
                    t1 = 0
                    mem64[stack + frame.top_down] = t1
                end
                movi @t1, WALLPAPER_MAX_DIM
                if t0 >u t1 then
                    goto .cleanup
                end
                img_h := t0

                // biPlanes (+26: u16) == 1
                a0 := src
                a1 = 26
                invoke math.read_le16_u
                if r0 ~= 1 then
                    goto .cleanup
                end

                // biBitCount (+28: u16) == 24 or 32
                a0 := src
                a1 = 28
                invoke math.read_le16_u
                if r0 ~= 24 then
                    if r0 ~= 32 then
                        goto .cleanup
                    end
                end
                mem64[stack + frame.bpp] = r0

                // biCompression (+30: u32) == 0 (BI_RGB uncompressed)
                a0 := src
                a1 = 30
                invoke math.read_le32_u
                if r0 ~= 0 then
                    goto .cleanup
                end

                // Compute 4-byte padded BMP row stride & verify total pixel bytes fit in slen
                t0 = mem64[stack + frame.bpp]
                if t0 == 24 then
                    t0 := img_w
                    t1 := t0
                    t1 <<= 1
                    t0 += t1                        // img_w * 3
                    t0 += 3
                    t0 &= -4                        // align_up(img_w * 3, 4)
                else
                    t0 := img_w
                    t0 <<= 2                        // img_w * 4
                end
                mem64[stack + frame.row_bytes] = t0

                t1 := t0
                t1 *= img_h                         // need_bytes
                a0 = mem64[stack + frame.pix_off]
                a0 += t1
                if a0 >u slen then
                    goto .cleanup
                end

                // Allocate temporary RGBA8 buffer (w * h * 4, page-aligned)
                t0 := img_w
                t0 *= img_h
                t0 <<= 2
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.rgba_sz] = t0

                a0 := t0
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                rgba_va := r0
                rgba_vmo := r1

                // Decode BMP rows into tightly packed RGBA8 (R, G, B, 255)
                t0 = 0
                mem64[stack + frame.dst_y] = t0
                while t0 <u img_h do
                    a0 := t0
                    t1 = mem64[stack + frame.top_down]
                    if t1 == 0 then
                        a1 := img_h
                        a1 -= 1
                        a1 -= a0
                        a0 := a1                    // bottom-up: src_y = img_h - 1 - dst_y
                    end
                    a1 = mem64[stack + frame.row_bytes]
                    a0 *= a1
                    a1 = mem64[stack + frame.pix_off]
                    a0 += a1
                    a0 += src                       // src_row

                    a1 := t0
                    a1 *= img_w
                    a1 <<= 2
                    a1 += rgba_va                   // dst_row

                    a2 = 0                          // x
                    t1 = mem64[stack + frame.bpp]
                    if t1 == 24 then
                        movi @a4, 0xFF000000
                        while a2 <u img_w do
                            t0 = mem8[a0 + 2]       // R
                            t1 = mem8[a0 + 1]       // G
                            t1 <<= 8
                            t0 |= t1
                            t1 = mem8[a0 + 0]       // B
                            t1 <<= 16
                            t0 |= t1
                            t0 |= a4                // LE u32 0xFFBBGGRR = [R, G, B, 255]
                            mem32[a1] = t0:32
                            a0 += 3
                            a1 += 4
                            a2 += 1
                        end
                    else
                        movi @a4, 0x0000FF00
                        movi @a5, 0xFF000000
                        while a2 <u img_w do
                            t0:32 = mem32[a0]       // LE u32 0xAARRGGBB = [B, G, R, A]
                            t1 := t0
                            t1 >>= 16
                            t1 &= 0xFF              // R
                            a3 := t0
                            a3 &= a4                // G << 8
                            t1 |= a3
                            t0 &= 0xFF
                            t0 <<= 16               // B << 16
                            t1 |= t0
                            t1 |= a5                // LE u32 0xFFBBGGRR = [R, G, B, 255]
                            mem32[a1] = t1:32
                            a0 += 4
                            a1 += 4
                            a2 += 1
                        end
                    end

                    t0 = mem64[stack + frame.dst_y]
                    t0 += 1
                    mem64[stack + frame.dst_y] = t0
                end

                a0 := rgba_va
                a1 := img_w
                a2 := img_h
                invoke blit_rgba_to_wallpaper_fit

                t0 = 1
                mem64[stack + frame.ok] = t0

            .cleanup:
                a0 := rgba_vmo
                a1 := rgba_va
                a2 = mem64[stack + frame.rgba_sz]
                invoke pstate.unmap_and_close_vmo

                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // decode_vex_to_wallpaper(vex_ptr, vex_len) -> ret0 = 1 ok, 0 failed
    // Renders VEX v1 directly onto wallpaper_va at native (screen_w, screen_h) over a solid theme backdrop.
    align 4
    decode_vex_to_wallpaper:
        do
            let src @ abi.s0, slen @ abi.s1, scr_vmo @ abi.s2, scr_va @ abi.s3, scr_w @ abi.s4, scr_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u 8 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(scr_sz: u64, ok: u64, surf: u8[blit.BlitSurface.SIZE], spec: u8[vector.RenderSpec.SIZE]), align 16
                src := a0
                slen := a1
                scr_vmo = 0
                scr_va = 0
                t0 = 0
                mem64[stack + frame.scr_sz] = t0
                mem64[stack + frame.ok] = t0

                // Verify "vex " or "vex\t" prefix
                t0 = mem8[src + 0]
                if t0 ~= 'v' then
                    goto .cleanup
                end
                t0 = mem8[src + 1]
                if t0 ~= 'e' then
                    goto .cleanup
                end
                t0 = mem8[src + 2]
                if t0 ~= 'x' then
                    goto .cleanup
                end
                t0 = mem8[src + 3]
                if t0 ~= ' ' then
                    if t0 ~= 9 then
                        goto .cleanup
                    end
                end

                addr @t0, pstate.comp
                scr_w:32 = mem32[t0 + pstate.CompositorState.screen_w]
                scr_h:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                if a1 == 0 then
                    goto .cleanup
                end
                if scr_w == 0 then
                    goto .cleanup
                end
                if scr_h == 0 then
                    goto .cleanup
                end
                movi @t1, 8192
                if scr_w >u t1 then
                    goto .cleanup
                end
                if scr_h >u t1 then
                    goto .cleanup
                end
                t0 := scr_w
                t0 *= scr_h
                movi @t1, 16777216
                if t0 >u t1 then
                    goto .cleanup
                end

                // scr_sz = align_up(scr_w * scr_h * 4 + WALLPAPER_VEX_HEADROOM, 4096)
                t0 <<= 2
                movi @t1, WALLPAPER_VEX_HEADROOM
                t0 += t1
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.scr_sz] = t0

                a0 := t0
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                scr_va := r0
                scr_vmo := r1

                // Initialize BlitSurface targeting wallpaper_va
                addr @t0, pstate.comp
                a1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                addr_stack @a0, frame.surf
                a2 := scr_w
                a3 := scr_h
                a4 := scr_w
                invoke blit.surface_init

                // Fill solid neutral/theme backdrop so transparent VEX artwork renders cleanly
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.theme]
                if t1:32 == color.THEME_DARK then
                    movi @a5, 0xFF1E222B
                else
                    movi @a5, 0xFFF4F5F7
                end
                addr_stack @a0, frame.surf
                a1 = 0
                a2 = 0
                a3 := scr_w
                a4 := scr_h
                invoke blit.fill_rect

                // Populate RenderSpec (Centered fits a centered square inside the matte; Zoom/Spanned fills screen)
                addr @t1, pstate.comp
                a2 = mem8[t1 + pstate.CompositorState.wallpaper_fit]
                a0 = 0                          // dst_x
                a1 = 0                          // dst_y
                a3 := scr_w                     // dst_w
                a4 := scr_h                     // dst_h
                if a2 == proto.WP_FIT_CENTERED then
                    if scr_w >u scr_h then
                        a3 := scr_h
                        a4 := scr_h
                        a0 := scr_w
                        a0 -= scr_h
                        a0 >>= 1
                    elseif scr_h >u scr_w then
                        a3 := scr_w
                        a4 := scr_w
                        a1 := scr_h
                        a1 -= scr_w
                        a1 >>= 1
                    end
                end
                addr_stack @t0, frame.spec
                mem64[t0 + vector.RenderSpec.src_ptr] = src
                mem64[t0 + vector.RenderSpec.src_len] = slen
                mem64[t0 + vector.RenderSpec.scratch_ptr] = scr_va
                t1 = mem64[stack + frame.scr_sz]
                mem64[t0 + vector.RenderSpec.scratch_len] = t1
                mem32[t0 + vector.RenderSpec.dst_x] = a0:32
                mem32[t0 + vector.RenderSpec.dst_y] = a1:32
                mem32[t0 + vector.RenderSpec.dst_width] = a3:32
                mem32[t0 + vector.RenderSpec.dst_height] = a4:32
                t1 = 0
                mem32[t0 + vector.RenderSpec.tint_argb] = t1:32
                mem32[t0 + vector.RenderSpec.flags] = t1:32
                mem64[t0 + vector.RenderSpec.out_diag] = t1

                addr_stack @a0, frame.surf
                addr_stack @a1, frame.spec
                invoke vector.render
                if r0 == vector.ERR_OK then
                    t0 = 1
                    mem64[stack + frame.ok] = t0
                end

            .cleanup:
                a0 := scr_vmo
                a1 := scr_va
                a2 = mem64[stack + frame.scr_sz]
                invoke pstate.unmap_and_close_vmo

                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // decode_jpeg_to_wallpaper(jpg_ptr, jpg_len) -> ret0 = 1 ok, 0 failed
    // Decodes baseline (SOF0), sequential (SOF1), and progressive (SOF2) JPEG images at full native
    // resolution (<= 4096x4096 1:1; > 4096 auto 2x downscale via jpeg.decode_rgba8).
    align 4
    decode_jpeg_to_wallpaper:
        do
            let jpg_p @ abi.s0, jpg_l @ abi.s1, rgba_vmo @ abi.s2, rgba_va @ abi.s3, scr_vmo @ abi.s4, scr_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u 16 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rgba_sz: u64, scr_sz: u64, ok: u64, jinfo: u8[jpeg.JpegInfo.SIZE], jscr: u8[jpeg.JpegScratch.SIZE]), align 16
                jpg_p := a0
                jpg_l := a1
                rgba_vmo = 0
                rgba_va = 0
                scr_vmo = 0
                scr_va = 0
                t0 = 0
                mem64[stack + frame.rgba_sz] = t0
                mem64[stack + frame.scr_sz] = t0
                mem64[stack + frame.ok] = t0

                a0 := jpg_p
                a1 := jpg_l
                addr_stack @a2, frame.jinfo
                invoke jpeg.probe
                if r0 == 0 then
                    goto .cleanup
                end

                // Compute output dimensions (1:1 up to 4096x4096; shift by 1 if >4096, by 2 if >8192)
                addr_stack @t0, frame.jinfo
                a0:32 = mem32[t0 + jpeg.JpegInfo.orig_width]
                a1:32 = mem32[t0 + jpeg.JpegInfo.orig_height]
                if a0 == 0 then
                    goto .cleanup
                end
                if a1 == 0 then
                    goto .cleanup
                end
                movi @t1, WALLPAPER_MAX_DIM
                if a0 >u t1 then
                    a0 += 1
                    a0 >>= 1
                    a1 += 1
                    a1 >>= 1
                elseif a1 >u t1 then
                    a0 += 1
                    a0 >>= 1
                    a1 += 1
                    a1 >>= 1
                end
                if a0 >u t1 then
                    a0 += 1
                    a0 >>= 1
                    a1 += 1
                    a1 >>= 1
                elseif a1 >u t1 then
                    a0 += 1
                    a0 >>= 1
                    a1 += 1
                    a1 >>= 1
                end

                // rgba_sz = align_up(out_w * out_h * 4, 4096)
                t0 := a0
                t0 *= a1
                t0 <<= 2
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.rgba_sz] = t0

                // scr_sz = align_up(max(jinfo.scratch_needed, JPEG_SCRATCH_MIN), 4096)
                addr_stack @t0, frame.jinfo
                t0 = mem64[t0 + jpeg.JpegInfo.scratch_needed]
                movi @t1, jpeg.JPEG_SCRATCH_MIN
                if t0 <u t1 then
                    t0 := t1
                end
                movi @t1, 67108864                  // 64 MiB safety cap on progressive scratch
                if t0 >u t1 then
                    goto .cleanup
                end
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.scr_sz] = t0

                a0 = mem64[stack + frame.rgba_sz]
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                rgba_va := r0
                rgba_vmo := r1

                a0 = mem64[stack + frame.scr_sz]
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                scr_va := r0
                scr_vmo := r1

                addr_stack @t0, frame.jscr
                mem64[t0 + jpeg.JpegScratch.buf] = scr_va
                t1 = mem64[stack + frame.scr_sz]
                mem64[t0 + jpeg.JpegScratch.cap] = t1

                a0 := jpg_p
                a1 := jpg_l
                a2 := rgba_va
                a3 = mem64[stack + frame.rgba_sz]
                addr_stack @a4, frame.jinfo
                addr_stack @a5, frame.jscr
                invoke jpeg.decode_rgba8
                if r0 == 0 then
                    goto .cleanup
                end

                addr_stack @t0, frame.jinfo
                a0 := rgba_va
                a1:32 = mem32[t0 + jpeg.JpegInfo.width]
                a2:32 = mem32[t0 + jpeg.JpegInfo.height]
                invoke blit_rgba_to_wallpaper_fit

                t0 = 1
                mem64[stack + frame.ok] = t0

            .cleanup:
                a0 := scr_vmo
                a1 := scr_va
                a2 = mem64[stack + frame.scr_sz]
                invoke pstate.unmap_and_close_vmo

                a0 := rgba_vmo
                a1 := rgba_va
                a2 = mem64[stack + frame.rgba_sz]
                invoke pstate.unmap_and_close_vmo

                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // decode_image_to_wallpaper(data_ptr, data_len) -> ret0 = 1 ok, 0 failed
    // Auto-detects format by magic bytes: PNG, JPEG, QOI, BMP, VEX v1.
    align 4
    decode_image_to_wallpaper:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u 8 then
                r0 = 0
                ret
            end

            t0 = mem8[a0 + 0]

            // PNG: 89 'P' 'N' 'G'
            if t0 == 0x89 then
                t1 = mem8[a0 + 1]
                if t1 == 'P' then
                    t1 = mem8[a0 + 2]
                    if t1 == 'N' then
                        t1 = mem8[a0 + 3]
                        if t1 == 'G' then
                            tail_invoke decode_png_to_wallpaper
                        end
                    end
                end
            // QOI: 'q' 'o' 'i' 'f'
            elseif t0 == 'q' then
                t1 = mem8[a0 + 1]
                if t1 == 'o' then
                    t1 = mem8[a0 + 2]
                    if t1 == 'i' then
                        t1 = mem8[a0 + 3]
                        if t1 == 'f' then
                            tail_invoke decode_qoi_to_wallpaper
                        end
                    end
                end
            // BMP: 'B' 'M'
            elseif t0 == 'B' then
                t1 = mem8[a0 + 1]
                if t1 == 'M' then
                    tail_invoke decode_bmp_to_wallpaper
                end
            // VEX v1: "vex " or "vex\t"
            elseif t0 == 'v' then
                t1 = mem8[a0 + 1]
                if t1 == 'e' then
                    t1 = mem8[a0 + 2]
                    if t1 == 'x' then
                        t1 = mem8[a0 + 3]
                        if t1 == ' ' then
                            tail_invoke decode_vex_to_wallpaper
                        elseif t1 == 9 then
                            tail_invoke decode_vex_to_wallpaper
                        end
                    end
                end
            // JPEG: 0xFF 0xD8 0xFF (baseline SOF0, sequential SOF1, progressive SOF2)
            elseif t0 == 0xFF then
                t1 = mem8[a0 + 1]
                if t1 == 0xD8 then
                    t1 = mem8[a0 + 2]
                    if t1 == 0xFF then
                        tail_invoke decode_jpeg_to_wallpaper
                    end
                end
            end

            r0 = 0
            ret
        end

    // solid_accent_argb(theme: u32, accent: u32) -> ret0 = calibrated 0xFFRRGGBB desktop backdrop
    align 4
    solid_accent_argb:
        do
            let th @ abi.arg0, ac @ abi.arg1, r0 @ abi.ret0
            if th:32 == color.THEME_DARK then
                if ac:32 == color.ACCENT_PURPLE then
                    movi @r0, 0xFF34234A
                elseif ac:32 == color.ACCENT_PINK then
                    movi @r0, 0xFF4D1F37
                elseif ac:32 == color.ACCENT_RED then
                    movi @r0, 0xFF4F1F1F
                elseif ac:32 == color.ACCENT_ORANGE then
                    movi @r0, 0xFF522E17
                elseif ac:32 == color.ACCENT_YELLOW then
                    movi @r0, 0xFF4A3D17
                elseif ac:32 == color.ACCENT_GREEN then
                    movi @r0, 0xFF1B3D2C
                elseif ac:32 == color.ACCENT_GRAPHITE then
                    movi @r0, 0xFF23272F
                else
                    movi @r0, 0xFF1B3A5C
                end
            else
                if ac:32 == color.ACCENT_PURPLE then
                    movi @r0, 0xFF5E4085
                elseif ac:32 == color.ACCENT_PINK then
                    movi @r0, 0xFF8E3A63
                elseif ac:32 == color.ACCENT_RED then
                    movi @r0, 0xFF963B3B
                elseif ac:32 == color.ACCENT_ORANGE then
                    movi @r0, 0xFF9A5527
                elseif ac:32 == color.ACCENT_YELLOW then
                    movi @r0, 0xFF8C7222
                elseif ac:32 == color.ACCENT_GREEN then
                    movi @r0, 0xFF2F6E4E
                elseif ac:32 == color.ACCENT_GRAPHITE then
                    movi @r0, 0xFF48515C
                else
                    movi @r0, 0xFF2E6DA4
                end
            end
            ret
        end

    // fill_solid_wallpaper(argb: u32) — fills wallpaper_va with a flat solid color via blit.fill_rect
    align 4
    fill_solid_wallpaper:
        do
            let col @ abi.s0, sw @ abi.s1, sh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(surf: u8[blit.BlitSurface.SIZE]), align 16
                col := a0
                movi @t1, 0xFF000000
                col |= t1

                addr @t0, pstate.comp
                sw:32 = mem32[t0 + pstate.CompositorState.screen_w]
                sh:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                if a1 ~= 0 then
                    if sw ~= 0 then
                        if sh ~= 0 then
                            addr_stack @a0, frame.surf
                            a2 := sw
                            a3 := sh
                            a4 := sw
                            invoke blit.surface_init

                            addr_stack @a0, frame.surf
                            a1 = 0
                            a2 = 0
                            a3 := sw
                            a4 := sh
                            a5 := col
                            invoke blit.fill_rect
                        end
                    end
                end
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
            end
            ret
        end

    // apply_wallpaper_dim() — when comp.dim_wallpaper != 0 && comp.theme == THEME_DARK,
    // dims wallpaper_va RGB channels by 196/256 (~23%) in-place while preserving 0xFF alpha.
    align 4
    apply_wallpaper_dim:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1 = mem8[t0 + pstate.CompositorState.dim_wallpaper]
            if t1 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.theme]
            if t1:32 ~= color.THEME_DARK then
                ret
            end
            a0 = mem64[t0 + pstate.CompositorState.wallpaper_va]
            if a0 == 0 then
                ret
            end
            a1:32 = mem32[t0 + pstate.CompositorState.screen_w]
            a2:32 = mem32[t0 + pstate.CompositorState.screen_h]
            a1 *= a2
            if a1 == 0 then
                ret
            end
            a1 <<= 2                            // total bytes
            a2 = 0                              // byte offset
            movi @a3, 0x00FF00FF
            movi @a4, 0xFF000000
            a5 = 196
            while a2 <u a1 do
                t0:32 = mem32[a0 + a2]
                t1 := t0
                t1 &= a3                        // 0x00RR00BB
                t1 *= a5
                t1 >>= 8
                t1 &= a3                        // dimmed R & B
                t0 >>= 8
                t0 &= 0xFF
                t0 *= a5
                t0 >>= 8
                t0 <<= 8                        // dimmed G << 8
                t1 |= t0
                t1 |= a4                        // 0xFFRRGGBB
                mem32[a0 + a2] = t1:32
                a2 += 4
            end
            ret
        end

    // fill_fallback_wallpaper() — crisp elementary-inspired vertical gradient
    align 4
    fill_fallback_wallpaper:
        do
            let sw @ abi.s0, sh @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(surf: u8[blit.BlitSurface.SIZE]), align 16
                addr @t0, pstate.comp
                sw:32 = mem32[t0 + pstate.CompositorState.screen_w]
                sh:32 = mem32[t0 + pstate.CompositorState.screen_h]
                addr_stack @a0, frame.surf
                a1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                a2 := sw
                a3 := sh
                a4 := sw
                invoke blit.surface_init

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.theme]
                if t1:32 == color.THEME_DARK then
                    movi @a4, 0xFF0F172A
                    movi @a5, 0xFF1E293B
                else
                    movi @a4, 0xFF2B6CB0
                    movi @a5, 0xFF90CDF4
                end
                addr_stack @a0, frame.surf
                a1 = 0
                a2 = 0
                a3 := sw
                a3 <<= 16
                a3 |= sh
                invoke blit.vgrad_rect
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
            end
            ret
        end

    // snapshot_wallpaper_for_fade() -> ret0 = 1 if snapshot ready for crossfade, 0 otherwise
    // Lazily allocates/resizes wallpaper_prev_vmo; if a crossfade is already mid-flight, flattens
    // the current blended frame in-place into wallpaper_prev_va so rapid switching never snaps back.
    align 4
    snapshot_wallpaper_for_fade:
        do
            let wp_bytes @ abi.s0, sw @ abi.s1, sh @ abi.s2, prev_va @ abi.s3, cur_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_loaded]
            if t1:32 == 0 then
                r0 = 0
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.reduce_motion]
            if t1:32 ~= 0 then
                r0 = 0
                ret
            end
            t1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
            if t1 == 0 then
                r0 = 0
                ret
            end
            t1 = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
            if t1 == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dst_s: u8[blit.BlitSurface.SIZE], xf_spec: u8[surface.CrossfadeRectSpec.SIZE]), align 16
                addr @t0, pstate.comp
                wp_bytes = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
                cur_va = mem64[t0 + pstate.CompositorState.wallpaper_va]
                sw:32 = mem32[t0 + pstate.CompositorState.screen_w]
                sh:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if sw == 0 then
                    r0 = 0
                    goto .done
                end
                if sh == 0 then
                    r0 = 0
                    goto .done
                end

                // Lazily allocate or resize wallpaper_prev_vmo to match wallpaper_bytes
                prev_va = mem64[t0 + pstate.CompositorState.wallpaper_prev_va]
                t1 = mem64[t0 + pstate.CompositorState.wallpaper_prev_bytes]
                if prev_va == 0 then
                    goto .alloc_prev
                elseif t1 ~= wp_bytes then
                .alloc_prev:
                    invoke pstate.release_wallpaper_prev

                    a0 := wp_bytes
                    invoke rt.alloc_rw_vmo
                    if r0 == 0 then
                        r0 = 0
                        goto .done
                    end
                    prev_va := r0
                    addr @t0, pstate.comp
                    mem64[t0 + pstate.CompositorState.wallpaper_prev_va] = prev_va
                    mem64[t0 + pstate.CompositorState.wallpaper_prev_vmo] = r1
                    mem64[t0 + pstate.CompositorState.wallpaper_prev_bytes] = wp_bytes
                    // Brand-new buffer has no prior blended content -> copy full cur_va directly
                    a0 := prev_va
                    a1 := cur_va
                    a2:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                    a2 *= sh
                    invoke mem.copy
                    r0 = 1
                    goto .done
                end

                // If previous crossfade is already mid-flight, flatten blended frame in-place into prev_va
                t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_fade_u8]
                if t1:32 <u 255 then
                    addr_stack @a0, frame.dst_s
                    a1 := prev_va
                    a2 := sw
                    a3 := sh
                    a4 := sw
                    invoke blit.surface_init

                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_fade_u8]
                    addr_stack @a1, frame.xf_spec
                    mem64[a1 + surface.CrossfadeRectSpec.prev_pixels] = prev_va
                    mem64[a1 + surface.CrossfadeRectSpec.next_pixels] = cur_va
                    mem32[a1 + surface.CrossfadeRectSpec.src_stride_px] = sw:32
                    t0 = 0
                    mem32[a1 + surface.CrossfadeRectSpec.x] = t0:32
                    mem32[a1 + surface.CrossfadeRectSpec.y] = t0:32
                    mem32[a1 + surface.CrossfadeRectSpec.width] = sw:32
                    mem32[a1 + surface.CrossfadeRectSpec.height] = sh:32
                    mem32[a1 + surface.CrossfadeRectSpec.alpha_u8] = t1:32
                    mem64[a1 + surface.CrossfadeRectSpec._pad] = t0

                    addr_stack @a0, frame.dst_s
                    invoke surface.crossfade_xrgb_rect
                else
                    a0 := prev_va
                    a1 := cur_va
                    a2:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                    a2 *= sh
                    invoke mem.copy
                end
                r0 = 1
            .done:
            end
            ret
        end

    // load_solid_wallpaper(argb: u32) — renders flat solid color + optional dark dimming with smooth crossfade
    align 4
    load_solid_wallpaper:
        do
            let col @ abi.s0, snap_ok @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                col := a0
                invoke pstate.release_overview_blur
                invoke snapshot_wallpaper_for_fade
                snap_ok := r0

                a0 := col
                invoke fill_solid_wallpaper
                invoke apply_wallpaper_dim

                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                t1 = 1
                mem32[t0 + pstate.CompositorState.wallpaper_loaded] = t1:32
                if snap_ok ~= 0 then
                    a0 = anim.PROP_WALLPAPER_FADE
                    a1 = pstate.SLOT_NONE
                    a2 = 16
                    a3 = 255
                    movi @a4, anim.ANIM_WALLPAPER_FADE_NS
                    invoke anim.start
                else
                    t1 = 255
                    mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = t1:32
                    invoke pstate.release_wallpaper_prev
                end
            end
            ret
        end

    // load_builtin_wallpaper(which: u32) — 0=default_light.{qoi,png}, 1=default_dark.{qoi,png}, 2=fallback gradient
    align 4
    load_builtin_wallpaper:
        do
            let which @ abi.s0, snap_ok @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                which := a0
                invoke pstate.release_overview_blur
                invoke snapshot_wallpaper_for_fade
                snap_ok := r0

                if which:32 == 2 then
                    invoke fill_fallback_wallpaper
                    goto .decoded
                end
                // Prefer lossless fast-decode QOI when present in emerald.grd, fallback to PNG
                if which:32 == 1 then
                    addr @a0, name_wp_dark_qoi
                else
                    addr @a0, name_wp_light_qoi
                end
                invoke grd1_find
                if r0 == 0 then
                    if which:32 == 1 then
                        addr @a0, name_wp_dark
                    else
                        addr @a0, name_wp_light
                    end
                    invoke grd1_find
                end
                if r0 ~= 0 then
                    a0 := r0
                    a1 := r1
                    invoke decode_image_to_wallpaper
                    if r0 ~= 0 then
                        goto .decoded
                    end
                end
                invoke fill_fallback_wallpaper
            .decoded:
                invoke apply_wallpaper_dim
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                t1 = 1
                mem32[t0 + pstate.CompositorState.wallpaper_loaded] = t1:32
                if snap_ok ~= 0 then
                    a0 = anim.PROP_WALLPAPER_FADE
                    a1 = pstate.SLOT_NONE
                    a2 = 16
                    a3 = 255
                    movi @a4, anim.ANIM_WALLPAPER_FADE_NS
                    invoke anim.start
                else
                    t1 = 255
                    mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = t1:32
                    invoke pstate.release_wallpaper_prev
                end
            end
            ret
        end

    // load_wallpaper_for_theme() — decodes default_light.png / default_dark.png or gradient fallback
    align 4
    load_wallpaper_for_theme:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1 = 0
            mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
            t0:32 = mem32[t0 + pstate.CompositorState.theme]
            if t0:32 == color.THEME_DARK then
                a0 = 1
            else
                a0 = 0
            end
            tail_invoke load_builtin_wallpaper
        end

    // load_custom_wallpaper(vmo_h, img_bytes, take_ownership) -> ret0 = 1 ok, 0 failed
    // Releases overview_blur_vmo first for OOM resilience, maps RO VmObj, decodes PNG/JPEG/QOI/BMP/VEX
    // into wallpaper_va, and IMMEDIATELY unmaps VA.
    // - take_ownership == 1 (incoming SHELL_SET_WALLPAPER): retains vmo_h in comp.custom_wp_vmo on success
    //   (closing any previous retained VMO), or closes vmo_h on failure leaving prior wallpaper intact.
    // - take_ownership == 0 (re-render on resize/fit/dim): never closes comp.custom_wp_vmo.
    align 4
    load_custom_wallpaper:
        do
            let vh @ abi.s0, plen @ abi.s1, mbytes @ abi.s2, va @ abi.s3, snap_ok @ abi.s4, take_own @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(saved_rm: u64, ok: u64), align 16
                vh := a0
                plen := a1
                take_own := a2
                va = 0
                mbytes = 0
                snap_ok = 0
                t0 = 0
                mem64[stack + frame.saved_rm] = t0
                mem64[stack + frame.ok] = t0

                // Free cached overview blur BEFORE allocating decode scratch VMOs (OOM resilience)
                invoke pstate.release_overview_blur

                if plen <u 8 then
                    goto .fail_close
                end
                movi @t0, 16777216          // 16 MiB sanity cap
                if plen >u t0 then
                    goto .fail_close
                end
                mbytes := plen
                mbytes += 4095
                movi @t0, typ.PAGE_MASK
                mbytes &= t0

                movi @a0, pstate.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := mbytes
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail_close
                end
                va := r0

                // Snapshot wallpaper_va before decode when possible (even when reduce_motion == 1)
                // so a failed decode never corrupts active wallpaper; gracefully proceed if OOM.
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.reduce_motion]
                mem64[stack + frame.saved_rm] = t1
                t1 = 0
                mem32[t0 + pstate.CompositorState.reduce_motion] = t1:32
                invoke snapshot_wallpaper_for_fade
                snap_ok := r0
                addr @t0, pstate.comp
                t1 = mem64[stack + frame.saved_rm]
                mem32[t0 + pstate.CompositorState.reduce_motion] = t1:32

                a0 := va
                a1 := plen
                invoke decode_image_to_wallpaper
                mem64[stack + frame.ok] = r0

                // Immediately unmap VA right after decode so address space is never held!
                a0 = sc.SYS_VM_UNMAP
                movi @a1, pstate.HANDLE_SELF_SPACE
                a2 := va
                a3 := mbytes
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                va = 0

                t0 = mem64[stack + frame.ok]
                if t0 ~= 0 then
                    invoke apply_wallpaper_dim
                    if take_own ~= 0 then
                        invoke pstate.release_custom_wp_vmo
                        addr @t0, pstate.comp
                        mem64[t0 + pstate.CompositorState.custom_wp_vmo] = vh
                        mem64[t0 + pstate.CompositorState.custom_wp_bytes] = plen
                    end
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                    t1 = 5
                    mem32[t0 + pstate.CompositorState.wallpaper_kind] = t1:32
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.wallpaper_loaded] = t1:32
                    a0 = 0
                    if snap_ok ~= 0 then
                        t1 = mem64[stack + frame.saved_rm]
                        if t1 == 0 then
                            a0 = 1
                        end
                    end
                    if a0 ~= 0 then
                        a0 = anim.PROP_WALLPAPER_FADE
                        a1 = pstate.SLOT_NONE
                        a2 = 16
                        a3 = 255
                        movi @a4, anim.ANIM_WALLPAPER_FADE_NS
                        invoke anim.start
                    else
                        t1 = 255
                        mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = t1:32
                        invoke pstate.release_wallpaper_prev
                        invoke pstate.mark_full_repaint
                    end
                    goto .done
                end

                // Decode failed: restore wallpaper_va from wallpaper_prev_va if snapshot succeeded
                if snap_ok ~= 0 then
                    a0 = anim.PROP_WALLPAPER_FADE
                    invoke anim.cancel_prop
                    addr @t0, pstate.comp
                    t1 = 255
                    mem32[t0 + pstate.CompositorState.wallpaper_fade_u8] = t1:32
                    a0 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                    a1 = mem64[t0 + pstate.CompositorState.wallpaper_prev_va]
                    a2:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                    t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                    a2 *= t1
                    if a0 ~= 0 then
                        if a1 ~= 0 then
                            if a2 ~= 0 then
                                invoke mem.copy
                            end
                        end
                    end
                    invoke pstate.release_wallpaper_prev
                end

            .fail_close:
                if take_own ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

            .done:
                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // reload_active_wallpaper() — unified dispatcher across wallpaper_kind 0..5
    // (0=Auto theme, 1=Fixed Day, 2=Fixed Night, 3=Solid Accent, 4=Solid RGB, 5=Retained Custom VMO)
    align 4
    reload_active_wallpaper:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_kind]
            if t1:32 == 1 then
                a0 = 0
                tail_invoke load_builtin_wallpaper
            elseif t1:32 == 2 then
                a0 = 1
                tail_invoke load_builtin_wallpaper
            elseif t1:32 == 3 then
                frame save abi.lr, align 16
                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.theme]
                    a1:32 = mem32[t0 + pstate.CompositorState.accent]
                    invoke solid_accent_argb
                    a0 := r0
                    invoke load_solid_wallpaper
                end
                ret
            elseif t1:32 == 4 then
                a0:32 = mem32[t0 + pstate.CompositorState.wallpaper_solid_argb]
                tail_invoke load_solid_wallpaper
            elseif t1:32 == 5 then
                frame save abi.lr, align 16
                    addr @t0, pstate.comp
                    a0 = mem64[t0 + pstate.CompositorState.custom_wp_vmo]
                    a1 = mem64[t0 + pstate.CompositorState.custom_wp_bytes]
                    if a0 ~= 0 then
                        if a1 ~= 0 then
                            a2 = 0              // take_ownership = 0 (keep retained VMO!)
                            invoke load_custom_wallpaper
                            if r0 ~= 0 then
                                goto .custom_done
                            end
                        end
                    end
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_loaded]
                    if t1:32 == 0 then
                        invoke load_wallpaper_for_theme
                    end
                .custom_done:
                end
                ret
            end
            tail_invoke load_wallpaper_for_theme
        end

    // cursor_meta_lookup(kind: u32) -> (ret0=name_ptr, ret1=name_len)
    align 4
    cursor_meta_lookup:
        do
            let k @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1
            if k == proto.CURSOR_POINTER then
                addr @r0, name_cur_pointer
                r1 = 14
            elseif k == proto.CURSOR_TEXT then
                addr @r0, name_cur_text
                r1 = 11
            elseif k == proto.CURSOR_MOVE then
                addr @r0, name_cur_move
                r1 = 11
            elseif k == proto.CURSOR_EW_RESIZE then
                addr @r0, name_cur_ew
                r1 = 16
            elseif k == proto.CURSOR_NS_RESIZE then
                addr @r0, name_cur_ns
                r1 = 16
            elseif k == proto.CURSOR_NWSE_RESIZE then
                addr @r0, name_cur_nwse
                r1 = 18
            elseif k == proto.CURSOR_NESW_RESIZE then
                addr @r0, name_cur_nesw
                r1 = 18
            elseif k == proto.CURSOR_GRAB then
                addr @r0, name_cur_grab
                r1 = 11
            elseif k == proto.CURSOR_GRABBING then
                addr @r0, name_cur_grabbing
                r1 = 15
            elseif k == proto.CURSOR_CROSSHAIR then
                addr @r0, name_cur_crosshair
                r1 = 16
            elseif k == proto.CURSOR_COPY then
                addr @r0, name_cur_copy
                r1 = 11
            elseif k == proto.CURSOR_NOT_ALLOWED then
                addr @r0, name_cur_not_allowed
                r1 = 18
            elseif k == proto.CURSOR_WAIT then
                addr @r0, name_cur_wait
                r1 = 11
            elseif k == proto.CURSOR_PROGRESS then
                addr @r0, name_cur_progress
                r1 = 15
            elseif k == proto.CURSOR_HELP then
                addr @r0, name_cur_help
                r1 = 11
            elseif k == proto.CURSOR_ALIAS then
                addr @r0, name_cur_alias
                r1 = 12
            elseif k == proto.CURSOR_CELL then
                addr @r0, name_cur_cell
                r1 = 11
            elseif k == proto.CURSOR_CONTEXT_MENU then
                addr @r0, name_cur_context_menu
                r1 = 19
            elseif k == proto.CURSOR_NO_DROP then
                addr @r0, name_cur_no_drop
                r1 = 14
            elseif k == proto.CURSOR_ALL_SCROLL then
                addr @r0, name_cur_all_scroll
                r1 = 17
            elseif k == proto.CURSOR_VERTICAL_TEXT then
                addr @r0, name_cur_vertical_text
                r1 = 20
            elseif k == proto.CURSOR_ZOOM_IN then
                addr @r0, name_cur_zoom_in
                r1 = 14
            elseif k == proto.CURSOR_ZOOM_OUT then
                addr @r0, name_cur_zoom_out
                r1 = 15
            else
                addr @r0, name_cur_default
                r1 = 14
            end
            ret
        end

    // cursor_hotspot_pt(kind: u32) -> (ret0=hx_pt, ret1=hy_pt)
    align 4
    cursor_hotspot_pt:
        do
            let k @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if k >=u pstate.CURSOR_KIND_COUNT then
                k = proto.CURSOR_DEFAULT
            end
            t1 := k
            t1 <<= 1
            addr @t0, cursor_hot_tbl
            t0 += t1
            r0 = mem8[t0 + 0]
            r1 = mem8[t0 + 1]
            ret
        end

    // draw_fallback_cursor(cpx: u32, kind: u32, dst_pixels: *u32)
    // Crisp geometric cursor sprites scaled to cpx when a .vex icon isn't in the boot pack.
    align 4
    draw_fallback_cursor:
        do
            let cpx @ abi.s0, kind @ abi.s1, dst @ abi.s2, y @ abi.s3, x @ abi.s4, half @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                cpx := a0
                kind := a1
                dst := a2
                half := cpx
                half >>= 1

                if kind == proto.CURSOR_EW_RESIZE then
                    // Horizontal double-arrow bar centered at y = half
                    y = 0
                    while y <u cpx do
                        t0 := y
                        if t0 >=u half then
                            t0 -= half
                        else
                            t1 := half
                            t1 -= t0
                            t0 := t1
                        end
                        if t0 <=u 5 then
                            a0 := y
                            movi @t1, pstate.CURSOR_MAX_PX
                            a0 *= t1
                            a0 <<= 2
                            a0 += dst
                            x = 2
                            a1 := cpx
                            a1 -= 2
                            while x <u a1 do
                                a2 = 0
                                if t0 <=u 1 then
                                    a2 = 1
                                else
                                    // Arrowheads at left/right ends
                                    a3 := x
                                    a3 -= 2
                                    if a3 <u 6 then
                                        if t0 <=u a3 then
                                            a2 = 1
                                        end
                                    end
                                    a3 := a1
                                    a3 -= 1
                                    a3 -= x
                                    if a3 <u 6 then
                                        if t0 <=u a3 then
                                            a2 = 1
                                        end
                                    end
                                end
                                if a2 ~= 0 then
                                    movi @t1, 0xFFFFFFFF
                                    if t0 == 1 then
                                        movi @t1, 0xFF101010
                                    elseif x == 2 then
                                        movi @t1, 0xFF101010
                                    end
                                    mem32[a0 + x * 4] = t1:32
                                end
                                x += 1
                            end
                        end
                        y += 1
                    end
                    goto .done
                elseif kind == proto.CURSOR_NS_RESIZE then
                    // Vertical double-arrow bar centered at x = half
                    y = 2
                    a1 := cpx
                    a1 -= 2
                    while y <u a1 do
                        a0 := y
                        movi @t1, pstate.CURSOR_MAX_PX
                        a0 *= t1
                        a0 <<= 2
                        a0 += dst
                        x = 0
                        while x <u cpx do
                            t0 := x
                            if t0 >=u half then
                                t0 -= half
                            else
                                t1 := half
                                t1 -= t0
                                t0 := t1
                            end
                            a2 = 0
                            if t0 <=u 1 then
                                a2 = 1
                            elseif t0 <=u 5 then
                                a3 := y
                                a3 -= 2
                                if a3 <u 6 then
                                    if t0 <=u a3 then
                                        a2 = 1
                                    end
                                end
                                a3 := a1
                                a3 -= 1
                                a3 -= y
                                if a3 <u 6 then
                                    if t0 <=u a3 then
                                        a2 = 1
                                    end
                                end
                            end
                            if a2 ~= 0 then
                                movi @t1, 0xFFFFFFFF
                                if t0 == 1 then
                                    movi @t1, 0xFF101010
                                end
                                mem32[a0 + x * 4] = t1:32
                            end
                            x += 1
                        end
                        y += 1
                    end
                    goto .done
                elseif kind == proto.CURSOR_TEXT then
                    // Crisp I-beam centered at x = half
                    y = 3
                    a1 := cpx
                    a1 -= 3
                    while y <u a1 do
                        a0 := y
                        movi @t1, pstate.CURSOR_MAX_PX
                        a0 *= t1
                        a0 <<= 2
                        a0 += dst
                        x = 0
                        while x <u cpx do
                            t0 := x
                            if t0 >=u half then
                                t0 -= half
                            else
                                t1 := half
                                t1 -= t0
                                t0 := t1
                            end
                            a2 = 0
                            if t0 <=u 1 then
                                a2 = 1
                            elseif y <=u 4 then
                                if t0 <=u 4 then
                                    a2 = 1
                                end
                            else
                                a3 := a1
                                a3 -= 2
                                if y >=u a3 then
                                    if t0 <=u 4 then
                                        a2 = 1
                                    end
                                end
                            end
                            if a2 ~= 0 then
                                movi @t1, 0xFF101010
                                if t0 == 0 then
                                    movi @t1, 0xFFFFFFFF
                                end
                                mem32[a0 + x * 4] = t1:32
                            end
                            x += 1
                        end
                        y += 1
                    end
                    goto .done
                elseif kind == proto.CURSOR_CROSSHAIR then
                    // Centered crosshair (+)
                    y = 2
                    a1 := cpx
                    a1 -= 2
                    while y <u a1 do
                        a0 := y
                        movi @t1, pstate.CURSOR_MAX_PX
                        a0 *= t1
                        a0 <<= 2
                        a0 += dst
                        t0 := y
                        if t0 >=u half then
                            t0 -= half
                        else
                            t1 := half
                            t1 -= t0
                            t0 := t1
                        end
                        x = 2
                        while x <u a1 do
                            a2 := x
                            if a2 >=u half then
                                a2 -= half
                            else
                                t1 := half
                                t1 -= a2
                                a2 := t1
                            end
                            if t0 <=u 1 then
                                movi @t1, 0xFF101010
                                if t0 == 0 then
                                    movi @t1, 0xFFFFFFFF
                                end
                                mem32[a0 + x * 4] = t1:32
                            elseif a2 <=u 1 then
                                movi @t1, 0xFF101010
                                if a2 == 0 then
                                    movi @t1, 0xFFFFFFFF
                                end
                                mem32[a0 + x * 4] = t1:32
                            end
                            x += 1
                        end
                        y += 1
                    end
                    goto .done
                elseif kind == proto.CURSOR_NOT_ALLOWED then
                    // Red circle-slash badge centered at (half, half)
                    y = 2
                    a1 := cpx
                    a1 -= 2
                    while y <u a1 do
                        a0 := y
                        movi @t1, pstate.CURSOR_MAX_PX
                        a0 *= t1
                        a0 <<= 2
                        a0 += dst
                        x = 2
                        while x <u a1 do
                            t0 := x
                            t0 -= half
                            t0 *= t0
                            t1 := y
                            t1 -= half
                            t1 *= t1
                            t0 += t1
                            a2 := half
                            a2 -= 3
                            a2 *= a2
                            a3 := half
                            a3 -= 6
                            a3 *= a3
                            if t0 <=u a2 then
                                if t0 >=u a3 then
                                    movi @t1, 0xFFED5353
                                    mem32[a0 + x * 4] = t1:32
                                else
                                    // Diagonal slash x == y (+/- 1)
                                    t0 := x
                                    if t0 >=u y then
                                        t0 -= y
                                    else
                                        t1 := y
                                        t1 -= t0
                                        t0 := t1
                                    end
                                    if t0 <=u 1 then
                                        movi @t1, 0xFFED5353
                                        mem32[a0 + x * 4] = t1:32
                                    end
                                end
                            end
                            x += 1
                        end
                        y += 1
                    end
                    goto .done
                end

                // Default / pointer / grabbing / copy / diagonal resize / wait: crisp outlined arrow + kind accent badge
                y = 0
                while y <u cpx do
                    t0 = 3
                    a0 := cpx
                    a0 *= t0
                    a0 >>= 2
                    if y <=u a0 then
                        a1 := y
                        a1 *= t0
                        a1 >>= 2
                        if a1 >=u cpx then
                            a1 := cpx
                            a1 -= 1
                        end
                        a2 := y
                        movi @t0, pstate.CURSOR_MAX_PX
                        a2 *= t0
                        a2 <<= 2
                        a2 += dst

                        x = 0
                        while x <=u a1 do
                            movi @t1, 0xFFFFFFFF
                            if kind == proto.CURSOR_GRABBING then
                                movi @t1, 0xFF3689E6
                            elseif kind == proto.CURSOR_WAIT then
                                movi @t1, 0xFF64BAFF
                            elseif kind == proto.CURSOR_POINTER then
                                movi @t1, 0xFFF2F6FF
                            end
                            if x == 0 then
                                movi @t1, 0xFF101010
                            elseif x == a1 then
                                movi @t1, 0xFF101010
                            elseif y == a0 then
                                movi @t1, 0xFF101010
                            end
                            mem32[a2 + x * 4] = t1:32
                            x += 1
                        end
                    end
                    y += 1
                end

                // If CURSOR_COPY, add green '+' badge in bottom-right quadrant
                if kind == proto.CURSOR_COPY then
                    y := half
                    y += 2
                    while y <u cpx do
                        a2 := y
                        movi @t0, pstate.CURSOR_MAX_PX
                        a2 *= t0
                        a2 <<= 2
                        a2 += dst
                        x := half
                        x += 2
                        while x <u cpx do
                            movi @t1, 0xFF68B723
                            mem32[a2 + x * 4] = t1:32
                            x += 1
                        end
                        y += 1
                    end
                end
            .done:
            end
            ret
        end

    // compute_vex_hotspot_px(doc_info_ptr, cpx, kind, scale_q16) -> (ret0=hx_px, ret1=hy_px)
    // Scales VEX DocumentInfo hotspot from canvas_w/h_q16 to rendered pixel size cpx;
    // falls back to cursor_hot_tbl scaled by scale_q16 only if VEX lacks hotspot metadata.
    align 4
    compute_vex_hotspot_px:
        do
            let doc_p @ abi.s0, cpx @ abi.s1, kind @ abi.s2, sc_q @ abi.s3, hx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                doc_p := a0
                cpx:32 := a1:32
                kind:32 := a2:32
                sc_q:32 := a3:32

                if doc_p ~= 0 then
                    t0:32 = mem32[doc_p + vector.DocumentInfo.flags]
                    t0 &= vector.DOC_FLAG_HAS_HOTSPOT
                    if t0 ~= 0 then
                        a1 = mem64[doc_p + vector.DocumentInfo.canvas_w_q16]
                        t1 = mem64[doc_p + vector.DocumentInfo.canvas_h_q16]
                        if a1 >s 0 then
                            if t1 >s 0 then
                                a0 = mem64[doc_p + vector.DocumentInfo.hotspot_x_q16]
                                if a0 <=s 0 then
                                    hx = 0
                                else
                                    a0 *= cpx
                                    t0 := a1
                                    t0 >>= 1
                                    a0 += t0
                                    invoke math.divide_unsigned_64
                                    hx := r0
                                    if hx >=u cpx then
                                        hx := cpx
                                        hx -= 1
                                    end
                                end

                                a1 = mem64[doc_p + vector.DocumentInfo.canvas_h_q16]
                                a0 = mem64[doc_p + vector.DocumentInfo.hotspot_y_q16]
                                if a0 <=s 0 then
                                    r1 = 0
                                else
                                    a0 *= cpx
                                    t0 := a1
                                    t0 >>= 1
                                    a0 += t0
                                    invoke math.divide_unsigned_64
                                    if r0 >=u cpx then
                                        r0 := cpx
                                        r0 -= 1
                                    end
                                    r1 := r0
                                end
                                r0 := hx
                                goto .done
                            end
                        end
                    end
                end

                // Fallback to logical 24pt table scaled by scale_q16
                a0 := kind
                invoke cursor_hotspot_pt
                a0 := r0
                doc_p := r1                     // save hy_pt before writing a1/a2
                a1 := sc_q
                invoke math.scale_q16
                hx := r0
                a0 := doc_p
                a1 := sc_q
                invoke math.scale_q16
                r1 := r0
                r0 := hx
            .done:
            end
            ret
        end

    // arm_cursor_anim_timer(delay_ms: u32) — arms one-shot KEY_CURSOR_ANIM_TIMER if not already armed
    align 4
    arm_cursor_anim_timer:
        do
            let dms @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.cursor_anim_armed]
            if t1:32 ~= 0 then
                ret
            end

            frame save abi.lr, abi.s0, align 16
                dms:32 := a0:32
                if dms == 0 then
                    dms = CURSOR_ANIM_DEFAULT_MS
                elseif dms <u CURSOR_ANIM_MIN_MS then
                    dms = CURSOR_ANIM_MIN_MS
                end

                invoke usys.u_clock_monotonic
                a2 := dms
                movi @t1, NS_PER_MS
                a2 *= t1
                a2 += r0

                a0 = sc.SYS_PORT_TIMER
                addr @t0, pstate.comp
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                a3 = pstate.KEY_CURSOR_ANIM_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, pstate.comp
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.cursor_anim_armed] = t1:32
                    mem64[t0 + pstate.CompositorState.cursor_anim_timer_id] = r0
                end
            end
            ret
        end

    // update_cursor_animation_state()
    // Arms one-shot KEY_CURSOR_ANIM_TIMER ONLY while an animated cursor (frame_count > 1) is active;
    // cancels any pending timer immediately when switching back to a static cursor (strict 0% idle CPU!).
    align 4
    update_cursor_animation_state:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.cursor_active_anim]
                if t1:32 ~= 0 then
                    addr @a1, anim_cur
                    a2:32 = mem32[a1 + AnimCursorCache.frame_count]
                    if a2:32 >u 1 then
                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_anim_armed]
                        if t1:32 == 0 then
                            a3:32 = mem32[a1 + AnimCursorCache.frame_idx]
                            if a3:32 >=u a2:32 then
                                a3 = 0
                            end
                            a1 += AnimCursorCache.frame_delays
                            a0:32 = mem32[a1 + a3 * 4]
                            invoke arm_cursor_anim_timer
                        end
                        goto .done
                    end
                end

                // Static cursor active: cancel any pending cursor animation timer -> 0% idle CPU!
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.cursor_anim_armed]
                if t1:32 ~= 0 then
                    a2 = mem64[t0 + pstate.CompositorState.cursor_anim_timer_id]
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.cursor_anim_armed] = t1:32
                    mem64[t0 + pstate.CompositorState.cursor_anim_timer_id] = t1
                    if a2 ~= 0 then
                        a0 = sc.SYS_PORT_CANCEL
                        a1 = mem64[t0 + pstate.CompositorState.port_h]
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
            .done:
            end
            ret
        end

    // sync_hw_cursor(force_upload: u32)
    // Uploads active VEX cursor sprite (w<=64, h<=64) to hardware cursor plane via DEV_OP_DISPLAY_CURSOR_SET
    // when eligible (hw_cursor_caps!=0, night_light==0, remote_h==0, locked==0, dpms_blanked==0, capture_clean==0),
    // or seamlessly disables HW cursor and falls back to software cursor when ineligible or on error.
    align 4
    sync_hw_cursor:
        do
            let force @ abi.s0, cur_w @ abi.s1, cur_h @ abi.s2, srcp @ abi.s3, dstp @ abi.s4, row @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_caps]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(req: u8[devt.DispCursorSetReq.SIZE], stride_b: u64, row_b: u64, was_act: u64), align 16
                force:32 := a0:32
                addr @t0, pstate.comp

                // Eligibility gate: active_cursor_ptr!=0, 1<=w,h<=64, night_light==0, remote_h==0, locked==0, dpms_blanked==0, capture_clean==0
                a0 = 1
                srcp = mem64[t0 + pstate.CompositorState.active_cursor_ptr]
                if srcp == 0 then
                    a0 = 0
                end
                cur_w:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                cur_h:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                if cur_w == 0 then
                    a0 = 0
                elseif cur_w >u 64 then
                    a0 = 0
                elseif cur_h == 0 then
                    a0 = 0
                elseif cur_h >u 64 then
                    a0 = 0
                end
                t1:32 = mem32[t0 + pstate.CompositorState.night_light]
                if t1:32 ~= 0 then
                    a0 = 0
                end
                t1 = mem64[t0 + pstate.CompositorState.remote_h]
                if t1 ~= 0 then
                    a0 = 0
                end
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    a0 = 0
                end
                t1:32 = mem32[t0 + pstate.CompositorState.dpms_blanked]
                if t1:32 ~= 0 then
                    a0 = 0
                end
                t1:32 = mem32[t0 + pstate.CompositorState.capture_clean]
                if t1:32 ~= 0 then
                    a0 = 0
                end

                if a0 == 0 then
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 ~= 0 then
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.hw_cursor_active] = t1:32
                        a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                        a2 = 0
                        invoke pstate.hw_cursor_move
                        addr @t0, pstate.comp
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                        mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    end
                    goto .done
                end

                // Check whether sprite upload is required
                a0 = 0
                if force:32 ~= 0 then
                    a0 = 1
                else
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 == 0 then
                        a0 = 1
                    else
                        a1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_uploaded_kind]
                        a2:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]
                        if a1:32 ~= a2:32 then
                            a0 = 1
                        else
                            a1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_uploaded_w]
                            if a1:32 ~= cur_w:32 then
                                a0 = 1
                            end
                        end
                    end
                end
                if a0 == 0 then
                    goto .done
                end

                // Pack cursor pixels tightly into hw_cursor_pack_buf when src_stride_px != cursor_w
                a1:32 = mem32[t0 + pstate.CompositorState.cursor_active_stride]
                if a1:32 == 0 then
                    a1 = pstate.CURSOR_MAX_PX
                end
                if a1:32 == cur_w:32 then
                    dstp := srcp
                else
                    a1 <<= 2
                    mem64[stack + frame.stride_b] = a1
                    a2 := cur_w
                    a2 <<= 2
                    mem64[stack + frame.row_b] = a2
                    addr @dstp, hw_cursor_pack_buf
                    row = 0
                    while row <u cur_h do
                        a0 := dstp
                        a1 := srcp
                        a2 = mem64[stack + frame.row_b]
                        invoke mem.copy
                        a2 = mem64[stack + frame.row_b]
                        dstp += a2
                        a1 = mem64[stack + frame.stride_b]
                        srcp += a1
                        row += 1
                    end
                    addr @dstp, hw_cursor_pack_buf
                end

                // Populate DispCursorSetReq (32 B) & submit DEV_OP_DISPLAY_CURSOR_SET
                addr @t0, pstate.comp
                addr_stack @a3, frame.req
                t1 = 0
                mem32[a3 + devt.DispCursorSetReq.output_idx] = t1:32
                mem32[a3 + devt.DispCursorSetReq.width] = cur_w:32
                mem32[a3 + devt.DispCursorSetReq.height] = cur_h:32
                t1:32 = mem32[t0 + pstate.CompositorState.cursor_hot_x]
                mem32[a3 + devt.DispCursorSetReq.hot_x] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.cursor_hot_y]
                mem32[a3 + devt.DispCursorSetReq.hot_y] = t1:32
                t1 = 1
                mem32[a3 + devt.DispCursorSetReq.visible] = t1:32
                mem64[a3 + devt.DispCursorSetReq.pixels_ptr] = dstp

                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_DISPLAY_CURSOR_SET
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 ~= 0 then
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.hw_cursor_active] = t1:32
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                        mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    end
                    goto .done
                end

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                mem64[stack + frame.was_act] = t1
                t1 = 1
                mem32[t0 + pstate.CompositorState.hw_cursor_active] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]
                mem32[t0 + pstate.CompositorState.hw_cursor_uploaded_kind] = t1:32
                mem32[t0 + pstate.CompositorState.hw_cursor_uploaded_w] = cur_w:32

                // Position hardware cursor immediately at live pointer coordinates
                a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                a2 = 1
                invoke pstate.hw_cursor_move

                // On 0 -> 1 transition, clear any stale software cursor once!
                t1 = mem64[stack + frame.was_act]
                if t1 == 0 then
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_valid]
                    if t1:32 ~= 0 then
                        a0:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_x]
                        a1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_y]
                        a2:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_w]
                        a3:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_h]
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.cursor_drawn_valid] = t1:32
                        invoke pstate.add_dirty_px
                        addr @t0, pstate.comp
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    end
                end
            .done:
            end
            ret
        end

    // ensure_cursor_rendered(kind: u32)
    // Supports all 24 upstream VEX cursors with dynamic DocumentInfo hotspots,
    // an 8-slot static sprite cache, and a dedicated pre-rasterized animated frame-strip VMO
    // (zero per-tick re-rasterization, invalidated cleanly on Retina scale_q16 changes).
    align 4
    ensure_cursor_rendered:
        do
            let kind @ abi.s0, cpx @ abi.s1, slot_px @ abi.s2, scr_vmo @ abi.s3, scr_va @ abi.s4, rendered @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sc_q: u64, slot_idx: u64, pack_ptr: u64, pack_len: u64, hx_px: u64, hy_px: u64, fcnt: u64, fbytes: u64, t_ms: u64, tot_ms: u64, fi: u64, anim_ok: u64, surf: u8[blit.BlitSurface.SIZE], entry: u8[vector.PackEntry.SIZE], spec: u8[vector.RenderSpec.SIZE], doc_info: u8[vector.DocumentInfo.SIZE], timing: u8[vector.FrameTiming.SIZE]), align 16
                kind:32 := a0:32
                if kind >=u pstate.CURSOR_KIND_COUNT then
                    kind = proto.CURSOR_DEFAULT
                end

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a0
                a1:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_scale]
                a2:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]

                // Fast path: already active at current scale
                if a0:32 == a1:32 then
                    if a2:32 == kind:32 then
                        a0 = 0
                        invoke sync_hw_cursor
                        invoke update_cursor_animation_state
                        goto .done
                    end
                end

                // If scale changed (or first run), invalidate static & animated caches & recompute cursor_w/h
                if a0:32 ~= a1:32 then
                    addr @t1, cursor_cache_kinds
                    a3 = 0
                    movi @a4, 0xFFFFFFFF
                    while a3 <u CURSOR_CACHE_SLOTS do
                        mem32[t1 + a3 * 4] = a4:32
                        a3 += 1
                    end
                    addr @t1, cursor_cache_next
                    a3 = 0
                    mem32[t1] = a3:32

                    // Invalidate & release animated cursor frame VMO cleanly on scale change
                    addr @t1, anim_cur
                    a0 = mem64[t1 + AnimCursorCache.vmo]
                    a1 = mem64[t1 + AnimCursorCache.va]
                    a2 = mem64[t1 + AnimCursorCache.bytes]
                    a3 = 0
                    mem64[t1 + AnimCursorCache.vmo] = a3
                    mem64[t1 + AnimCursorCache.va] = a3
                    mem64[t1 + AnimCursorCache.bytes] = a3
                    mem32[t1 + AnimCursorCache.frame_count] = a3:32
                    mem32[t1 + AnimCursorCache.scale_q16] = a3:32
                    movi @a4, 0xFFFFFFFF
                    mem32[t1 + AnimCursorCache.kind] = a4:32
                    invoke pstate.unmap_and_close_vmo

                    addr @t0, pstate.comp
                    a0 = mem64[stack + frame.sc_q]
                    mem32[t0 + pstate.CompositorState.rendered_cursor_scale] = a0:32
                    movi @a4, 0xFFFFFFFF
                    mem32[t0 + pstate.CompositorState.rendered_cursor_kind] = a4:32

                    a1 := a0
                    a0 = pstate.CURSOR_LOGICAL_PT
                    invoke math.scale_q16_min1
                    cpx := r0
                    if cpx <u 16 then
                        cpx = 16
                    end
                    if cpx >u pstate.CURSOR_MAX_PX then
                        cpx = pstate.CURSOR_MAX_PX
                    end
                    addr @t0, pstate.comp
                    mem32[t0 + pstate.CompositorState.cursor_w] = cpx:32
                    mem32[t0 + pstate.CompositorState.cursor_h] = cpx:32
                else
                    cpx:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                end

                // 1. Check Animated Cursor Cache HIT!
                addr @t1, anim_cur
                a0:32 = mem32[t1 + AnimCursorCache.kind]
                if a0:32 == kind:32 then
                    a1:32 = mem32[t1 + AnimCursorCache.scale_q16]
                    a2 = mem64[stack + frame.sc_q]
                    if a1:32 == a2:32 then
                        a1:32 = mem32[t1 + AnimCursorCache.frame_count]
                        if a1:32 >u 1 then
                            a2 = mem64[t1 + AnimCursorCache.va]
                            if a2 ~= 0 then
                                // Restart cleanly at frame 0 with fresh monotonic start_ns
                                invoke usys.u_clock_monotonic
                                addr @t1, anim_cur
                                mem64[t1 + AnimCursorCache.start_ns] = r0
                                a0 = 0
                                mem32[t1 + AnimCursorCache.frame_idx] = a0:32

                                addr @t0, pstate.comp
                                a0 = mem64[t1 + AnimCursorCache.va]
                                mem64[t0 + pstate.CompositorState.active_cursor_ptr] = a0
                                a0:32 = mem32[t1 + AnimCursorCache.cpx]
                                mem32[t0 + pstate.CompositorState.cursor_active_stride] = a0:32
                                a0:32 = mem32[t1 + AnimCursorCache.hx_px]
                                mem32[t0 + pstate.CompositorState.cursor_hot_x] = a0:32
                                a0:32 = mem32[t1 + AnimCursorCache.hy_px]
                                mem32[t0 + pstate.CompositorState.cursor_hot_y] = a0:32
                                a0 = 1
                                mem32[t0 + pstate.CompositorState.cursor_active_anim] = a0:32
                                mem32[t0 + pstate.CompositorState.rendered_cursor_kind] = kind:32
                                goto .log_and_sync
                            end
                        end
                    end
                end

                // 2. Check 8-entry Static Cursor Sprite Cache HIT!
                a0 = 0
                addr @t1, cursor_cache_kinds
                while a0 <u CURSOR_CACHE_SLOTS do
                    a1:32 = mem32[t1 + a0 * 4]
                    if a1:32 == kind:32 then
                        slot_px := a0
                        movi @a2, pstate.CURSOR_MAX_PX * pstate.CURSOR_MAX_PX * 4
                        slot_px *= a2
                        addr @a2, cursor_cache_pixels
                        slot_px += a2

                        addr @a2, cursor_cache_hx_px
                        a3:32 = mem32[a2 + a0 * 4]
                        addr @a2, cursor_cache_hy_px
                        a4:32 = mem32[a2 + a0 * 4]

                        addr @t0, pstate.comp
                        mem64[t0 + pstate.CompositorState.active_cursor_ptr] = slot_px
                        t1 = pstate.CURSOR_MAX_PX
                        mem32[t0 + pstate.CompositorState.cursor_active_stride] = t1:32
                        mem32[t0 + pstate.CompositorState.cursor_hot_x] = a3:32
                        mem32[t0 + pstate.CompositorState.cursor_hot_y] = a4:32
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.cursor_active_anim] = t1:32
                        mem32[t0 + pstate.CompositorState.rendered_cursor_kind] = kind:32
                        goto .log_and_sync
                    end
                    a0 += 1
                end

                // 3. Cache MISS: look up VEX asset in icons.vpk (fallback core_icons.vpk)
                scr_vmo = 0
                scr_va = 0
                rendered = 0
                t0 = 0
                mem64[stack + frame.hx_px] = t0
                mem64[stack + frame.hy_px] = t0
                mem64[stack + frame.anim_ok] = t0

                addr @a0, name_full_icons_vpk
                invoke grd1_find
                if r0 == 0 then
                    addr @a0, name_icons_vpk
                    invoke grd1_find
                end
                if r0 == 0 then
                    goto .alloc_static_fallback
                end
                mem64[stack + frame.pack_ptr] = r0
                mem64[stack + frame.pack_len] = r1

                a0 := kind
                invoke cursor_meta_lookup
                a3 := r1                        // name_len (must read r1 before writing a2/rdx on sysv_x64!)
                a2 := r0                        // name_ptr
                a0 = mem64[stack + frame.pack_ptr]
                a1 = mem64[stack + frame.pack_len]
                addr_stack @a4, frame.entry
                invoke vector.pack_find
                if r0 ~= vector.ERR_OK then
                    goto .alloc_static_fallback
                end

                // Allocate temporary 512 KiB scratch VMO for VEX inspect/frame_at/rasterization
                movi @a0, CURSOR_SCRATCH_BYTES
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .alloc_static_fallback
                end
                scr_va := r0
                scr_vmo := r1

                // Populate RenderSpec
                addr_stack @t0, frame.spec
                addr_stack @a1, frame.entry
                t1 = mem64[a1 + vector.PackEntry.payload_ptr]
                mem64[t0 + vector.RenderSpec.src_ptr] = t1
                t1:32 = mem32[a1 + vector.PackEntry.payload_len]
                mem64[t0 + vector.RenderSpec.src_len] = t1
                mem64[t0 + vector.RenderSpec.scratch_ptr] = scr_va
                movi @t1, CURSOR_SCRATCH_BYTES
                mem64[t0 + vector.RenderSpec.scratch_len] = t1
                t1 = 0
                mem32[t0 + vector.RenderSpec.dst_x] = t1:32
                mem32[t0 + vector.RenderSpec.dst_y] = t1:32
                mem32[t0 + vector.RenderSpec.dst_width] = cpx:32
                mem32[t0 + vector.RenderSpec.dst_height] = cpx:32
                mem32[t0 + vector.RenderSpec.tint_argb] = t1:32
                t1 = mem8[a1 + vector.PackEntry.kind]
                if t1 == vector.PACK_KIND_DEFLATE then
                    t1 = vector.RENDER_DEFLATE
                else
                    t1 = 0
                end
                mem32[t0 + vector.RenderSpec.flags] = t1:32
                t1 = 0
                mem64[t0 + vector.RenderSpec.out_diag] = t1

                // Inspect VEX metadata (real canvas dimensions, hotspot, and frame_count!)
                addr_stack @a0, frame.spec
                addr_stack @a1, frame.doc_info
                invoke vector.inspect
                if r0 == vector.ERR_OK then
                    addr_stack @a0, frame.doc_info
                    a1 := cpx
                    a2 := kind
                    a3 = mem64[stack + frame.sc_q]
                    invoke compute_vex_hotspot_px
                    mem64[stack + frame.hx_px] = r0
                    mem64[stack + frame.hy_px] = r1

                    // Check if animated (frame_count > 1)
                    addr_stack @t0, frame.doc_info
                    a0:32 = mem32[t0 + vector.DocumentInfo.frame_count]
                    if a0:32 >u 1 then
                        if a0:32 >u CURSOR_ANIM_MAX_FRAMES then
                            a0 = CURSOR_ANIM_MAX_FRAMES
                        end
                        mem64[stack + frame.fcnt] = a0

                        // frame_bytes = cpx * cpx * 4; need_bytes = align_up(fcnt * frame_bytes, 4096)
                        a1 := cpx
                        a1 *= cpx
                        a1 <<= 2
                        mem64[stack + frame.fbytes] = a1

                        a2 := a0
                        a2 *= a1
                        a2 += 4095
                        movi @t1, typ.PAGE_MASK
                        a2 &= t1                        // need_bytes

                        // Allocate or reuse single RW VmObj for all pre-rasterized animation frames
                        addr @t1, anim_cur
                        a3 = mem64[t1 + AnimCursorCache.va]
                        a4 = mem64[t1 + AnimCursorCache.bytes]
                        if a3 == 0 then
                            goto .need_anim_alloc
                        elseif a4 <u a2 then
                        .need_anim_alloc:
                            mem64[stack + frame.slot_idx] = a2      // save need_bytes
                            a0 = mem64[t1 + AnimCursorCache.vmo]
                            a1 = mem64[t1 + AnimCursorCache.va]
                            a2 = mem64[t1 + AnimCursorCache.bytes]
                            a3 = 0
                            mem64[t1 + AnimCursorCache.vmo] = a3
                            mem64[t1 + AnimCursorCache.va] = a3
                            mem64[t1 + AnimCursorCache.bytes] = a3
                            mem32[t1 + AnimCursorCache.frame_count] = a3:32
                            movi @a4, 0xFFFFFFFF
                            mem32[t1 + AnimCursorCache.kind] = a4:32
                            invoke pstate.unmap_and_close_vmo

                            a0 = mem64[stack + frame.slot_idx]
                            invoke rt.alloc_rw_vmo
                            if r0 == 0 then
                                goto .alloc_static_fallback
                            end
                            addr @t1, anim_cur
                            mem64[t1 + AnimCursorCache.va] = r0
                            mem64[t1 + AnimCursorCache.vmo] = r1
                            a2 = mem64[stack + frame.slot_idx]
                            mem64[t1 + AnimCursorCache.bytes] = a2
                        end

                        // Invalidate prior cached kind before overwriting frame strip buffer
                        addr @t1, anim_cur
                        a0 = 0
                        mem32[t1 + AnimCursorCache.frame_count] = a0:32
                        movi @a0, 0xFFFFFFFF
                        mem32[t1 + AnimCursorCache.kind] = a0:32

                        // Zero frame strip buffer (fcnt * frame_bytes)
                        a0 = mem64[t1 + AnimCursorCache.va]
                        a1 = mem64[stack + frame.fcnt]
                        a2 = mem64[stack + frame.fbytes]
                        a1 *= a2
                        invoke mem.zero

                        // Pre-rasterize EVERY frame once & record exact per-frame delays via vector.frame_at!
                        t0 = 0
                        mem64[stack + frame.t_ms] = t0
                        mem64[stack + frame.tot_ms] = t0
                        mem64[stack + frame.fi] = t0
                        t0 = 1
                        mem64[stack + frame.anim_ok] = t0

                        a0 = 0
                        a1 = mem64[stack + frame.fcnt]
                        while a0 <u a1 do
                            // Query frame delay via vector.frame_at(&spec, t_ms, &timing)
                            addr_stack @a0, frame.spec
                            a1 = mem64[stack + frame.t_ms]
                            addr_stack @a2, frame.timing
                            invoke vector.frame_at
                            if r0 == vector.ERR_OK then
                                addr_stack @t0, frame.timing
                                a2:32 = mem32[t0 + vector.FrameTiming.delay_ms]
                                if a2:32 <u CURSOR_ANIM_MIN_MS then
                                    a2 = CURSOR_ANIM_DEFAULT_MS
                                end
                                a3:32 = mem32[t0 + vector.FrameTiming.next_change_ms]
                                a4 = mem64[stack + frame.t_ms]
                                if a3 <=u a4 then
                                    a3 := a4
                                    a3 += a2
                                end
                                mem64[stack + frame.t_ms] = a3
                            else
                                a2 = CURSOR_ANIM_DEFAULT_MS
                                a3 = mem64[stack + frame.t_ms]
                                a3 += a2
                                mem64[stack + frame.t_ms] = a3
                            end

                            a4 = mem64[stack + frame.fi]
                            addr @t1, anim_cur
                            t1 += AnimCursorCache.frame_delays
                            mem32[t1 + a4 * 4] = a2:32
                            a3 = mem64[stack + frame.tot_ms]
                            a3 += a2
                            mem64[stack + frame.tot_ms] = a3

                            // frame_ptr = anim_cur.va + fi * frame_bytes
                            addr @t1, anim_cur
                            slot_px = mem64[t1 + AnimCursorCache.va]
                            a2 = mem64[stack + frame.fbytes]
                            a4 *= a2
                            slot_px += a4

                            addr_stack @a0, frame.surf
                            a1 := slot_px
                            a2 := cpx
                            a3 := cpx
                            a4 := cpx
                            invoke blit.surface_init

                            addr_stack @a0, frame.surf
                            addr_stack @a1, frame.spec
                            a2 = 0
                            a3 = mem64[stack + frame.fi]
                            invoke vector.render_at
                            if r0 ~= vector.ERR_OK then
                                t0 = 0
                                mem64[stack + frame.anim_ok] = t0
                                break
                            end

                            // Premultiply frame pixels for BLIT_FLAG_PREMUL compositing
                            a0 := slot_px
                            a1 := cpx
                            a1 *= cpx
                            invoke blit.premul_buffer

                            a0 = mem64[stack + frame.fi]
                            a0 += 1
                            mem64[stack + frame.fi] = a0
                            a1 = mem64[stack + frame.fcnt]
                        end

                        a0 = mem64[stack + frame.anim_ok]
                        if a0 ~= 0 then
                            // Release temporary rasterizer scratch VMO immediately
                            a0 := scr_vmo
                            a1 := scr_va
                            movi @a2, CURSOR_SCRATCH_BYTES
                            invoke pstate.unmap_and_close_vmo

                            invoke usys.u_clock_monotonic
                            addr @t1, anim_cur
                            mem64[t1 + AnimCursorCache.start_ns] = r0
                            mem32[t1 + AnimCursorCache.kind] = kind:32
                            a0 = mem64[stack + frame.sc_q]
                            mem32[t1 + AnimCursorCache.scale_q16] = a0:32
                            mem32[t1 + AnimCursorCache.cpx] = cpx:32
                            a0 = mem64[stack + frame.fcnt]
                            mem32[t1 + AnimCursorCache.frame_count] = a0:32
                            a0 = 0
                            mem32[t1 + AnimCursorCache.frame_idx] = a0:32
                            a0 = mem64[stack + frame.tot_ms]
                            mem32[t1 + AnimCursorCache.total_ms] = a0:32
                            a0 = mem64[stack + frame.hx_px]
                            mem32[t1 + AnimCursorCache.hx_px] = a0:32
                            a0 = mem64[stack + frame.hy_px]
                            mem32[t1 + AnimCursorCache.hy_px] = a0:32

                            addr @t0, pstate.comp
                            a0 = mem64[t1 + AnimCursorCache.va]
                            mem64[t0 + pstate.CompositorState.active_cursor_ptr] = a0
                            mem32[t0 + pstate.CompositorState.cursor_active_stride] = cpx:32
                            a0 = mem64[stack + frame.hx_px]
                            mem32[t0 + pstate.CompositorState.cursor_hot_x] = a0:32
                            a0 = mem64[stack + frame.hy_px]
                            mem32[t0 + pstate.CompositorState.cursor_hot_y] = a0:32
                            a0 = 1
                            mem32[t0 + pstate.CompositorState.cursor_active_anim] = a0:32
                            mem32[t0 + pstate.CompositorState.rendered_cursor_kind] = kind:32
                            goto .log_and_sync
                        end
                    end
                else
                    // inspect failed -> compute fallback table hotspot in case render still succeeds
                    a0 = 0
                    a1 := cpx
                    a2 := kind
                    a3 = mem64[stack + frame.sc_q]
                    invoke compute_vex_hotspot_px
                    mem64[stack + frame.hx_px] = r0
                    mem64[stack + frame.hy_px] = r1
                end

                // 4. Static VEX render into next round-robin static cache slot
            .alloc_static_fallback:
                addr @t1, cursor_cache_next
                a0:32 = mem32[t1]
                mem64[stack + frame.slot_idx] = a0
                a1 := a0
                a1 += 1
                a1 &= (CURSOR_CACHE_SLOTS - 1)
                mem32[t1] = a1:32

                slot_px := a0
                movi @a2, pstate.CURSOR_MAX_PX * pstate.CURSOR_MAX_PX * 4
                slot_px *= a2
                addr @a2, cursor_cache_pixels
                slot_px += a2

                // Zero slot pixel buffer
                a1 = 0
                movi @a2, pstate.CURSOR_MAX_PX * pstate.CURSOR_MAX_PX * 4
                t0 = 0
                while a1 <u a2 do
                    mem64[slot_px + a1] = t0
                    a1 += 8
                end

                if scr_va ~= 0 then
                    addr_stack @a0, frame.surf
                    a1 := slot_px
                    a2 := cpx
                    a3 := cpx
                    a4 = pstate.CURSOR_MAX_PX
                    invoke blit.surface_init

                    addr_stack @a0, frame.surf
                    addr_stack @a1, frame.spec
                    invoke vector.render
                    if r0 == vector.ERR_OK then
                        a0 := slot_px
                        movi @a1, pstate.CURSOR_MAX_PX * pstate.CURSOR_MAX_PX
                        invoke blit.premul_buffer
                        rendered = 1
                    end
                end

                a0 := scr_vmo
                a1 := scr_va
                movi @a2, CURSOR_SCRATCH_BYTES
                invoke pstate.unmap_and_close_vmo

                if rendered == 0 then
                    a0 := cpx
                    a1 := kind
                    a2 := slot_px
                    invoke draw_fallback_cursor
                    t0 = 0
                    mem64[stack + frame.hx_px] = t0
                    mem64[stack + frame.hy_px] = t0
                end

                // Record newly populated static cache slot + per-slot scaled hotspot
                a0 = mem64[stack + frame.slot_idx]
                addr @t1, cursor_cache_kinds
                mem32[t1 + a0 * 4] = kind:32
                addr @t1, cursor_cache_rendered
                mem8[t1 + a0] = rendered
                a1 = mem64[stack + frame.hx_px]
                addr @t1, cursor_cache_hx_px
                mem32[t1 + a0 * 4] = a1:32
                a2 = mem64[stack + frame.hy_px]
                addr @t1, cursor_cache_hy_px
                mem32[t1 + a0 * 4] = a2:32

                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.active_cursor_ptr] = slot_px
                t1 = pstate.CURSOR_MAX_PX
                mem32[t0 + pstate.CompositorState.cursor_active_stride] = t1:32
                mem32[t0 + pstate.CompositorState.cursor_hot_x] = a1:32
                mem32[t0 + pstate.CompositorState.cursor_hot_y] = a2:32
                t1 = 0
                mem32[t0 + pstate.CompositorState.cursor_active_anim] = t1:32
                mem32[t0 + pstate.CompositorState.rendered_cursor_kind] = kind:32

            .log_and_sync:
                // Log cursor switch beacon (always intact for E2E & diagnostics)
                addr @a0, str_cur_log_pfx
                invoke pstate.log_cstr
                a0 := kind
                invoke pstate.log_u64_dec
                addr @a0, str_cur_nl
                invoke pstate.log_cstr

                // Upload sprite to hardware cursor plane if eligible; else mark software cursor dirty
                a0 = 1
                invoke sync_hw_cursor
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                end

                // Arm/cancel one-shot animation timer strictly per static vs animated cursor
                invoke update_cursor_animation_state
            .done:
            end
            ret
        end

    // tick_cursor_animation(req_id: u64, status: i32)
    // Invoked on KEY_CURSOR_ANIM_TIMER completion: strictly gates on status == err.OK,
    // cursor_anim_armed != 0, and req_id == cursor_anim_timer_id before mutating any state;
    // then advances animated cursor frame from monotonic clock, damages ONLY the cursor rect,
    // and re-arms ONLY while an animated cursor remains active.
    align 4
    tick_cursor_animation:
        do
            let kind @ abi.s0, fcnt @ abi.s1, el_ms @ abi.s2, tot_ms @ abi.s3, cyc_ms @ abi.s4, fi @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // Gate 1: ignore canceled or errored completions (e.g. ERR_CANCELED from SYS_PORT_CANCEL)
            a1 = sext32(a1)
            if a1 ~= err.OK then
                ret
            end
            // Gate 2: ignore stale completions when no animation timer is armed
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.cursor_anim_armed]
            if t1:32 == 0 then
                ret
            end
            // Gate 3: ignore stale completions whose req_id does not match the armed timer ID
            t1 = mem64[t0 + pstate.CompositorState.cursor_anim_timer_id]
            if a0 ~= t1 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rem_ms: u64, old_idx: u64), align 16
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.cursor_anim_armed] = t1:32
                mem64[t0 + pstate.CompositorState.cursor_anim_timer_id] = t1

                // Re-check effective cursor kind; if changed, switch cleanly & damage cursor rect
                invoke pstate.resolve_effective_cursor
                kind:32 := r0:32
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.rendered_cursor_kind]
                if kind:32 ~= a0:32 then
                    a0 := kind
                    invoke ensure_cursor_rendered
                    addr @t0, pstate.comp
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a1 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                    a0 -= a1
                    a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a2 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                    a1 -= a2
                    a2:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                    a3:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                    invoke pstate.add_dirty_px
                    goto .done
                end

                // If static cursor is now active, do NOT damage or re-arm (strict 0% idle CPU!)
                t1:32 = mem32[t0 + pstate.CompositorState.cursor_active_anim]
                if t1:32 == 0 then
                    goto .done
                end

                addr @t1, anim_cur
                a0:32 = mem32[t1 + AnimCursorCache.kind]
                if a0:32 ~= kind:32 then
                    goto .done
                end
                fcnt:32 = mem32[t1 + AnimCursorCache.frame_count]
                if fcnt <=u 1 then
                    goto .done
                end
                a0 = mem64[t1 + AnimCursorCache.va]
                if a0 == 0 then
                    goto .done
                end
                a0:32 = mem32[t1 + AnimCursorCache.frame_idx]
                mem64[stack + frame.old_idx] = a0

                // Compute drift-free monotonic elapsed ms since animation start
                invoke usys.u_clock_monotonic
                addr @t1, anim_cur
                t0 = mem64[t1 + AnimCursorCache.start_ns]
                if r0 >u t0 then
                    a0 := r0
                    a0 -= t0
                    movi @a1, NS_PER_MS
                    invoke math.divide_unsigned_64
                    el_ms := r0
                else
                    el_ms = 0
                end

                addr @t1, anim_cur
                tot_ms:32 = mem32[t1 + AnimCursorCache.total_ms]
                if tot_ms == 0 then
                    tot_ms := fcnt
                    a0 = CURSOR_ANIM_DEFAULT_MS
                    tot_ms *= a0
                end

                // cyc_ms = el_ms % tot_ms
                a0 := el_ms
                a1 := tot_ms
                invoke math.divide_unsigned_64
                t0 := r0
                t0 *= tot_ms
                cyc_ms := el_ms
                cyc_ms -= t0

                // Locate exact frame index & remaining delay until next change
                fi = 0
                a2 = CURSOR_ANIM_DEFAULT_MS
                mem64[stack + frame.rem_ms] = a2
                addr @t1, anim_cur
                t1 += AnimCursorCache.frame_delays
                while fi <u fcnt do
                    a0:32 = mem32[t1 + fi * 4]
                    if a0 <u CURSOR_ANIM_MIN_MS then
                        a0 = CURSOR_ANIM_DEFAULT_MS
                    end
                    if cyc_ms <u a0 then
                        a0 -= cyc_ms
                        mem64[stack + frame.rem_ms] = a0
                        break
                    end
                    cyc_ms -= a0
                    fi += 1
                end
                if fi >=u fcnt then
                    fi = 0
                end

                // Avoid firing an empty duplicate tick if timer woke <= 8ms before frame boundary
                a0 = mem64[stack + frame.old_idx]
                if fi == a0 then
                    a1 = mem64[stack + frame.rem_ms]
                    if a1 <=u 8 then
                        fi += 1
                        if fi >=u fcnt then
                            fi = 0
                        end
                        addr @t1, anim_cur
                        t1 += AnimCursorCache.frame_delays
                        a2:32 = mem32[t1 + fi * 4]
                        mem64[stack + frame.rem_ms] = a2
                    end
                end

                // Advance active frame pointer (zero re-rasterization!)
                addr @t1, anim_cur
                mem32[t1 + AnimCursorCache.frame_idx] = fi:32
                a0:32 = mem32[t1 + AnimCursorCache.cpx]
                a1 := a0
                a1 *= a0
                a1 <<= 2
                a1 *= fi
                a2 = mem64[t1 + AnimCursorCache.va]
                a2 += a1

                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.active_cursor_ptr] = a2
                mem32[t0 + pstate.CompositorState.cursor_active_stride] = a0:32
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                if t1:32 ~= 0 then
                    a0 = 1
                    invoke sync_hw_cursor
                end
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32

                    // Mark ONLY the cursor bounding rect damaged!
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a1 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                    a0 -= a1
                    a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a2 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                    a1 -= a2
                    a2:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                    a3:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                    invoke pstate.add_dirty_px
                end

                // Re-arm one-shot timer for exact next frame delay
                a0 = mem64[stack + frame.rem_ms]
                invoke arm_cursor_anim_timer
            .done:
            end
            ret
        end

    // render_cursor_bitmap() — resolves effective cursor & renders/caches it at live scale_q16
    align 4
    render_cursor_bitmap:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, align 16
                invoke pstate.resolve_effective_cursor
                a0 := r0
                invoke ensure_cursor_rendered
            end
            ret
        end

    // restore_wallpaper_rect(x, y, w, h) — linear-light crossfade when fading, else fast 64-bit row copy
    align 4
    restore_wallpaper_rect:
        do
            let rx @ abi.s0, ry @ abi.s1, rw @ abi.s2, rh @ abi.s3, stride @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            if a2 == 0 then
                ret
            end
            if a3 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dst_s: u8[blit.BlitSurface.SIZE], xf_spec: u8[surface.CrossfadeRectSpec.SIZE]), align 16
                rx:32 := a0:32
                ry:32 := a1:32
                rw:32 := a2:32
                rh:32 := a3:32
                addr @t0, pstate.comp

                // Linear-light crossfade path when wallpaper_fade_u8 < 255 and prev buffer mapped
                t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_fade_u8]
                if t1:32 <u 255 then
                    a4 = mem64[t0 + pstate.CompositorState.wallpaper_prev_va]
                    if a4 ~= 0 then
                        addr_stack @a0, frame.dst_s
                        a1 = mem64[t0 + pstate.CompositorState.scanout_va]
                        a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        a3:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        a4:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        invoke blit.surface_init

                        addr @t0, pstate.comp
                        addr_stack @a1, frame.xf_spec
                        t1 = mem64[t0 + pstate.CompositorState.wallpaper_prev_va]
                        mem64[a1 + surface.CrossfadeRectSpec.prev_pixels] = t1
                        t1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                        mem64[a1 + surface.CrossfadeRectSpec.next_pixels] = t1
                        t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        mem32[a1 + surface.CrossfadeRectSpec.src_stride_px] = t1:32
                        mem32[a1 + surface.CrossfadeRectSpec.x] = rx:32
                        mem32[a1 + surface.CrossfadeRectSpec.y] = ry:32
                        mem32[a1 + surface.CrossfadeRectSpec.width] = rw:32
                        mem32[a1 + surface.CrossfadeRectSpec.height] = rh:32
                        t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_fade_u8]
                        mem32[a1 + surface.CrossfadeRectSpec.alpha_u8] = t1:32
                        t1 = 0
                        mem64[a1 + surface.CrossfadeRectSpec._pad] = t1

                        addr_stack @a0, frame.dst_s
                        invoke surface.crossfade_xrgb_rect
                        goto .done
                    end
                end

                stride:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                a0 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                a1 = mem64[t0 + pstate.CompositorState.scanout_va]

                // Starting byte offset = ry * stride + rx * 4
                a2 := ry
                a2 *= stride
                a3 := rx
                a3 <<= 2
                a2 += a3
                a0 += a2
                a1 += a2

                a4 := rw
                a4 <<= 2                    // row_bytes
                a5 = 0                      // row counter
                while a5 <u rh do
                    a2 = 0
                    while a2 <u a4 do
                        t1 := a2
                        t1 += 8
                        if t1 <=u a4 then
                            t0 = mem64[a0 + a2]
                            mem64[a1 + a2] = t0
                            a2 += 8
                        else
                            t0:32 = mem32[a0 + a2]
                            mem32[a1 + a2] = t0:32
                            a2 += 4
                        end
                    end
                    a0 += stride
                    a1 += stride
                    a5 += 1
                end
            .done:
            end
            ret
        end

    // blur_rounded_rect(dst_s, rx0, ry0, rx1, ry1, rad_px | (sigma_pt << 16) | (sat_q8 << 32) | (bri_q8 << 44))
    // Zero-cap downsampled 12-bit linear CSS Gaussian blur with analytic SDF rounded-corner AA & optional linear12 vibrancy.
    // Used by Alt+Tab switcher, secondary blur subrects, and as the OOM fallback when per-surface backdrop cache VMO cannot be allocated.
    align 4
    blur_rounded_rect:
        do
            let dst_s @ abi.s0, rx0 @ abi.s1, ry0 @ abi.s2, box_w @ abi.s3, box_h @ abi.s4, rad @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            a1 = sext32(a1)
            a2 = sext32(a2)
            a3 = sext32(a3)
            a4 = sext32(a4)
            if a3 <=s a1 then
                ret
            end
            if a4 <=s a2 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(spec: u8[effects.BlurGaussRectSpec.SIZE], sat_q8: u64, bri_q8: u64), align 16
                dst_s := a0
                rx0 := a1
                ry0 := a2
                box_w := a3
                box_w -= a1
                box_h := a4
                box_h -= a2
                rad := a5
                rad &= 0xFFFF

                // Unpack optional linear12 saturation sat_q8 (bits 32..43; 0 -> 256) & brightness bri_q8 (bits 44..55; 0 -> 256)
                t0 := a5
                t0 >>= 32
                t0 &= 0xFFF
                if t0 == 0 then
                    t0 = 256
                end
                mem64[stack + frame.sat_q8] = t0
                t0 := a5
                t0 >>= 44
                t0 &= 0xFFF
                if t0 == 0 then
                    t0 = 256
                end
                mem64[stack + frame.bri_q8] = t0

                // Unpack sigma_pt (bits 16..31; default 7pt) and scale to physical px (clamped 1..128, zero <=24 cap)
                a0 := a5
                a0 >>= 16
                a0 &= 0xFFFF
                if a0 == 0 then
                    a0 = 7
                end
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.scale_q16_min1
                if r0 <u 1 then
                    r0 = 1
                elseif r0 >u 128 then
                    r0 = 128
                end

                addr_stack @a1, frame.spec
                mem32[a1 + effects.BlurGaussRectSpec.box_x0] = rx0:32
                mem32[a1 + effects.BlurGaussRectSpec.box_y0] = ry0:32
                mem32[a1 + effects.BlurGaussRectSpec.box_w] = box_w:32
                mem32[a1 + effects.BlurGaussRectSpec.box_h] = box_h:32
                mem32[a1 + effects.BlurGaussRectSpec.r_tl] = rad:32
                mem32[a1 + effects.BlurGaussRectSpec.r_tr] = rad:32
                mem32[a1 + effects.BlurGaussRectSpec.r_br] = rad:32
                mem32[a1 + effects.BlurGaussRectSpec.r_bl] = rad:32
                mem32[a1 + effects.BlurGaussRectSpec.sigma_px] = r0:32
                t0 = effects.BLUR_FLAG_OPAQUE
                a2 = mem64[stack + frame.sat_q8]
                a3 = mem64[stack + frame.bri_q8]
                a4 = 0
                if a2 ~= 256 then
                    a4 = 1
                elseif a3 ~= 256 then
                    a4 = 1
                end
                if a4 ~= 0 then
                    t0 |= effects.BLUR_FLAG_HAS_GRADE
                    a2 &= effects.BLUR_SAT_MASK
                    a2 <<= effects.BLUR_SAT_SHIFT
                    t0 |= a2
                    a3 &= effects.BLUR_BRI_MASK
                    a3 <<= effects.BLUR_BRI_SHIFT
                    t0 |= a3
                end
                mem32[a1 + effects.BlurGaussRectSpec.flags] = t0:32
                addr @t0, blur_scratch
                mem64[a1 + effects.BlurGaussRectSpec.scratch_ptr] = t0
                movi @t0, BLUR_SCRATCH_PX * 4
                mem64[a1 + effects.BlurGaussRectSpec.scratch_bytes] = t0
                t0 = 0
                mem32[a1 + effects.BlurGaussRectSpec.src_x0] = t0:32
                mem32[a1 + effects.BlurGaussRectSpec.src_y0] = t0:32
                mem32[a1 + effects.BlurGaussRectSpec.src_w] = t0:32
                mem32[a1 + effects.BlurGaussRectSpec.src_h] = t0:32

                a0 := dst_s
                invoke effects.blur_gaussian_css_rect
            end
            ret
        end

    // ensure_backdrop_cache(cache_p: *SurfaceBackdropCache, needed_bytes: u64) -> ret0 = mapped VA (or 0 on OOM)
    // Rounds needed_bytes up to 4096 B, reuses existing VMO when needed <= cap_bytes, frees old before
    // mapping new, and returns 0 cleanly on OOM so caller falls back to blur_rounded_rect.
    align 4
    ensure_backdrop_cache:
        do
            let cp @ abi.s0, alen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end
            // Guard against huge/overflowing allocations (max 64 MiB per surface backdrop pyramid)
            movi @t0, 67108864
            if a1 >u t0 then
                r0 = 0
                ret
            end

            // Page-align needed_bytes up to 4096 B
            t0 := a1
            t0 += 4095
            movi @t1, 0xFFFFFFFFFFFFF000
            t0 &= t1

            // Fast path: reuse existing VMO if capacity is sufficient
            t1 = mem64[a0 + pstate.SurfaceBackdropCache.va]
            if t1 ~= 0 then
                a2 = mem64[a0 + pstate.SurfaceBackdropCache.cap_bytes]
                if t0 <=u a2 then
                    r0 := t1
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                cp := a0
                alen := t0

                // Free existing VMO first (zero fields before unmap/close)
                a0 = mem64[cp + pstate.SurfaceBackdropCache.vmo_h]
                a1 = mem64[cp + pstate.SurfaceBackdropCache.va]
                a2 = mem64[cp + pstate.SurfaceBackdropCache.cap_bytes]
                t1 = 0
                mem64[cp + pstate.SurfaceBackdropCache.vmo_h] = t1
                mem64[cp + pstate.SurfaceBackdropCache.va] = t1
                mem64[cp + pstate.SurfaceBackdropCache.cap_bytes] = t1
                t1 = 1
                mem32[cp + pstate.SurfaceBackdropCache.dirty] = t1:32
                if a0 ~= 0 then
                    invoke pstate.unmap_and_close_vmo
                elseif a1 ~= 0 then
                    invoke pstate.unmap_and_close_vmo
                end

                // Allocate new RW VMO (rt.alloc_rw_vmo closes vmo_h if vm_map fails)
                a0 := alen
                invoke rt.alloc_rw_vmo
                if r0 ~= 0 then
                    mem64[cp + pstate.SurfaceBackdropCache.va] = r0
                    mem64[cp + pstate.SurfaceBackdropCache.vmo_h] = r1
                    mem64[cp + pstate.SurfaceBackdropCache.cap_bytes] = alen
                    t1 = 1
                    mem32[cp + pstate.SurfaceBackdropCache.dirty] = t1:32
                end
            end
            ret
        end

    // compute_surface_blur_box(slotp, px_x, px_y, px_w, px_h, out_box: *u64[5])
    // Writes canonical physical blur box [rx0, ry0, rx1, ry1, rad_px] into out_box (handling Pelipper's
    // ANCHOR_BOTTOM floating dock capsule identically across composite_surface_slot, expand_blur_panel_dirty,
    // and build_frame_plan).
    align 4
    compute_surface_blur_box:
        do
            let slotp @ abi.s0, px_x @ abi.s1, px_y @ abi.s2, px_w @ abi.s3, px_h @ abi.s4, outp @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sc_q: u64), align 16
                slotp := a0
                px_x = sext32(a1)
                px_y = sext32(a2)
                px_w = sext32(a3)
                px_h = sext32(a4)
                outp := a5

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = t1

                // Default blur box = full surface rect + scaled corner_radius
                mem64[outp + 0] = px_x
                mem64[outp + 8] = px_y
                t0 := px_x
                t0 += px_w
                mem64[outp + 16] = t0
                t0 := px_y
                t0 += px_h
                mem64[outp + 24] = t0

                t0 = 0
                mem64[outp + 32] = t0
                a0:32 = mem32[slotp + pstate.SurfaceSlot.corner_radius]
                if a0:32 ~= 0 then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                    t0 &= proto.FLAG_ROUNDED_CLIP
                    if t0 ~= 0 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        movi @t1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                        t0 &= t1
                        if t0 == 0 then
                            a1 = mem64[stack + frame.sc_q]
                            invoke math.scale_q16_min1
                            mem64[outp + 32] = r0
                        end
                    end
                end

                // For ANCHOR_BOTTOM panels (Pelipper dock), blur ONLY the dynamic floating dock capsule
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 == proto.ROLE_PANEL then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                    if t0:32 == proto.ANCHOR_BOTTOM then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.exclusive_zone]
                        if a0:32 <u 24 then
                            a0 = 74
                        end
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16_min1
                        t1 := px_y
                        t1 += px_h
                        if t1 >s r0 then
                            t1 -= r0
                        else
                            t1 := px_y
                        end
                        if t1 <s px_y then
                            t1 := px_y
                        end
                        mem64[outp + 8] = t1                            // cap_y0

                        a0 = 8
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16_min1
                        t1 := px_y
                        t1 += px_h
                        t1 -= r0
                        mem64[outp + 24] = t1                           // cap_y1

                        a0 = 12
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16_min1
                        t0 := r0
                        a1 := px_x
                        a1 += t0
                        a3 := px_x
                        a3 += px_w
                        a3 -= t0
                        if a3 <=s a1 then
                            a1 := px_x
                            a3 := px_x
                            a3 += px_w
                        end
                        mem64[outp + 0] = a1                            // cap_x0
                        mem64[outp + 16] = a3                           // cap_x1

                        a0:32 = mem32[slotp + pstate.SurfaceSlot.corner_radius]
                        if a0:32 == 0 then
                            a0 = 14
                        end
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16_min1
                        mem64[outp + 32] = r0                           // rad_px
                    elseif t0:32 == proto.ANCHOR_TOP then
                        // For ANCHOR_TOP panels (Wingull), blur ONLY the exclusive_zone top bar
                        // when a window is maximized (has_maximized != 0). When unmaximized, the
                        // top bar is a full-transparent gradient scrim so wallpaper stays razor-sharp
                        // (while any active surface_blur_subrect behind popovers/menus still blurs!).
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.has_maximized]
                        if t1:32 == 0 then
                            t0 = 0
                            mem64[outp + 0] = t0
                            mem64[outp + 8] = t0
                            mem64[outp + 16] = t0
                            mem64[outp + 24] = t0
                            mem64[outp + 32] = t0
                        else
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.exclusive_zone]
                            if a0:32 == 0 then
                                a0 = 28
                            end
                            a1 = mem64[stack + frame.sc_q]
                            invoke math.scale_q16_min1
                            if r0 >s px_h then
                                r0 := px_h
                            end
                            t1 := px_y
                            t1 += r0
                            mem64[outp + 24] = t1                           // bar_y1
                            t0 = 0
                            mem64[outp + 32] = t0                           // rad_px = 0
                        end
                    end
                end
            end
            ret
        end

    // surface_backdrop_needs_rebuild(slotp, bbox: *const u64[5]) -> ret0 = 1 if cache miss/dirty, 0 if clean hit
    align 4
    surface_backdrop_needs_rebuild:
        do
            let slotp @ abi.s0, cp @ abi.s1, sx0 @ abi.s2, sy0 @ abi.s3, sw @ abi.s4, sh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                slotp := a0
                // Visible intersection test against primary screen [0..screen_w) x [0..screen_h),
                // then clamp cache box to [-pad..screen_w+pad] x [-pad..screen_h+pad] (pad=min(rad_px,256))
                // so partially offscreen rounded corners keep exact SDF geometry without hostile VMO blowup.
                sx0 = mem64[a1 + 0]
                sy0 = mem64[a1 + 8]
                sw = mem64[a1 + 16]
                sh = mem64[a1 + 24]
                a0 = mem64[a1 + 32]
                if a0 >u 256 then
                    a0 = 256
                end

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                if sw <=s 0 then
                    r0 = 0
                    goto .done
                end
                if sx0 >=s t1 then
                    r0 = 0
                    goto .done
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if sh <=s 0 then
                    r0 = 0
                    goto .done
                end
                if sy0 >=s t1 then
                    r0 = 0
                    goto .done
                end

                t1 = 0
                t1 -= a0
                if sx0 <s t1 then
                    sx0 := t1
                end
                if sy0 <s t1 then
                    sy0 := t1
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                t1 += a0
                if sw >s t1 then
                    sw := t1
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                t1 += a0
                if sh >s t1 then
                    sh := t1
                end
                if sw <=s sx0 then
                    r0 = 0
                    goto .done
                end
                if sh <=s sy0 then
                    r0 = 0
                    goto .done
                end
                sw -= sx0
                sh -= sy0

                a0 := slotp
                invoke pstate.backdrop_cache_for_ptr
                cp := r0
                if cp == 0 then
                    r0 = 1
                    goto .done
                end
                t0 = mem64[cp + pstate.SurfaceBackdropCache.va]
                if t0 == 0 then
                    r0 = 1
                    goto .done
                end
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.dirty]
                if t0:32 ~= 0 then
                    r0 = 1
                    goto .done
                end

                // Check geometry match
                t0 = smem32[cp + pstate.SurfaceBackdropCache.cached_x0]
                if t0 ~= sx0 then
                    r0 = 1
                    goto .done
                end
                t0 = smem32[cp + pstate.SurfaceBackdropCache.cached_y0]
                if t0 ~= sy0 then
                    r0 = 1
                    goto .done
                end
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.cached_w]
                if t0 ~= sw then
                    r0 = 1
                    goto .done
                end
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.cached_h]
                if t0 ~= sh then
                    r0 = 1
                    goto .done
                end

                // Check sigma_px match
                a0 := slotp
                invoke pstate.blur_sigma_for_ptr
                if r0 == 0 then
                    r0 = 7
                end
                a0 := r0
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.scale_q16_min1
                if r0 <u 1 then
                    r0 = 1
                elseif r0 >u 128 then
                    r0 = 128
                end
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.sigma_px]
                if t0 ~= r0 then
                    r0 = 1
                    goto .done
                end

                r0 = 0
            .done:
            end
            ret
        end

    // draw_cached_surface_backdrop(dst_s, slotp, bbox: *const u64[5])
    // Per-surface cached downsampled linear12 u16[4] CSS Gaussian backdrop blur.
    // On cache hit (self-damage / hover / tab switch / SW cursor), runs ONLY blur_upsample_lin12
    // clipped to dst_s.clip_*. Falls back cleanly to blur_rounded_rect on OOM.
    align 4
    draw_cached_surface_backdrop:
        do
            let dst_s @ abi.s0, slotp @ abi.s1, cp @ abi.s2, sx0 @ abi.s3, sy0 @ abi.s4, sig_px @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rx0: u64, ry0: u64, rx1: u64, ry1: u64, rad_px: u64, sx1: u64, sy1: u64, sw: u64, sh: u64, sig_pt: u64, plan: u8[effects.BlurPyramidPlan.SIZE], dspec: u8[effects.BlurDownsampleSpec.SIZE], uspec: u8[effects.BlurUpsampleSpec.SIZE]), align 16
                dst_s := a0
                slotp := a1

                t0 = mem64[a2 + 0]
                mem64[stack + frame.rx0] = t0
                t1 = mem64[a2 + 8]
                mem64[stack + frame.ry0] = t1
                a3 = mem64[a2 + 16]
                mem64[stack + frame.rx1] = a3
                a4 = mem64[a2 + 24]
                mem64[stack + frame.ry1] = a4
                a5 = mem64[a2 + 32]
                mem64[stack + frame.rad_px] = a5

                // Visibility check against [0..dst_s.width) x [0..dst_s.height), then clamp
                // cache box to [-pad..width+pad] x [-pad..height+pad] (pad=min(rad_px,256))
                // so partially offscreen rounded corners preserve exact SDF arcs.
                sx0 := t0
                sy0 := t1
                t0:32 = mem32[dst_s + blit.BlitSurface.width]
                if a3 <=s 0 then
                    goto .done
                end
                if sx0 >=s t0 then
                    goto .done
                end
                t1:32 = mem32[dst_s + blit.BlitSurface.height]
                if a4 <=s 0 then
                    goto .done
                end
                if sy0 >=s t1 then
                    goto .done
                end

                if a5 >u 256 then
                    a5 = 256
                end
                a2 = 0
                a2 -= a5
                if sx0 <s a2 then
                    sx0 := a2
                end
                if sy0 <s a2 then
                    sy0 := a2
                end
                t0 += a5
                if a3 >s t0 then
                    a3 := t0
                end
                t1 += a5
                if a4 >s t1 then
                    a4 := t1
                end
                if a3 <=s sx0 then
                    goto .done
                end
                if a4 <=s sy0 then
                    goto .done
                end
                mem64[stack + frame.sx1] = a3
                mem64[stack + frame.sy1] = a4
                a3 -= sx0
                a4 -= sy0
                mem64[stack + frame.sw] = a3
                mem64[stack + frame.sh] = a4

                // Resolve sigma_pt (default 7pt) and DPI-scaled sigma_px (1..128, zero <=24 cap)
                a0 := slotp
                invoke pstate.blur_sigma_for_ptr
                if r0 == 0 then
                    r0 = 7
                end
                mem64[stack + frame.sig_pt] = r0
                a0 := r0
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.scale_q16_min1
                if r0 <u 1 then
                    r0 = 1
                elseif r0 >u 128 then
                    r0 = 128
                end
                sig_px := r0

                a0 := slotp
                invoke pstate.backdrop_cache_for_ptr
                cp := r0
                if cp == 0 then
                    goto .fallback_oom
                end

                // Check cache hit
                t0 = mem64[cp + pstate.SurfaceBackdropCache.va]
                if t0 ~= 0 then
                    t0:32 = mem32[cp + pstate.SurfaceBackdropCache.dirty]
                    if t0:32 == 0 then
                        t0 = smem32[cp + pstate.SurfaceBackdropCache.cached_x0]
                        if t0 == sx0 then
                            t0 = smem32[cp + pstate.SurfaceBackdropCache.cached_y0]
                            if t0 == sy0 then
                                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.cached_w]
                                t1 = mem64[stack + frame.sw]
                                if t0 == t1 then
                                    t0:32 = mem32[cp + pstate.SurfaceBackdropCache.cached_h]
                                    t1 = mem64[stack + frame.sh]
                                    if t0 == t1 then
                                        t0:32 = mem32[cp + pstate.SurfaceBackdropCache.sigma_px]
                                        if t0 == sig_px then
                                            goto .upsample
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

                // Cache miss: plan pyramid & ensure RW VMO capacity
                a0 = mem64[stack + frame.sw]
                a1 = mem64[stack + frame.sh]
                a2 := sig_px
                addr_stack @a3, frame.plan
                invoke effects.blur_plan_pyramid

                // needed_bytes = (dw * dh + max(dw, dh)) * 8 (checked u64)
                addr_stack @t0, frame.plan
                a0:32 = mem32[t0 + effects.BlurPyramidPlan.dw]
                a1:32 = mem32[t0 + effects.BlurPyramidPlan.dh]
                a2 := a0
                a2 *= a1                                // dw * dh
                t1 := a0
                if a1 >u t1 then
                    t1 := a1
                end
                a2 += t1                                // dw * dh + max(dw, dh)
                a2 <<= 3                                // * 8 bytes per u16[4] texel

                a0 := cp
                a1 := a2
                invoke ensure_backdrop_cache
                if r0 == 0 then
                    goto .fallback_oom
                end

                // 1. Downsample screen-clipped backdrop [sx0..sx1) x [sy0..sy1) into linear12 u16[4]
                addr_stack @a1, frame.dspec
                mem64[a1 + effects.BlurDownsampleSpec.dst_lin12] = r0
                mem32[a1 + effects.BlurDownsampleSpec.box_x0] = sx0:32
                mem32[a1 + effects.BlurDownsampleSpec.box_y0] = sy0:32
                t0 = mem64[stack + frame.sw]
                mem32[a1 + effects.BlurDownsampleSpec.box_w] = t0:32
                t0 = mem64[stack + frame.sh]
                mem32[a1 + effects.BlurDownsampleSpec.box_h] = t0:32
                addr_stack @t0, frame.plan
                t1:32 = mem32[t0 + effects.BlurPyramidPlan.shift_d]
                mem32[a1 + effects.BlurDownsampleSpec.shift_d] = t1:32
                t1 = effects.BLUR_FLAG_OPAQUE
                mem32[a1 + effects.BlurDownsampleSpec.flags] = t1:32
                a0 := dst_s
                invoke effects.blur_downsample_lin12

                // 2. Run 3-pass separable Gaussian in-place in linear12 u16[4]
                addr_stack @t0, frame.plan
                a1:32 = mem32[t0 + effects.BlurPyramidPlan.dw]
                a2:32 = mem32[t0 + effects.BlurPyramidPlan.dh]
                a3:32 = mem32[t0 + effects.BlurPyramidPlan.r1]
                t1:32 = mem32[t0 + effects.BlurPyramidPlan.r2]
                t1 <<= 8
                a3 |= t1
                t1:32 = mem32[t0 + effects.BlurPyramidPlan.r3]
                t1 <<= 16
                a3 |= t1
                a0 = mem64[cp + pstate.SurfaceBackdropCache.va]
                a4 := a1
                a4 *= a2
                a4 <<= 3
                a4 += a0                                // scratch_row right after dw*dh*8
                invoke effects.blur_lin12_3pass

                // 2b. Optional linear-light saturation & brightness vibrancy grade on coarse cached buffer (0.000 ms on cache hit!)
                a0 := slotp
                invoke pstate.blur_sat_for_ptr
                a3 := r0
                a0 := slotp
                invoke pstate.blur_bri_for_ptr
                a4 := r0
                t0 = 0
                if a3 ~= 256 then
                    t0 = 1
                elseif a4 ~= 256 then
                    t0 = 1
                end
                if t0 ~= 0 then
                    a0 = mem64[cp + pstate.SurfaceBackdropCache.va]
                    addr_stack @t0, frame.plan
                    a1:32 = mem32[t0 + effects.BlurPyramidPlan.dw]
                    a2:32 = mem32[t0 + effects.BlurPyramidPlan.dh]
                    invoke effects.blur_lin12_grade
                end

                // 3. Commit cache tags & mark clean
                mem32[cp + pstate.SurfaceBackdropCache.cached_x0] = sx0:32
                mem32[cp + pstate.SurfaceBackdropCache.cached_y0] = sy0:32
                t0 = mem64[stack + frame.sw]
                mem32[cp + pstate.SurfaceBackdropCache.cached_w] = t0:32
                t0 = mem64[stack + frame.sh]
                mem32[cp + pstate.SurfaceBackdropCache.cached_h] = t0:32
                addr_stack @t0, frame.plan
                t1:32 = mem32[t0 + effects.BlurPyramidPlan.dw]
                mem32[cp + pstate.SurfaceBackdropCache.dw] = t1:32
                t1:32 = mem32[t0 + effects.BlurPyramidPlan.dh]
                mem32[cp + pstate.SurfaceBackdropCache.dh] = t1:32
                t1:32 = mem32[t0 + effects.BlurPyramidPlan.shift_d]
                mem32[cp + pstate.SurfaceBackdropCache.shift_d] = t1:32
                mem32[cp + pstate.SurfaceBackdropCache.sigma_px] = sig_px:32
                t1 = 0
                mem32[cp + pstate.SurfaceBackdropCache.dirty] = t1:32

            .upsample:
                // Bilinear linear12 -> sRGB upsample clipped automatically to dst_s.clip_*!
                // Corner radii are zeroed on any edge clipped offscreen so no false rounded corner appears at screen edges.
                addr_stack @a1, frame.uspec
                t0 = mem64[cp + pstate.SurfaceBackdropCache.va]
                mem64[a1 + effects.BlurUpsampleSpec.src_lin12] = t0
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.dw]
                mem32[a1 + effects.BlurUpsampleSpec.dw] = t0:32
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.dh]
                mem32[a1 + effects.BlurUpsampleSpec.dh] = t0:32
                t0:32 = mem32[cp + pstate.SurfaceBackdropCache.shift_d]
                mem32[a1 + effects.BlurUpsampleSpec.shift_d] = t0:32
                t0 = effects.BLUR_FLAG_OPAQUE
                mem32[a1 + effects.BlurUpsampleSpec.flags] = t0:32
                mem32[a1 + effects.BlurUpsampleSpec.box_x0] = sx0:32
                mem32[a1 + effects.BlurUpsampleSpec.box_y0] = sy0:32
                t0 = mem64[stack + frame.sw]
                mem32[a1 + effects.BlurUpsampleSpec.box_w] = t0:32
                t0 = mem64[stack + frame.sh]
                mem32[a1 + effects.BlurUpsampleSpec.box_h] = t0:32

                a2 = mem64[stack + frame.rad_px]
                // r_tl: sx0 == rx0 && sy0 == ry0
                a3 = 0
                t0 = mem64[stack + frame.rx0]
                if sx0 == t0 then
                    t1 = mem64[stack + frame.ry0]
                    if sy0 == t1 then
                        a3 := a2
                    end
                end
                mem32[a1 + effects.BlurUpsampleSpec.r_tl] = a3:32

                // r_tr: sx1 == rx1 && sy0 == ry0
                a3 = 0
                t0 = mem64[stack + frame.sx1]
                t1 = mem64[stack + frame.rx1]
                if t0 == t1 then
                    t1 = mem64[stack + frame.ry0]
                    if sy0 == t1 then
                        a3 := a2
                    end
                end
                mem32[a1 + effects.BlurUpsampleSpec.r_tr] = a3:32

                // r_br: sx1 == rx1 && sy1 == ry1
                a3 = 0
                t0 = mem64[stack + frame.sx1]
                t1 = mem64[stack + frame.rx1]
                if t0 == t1 then
                    t0 = mem64[stack + frame.sy1]
                    t1 = mem64[stack + frame.ry1]
                    if t0 == t1 then
                        a3 := a2
                    end
                end
                mem32[a1 + effects.BlurUpsampleSpec.r_br] = a3:32

                // r_bl: sx0 == rx0 && sy1 == ry1
                a3 = 0
                t0 = mem64[stack + frame.rx0]
                if sx0 == t0 then
                    t0 = mem64[stack + frame.sy1]
                    t1 = mem64[stack + frame.ry1]
                    if t0 == t1 then
                        a3 := a2
                    end
                end
                mem32[a1 + effects.BlurUpsampleSpec.r_bl] = a3:32

                a0 := dst_s
                invoke effects.blur_upsample_lin12
                goto .done

            .fallback_oom:
                a0 := slotp
                invoke pstate.blur_sat_for_ptr
                a2 := r0
                a2 &= 0xFFF
                a2 <<= 32
                a0 := slotp
                invoke pstate.blur_bri_for_ptr
                t1 := r0
                t1 &= 0xFFF
                t1 <<= 44
                t1 |= a2
                a0 := dst_s
                a1 = mem64[stack + frame.rx0]
                a2 = mem64[stack + frame.ry0]
                a3 = mem64[stack + frame.rx1]
                a4 = mem64[stack + frame.ry1]
                a5 = mem64[stack + frame.rad_px]
                a5 &= 0xFFFF
                t0 = mem64[stack + frame.sig_pt]
                t0 <<= 16
                a5 |= t0
                a5 |= t1
                invoke blur_rounded_rect

            .done:
            end
            ret
        end

    // blit_swapchain_surface(dst_surf_ptr, spec_ptr: *SwapBlitSpec)
    // Pure-integer (--no-simd) clipped blitter for PIXEL_RGBA8888, PIXEL_BGRA8888, and
    // PIXEL_RGBA16F (with NaN/+-Inf/negative sanitization -> Reinhard HDR tonemap -> IEC sRGB).
    align 4
    blit_swapchain_surface:
        do
            let dst_s @ abi.s0, sp_s @ abi.s1, cy_s @ abi.s2, cx_s @ abi.s3, x0_s @ abi.s4, x1_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(y1_l: u64, dst_x_l: u64, dst_y_l: u64, dst_w_l: u64, dst_h_l: u64, src_w_l: u64, src_h_l: u64, src_row_l: u64, dst_row_l: u64, fmt_l: u64, alp_l: u64), align 16
                dst_s := a0
                sp_s := a1

                a0 = smem32[sp_s + SwapBlitSpec.dst_width]
                a1 = smem32[sp_s + SwapBlitSpec.dst_height]
                if a0 <=s 0 then
                    goto .done
                end
                if a1 <=s 0 then
                    goto .done
                end
                mem64[stack + frame.dst_w_l] = a0
                mem64[stack + frame.dst_h_l] = a1

                t0:32 = mem32[sp_s + SwapBlitSpec.src_width]
                t1:32 = mem32[sp_s + SwapBlitSpec.src_height]
                if t0 == 0 then
                    goto .done
                end
                if t1 == 0 then
                    goto .done
                end
                mem64[stack + frame.src_w_l] = t0
                mem64[stack + frame.src_h_l] = t1

                t0:32 = mem32[sp_s + SwapBlitSpec.pixel_fmt]
                mem64[stack + frame.fmt_l] = t0
                t0:32 = mem32[sp_s + SwapBlitSpec.alpha_u8]
                if t0 == 0 then
                    goto .done
                end
                if t0 >u 255 then
                    t0 = 255
                end
                mem64[stack + frame.alp_l] = t0

                // Clip destination rect against BlitSurface clip_x0/y0/x1/y1
                x0_s = smem32[sp_s + SwapBlitSpec.dst_x]
                cy_s = smem32[sp_s + SwapBlitSpec.dst_y]
                mem64[stack + frame.dst_x_l] = x0_s
                mem64[stack + frame.dst_y_l] = cy_s
                x1_s := x0_s
                x1_s += a0
                t0 := cy_s
                t0 += a1

                t1 = smem32[dst_s + blit.BlitSurface.clip_x0]
                if x0_s <s t1 then
                    x0_s := t1
                end
                t1 = smem32[dst_s + blit.BlitSurface.clip_y0]
                if cy_s <s t1 then
                    cy_s := t1
                end
                t1 = smem32[dst_s + blit.BlitSurface.clip_x1]
                if x1_s >s t1 then
                    x1_s := t1
                end
                t1 = smem32[dst_s + blit.BlitSurface.clip_y1]
                if t0 >s t1 then
                    t0 := t1
                end
                if x0_s >=s x1_s then
                    goto .done
                end
                if cy_s >=s t0 then
                    goto .done
                end
                mem64[stack + frame.y1_l] = t0

                // Outer scanline loop: cy_s in [y0..y1)
                t0 = mem64[stack + frame.y1_l]
                while cy_s <s t0 do
                    // Compute sy = ((cy_s - dst_y) * src_h) / dst_h (1:1 fast path if src_h == dst_h)
                    a0 := cy_s
                    t0 = mem64[stack + frame.dst_y_l]
                    a0 -= t0
                    t0 = mem64[stack + frame.src_h_l]
                    a1 = mem64[stack + frame.dst_h_l]
                    if t0 ~= a1 then
                        a0 *= t0
                        invoke math.divide_unsigned_64
                        a0 := r0
                    end
                    t1 = mem64[stack + frame.src_h_l]
                    if a0 >=u t1 then
                        a0 := t1
                        a0 -= 1
                    end
                    t0:32 = mem32[sp_s + SwapBlitSpec.src_stride_bytes]
                    a0 *= t0
                    t0 = mem64[sp_s + SwapBlitSpec.src_pixels]
                    a0 += t0
                    mem64[stack + frame.src_row_l] = a0

                    // dst_row = dst.pixels + cy_s * dst.stride_px * 4
                    t0:32 = mem32[dst_s + blit.BlitSurface.stride_px]
                    t0 *= cy_s
                    t0 <<= 2
                    t1 = mem64[dst_s + blit.BlitSurface.pixels]
                    t0 += t1
                    mem64[stack + frame.dst_row_l] = t0

                    cx_s := x0_s
                    while cx_s <s x1_s do
                        // Compute sx = ((cx_s - dst_x) * src_w) / dst_w (1:1 fast path if src_w == dst_w)
                        a0 := cx_s
                        t0 = mem64[stack + frame.dst_x_l]
                        a0 -= t0
                        t0 = mem64[stack + frame.src_w_l]
                        a1 = mem64[stack + frame.dst_w_l]
                        if t0 ~= a1 then
                            a0 *= t0
                            invoke math.divide_unsigned_64
                            a0 := r0
                        end
                        t1 = mem64[stack + frame.src_w_l]
                        if a0 >=u t1 then
                            a0 := t1
                            a0 -= 1
                        end

                        t0 = mem64[stack + frame.fmt_l]
                        t1 = mem64[stack + frame.src_row_l]
                        if t0 == proto.PIXEL_RGBA16F then
                            a0 <<= 3
                            a0 = mem64[t1 + a0]
                            invoke swap.rgba16f_to_xrgb8888
                            a1 := r0
                        elseif t0 == proto.PIXEL_RGBA8888 then
                            // LE u32 0xAABBGGRR -> 0xFFRRGGBB (swap R and B)
                            a0 <<= 2
                            a2:32 = mem32[t1 + a0]
                            a1 := a2
                            a1 &= 0xFF              // R
                            a1 <<= 16
                            t0 := a2
                            movi @t1, 0x0000FF00
                            t0 &= t1                // G
                            a1 |= t0
                            t0 := a2
                            t0 >>= 16
                            t0 &= 0xFF              // B
                            a1 |= t0
                            movi @t0, 0xFF000000
                            a1 |= t0
                        else
                            // PIXEL_BGRA8888: LE u32 0xAARRGGBB -> 0xFFRRGGBB
                            a0 <<= 2
                            a1:32 = mem32[t1 + a0]
                            movi @t0, 0xFF000000
                            a1 |= t0
                        end

                        // Store or alpha-blend into dst_row[cx_s]
                        t0 = mem64[stack + frame.dst_row_l]
                        t1 := cx_s
                        t1 <<= 2
                        a2 = mem64[stack + frame.alp_l]
                        if a2 <u 255 then
                            a0:32 = mem32[t0 + t1]
                            invoke color.blend_straight_over
                            t0 = mem64[stack + frame.dst_row_l]
                            t1 := cx_s
                            t1 <<= 2
                            mem32[t0 + t1] = r0:32
                        else
                            mem32[t0 + t1] = a1:32
                        end

                        cx_s += 1
                    end

                    cy_s += 1
                    t0 = mem64[stack + frame.y1_l]
                end
            .done:
            end
            ret
        end

    // composite_surface_slot(dst_surf_ptr, slot_ptr)
    // Draws shadow (unless FLAG_NO_SHADOW), backdrop blur (if FLAG_BACKDROP_BLUR), optional
    // underlay 3D subsurface (SWAP_FLAG_SUBSURFACE_3D), and main surface via blit_retina / blit_swapchain_surface.
    align 4
    composite_surface_slot:
        do
            let dst_s @ abi.s0, slotp @ abi.s1, px_x @ abi.s2, px_y @ abi.s3, px_w @ abi.s4, px_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = mem64[a1 + pstate.SurfaceSlot.act_va]
            if t0 == 0 then
                ret
            end
            t0:32 = mem32[a1 + pstate.SurfaceSlot.has_presented]
            if t0:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sc_q: u64, rad_px: u64, sflags: u64, win_alpha: u64, geom_act: u64, pan_src_x: u64, pan_src_y: u64, swp_p: u64, save_clip: u32[4], sub_vp: u32[4], bbox: u64[5], sh_spec: u8[effects.ElevationSpec.SIZE], bl_spec: u8[surface.RetinaBlitSpec.SIZE], box_spec: u8[surface.CornerBoxSpec.SIZE]), align 16
                dst_s := a0
                slotp := a1

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a1
                t0 = 255
                mem64[stack + frame.win_alpha] = t0
                t0 = 0
                mem64[stack + frame.geom_act] = t0
                mem64[stack + frame.pan_src_x] = t0
                mem64[stack + frame.pan_src_y] = t0

                // Compute physical destination rect (interpolating logical rect during PROP_WIN_GEOM)
                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 = smem32[slotp + pstate.SurfaceSlot.y]
                a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.height]

                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 ~= proto.ROLE_PANEL then
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                    movi @t0, math.SCALE_ONE
                    if t1:32 <u t0:32 then
                        t0 = 1
                        mem64[stack + frame.geom_act] = t0

                        a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_x]
                        a1 = smem32[slotp + pstate.SurfaceSlot.x]
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                        invoke motion.lerp_i32
                        a0 := r0
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16
                        px_x := r0

                        a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_y]
                        a1 = smem32[slotp + pstate.SurfaceSlot.y]
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                        invoke motion.lerp_i32
                        a0 := r0
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16
                        px_y := r0

                        a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_w]
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                        invoke motion.lerp_i32
                        if r0 <s 1 then
                            r0 = 1
                        end
                        a0 := r0
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16_min1
                        px_w := r0

                        a0 = smem32[slotp + pstate.SurfaceSlot.geom_start_h]
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.geom_anim_q16]
                        invoke motion.lerp_i32
                        if r0 <s 1 then
                            r0 = 1
                        end
                        a0 := r0
                        a1 = mem64[stack + frame.sc_q]
                        invoke math.scale_q16_min1
                        px_h := r0
                        goto .rect_ready
                    end
                end

                a0 = smem32[slotp + pstate.SurfaceSlot.x]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                px_x := r0

                a0 = smem32[slotp + pstate.SurfaceSlot.y]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                px_y := r0

                a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                px_w := r0

                a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                px_h := r0

            .rect_ready:
                // Translate by active secondary output origin (0, 0 on primary output 0)
                addr @t0, out_off_x_px
                a0 = smem32[t0]
                px_x -= a0
                addr @t0, out_off_y_px
                a0 = smem32[t0]
                px_y -= a0

                // Apply smooth intellihide vertical slide offset to ANCHOR_BOTTOM panels (skip when fully off-screen)
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 == proto.ROLE_PANEL then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                    if t0:32 == proto.ANCHOR_BOTTOM then
                        addr @t1, pstate.comp
                        a0 = smem32[t1 + pstate.CompositorState.dock_slide_px]
                        a1 = smem32[t1 + pstate.CompositorState.dock_slide_target]
                        if a1 >s 0 then
                            if a0 >=s a1 then
                                goto .done
                            end
                        end
                        px_y += a0
                    end
                end

                // Apply active (incoming) and previous (outgoing) workspace horizontal slide offset to windows & dialogs
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                a1 = 0
                if t0:32 == proto.ROLE_WINDOW then
                    a1 = 1
                elseif t0:32 == proto.ROLE_DIALOG then
                    a1 = 1
                end
                if a1 ~= 0 then
                    addr @t1, pstate.comp
                    a0 = smem32[t1 + pstate.CompositorState.ws_slide_px]
                    if a0 ~= 0 then
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                        a3:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                        if a2:32 == a3:32 then
                            px_x += a0
                        else
                            a4:32 = mem32[t1 + pstate.CompositorState.screen_w]
                            px_x += a0
                            if a0 >s 0 then
                                px_x -= a4
                            else
                                px_x += a4
                            end
                        end
                    end
                end

                // Apply crisp window/dialog/popover open & close scale (0.96 -> 1.00) + global alpha fade (never on ROLE_PANEL)
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 ~= proto.ROLE_PANEL then
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.open_anim_q16]
                    movi @t0, math.SCALE_ONE
                    if a0:32 <u t0:32 then
                        // win_alpha_u8 = (open_anim_q16 * 255) >> 16
                        a3 := a0
                        a4 = 255
                        a3 *= a4
                        a3 >>= 16
                        if a3 == 0 then
                            goto .done
                        end
                        if a3 >u 255 then
                            a3 = 255
                        end
                        mem64[stack + frame.win_alpha] = a3

                        // s = 62915 + ((2621 * open_anim_q16) >> 16) (0.96 -> 1.00)
                        movi @t1, 2621
                        a0 *= t1
                        a0 >>= 16
                        movi @t1, 62915
                        a0 += t1
                        a1 := px_w
                        a1 *= a0
                        a1 >>= 16
                        if a1 == 0 then
                            a1 = 1
                        end
                        a2 := px_h
                        a2 *= a0
                        a2 >>= 16
                        if a2 == 0 then
                            a2 = 1
                        end
                        t0 := px_w
                        t0 -= a1
                        t0 >>= 1
                        px_x += t0
                        t0 := px_h
                        t0 -= a2
                        t0 >>= 1
                        px_y += t0
                        px_w := a1
                        px_h := a2
                    end
                end

                // Anchor unstretched act_width/act_height during STATE_RESIZING OR resize_settle BEFORE clip check,
                // elevation shadow, blur, blit, and 1px hairline border so all layers stay locked
                // and EDGE_LEFT/EDGE_TOP keep opposite edges strictly pinned!
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 ~= proto.ROLE_PANEL then
                    a2 = 0
                    a3 = 0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t0 &= proto.STATE_RESIZING
                    if t0 ~= 0 then
                        a3 = 1
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                        if t1:32 == pstate.GRAB_RESIZE then
                            a0 = smem32[t0 + pstate.CompositorState.grab_slot]
                            if a0 >=s 0 then
                                if a0 <s pstate.MAX_SURFACES then
                                    invoke pstate.slot_ptr
                                    if r0 == slotp then
                                        addr @t0, pstate.comp
                                        a2:32 = mem32[t0 + pstate.CompositorState.grab_edges]
                                    end
                                end
                            end
                        end
                    else
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.resize_settle]
                        if t0:32 ~= 0 then
                            a3 = 1
                            a2:32 = mem32[slotp + pstate.SurfaceSlot.resize_settle_edges]
                        end
                    end
                    if a3 ~= 0 then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                        if a0:32 >u 0 then
                            if a1:32 >u 0 then
                                t1 := a2
                                t1 &= proto.EDGE_LEFT
                                if t1 ~= 0 then
                                    px_x += px_w
                                    px_x -= a0
                                end
                                t1 := a2
                                t1 &= proto.EDGE_TOP
                                if t1 ~= 0 then
                                    px_y += px_h
                                    px_y -= a1
                                end
                                px_w := a0
                                px_h := a1
                            end
                        end
                    end
                end

                // Quick reject against clip rect (expanded by DPI-scaled SHADOW_MARGIN_PT for shadow spread)
                a0 = pstate.SHADOW_MARGIN_PT
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16_min1
                a5 := r0

                a0:32 = mem32[dst_s + blit.BlitSurface.clip_x0]
                a1:32 = mem32[dst_s + blit.BlitSurface.clip_y0]
                a2:32 = mem32[dst_s + blit.BlitSurface.clip_x1]
                a3:32 = mem32[dst_s + blit.BlitSurface.clip_y1]
                t0 := px_x
                t0 += px_w
                t0 += a5
                if t0 <=s a0 then
                    goto .done
                end
                t0 := px_x
                t0 -= a5
                if t0 >=s a2 then
                    goto .done
                end
                t0 := px_y
                t0 += px_h
                t0 += a5
                if t0 <=s a1 then
                    goto .done
                end
                t0 := px_y
                t0 -= a5
                if t0 >=s a3 then
                    goto .done
                end

                // Compute scaled corner radius (0 when maximized/tiled or FLAG_ROUNDED_CLIP clear)
                t0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                mem64[stack + frame.sflags] = t0
                t1 = 0
                a0 := t0
                a0 &= proto.FLAG_ROUNDED_CLIP
                if a0 ~= 0 then
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    movi @a1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    a0 &= a1
                    if a0 == 0 then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.corner_radius]
                        if a0 ~= 0 then
                            a1 = mem64[stack + frame.sc_q]
                            invoke math.scale_q16_min1
                            t1 := r0
                        end
                    end
                end
                mem64[stack + frame.rad_px] = t1

                // ROLE_PANEL non-stretch safety guard: clamp px_x/px_y/px_w/px_h to act_width/act_height
                // BEFORE elevation shadow, backdrop blur, and blit so neither shadow nor blur ever
                // protrudes past a resized panel before its matching MSG_PRESENT!
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if t0:32 == proto.ROLE_PANEL then
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                    if a0:32 == 0 then
                        goto .done
                    end
                    if a1:32 == 0 then
                        goto .done
                    end
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                    if t0:32 == proto.ANCHOR_BOTTOM then
                        // Horizontal center / clamp
                        if a0:32 <u px_w:32 then
                            t1 := px_w
                            t1 -= a0
                            t1 >>= 1
                            px_x += t1
                            px_w := a0
                            t1 = 0
                            mem64[stack + frame.pan_src_x] = t1
                        elseif a0:32 >u px_w:32 then
                            t1 := a0
                            t1 -= px_w
                            t1 >>= 1
                            mem64[stack + frame.pan_src_x] = t1
                        end
                        // Vertical bottom-align: clamp_h = min(act_h, px_h); dst_y = px_y + px_h - clamp_h; src_y = act_h - clamp_h
                        if a1:32 <u px_h:32 then
                            t1 := px_h
                            t1 -= a1
                            px_y += t1
                            px_h := a1
                            t1 = 0
                            mem64[stack + frame.pan_src_y] = t1
                        elseif a1:32 >u px_h:32 then
                            t1 := a1
                            t1 -= px_h
                            mem64[stack + frame.pan_src_y] = t1
                        end
                    else
                        // ANCHOR_TOP / ANCHOR_OVERLAY: clamp destination rect to min(act_w, px_w) x min(act_h, px_h)
                        if a0:32 <u px_w:32 then
                            px_w:32 := a0:32
                        end
                        if a1:32 <u px_h:32 then
                            px_h:32 := a1:32
                        end
                    end
                end

                // 1. Frosted backdrop blur FIRST if FLAG_BACKDROP_BLUR set (per-surface cached linear12 CSS Gaussian pyramid)
                // Runs BEFORE elevation shadow so the surface's own drop shadow NEVER bleeds into its blurred glass background.
                t0 = mem64[stack + frame.sflags]
                t0 &= proto.FLAG_BACKDROP_BLUR
                if t0 ~= 0 then
                    a0 := slotp
                    a1 := px_x
                    a2 := px_y
                    a3 := px_w
                    a4 := px_h
                    addr_stack @a5, frame.bbox
                    invoke compute_surface_blur_box

                    a0 := dst_s
                    a1 := slotp
                    addr_stack @a2, frame.bbox
                    invoke draw_cached_surface_backdrop

                    // 1a. Secondary frosted-glass blur sub-rect (e.g. Wingull popovers/menus, Pelipper context menu)
                    a0 := slotp
                    invoke pstate.blur_subrect_for_ptr
                    if r0 ~= 0 then
                        t0:32 = mem32[r0 + pstate.BlurSubrect.w_pt]
                        t1:32 = mem32[r0 + pstate.BlurSubrect.h_pt]
                        if t0:32 ~= 0 then
                            if t1:32 ~= 0 then
                                addr_stack @a5, frame.bbox
                                mem64[a5 + 0] = r0                          // sr_ptr
                                a0 = smem32[r0 + pstate.BlurSubrect.x_pt]
                                a1 = mem64[stack + frame.sc_q]
                                invoke math.scale_q16
                                r0 += px_x
                                addr_stack @a5, frame.bbox
                                mem64[a5 + 8] = r0                          // sx0

                                a4 = mem64[a5 + 0]
                                a0 = smem32[a4 + pstate.BlurSubrect.y_pt]
                                a1 = mem64[stack + frame.sc_q]
                                invoke math.scale_q16
                                r0 += px_y
                                addr_stack @a5, frame.bbox
                                mem64[a5 + 16] = r0                         // sy0

                                a4 = mem64[a5 + 0]
                                a0:32 = mem32[a4 + pstate.BlurSubrect.w_pt]
                                a1 = mem64[stack + frame.sc_q]
                                invoke math.scale_q16_min1
                                addr_stack @a5, frame.bbox
                                t0 = mem64[a5 + 8]
                                t0 += r0
                                mem64[a5 + 24] = t0                         // sx1

                                a4 = mem64[a5 + 0]
                                a0:32 = mem32[a4 + pstate.BlurSubrect.h_pt]
                                a1 = mem64[stack + frame.sc_q]
                                invoke math.scale_q16_min1
                                addr_stack @a5, frame.bbox
                                t0 = mem64[a5 + 16]
                                t0 += r0
                                mem64[a5 + 32] = t0                         // sy1

                                // Scale radius_pt and resolve sigma_pt (fallback to surface sigma or 14pt)
                                a4 = mem64[a5 + 0]
                                a0:32 = mem32[a4 + pstate.BlurSubrect.radius_pt]
                                if a0:32 ~= 0 then
                                    a1 = mem64[stack + frame.sc_q]
                                    invoke math.scale_q16_min1
                                else
                                    r0 = 0
                                end
                                r0 &= 0xFFFF
                                mem64[stack + frame.swp_p] = r0

                                addr_stack @a5, frame.bbox
                                a4 = mem64[a5 + 0]
                                t0:32 = mem32[a4 + pstate.BlurSubrect.sigma_pt]
                                a0 := t0
                                a0 &= 0xFF
                                t1 := t0
                                t1 >>= 8
                                mem64[a5 + 0] = t1                          // reuse bbox[0] for sat_q8 | (bri_q8 << 12)
                                if a0 == 0 then
                                    a0 := slotp
                                    invoke pstate.blur_sigma_for_ptr
                                    a0 := r0
                                    if a0 == 0 then
                                        a0 = 14
                                    end
                                end
                                a0 <<= 16
                                a5 = mem64[stack + frame.swp_p]
                                a5 |= a0
                                mem64[stack + frame.swp_p] = a5

                                addr_stack @a4, frame.bbox
                                t0 = mem64[a4 + 0]
                                t0 &= 0xFFF                                 // sat_q8 (0 = inherit surface sat_q8)
                                if t0 == 0 then
                                    a0 := slotp
                                    invoke pstate.blur_sat_for_ptr
                                    t0 := r0
                                end
                                t0 &= 0xFFF
                                t0 <<= 32
                                a5 = mem64[stack + frame.swp_p]
                                a5 |= t0
                                mem64[stack + frame.swp_p] = a5

                                addr_stack @a4, frame.bbox
                                t0 = mem64[a4 + 0]
                                t0 >>= 12
                                t0 &= 0xFFF                                 // bri_q8 (0 = inherit surface bri_q8)
                                if t0 == 0 then
                                    a0 := slotp
                                    invoke pstate.blur_bri_for_ptr
                                    t0 := r0
                                end
                                t0 &= 0xFFF
                                t0 <<= 44
                                a5 = mem64[stack + frame.swp_p]
                                a5 |= t0

                                // Clip subrect to primary screen [0..screen_w) x [0..screen_h)
                                addr_stack @a4, frame.bbox
                                a1 = mem64[a4 + 8]                          // sx0
                                a2 = mem64[a4 + 16]                         // sy0
                                a3 = mem64[a4 + 24]                         // sx1
                                a4 = mem64[a4 + 32]                         // sy1
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                                if a1 <s 0 then
                                    a1 = 0
                                end
                                if a3 >s t1 then
                                    a3 := t1
                                end
                                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                                if a2 <s 0 then
                                    a2 = 0
                                end
                                if a4 >s t1 then
                                    a4 := t1
                                end
                                if a3 >s a1 then
                                    if a4 >s a2 then
                                        a0 := dst_s
                                        invoke blur_rounded_rect
                                    end
                                end
                            end
                        end
                    end
                end

                // 2. Canonical two-layer global elevation shadow AFTER backdrop blur (strictly outside caster rounded cutout)
                // Smoothly interpolates WINDOW_UNFOCUSED -> WINDOW_FOCUSED via slot.shadow_focus_q16 and scales by win_alpha.
                t0 = mem64[stack + frame.sflags]
                t0 &= proto.FLAG_NO_SHADOW
                if t0 == 0 then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    movi @a1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 := t0
                    t1 &= a1
                    if t1 == 0 then
                        t0 = mem64[stack + frame.win_alpha]
                        if t0 >u 0 then
                            addr_stack @a1, frame.sh_spec
                            mem32[a1 + effects.ElevationSpec.x] = px_x:32
                            mem32[a1 + effects.ElevationSpec.y] = px_y:32
                            mem32[a1 + effects.ElevationSpec.width] = px_w:32
                            mem32[a1 + effects.ElevationSpec.height] = px_h:32
                            t1 = mem64[stack + frame.rad_px]
                            mem32[a1 + effects.ElevationSpec.corner_radius] = t1:32
                            t1 = effects.SHADOW_TIER_WINDOW_UNFOCUSED
                            mem32[a1 + effects.ElevationSpec.tier] = t1:32
                            t1 = mem64[stack + frame.sc_q]
                            mem32[a1 + effects.ElevationSpec.scale_q16] = t1:32
                            mem32[a1 + effects.ElevationSpec.alpha_u8] = t0:32
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16]
                            mem32[a1 + effects.ElevationSpec.focus_q16] = t1:32
                            a0 := dst_s
                            invoke effects.draw_elevation_tier
                        end
                    end
                end

                // 2b. Underlay 3D subsurface punch-through (SWAP_FLAG_SUBSURFACE_3D):
                // Strictly clips dst_s to parent window bounds [px_x, px_y, px_x + px_w, px_y + px_h),
                // scales (sub_vp_x/y/w/h) proportionally during open/close/geom animations, blits UNDER
                // the parent window's UI surface, and restores dst_s's original clip rect!
                a0 := slotp
                invoke pstate.swap_slot_for_ptr
                a5 := r0
                if a5 ~= 0 then
                    t0 = mem8[a5 + pstate.SurfaceSwapSlot.sub_active]
                    if t0 ~= 0 then
                        t0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_has_presented]
                        if t0:32 ~= 0 then
                            t0 = mem64[a5 + pstate.SurfaceSwapSlot.sub_va]
                            if t0 ~= 0 then
                                mem64[stack + frame.swp_p] = a5

                                // Save dst_s's existing clip_x0/y0/x1/y1
                                addr_stack @a4, frame.save_clip
                                a0 = smem32[dst_s + blit.BlitSurface.clip_x0]
                                a1 = smem32[dst_s + blit.BlitSurface.clip_y0]
                                a2 = smem32[dst_s + blit.BlitSurface.clip_x1]
                                a3 = smem32[dst_s + blit.BlitSurface.clip_y1]
                                mem32[a4 + 0] = a0:32
                                mem32[a4 + 4] = a1:32
                                mem32[a4 + 8] = a2:32
                                mem32[a4 + 12] = a3:32

                                // Intersect strictly with parent window screen rect [px_x, px_y, px_x+px_w, px_y+px_h)
                                if a0 <s px_x then
                                    a0 := px_x
                                end
                                if a1 <s px_y then
                                    a1 := px_y
                                end
                                t0 := px_x
                                t0 += px_w
                                if a2 >s t0 then
                                    a2 := t0
                                end
                                t0 := px_y
                                t0 += px_h
                                if a3 >s t0 then
                                    a3 := t0
                                end

                                if a0 <s a2 then
                                    if a1 <s a3 then
                                        mem32[dst_s + blit.BlitSurface.clip_x0] = a0:32
                                        mem32[dst_s + blit.BlitSurface.clip_y0] = a1:32
                                        mem32[dst_s + blit.BlitSurface.clip_x1] = a2:32
                                        mem32[dst_s + blit.BlitSurface.clip_y1] = a3:32

                                        // Compute proportionally scaled viewport when px_w != act_width / px_h != act_height
                                        a5 = mem64[stack + frame.swp_p]
                                        a0 = smem32[a5 + pstate.SurfaceSwapSlot.sub_vp_x]
                                        if a0 <s 0 then
                                            a0 = 0
                                        end
                                        a2:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_vp_w]
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                                        if a1:32 ~= 0 then
                                            if px_w:32 ~= a1:32 then
                                                a0 *= px_w
                                                invoke math.divide_unsigned_64
                                                addr_stack @t0, frame.sub_vp
                                                r0 += px_x
                                                mem32[t0 + 0] = r0:32

                                                a5 = mem64[stack + frame.swp_p]
                                                a0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_vp_w]
                                                if a0:32 ~= 0 then
                                                    a0 *= px_w
                                                    a1:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                                                    invoke math.divide_unsigned_64
                                                    if r0 == 0 then
                                                        r0 = 1
                                                    end
                                                else
                                                    r0 = 0
                                                end
                                                addr_stack @t0, frame.sub_vp
                                                mem32[t0 + 8] = r0:32
                                            else
                                                addr_stack @t0, frame.sub_vp
                                                a0 += px_x
                                                mem32[t0 + 0] = a0:32
                                                mem32[t0 + 8] = a2:32
                                            end
                                        else
                                            addr_stack @t0, frame.sub_vp
                                            a0 += px_x
                                            mem32[t0 + 0] = a0:32
                                            mem32[t0 + 8] = a2:32
                                        end

                                        a5 = mem64[stack + frame.swp_p]
                                        a0 = smem32[a5 + pstate.SurfaceSwapSlot.sub_vp_y]
                                        if a0 <s 0 then
                                            a0 = 0
                                        end
                                        a2:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_vp_h]
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                                        if a1:32 ~= 0 then
                                            if px_h:32 ~= a1:32 then
                                                a0 *= px_h
                                                invoke math.divide_unsigned_64
                                                addr_stack @t0, frame.sub_vp
                                                r0 += px_y
                                                mem32[t0 + 4] = r0:32

                                                a5 = mem64[stack + frame.swp_p]
                                                a0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_vp_h]
                                                if a0:32 ~= 0 then
                                                    a0 *= px_h
                                                    a1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                                                    invoke math.divide_unsigned_64
                                                    if r0 == 0 then
                                                        r0 = 1
                                                    end
                                                else
                                                    r0 = 0
                                                end
                                                addr_stack @t0, frame.sub_vp
                                                mem32[t0 + 12] = r0:32
                                            else
                                                addr_stack @t0, frame.sub_vp
                                                a0 += px_y
                                                mem32[t0 + 4] = a0:32
                                                mem32[t0 + 12] = a2:32
                                            end
                                        else
                                            addr_stack @t0, frame.sub_vp
                                            a0 += px_y
                                            mem32[t0 + 4] = a0:32
                                            mem32[t0 + 12] = a2:32
                                        end

                                        // Sample latest presented slot (sub_queued_slot if >= 0 else sub_act_slot_idx)
                                        a5 = mem64[stack + frame.swp_p]
                                        t0 = mem64[a5 + pstate.SurfaceSwapSlot.sub_va]
                                        t1 = smem8[a5 + pstate.SurfaceSwapSlot.sub_queued_slot]
                                        if t1 <s 0 then
                                            t1:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_act_slot_idx]
                                        end
                                        a0 = mem64[a5 + pstate.SurfaceSwapSlot.sub_slot_stride]
                                        t1 *= a0
                                        t0 += t1

                                        a2:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_pixel_fmt]
                                        if a2:32 >=u proto.PIXEL_RGBA8888 then
                                            // Reuse frame.bl_spec storage (48 B == SwapBlitSpec.SIZE!)
                                            addr_stack @a1, frame.bl_spec
                                            mem64[a1 + SwapBlitSpec.src_pixels] = t0
                                            t0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_width]
                                            mem32[a1 + SwapBlitSpec.src_width] = t0:32
                                            t0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_height]
                                            mem32[a1 + SwapBlitSpec.src_height] = t0:32
                                            t0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_stride_bytes]
                                            mem32[a1 + SwapBlitSpec.src_stride_bytes] = t0:32
                                            mem32[a1 + SwapBlitSpec.pixel_fmt] = a2:32
                                            addr_stack @a4, frame.sub_vp
                                            t0:32 = mem32[a4 + 0]
                                            mem32[a1 + SwapBlitSpec.dst_x] = t0:32
                                            t0:32 = mem32[a4 + 4]
                                            mem32[a1 + SwapBlitSpec.dst_y] = t0:32
                                            t0:32 = mem32[a4 + 8]
                                            mem32[a1 + SwapBlitSpec.dst_width] = t0:32
                                            t0:32 = mem32[a4 + 12]
                                            mem32[a1 + SwapBlitSpec.dst_height] = t0:32
                                            t0 = mem64[stack + frame.win_alpha]
                                            mem32[a1 + SwapBlitSpec.alpha_u8] = t0:32
                                            t0 = 0
                                            mem32[a1 + SwapBlitSpec._pad] = t0:32
                                            a0 := dst_s
                                            invoke blit_swapchain_surface
                                        else
                                            addr_stack @a1, frame.bl_spec
                                            mem64[a1 + surface.RetinaBlitSpec.src_pixels] = t0
                                            t0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_width]
                                            mem32[a1 + surface.RetinaBlitSpec.src_width] = t0:32
                                            t1:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_height]
                                            mem32[a1 + surface.RetinaBlitSpec.src_height] = t1:32
                                            a0:32 = mem32[a5 + pstate.SurfaceSwapSlot.sub_stride_bytes]
                                            a0 >>= 2
                                            mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = a0:32
                                            addr_stack @a4, frame.sub_vp
                                            a0:32 = mem32[a4 + 0]
                                            mem32[a1 + surface.RetinaBlitSpec.dst_x] = a0:32
                                            a0:32 = mem32[a4 + 4]
                                            mem32[a1 + surface.RetinaBlitSpec.dst_y] = a0:32
                                            a3:32 = mem32[a4 + 8]
                                            mem32[a1 + surface.RetinaBlitSpec.dst_width] = a3:32
                                            a4:32 = mem32[a4 + 12]
                                            mem32[a1 + surface.RetinaBlitSpec.dst_height] = a4:32
                                            a0 = 0
                                            mem32[a1 + surface.RetinaBlitSpec.corner_radius] = a0:32
                                            if a2:32 == proto.PIXEL_ARGB8888_PREMUL then
                                                a0 |= surface.BLIT_FLAG_PREMUL
                                            end
                                            if t0:32 ~= a3:32 then
                                                a0 |= surface.BLIT_FLAG_BILINEAR
                                            elseif t1:32 ~= a4:32 then
                                                a0 |= surface.BLIT_FLAG_BILINEAR
                                            end
                                            t0 = mem64[stack + frame.win_alpha]
                                            if t0 <u 255 then
                                                t0 <<= surface.BLIT_ALPHA_SHIFT
                                                a0 |= surface.BLIT_FLAG_GLOBAL_ALPHA
                                                a0 |= t0
                                            end
                                            mem32[a1 + surface.RetinaBlitSpec.flags] = a0:32
                                            t0 = 0
                                            mem32[a1 + surface.RetinaBlitSpec._pad] = t0:32
                                            a0 := dst_s
                                            invoke surface.blit_retina
                                        end

                                        // Restore dst_s's original clip rect
                                        addr_stack @a4, frame.save_clip
                                        a0:32 = mem32[a4 + 0]
                                        a1:32 = mem32[a4 + 4]
                                        a2:32 = mem32[a4 + 8]
                                        a3:32 = mem32[a4 + 12]
                                        mem32[dst_s + blit.BlitSurface.clip_x0] = a0:32
                                        mem32[dst_s + blit.BlitSurface.clip_y0] = a1:32
                                        mem32[dst_s + blit.BlitSurface.clip_x1] = a2:32
                                        mem32[dst_s + blit.BlitSurface.clip_y1] = a3:32
                                    end
                                end
                            end
                        end
                    end
                end

                // 3. Blit active surface buffer via surface.blit_retina (or blit_swapchain_surface for RGBA8/BGRA8/RGBA16F)
                addr_stack @a1, frame.bl_spec
                t0 = mem64[slotp + pstate.SurfaceSlot.act_va]
                t1:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                if t1 ~= 0 then
                    a0 = mem64[slotp + pstate.SurfaceSlot.act_slot_stride]
                    t1 *= a0
                    t0 += t1
                end
                // Extended 3D pixel formats (RGBA8888 / BGRA8888 / RGBA16F)
                a0:32 = mem32[slotp + pstate.SurfaceSlot.act_pixel_fmt]
                if a0:32 >=u proto.PIXEL_RGBA8888 then
                    mem64[a1 + SwapBlitSpec.src_pixels] = t0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                    mem32[a1 + SwapBlitSpec.src_width] = t0:32
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                    mem32[a1 + SwapBlitSpec.src_height] = t0:32
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.act_stride_bytes]
                    mem32[a1 + SwapBlitSpec.src_stride_bytes] = t0:32
                    mem32[a1 + SwapBlitSpec.pixel_fmt] = a0:32
                    mem32[a1 + SwapBlitSpec.dst_x] = px_x:32
                    mem32[a1 + SwapBlitSpec.dst_y] = px_y:32
                    mem32[a1 + SwapBlitSpec.dst_width] = px_w:32
                    mem32[a1 + SwapBlitSpec.dst_height] = px_h:32
                    t0 = mem64[stack + frame.win_alpha]
                    mem32[a1 + SwapBlitSpec.alpha_u8] = t0:32
                    t0 = 0
                    mem32[a1 + SwapBlitSpec._pad] = t0:32
                    a0 := dst_s
                    invoke blit_swapchain_surface
                    goto .after_main_blit
                end
                // Apply bottom-aligned / centered source crop offset for ANCHOR_BOTTOM panels if needed
                a2 = mem64[stack + frame.pan_src_y]
                if a2 ~= 0 then
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.act_stride_bytes]
                    a2 *= a3
                    t0 += a2
                end
                a2 = mem64[stack + frame.pan_src_x]
                if a2 ~= 0 then
                    a2 <<= 2
                    t0 += a2
                end
                mem64[a1 + surface.RetinaBlitSpec.src_pixels] = t0
                t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                t1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                // Never stretch a ROLE_PANEL buffer when panel resizes before MSG_PRESENT
                // (px_w/px_h were already clamped <= act_width/act_height before shadow & blur)
                a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                if a0:32 == proto.ROLE_PANEL then
                    t0:32 := px_w:32
                    t1:32 := px_h:32
                end
                mem32[a1 + surface.RetinaBlitSpec.src_width] = t0:32
                mem32[a1 + surface.RetinaBlitSpec.src_height] = t1:32
                a0:32 = mem32[slotp + pstate.SurfaceSlot.act_stride_bytes]
                a0 >>= 2
                mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = a0:32
                mem32[a1 + surface.RetinaBlitSpec.dst_x] = px_x:32
                mem32[a1 + surface.RetinaBlitSpec.dst_y] = px_y:32
                mem32[a1 + surface.RetinaBlitSpec.dst_width] = px_w:32
                mem32[a1 + surface.RetinaBlitSpec.dst_height] = px_h:32
                a0 = mem64[stack + frame.rad_px]
                mem32[a1 + surface.RetinaBlitSpec.corner_radius] = a0:32

                // Build blit flags: BLIT_FLAG_PREMUL + BLIT_FLAG_BILINEAR when scaling/morphing + BLIT_FLAG_GLOBAL_ALPHA when fading
                a2 = 0
                a0 = mem64[stack + frame.sflags]
                a0 &= proto.FLAG_PREMUL_ALPHA
                if a0 ~= 0 then
                    a2 |= surface.BLIT_FLAG_PREMUL
                else
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.act_pixel_fmt]
                    if a0:32 == proto.PIXEL_ARGB8888_PREMUL then
                        a2 |= surface.BLIT_FLAG_PREMUL
                    end
                end
                if t0:32 ~= px_w:32 then
                    a2 |= surface.BLIT_FLAG_BILINEAR
                elseif t1:32 ~= px_h:32 then
                    a2 |= surface.BLIT_FLAG_BILINEAR
                else
                    a0 = mem64[stack + frame.geom_act]
                    if a0 ~= 0 then
                        a2 |= surface.BLIT_FLAG_BILINEAR
                    end
                end
                a0 = mem64[stack + frame.win_alpha]
                if a0 <u 255 then
                    a0 <<= surface.BLIT_ALPHA_SHIFT
                    a2 |= surface.BLIT_FLAG_GLOBAL_ALPHA
                    a2 |= a0
                end
                mem32[a1 + surface.RetinaBlitSpec.flags] = a2:32
                a0 = 0
                mem32[a1 + surface.RetinaBlitSpec._pad] = a0:32

                a0 := dst_s
                invoke surface.blit_retina

            .after_main_blit:
                // 4. Yosemite-calibrated 1px outer hairline border (+ whisper inner light rim in Dark Mode)
                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                a2 = 0
                if t0:32 == proto.ROLE_WINDOW then
                    a2 = 1
                elseif t0:32 == proto.ROLE_DIALOG then
                    a2 = 1
                end
                if a2 ~= 0 then
                    // Borderless glass: skip outer window hairline when FLAG_BACKDROP_BLUR or FLAG_NO_SHADOW is set
                    t0 = mem64[stack + frame.sflags]
                    movi @t1, proto.FLAG_NO_SHADOW | proto.FLAG_BACKDROP_BLUR
                    t0 &= t1
                    if t0 == 0 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        movi @t1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                        t0 &= t1
                        if t0 == 0 then
                            addr_stack @a1, frame.box_spec
                            mem32[a1 + surface.CornerBoxSpec.x] = px_x:32
                            mem32[a1 + surface.CornerBoxSpec.y] = px_y:32
                            mem32[a1 + surface.CornerBoxSpec.width] = px_w:32
                            mem32[a1 + surface.CornerBoxSpec.height] = px_h:32
                            t0 = mem64[stack + frame.rad_px]
                            mem32[a1 + surface.CornerBoxSpec.radius_tl] = t0:32
                            mem32[a1 + surface.CornerBoxSpec.radius_tr] = t0:32
                            mem32[a1 + surface.CornerBoxSpec.radius_br] = t0:32
                            mem32[a1 + surface.CornerBoxSpec.radius_bl] = t0:32
                            t0 = 0
                            mem32[a1 + surface.CornerBoxSpec.fill_top_argb] = t0:32
                            mem32[a1 + surface.CornerBoxSpec.fill_bottom_argb] = t0:32
                            mem32[a1 + surface.CornerBoxSpec.inner_highlight_argb] = t0:32
                            t0 = 1
                            mem32[a1 + surface.CornerBoxSpec.border_width_px] = t0:32
                            t0 = surface.BORDER_SIDE_ALL
                            mem32[a1 + surface.CornerBoxSpec.border_sides_mask] = t0:32

                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.theme]
                            if t1:32 == color.THEME_DARK then
                                // Calm dark outer seam + whisper macOS-style translucent inner light rim
                                movi @a0, 0x0CB0B0B0
                                a1 = mem64[stack + frame.win_alpha]
                                if a1 <u 255 then
                                    invoke color.scale_alpha
                                    a0 := r0
                                end
                                addr_stack @a1, frame.box_spec
                                mem32[a1 + surface.CornerBoxSpec.inner_highlight_argb] = a0:32
                                movi @t0, surface.BORDER_SIDE_ALL | surface.BOX_FLAG_OUTSET_BEVEL | (1 << surface.BOX_BEVEL_WIDTH_SHIFT)
                                mem32[a1 + surface.CornerBoxSpec.border_sides_mask] = t0:32

                                movi @a0, 0x5C000000
                            else
                                a0 = 0x42
                                a1 = 0x58
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.shadow_focus_q16]
                                invoke motion.lerp_i32
                                a0 := r0
                                a0 <<= 24
                            end
                            a1 = mem64[stack + frame.win_alpha]
                            if a1 <u 255 then
                                invoke color.scale_alpha
                                a0 := r0
                            end
                            addr_stack @a1, frame.box_spec
                            mem32[a1 + surface.CornerBoxSpec.border_argb] = a0:32
                            a0 := dst_s
                            invoke surface.draw_bordered_box_ex
                        end
                    end
                end
            .done:
            end
            ret
        end

    // ov_scrim_cb(y0, y1, worker_id, ctx_ptr:*OvScrimCtx) -> ret0 = 0
    // Bakes settled 0xC40B1018 linear-light overview scrim over scanlines [y0..y1) of overview_blur_va.
    align 4
    ov_scrim_cb:
        do
            let y0 @ abi.s0, y1 @ abi.s1, ctxp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0

            if a1 <=u a0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(surf: u8[blit.BlitSurface.SIZE], box_spec: u8[surface.RoundedBoxSpec.SIZE]), align 16
                y0 := a0
                y1 := a1
                ctxp := a3

                addr_stack @a0, frame.surf
                a1 = mem64[ctxp + OvScrimCtx.pixels]
                a2:32 = mem32[ctxp + OvScrimCtx.sw]
                a3:32 = mem32[ctxp + OvScrimCtx.sh]
                a4 := a2
                invoke blit.surface_init

                addr_stack @a0, frame.surf
                a1 = 0
                a2 := y0
                a3:32 = mem32[ctxp + OvScrimCtx.sw]
                a4 := y1
                invoke blit.set_clip

                addr_stack @a1, frame.box_spec
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.y] = y0:32
                a2:32 = mem32[ctxp + OvScrimCtx.sw]
                mem32[a1 + surface.RoundedBoxSpec.width] = a2:32
                a2 := y1
                a2 -= y0
                mem32[a1 + surface.RoundedBoxSpec.height] = a2:32
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                movi @a5, 0xC40B1018
                mem32[a1 + surface.RoundedBoxSpec.fill_top] = a5:32
                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = a5:32
                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                addr_stack @a0, frame.surf
                invoke surface.draw_rounded_box

                r0 = 0
            end
            ret
        end

    // prepare_overview_phase1(rx, ry, rw, rh) — Phase 1 (Main Thread, sequential):
    // Builds cached overview_blur_va (via parallel_blur_backdrop + parallel scrim), collects active-workspace
    // windows into z_order_list, computes grid & writes SurfaceSlot.overview_x/y/w/h once, populates ov_plan.
    align 4
    prepare_overview_phase1:
        do
            let cnt @ abi.s0, cols @ abi.s1, rows @ abi.s2, idx @ abi.s3, slotp @ abi.s4, act_ws @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sw: u64, sh: u64, gx: u64, gy: u64, cw: u64, ch: u64, tx: u64, ty: u64, tw: u64, th: u64, scrim_ctx: u8[OvScrimCtx.SIZE]), align 16
                addr @t0, ov_plan
                mem32[t0 + OverviewPlan.rx] = a0:32
                mem32[t0 + OverviewPlan.ry] = a1:32
                mem32[t0 + OverviewPlan.rw] = a2:32
                mem32[t0 + OverviewPlan.rh] = a3:32
                t1 = 0
                mem32[t0 + OverviewPlan.win_cnt] = t1:32
                mem32[t0 + OverviewPlan.cached_ok] = t1:32

                addr @t1, pstate.comp
                a0:32 = mem32[t1 + pstate.CompositorState.screen_w]
                a1:32 = mem32[t1 + pstate.CompositorState.screen_h]
                act_ws:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                a2:32 = mem32[t1 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sw] = a0
                mem64[stack + frame.sh] = a1
                mem32[t0 + OverviewPlan.sw] = a0:32
                mem32[t0 + OverviewPlan.sh] = a1:32
                mem32[t0 + OverviewPlan.sc_q] = a2:32

                a0 = smem32[t1 + pstate.CompositorState.overview_hover_slot]
                if a0 <s 0 then
                    a0 = smem32[t1 + pstate.CompositorState.focused_slot]
                end
                mem32[t0 + OverviewPlan.hover_s] = a0:32

                a0:32 = mem32[t1 + pstate.CompositorState.prev_accent]
                a1:32 = mem32[t1 + pstate.CompositorState.accent]
                a2 = color.SHADE_500
                a3:32 = mem32[t1 + pstate.CompositorState.accent_fade_q16]
                invoke color.lerp_accent_shade
                addr @t0, ov_plan
                mem32[t0 + OverviewPlan.acc_c] = r0:32

                // 1. Ensure cached overview_blur_va (r=10 parallel blur + parallel 0xC40B1018 scrim)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_fade_u8]
                if t1:32 >=u 255 then
                    a0 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                    a1 = mem64[t0 + pstate.CompositorState.wallpaper_bytes]
                    if a0 ~= 0 then
                        if a1 ~= 0 then
                            a2 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                            a3 = mem64[t0 + pstate.CompositorState.overview_blur_bytes]
                            if a2 == 0 then
                                goto .alloc_ov_blur
                            elseif a3 ~= a1 then
                            .alloc_ov_blur:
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
                                    t1 = pstate.OVERVIEW_BLUR_INVALID
                                    mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                                end
                                addr @t0, pstate.comp
                            end

                            a2 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                            if a2 ~= 0 then
                                t1:32 = mem32[t0 + pstate.CompositorState.overview_blur_valid]
                                if t1:32 ~= pstate.OVERVIEW_BLUR_OVERVIEW then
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
                                    a4 = 10
                                    invoke pstate.parallel_blur_backdrop

                                    // Bake settled 0xC40B1018 linear-light scrim in parallel horizontal bands
                                    addr @t0, pstate.comp
                                    addr_stack @t1, frame.scrim_ctx
                                    a0 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                                    mem64[t1 + OvScrimCtx.pixels] = a0
                                    a0 = mem64[stack + frame.sw]
                                    mem32[t1 + OvScrimCtx.sw] = a0:32
                                    a1 = mem64[stack + frame.sh]
                                    mem32[t1 + OvScrimCtx.sh] = a1:32

                                    invoke pstate.should_parallel_bands
                                    if r0 ~= 0 then
                                        addr @a0, pstate.porygon_pool
                                        a1 = mem64[stack + frame.sh]
                                        addr @a2, ov_scrim_cb
                                        addr_stack @a3, frame.scrim_ctx
                                        invoke workers.parallel_for
                                    else
                                        a0 = 0
                                        a1 = mem64[stack + frame.sh]
                                        a2 = 0
                                        addr_stack @a3, frame.scrim_ctx
                                        invoke ov_scrim_cb
                                    end

                                    addr @t0, pstate.comp
                                    t1 = pstate.OVERVIEW_BLUR_OVERVIEW
                                    mem32[t0 + pstate.CompositorState.overview_blur_valid] = t1:32
                                end

                                addr @t0, ov_plan
                                t1 = 1
                                mem32[t0 + OverviewPlan.cached_ok] = t1:32
                            end
                        end
                    end
                end

                // 2. Collect open ROLE_WINDOW surfaces on active workspace into z_order_list & clear overview hit-rects
                cnt = 0
                idx = 0
                while idx <u pstate.MAX_SURFACES do
                    a0 := idx
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0 = 0
                    mem32[slotp + pstate.SurfaceSlot.overview_w] = t0:32
                    mem32[slotp + pstate.SurfaceSlot.overview_h] = t0:32
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                                if t0:32 == act_ws:32 then
                                    addr @t0, z_order_list
                                    mem32[t0 + cnt * 4] = idx:32
                                    cnt += 1
                                end
                            end
                        end
                    end
                    idx += 1
                end

                addr @t0, ov_plan
                mem32[t0 + OverviewPlan.win_cnt] = cnt:32

                // 3. Compute overview grid & write SurfaceSlot.overview_x/y/w/h ONCE on main thread!
                if cnt ~= 0 then
                    if cnt <=u 1 then
                        cols = 1
                    elseif cnt <=u 4 then
                        cols = 2
                    elseif cnt <=u 9 then
                        cols = 3
                    else
                        cols = 4
                    end
                    a0 := cnt
                    a0 += cols
                    a0 -= 1
                    a1 := cols
                    invoke math.divide_unsigned_64
                    rows := r0

                    a0 = mem64[stack + frame.sw]
                    a1 = 10
                    invoke math.divide_unsigned_64
                    t0 := r0
                    mem64[stack + frame.gx] = t0
                    a0 = mem64[stack + frame.sw]
                    t0 <<= 1
                    a0 -= t0
                    a1 := cols
                    invoke math.divide_unsigned_64
                    mem64[stack + frame.cw] = r0

                    a0 = mem64[stack + frame.sh]
                    a1 = 10
                    invoke math.divide_unsigned_64
                    mem64[stack + frame.gy] = r0
                    a0 = mem64[stack + frame.sh]
                    t0 = 7
                    a0 *= t0
                    a1 = 10
                    invoke math.divide_unsigned_64
                    a0 := r0
                    a1 := rows
                    invoke math.divide_unsigned_64
                    mem64[stack + frame.ch] = r0

                    idx = 0
                    while idx <u cnt do
                        addr @t0, z_order_list
                        a0:32 = mem32[t0 + idx * 4]
                        invoke pstate.slot_ptr
                        slotp := r0

                        a0 := idx
                        a1 := cols
                        invoke math.divide_unsigned_64
                        a2 := r0
                        t0 := a2
                        t0 *= cols
                        t1 := idx
                        t1 -= t0

                        a0 = mem64[stack + frame.cw]
                        a0 *= t1
                        a1 = mem64[stack + frame.gx]
                        a0 += a1
                        a0 += 20
                        mem64[stack + frame.tx] = a0

                        a0 = mem64[stack + frame.ch]
                        a0 *= a2
                        a1 = mem64[stack + frame.gy]
                        a0 += a1
                        a0 += 20
                        mem64[stack + frame.ty] = a0

                        a0 = mem64[stack + frame.cw]
                        if a0 >u 40 then
                            a0 -= 40
                        end
                        a1 = mem64[stack + frame.ch]
                        if a1 >u 40 then
                            a1 -= 40
                        end
                        t0 = mem64[stack + frame.sw]
                        t1 = 6
                        t0 *= t1
                        t0 >>= 3
                        if a0 >u t0 then
                            a0 := t0
                        end
                        t0 = mem64[stack + frame.sh]
                        t1 = 5
                        t0 *= t1
                        t0 >>= 3
                        if a1 >u t0 then
                            a1 := t0
                        end

                        t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                        if t0 == 0 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        end
                        if t0 == 0 then
                            t0 = 320
                        end
                        if t1 == 0 then
                            t1 = 240
                        end

                        a2 := a0
                        a2 *= t1
                        a3 := a1
                        a3 *= t0
                        if a2 <=u a3 then
                            mem64[stack + frame.tw] = a0
                            a0 := a2
                            a1 := t0
                            invoke math.divide_unsigned_64
                            if r0 == 0 then
                                r0 = 1
                            end
                            mem64[stack + frame.th] = r0
                        else
                            mem64[stack + frame.th] = a1
                            a0 := a3
                            a1 := t1
                            invoke math.divide_unsigned_64
                            if r0 == 0 then
                                r0 = 1
                            end
                            mem64[stack + frame.tw] = r0
                        end

                        a0 = mem64[stack + frame.cw]
                        if a0 >u 40 then
                            a0 -= 40
                        end
                        a1 = mem64[stack + frame.tw]
                        if a0 >u a1 then
                            a0 -= a1
                            a0 >>= 1
                            t0 = mem64[stack + frame.tx]
                            t0 += a0
                            mem64[stack + frame.tx] = t0
                        end
                        a0 = mem64[stack + frame.ch]
                        if a0 >u 40 then
                            a0 -= 40
                        end
                        a1 = mem64[stack + frame.th]
                        if a0 >u a1 then
                            a0 -= a1
                            a0 >>= 1
                            t0 = mem64[stack + frame.ty]
                            t0 += a0
                            mem64[stack + frame.ty] = t0
                        end

                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.overview_anim_q16]
                        movi @t1, math.SCALE_ONE
                        if a0:32 <u t1:32 then
                            movi @t0, 5243
                            a0 *= t0
                            a0 >>= 16
                            movi @t0, 70779
                            t0 -= a0
                            a1 = mem64[stack + frame.tw]
                            a2 := a1
                            a2 *= t0
                            a2 >>= 16
                            if a2 == 0 then
                                a2 = 1
                            end
                            a3 = mem64[stack + frame.th]
                            a4 := a3
                            a4 *= t0
                            a4 >>= 16
                            if a4 == 0 then
                                a4 = 1
                            end
                            if a2 >u a1 then
                                t0 := a2
                                t0 -= a1
                                t0 >>= 1
                                t1 = mem64[stack + frame.tx]
                                if t1 >=u t0 then
                                    t1 -= t0
                                else
                                    t1 = 0
                                end
                                mem64[stack + frame.tx] = t1
                            end
                            if a4 >u a3 then
                                t0 := a4
                                t0 -= a3
                                t0 >>= 1
                                t1 = mem64[stack + frame.ty]
                                if t1 >=u t0 then
                                    t1 -= t0
                                else
                                    t1 = 0
                                end
                                mem64[stack + frame.ty] = t1
                            end
                            mem64[stack + frame.tw] = a2
                            mem64[stack + frame.th] = a4
                        end

                        t0 = mem64[stack + frame.tx]
                        mem32[slotp + pstate.SurfaceSlot.overview_x] = t0:32
                        t0 = mem64[stack + frame.ty]
                        mem32[slotp + pstate.SurfaceSlot.overview_y] = t0:32
                        t0 = mem64[stack + frame.tw]
                        mem32[slotp + pstate.SurfaceSlot.overview_w] = t0:32
                        t0 = mem64[stack + frame.th]
                        mem32[slotp + pstate.SurfaceSlot.overview_h] = t0:32

                        idx += 1
                    end
                end
            end
            ret
        end

    // overview_draw_cards_in_band(dst_s:*BlitSurface, ov_p:*const OverviewPlan)
    // 100% re-entrant Phase 2 worker helper: reads precomputed SurfaceSlot.overview_x/y/w/h and renders
    // window thumbnail shadows, hover rings, blit_retina thumbnails, and close pills clipped to dst_s!
    align 4
    overview_draw_cards_in_band:
        do
            let dst_s @ abi.s0, ovp @ abi.s1, idx @ abi.s2, cnt @ abi.s3, slotp @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tx: u64, ty: u64, tw: u64, th: u64, cur_s: u64, is_hov: u64, close_sz: u64, cross_x0: u64, cross_y0: u64, dot_sz: u64, span: u64, sh_spec: u8[effects.ElevationSpec.SIZE], bl_spec: u8[surface.RetinaBlitSpec.SIZE], box_spec: u8[surface.RoundedBoxSpec.SIZE]), align 16
                dst_s := a0
                ovp := a1
                cnt:32 = mem32[ovp + OverviewPlan.win_cnt]
                sc_q:32 = mem32[ovp + OverviewPlan.sc_q]

                idx = 0
                while idx <u cnt do
                    addr @t0, z_order_list
                    a0:32 = mem32[t0 + idx * 4]
                    mem64[stack + frame.cur_s] = a0
                    invoke pstate.slot_ptr
                    slotp := r0

                    t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_x]
                    mem64[stack + frame.tx] = t0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_y]
                    mem64[stack + frame.ty] = t0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                    mem64[stack + frame.tw] = t0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                    mem64[stack + frame.th] = t0

                    // Per-card clip quick-reject (accounting for -8pt close pill, 16px shadow, 2px hover ring)
                    a0 = 8
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    a4 := r0
                    a4 += 2
                    if a4 <u 18 then
                        a4 = 18
                    end
                    a0 = mem64[stack + frame.tx]
                    a0 -= a4
                    a1 = mem64[stack + frame.ty]
                    a1 -= a4
                    a2 = mem64[stack + frame.tx]
                    t0 = mem64[stack + frame.tw]
                    a2 += t0
                    a2 += 18
                    a3 = mem64[stack + frame.ty]
                    t0 = mem64[stack + frame.th]
                    a3 += t0
                    a3 += 24
                    t0 = smem32[dst_s + blit.BlitSurface.clip_x0]
                    t1 = smem32[dst_s + blit.BlitSurface.clip_x1]
                    if a2 <=s t0 then
                        goto .next_ov_card
                    end
                    if a0 >=s t1 then
                        goto .next_ov_card
                    end
                    t0 = smem32[dst_s + blit.BlitSurface.clip_y0]
                    t1 = smem32[dst_s + blit.BlitSurface.clip_y1]
                    if a3 <=s t0 then
                        goto .next_ov_card
                    end
                    if a1 >=s t1 then
                        goto .next_ov_card
                    end

                    // 1. Canonical two-layer elevation shadow behind thumbnail
                    addr_stack @a1, frame.sh_spec
                    t0 = mem64[stack + frame.tx]
                    mem32[a1 + effects.ElevationSpec.x] = t0:32
                    t0 = mem64[stack + frame.ty]
                    mem32[a1 + effects.ElevationSpec.y] = t0:32
                    t0 = mem64[stack + frame.tw]
                    mem32[a1 + effects.ElevationSpec.width] = t0:32
                    t0 = mem64[stack + frame.th]
                    mem32[a1 + effects.ElevationSpec.height] = t0:32
                    t0 = 8
                    mem32[a1 + effects.ElevationSpec.corner_radius] = t0:32
                    t0 = effects.SHADOW_TIER_POPOVER
                    mem32[a1 + effects.ElevationSpec.tier] = t0:32
                    mem32[a1 + effects.ElevationSpec.scale_q16] = sc_q:32
                    t0 = 255
                    mem32[a1 + effects.ElevationSpec.alpha_u8] = t0:32
                    t0 = 0
                    mem32[a1 + effects.ElevationSpec.focus_q16] = t0:32
                    a0 := dst_s
                    invoke effects.draw_elevation_tier

                    // 2. Hover highlight ring
                    a4 = 0
                    a0 = smem32[ovp + OverviewPlan.hover_s]
                    a1 = mem64[stack + frame.cur_s]
                    if a0 == a1 then
                        a4 = 1
                    end
                    mem64[stack + frame.is_hov] = a4
                    if a4 ~= 0 then
                        addr_stack @a1, frame.box_spec
                        t0 = mem64[stack + frame.tx]
                        if t0 >=u 2 then
                            t0 -= 2
                        end
                        mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                        t0 = mem64[stack + frame.ty]
                        if t0 >=u 2 then
                            t0 -= 2
                        end
                        mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                        t0 = mem64[stack + frame.tw]
                        t0 += 4
                        mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                        t0 = mem64[stack + frame.th]
                        t0 += 4
                        mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                        t0 = 10
                        mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                        t0:32 = mem32[ovp + OverviewPlan.acc_c]
                        mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                        mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                        movi @t0, 0xCCFFFFFF
                        mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                        a0 := dst_s
                        invoke surface.draw_bordered_box
                    end

                    // 3. Blit live thumbnail buffer via surface.blit_retina (bilinear scaled)
                    t0 = mem64[slotp + pstate.SurfaceSlot.act_va]
                    if t0 ~= 0 then
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                        if t1 ~= 0 then
                            a0 = mem64[slotp + pstate.SurfaceSlot.act_slot_stride]
                            t1 *= a0
                            t0 += t1
                        end
                        addr_stack @a1, frame.bl_spec
                        mem64[a1 + surface.RetinaBlitSpec.src_pixels] = t0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                        mem32[a1 + surface.RetinaBlitSpec.src_width] = t0:32
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                        mem32[a1 + surface.RetinaBlitSpec.src_height] = t0:32
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.act_stride_bytes]
                        t0 >>= 2
                        mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = t0:32
                        t0 = mem64[stack + frame.tx]
                        mem32[a1 + surface.RetinaBlitSpec.dst_x] = t0:32
                        t0 = mem64[stack + frame.ty]
                        mem32[a1 + surface.RetinaBlitSpec.dst_y] = t0:32
                        t0 = mem64[stack + frame.tw]
                        mem32[a1 + surface.RetinaBlitSpec.dst_width] = t0:32
                        t0 = mem64[stack + frame.th]
                        mem32[a1 + surface.RetinaBlitSpec.dst_height] = t0:32
                        t0 = 8
                        mem32[a1 + surface.RetinaBlitSpec.corner_radius] = t0:32
                        t0 = surface.BLIT_FLAG_BILINEAR
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                        a0 &= proto.FLAG_PREMUL_ALPHA
                        if a0 ~= 0 then
                            t0 |= surface.BLIT_FLAG_PREMUL
                        else
                            a0:32 = mem32[slotp + pstate.SurfaceSlot.act_pixel_fmt]
                            if a0:32 == proto.PIXEL_ARGB8888_PREMUL then
                                t0 |= surface.BLIT_FLAG_PREMUL
                            end
                        end
                        mem32[a1 + surface.RetinaBlitSpec.flags] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RetinaBlitSpec._pad] = t0:32
                        a0 := dst_s
                        invoke surface.blit_retina
                    end

                    // 4. Hovered/focused card top-left HiDPI red circular close pill (`22pt` at `ox - 8pt, oy - 8pt`)
                    //    (Title pill + FontService label runs in Phase 3 on main thread!)
                    a4 = mem64[stack + frame.is_hov]
                    if a4 ~= 0 then
                        a0 = 22
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.close_sz] = r0

                        a0 = 8
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        t0 := r0

                        a2 = mem64[stack + frame.tx]
                        if a2 >=u t0 then
                            a2 -= t0
                        else
                            a2 = 0
                        end
                        a3 = mem64[stack + frame.ty]
                        if a3 >=u t0 then
                            a3 -= t0
                        else
                            a3 = 0
                        end
                        mem64[stack + frame.cross_x0] = a2
                        mem64[stack + frame.cross_y0] = a3

                        addr_stack @a1, frame.box_spec
                        mem32[a1 + surface.RoundedBoxSpec.x] = a2:32
                        mem32[a1 + surface.RoundedBoxSpec.y] = a3:32
                        t0 = mem64[stack + frame.close_sz]
                        mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                        mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                        t0 >>= 1
                        mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                        movi @t0, 0xFFED5353
                        mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                        movi @t0, 0xFFC6262E
                        mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                        movi @t0, 0xAAFFFFFF
                        mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                        a0 := dst_s
                        invoke surface.draw_bordered_box

                        a0 = 2
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.dot_sz] = r0

                        t0 = mem64[stack + frame.close_sz]
                        t1 := t0
                        t1 <<= 2
                        t1 += t0
                        t1 >>= 4
                        a2 = mem64[stack + frame.cross_x0]
                        a2 += t1
                        mem64[stack + frame.cross_x0] = a2
                        a3 = mem64[stack + frame.cross_y0]
                        a3 += t1
                        mem64[stack + frame.cross_y0] = a3

                        t1 <<= 1
                        t0 -= t1
                        t1 = mem64[stack + frame.dot_sz]
                        if t0 >u t1 then
                            t0 -= t1
                        else
                            t0 = 1
                        end
                        mem64[stack + frame.span] = t0

                        a4 = 0
                        while a4 <=u t0 do
                            mem64[stack + frame.cur_s] = a4
                            addr_stack @a1, frame.box_spec
                            a0 = mem64[stack + frame.cross_x0]
                            a0 += a4
                            mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                            a0 = mem64[stack + frame.cross_y0]
                            a0 += a4
                            mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                            t1 = mem64[stack + frame.dot_sz]
                            mem32[a1 + surface.RoundedBoxSpec.width] = t1:32
                            mem32[a1 + surface.RoundedBoxSpec.height] = t1:32
                            t1 = 0
                            mem32[a1 + surface.RoundedBoxSpec.radius_px] = t1:32
                            mem32[a1 + surface.RoundedBoxSpec._pad] = t1:32
                            movi @t1, 0xFFFFFFFF
                            mem32[a1 + surface.RoundedBoxSpec.fill_top] = t1:32
                            mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t1:32
                            t1 = 0
                            mem32[a1 + surface.RoundedBoxSpec.border_color] = t1:32
                            mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t1:32
                            a0 := dst_s
                            invoke surface.draw_rounded_box

                            addr_stack @a1, frame.box_spec
                            t1 = mem64[stack + frame.cur_s]
                            a0 = mem64[stack + frame.cross_x0]
                            a2 = mem64[stack + frame.span]
                            a0 += a2
                            a0 -= t1
                            mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                            a0 = mem64[stack + frame.cross_y0]
                            a0 += t1
                            mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                            a0 := dst_s
                            invoke surface.draw_rounded_box

                            a4 = mem64[stack + frame.cur_s]
                            a4 += 1
                            t0 = mem64[stack + frame.span]
                        end
                    end

                .next_ov_card:
                    idx += 1
                end
            end
            ret
        end

    // overview_band_cb(y0_rel, y1_rel, worker_id, ov_plan_ptr) -> ret0 = 0
    // Phase 2 parallel horizontal band worker for Multitasking View (when overview_blur_va is valid).
    align 4
    overview_band_cb:
        do
            let ovp @ abi.s0, rx @ abi.s1, by0 @ abi.s2, rw @ abi.s3, band_h @ abi.s4, y_cur @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <=u a0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(by1: u64, sw: u64, surf: u8[blit.BlitSurface.SIZE], xf_spec: u8[surface.CrossfadeRectSpec.SIZE]), align 16
                ovp := a3
                rx = smem32[ovp + OverviewPlan.rx]
                rw:32 = mem32[ovp + OverviewPlan.rw]
                by0 = smem32[ovp + OverviewPlan.ry]
                by0 += a0
                band_h := a1
                band_h -= a0
                t0 := by0
                t0 += band_h
                mem64[stack + frame.by1] = t0

                t0:32 = mem32[ovp + OverviewPlan.sw]
                mem64[stack + frame.sw] = t0

                // Init stack-local BlitSurface clipped to [rx, by0, rx + rw, by1)
                addr @t1, pstate.comp
                addr_stack @a0, frame.surf
                a1 = mem64[t1 + pstate.CompositorState.scanout_va]
                a2 := t0
                a3:32 = mem32[ovp + OverviewPlan.sh]
                a4 := t0
                invoke blit.surface_init

                addr_stack @a0, frame.surf
                a1 := rx
                a2 := by0
                a3 := rx
                a3 += rw
                a4 = mem64[stack + frame.by1]
                invoke blit.set_clip

                // 1. Copy or crossfade cached overview_blur_va into scanout_va for [rx, by0, rw, bh)
                addr @t0, pstate.comp
                a4:32 = mem32[t0 + pstate.CompositorState.overview_anim_q16]
                movi @t1, math.SCALE_ONE
                if a4:32 <u t1:32 then
                    t1 = 255
                    a4 *= t1
                    movi @t1, 32768
                    a4 += t1
                    a4 >>= 16
                    addr_stack @a1, frame.xf_spec
                    a2 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                    mem64[a1 + surface.CrossfadeRectSpec.prev_pixels] = a2
                    a2 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                    mem64[a1 + surface.CrossfadeRectSpec.next_pixels] = a2
                    a2 = mem64[stack + frame.sw]
                    mem32[a1 + surface.CrossfadeRectSpec.src_stride_px] = a2:32
                    mem32[a1 + surface.CrossfadeRectSpec.x] = rx:32
                    mem32[a1 + surface.CrossfadeRectSpec.y] = by0:32
                    mem32[a1 + surface.CrossfadeRectSpec.width] = rw:32
                    mem32[a1 + surface.CrossfadeRectSpec.height] = band_h:32
                    mem32[a1 + surface.CrossfadeRectSpec.alpha_u8] = a4:32
                    t0 = 0
                    mem64[a1 + surface.CrossfadeRectSpec._pad] = t0
                    addr_stack @a0, frame.surf
                    invoke surface.crossfade_xrgb_rect
                else
                    // Fast single mem.copy when full-width band (rx == 0 && rw == sw)
                    t1 = mem64[stack + frame.sw]
                    if rx == 0 then
                        if rw == t1 then
                            a2 := by0
                            a2 *= t1
                            a2 <<= 2
                            a0 = mem64[t0 + pstate.CompositorState.scanout_va]
                            a0 += a2
                            a1 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                            a1 += a2
                            a2 := band_h
                            a2 *= t1
                            a2 <<= 2
                            invoke mem.copy
                            goto .draw_cards
                        end
                    end

                    // Partial-width band row-by-row copy
                    y_cur := by0
                    a3 = mem64[stack + frame.by1]
                    while y_cur <s a3 do
                        t1 = mem64[stack + frame.sw]
                        t0 := y_cur
                        t0 *= t1
                        t0 += rx
                        t0 <<= 2
                        addr @t1, pstate.comp
                        a0 = mem64[t1 + pstate.CompositorState.scanout_va]
                        a0 += t0
                        a1 = mem64[t1 + pstate.CompositorState.overview_blur_va]
                        a1 += t0
                        a2 := rw
                        a2 <<= 2
                        invoke mem.copy
                        y_cur += 1
                        a3 = mem64[stack + frame.by1]
                    end
                end

            .draw_cards:
                addr_stack @a0, frame.surf
                a1 := ovp
                invoke overview_draw_cards_in_band

                r0 = 0
            end
            ret
        end

    // render_overview_phase3(dst_s:*BlitSurface) — Phase 3 (Main Thread, sequential after barrier):
    // 1. Hovered card title pill + draw_label_centered (porygon_font_svc) — BEFORE workspace strip!
    // 2. Gala miniature workspace thumbnail cards (108x68 pt) + `+` Add Workspace card!
    align 4
    render_overview_phase3:
        do
            let dst_s @ abi.s0, cols @ abi.s1, idx @ abi.s2, slotp @ abi.s3, sc_q @ abi.s4, act_ws @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sw: u64, sh: u64, acc_c: u64, cur_s: u64, gx: u64, gy: u64, tx: u64, ty: u64, tw: u64, th: u64, ws_cw: u64, ws_ch: u64, ws_gap: u64, ws_addw: u64, aux0: u64, aux1: u64, aux2: u64, aux3: u64, sv_cx0: u64, sv_cx1: u64, bl_spec: u8[surface.RetinaBlitSpec.SIZE], box_spec: u8[surface.RoundedBoxSpec.SIZE]), align 16
                dst_s := a0
                addr @t0, ov_plan
                a0:32 = mem32[t0 + OverviewPlan.sw]
                mem64[stack + frame.sw] = a0
                a0:32 = mem32[t0 + OverviewPlan.sh]
                mem64[stack + frame.sh] = a0
                sc_q:32 = mem32[t0 + OverviewPlan.sc_q]
                a0:32 = mem32[t0 + OverviewPlan.acc_c]
                mem64[stack + frame.acc_c] = a0
                addr @t1, pstate.comp
                act_ws:32 = mem32[t1 + pstate.CompositorState.active_workspace]

                // 1. Hovered/focused card dark bottom title pill + FontService label (strictly BEFORE workspace strip!)
                a0 = smem32[t0 + OverviewPlan.hover_s]
                if a0 >=s 0 then
                    if a0 <s pstate.MAX_SURFACES then
                        invoke pstate.slot_ptr
                        slotp := r0
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                        a3:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                        if a2:32 >u 32 then
                            if a3:32 >u 0 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_x]
                                mem64[stack + frame.tx] = t0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_y]
                                mem64[stack + frame.ty] = t0
                                mem64[stack + frame.tw] = a2
                                mem64[stack + frame.th] = a3

                                a0 = 22
                                a1 := sc_q
                                invoke math.scale_q16_min1
                                mem64[stack + frame.aux1] = r0          // pill_h

                                a0 = 200
                                a1 := sc_q
                                invoke math.scale_q16_min1
                                a5 := r0                                // max_pill_w

                                a2 = mem64[stack + frame.tw]
                                a2 -= 24
                                if a2 >u a5 then
                                    a2 := a5
                                end
                                t0 = mem64[stack + frame.tw]
                                t0 -= a2
                                t0 >>= 1
                                t1 = mem64[stack + frame.tx]
                                t0 += t1                                // pill_x
                                mem64[stack + frame.aux2] = t0
                                mem64[stack + frame.aux3] = a2          // pill_w

                                a3 = mem64[stack + frame.ty]
                                t1 = mem64[stack + frame.th]
                                a3 += t1
                                t1 = mem64[stack + frame.aux1]
                                t1 += 8
                                if a3 >u t1 then
                                    a3 -= t1
                                end                                     // pill_y
                                mem64[stack + frame.ws_cw] = a3

                                addr_stack @a1, frame.box_spec
                                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                                mem32[a1 + surface.RoundedBoxSpec.y] = a3:32
                                mem32[a1 + surface.RoundedBoxSpec.width] = a2:32
                                t0 = mem64[stack + frame.aux1]
                                mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                                t0 >>= 1
                                mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                                t0 = 0
                                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                                movi @t0, 0xD812161E
                                mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                                movi @t0, 0x2EFFFFFF
                                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                                t0 = 0
                                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                                a0 := dst_s
                                invoke surface.draw_bordered_box

                                a4:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                if a4 >u 0 then
                                    a0 = 6
                                    a1 := sc_q
                                    invoke math.scale_q16_min1
                                    a2 = mem64[stack + frame.aux2]
                                    a3 := a2
                                    t0 = mem64[stack + frame.aux3]
                                    a3 += t0
                                    a2 += r0
                                    a3 -= r0
                                    t0 = smem32[dst_s + blit.BlitSurface.clip_x0]
                                    t1 = smem32[dst_s + blit.BlitSurface.clip_x1]
                                    mem64[stack + frame.sv_cx0] = t0
                                    mem64[stack + frame.sv_cx1] = t1
                                    if a2 <s t0 then
                                        a2 := t0
                                    end
                                    if a3 >s t1 then
                                        a3 := t1
                                    end
                                    if a3 >s a2 then
                                        mem32[dst_s + blit.BlitSurface.clip_x0] = a2:32
                                        mem32[dst_s + blit.BlitSurface.clip_x1] = a3:32
                                        a0 := dst_s
                                        a1 = mem64[stack + frame.aux3]
                                        a1 >>= 1
                                        t0 = mem64[stack + frame.aux2]
                                        a1 += t0
                                        a2 = mem64[stack + frame.aux1]
                                        a2 >>= 1
                                        t0 = mem64[stack + frame.ws_cw]
                                        a2 += t0
                                        a3 := slotp
                                        a3 += pstate.SurfaceSlot.title
                                        a4:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                        movi @a5, 0xFFFFFFFF
                                        invoke draw_label_centered
                                        t0 = mem64[stack + frame.sv_cx0]
                                        t1 = mem64[stack + frame.sv_cx1]
                                        mem32[dst_s + blit.BlitSurface.clip_x0] = t0:32
                                        mem32[dst_s + blit.BlitSurface.clip_x1] = t1:32
                                    end
                                end
                            end
                        end
                    end
                end

                // 2. Render Gala miniature workspace thumbnail cards (108x68 pt) + `+` Add Workspace card!
                addr @t0, pstate.comp
                cols:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                if cols == 0 then
                    cols = 1
                end
                if cols >u 4 then
                    cols = 4
                end

                a0 = 108
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_cw] = r0
                a0 = 68
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_ch] = r0
                a0 = 14
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_gap] = r0
                a0 = 64
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.ws_addw] = r0

                a0 = mem64[stack + frame.ws_cw]
                a1 = mem64[stack + frame.ws_gap]
                a0 += a1
                a0 *= cols
                a0 -= a1
                a1 = mem64[stack + frame.sw]
                if a1 >u a0 then
                    a1 -= a0
                    a1 >>= 1
                else
                    a1 = 0
                end
                mem64[stack + frame.gx] = a1

                a0 = 108
                a1 := sc_q
                invoke math.scale_q16_min1
                t0 := r0
                a0 = mem64[stack + frame.sh]
                if a0 >u t0 then
                    a0 -= t0
                else
                    a0 = 0
                end
                mem64[stack + frame.gy] = a0

                idx = 0
                while idx <u cols do
                    t0 = mem64[stack + frame.ws_cw]
                    t1 = mem64[stack + frame.ws_gap]
                    t0 += t1
                    t0 *= idx
                    a0 = mem64[stack + frame.gx]
                    t0 += a0
                    mem64[stack + frame.tx] = t0

                    if idx == act_ws then
                        addr_stack @a1, frame.box_spec
                        a0 = mem64[stack + frame.tx]
                        if a0 >=u 2 then
                            a0 -= 2
                        end
                        mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                        a0 = mem64[stack + frame.gy]
                        if a0 >=u 2 then
                            a0 -= 2
                        end
                        mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                        a0 = mem64[stack + frame.ws_cw]
                        a0 += 4
                        mem32[a1 + surface.RoundedBoxSpec.width] = a0:32
                        a0 = mem64[stack + frame.ws_ch]
                        a0 += 4
                        mem32[a1 + surface.RoundedBoxSpec.height] = a0:32
                        t0 = 8
                        mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                        t0 = mem64[stack + frame.acc_c]
                        mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                        mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                        mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                        a0 := dst_s
                        invoke surface.draw_rounded_box

                        a0 = mem64[stack + frame.ws_ch]
                        if a0 >u 6 then
                            a0 -= 4
                        end
                        mem64[stack + frame.aux0] = a0
                    else
                        a0 = mem64[stack + frame.ws_ch]
                        mem64[stack + frame.aux0] = a0
                    end

                    addr @t0, pstate.comp
                    a2 = mem64[t0 + pstate.CompositorState.wallpaper_va]
                    if a2 ~= 0 then
                        addr_stack @a1, frame.bl_spec
                        mem64[a1 + surface.RetinaBlitSpec.src_pixels] = a2
                        t0 = mem64[stack + frame.sw]
                        mem32[a1 + surface.RetinaBlitSpec.src_width] = t0:32
                        mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = t0:32
                        t0 = mem64[stack + frame.sh]
                        mem32[a1 + surface.RetinaBlitSpec.src_height] = t0:32
                        t0 = mem64[stack + frame.tx]
                        mem32[a1 + surface.RetinaBlitSpec.dst_x] = t0:32
                        t0 = mem64[stack + frame.gy]
                        mem32[a1 + surface.RetinaBlitSpec.dst_y] = t0:32
                        t0 = mem64[stack + frame.ws_cw]
                        mem32[a1 + surface.RetinaBlitSpec.dst_width] = t0:32
                        t0 = mem64[stack + frame.aux0]
                        mem32[a1 + surface.RetinaBlitSpec.dst_height] = t0:32
                        t0 = 6
                        mem32[a1 + surface.RetinaBlitSpec.corner_radius] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RetinaBlitSpec.flags] = t0:32
                        mem32[a1 + surface.RetinaBlitSpec._pad] = t0:32
                        a0 := dst_s
                        invoke surface.blit_retina
                    else
                        addr_stack @a1, frame.box_spec
                        a0 = mem64[stack + frame.tx]
                        mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                        a0 = mem64[stack + frame.gy]
                        mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                        a0 = mem64[stack + frame.ws_cw]
                        mem32[a1 + surface.RoundedBoxSpec.width] = a0:32
                        a0 = mem64[stack + frame.aux0]
                        mem32[a1 + surface.RoundedBoxSpec.height] = a0:32
                        t0 = 6
                        mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                        movi @t0, 0xEE3B5B82
                        mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                        movi @t0, 0xEE1F314A
                        mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                        mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                        a0 := dst_s
                        invoke surface.draw_rounded_box
                    end

                    addr_stack @a1, frame.box_spec
                    a0 = mem64[stack + frame.tx]
                    a0 += 2
                    mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                    a0 = mem64[stack + frame.gy]
                    a0 += 2
                    mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                    a0 = mem64[stack + frame.ws_cw]
                    if a0 >u 4 then
                        a0 -= 4
                    end
                    mem32[a1 + surface.RoundedBoxSpec.width] = a0:32
                    t0 = 3
                    mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = 1
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t0, 0x66000000
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    invoke surface.draw_rounded_box

                    a2 = 0
                    while a2 <u pstate.MAX_SURFACES do
                        mem64[stack + frame.cur_s] = a2
                        a0 := a2
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                            if t0:32 == 0 then
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                if t0:32 == proto.ROLE_WINDOW then
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                                    if t0:32 == idx:32 then
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                        t0 &= proto.STATE_MINIMIZED
                                        if t0 == 0 then
                                            a0 = smem32[slotp + pstate.SurfaceSlot.x]
                                            if a0 <s 0 then
                                                a0 = 0
                                            end
                                            a1 := sc_q
                                            invoke math.scale_q16
                                            a0 := r0
                                            t0 = mem64[stack + frame.ws_cw]
                                            a0 *= t0
                                            a1 = mem64[stack + frame.sw]
                                            invoke math.divide_unsigned_64
                                            mem64[stack + frame.aux1] = r0

                                            a0 = smem32[slotp + pstate.SurfaceSlot.y]
                                            if a0 <s 0 then
                                                a0 = 0
                                            end
                                            a1 := sc_q
                                            invoke math.scale_q16
                                            a0 := r0
                                            t0 = mem64[stack + frame.aux0]
                                            a0 *= t0
                                            a1 = mem64[stack + frame.sh]
                                            invoke math.divide_unsigned_64
                                            mem64[stack + frame.aux2] = r0

                                            a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                            a1 := sc_q
                                            invoke math.scale_q16_min1
                                            a0 := r0
                                            t0 = mem64[stack + frame.ws_cw]
                                            a0 *= t0
                                            a1 = mem64[stack + frame.sw]
                                            invoke math.divide_unsigned_64
                                            if r0 <u 4 then
                                                r0 = 4
                                            end
                                            mem64[stack + frame.aux3] = r0

                                            a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                            a1 := sc_q
                                            invoke math.scale_q16_min1
                                            a0 := r0
                                            t0 = mem64[stack + frame.aux0]
                                            a0 *= t0
                                            a1 = mem64[stack + frame.sh]
                                            invoke math.divide_unsigned_64
                                            if r0 <u 3 then
                                                r0 = 3
                                            end

                                            a2 = mem64[stack + frame.aux1]
                                            a3 = mem64[stack + frame.aux2]
                                            a4 = mem64[stack + frame.aux3]
                                            a5 := r0
                                            t0 = mem64[stack + frame.ws_cw]
                                            if a2 >=u t0 then
                                                a2 := t0
                                                a2 -= 4
                                            end
                                            t1 := a2
                                            t1 += a4
                                            if t1 >u t0 then
                                                a4 := t0
                                                a4 -= a2
                                            end
                                            t0 = mem64[stack + frame.aux0]
                                            if a3 >=u t0 then
                                                a3 := t0
                                                a3 -= 3
                                            end
                                            t1 := a3
                                            t1 += a5
                                            if t1 >u t0 then
                                                a5 := t0
                                                a5 -= a3
                                            end

                                            addr_stack @a1, frame.box_spec
                                            t0 = mem64[stack + frame.tx]
                                            a2 += t0
                                            mem32[a1 + surface.RoundedBoxSpec.x] = a2:32
                                            t0 = mem64[stack + frame.gy]
                                            a3 += t0
                                            mem32[a1 + surface.RoundedBoxSpec.y] = a3:32
                                            mem32[a1 + surface.RoundedBoxSpec.width] = a4:32
                                            mem32[a1 + surface.RoundedBoxSpec.height] = a5:32
                                            t0 = 2
                                            mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                                            t0 = 0
                                            mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                                            addr @t0, pstate.comp
                                            t1:32 = mem32[t0 + pstate.CompositorState.theme]
                                            if t1:32 == color.THEME_DARK then
                                                movi @t0, 0xEC343D4B
                                                mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                                                movi @t0, 0xEC242B36
                                                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                                                movi @t0, 0xA6000000
                                                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                                            else
                                                movi @t0, 0xECF5F7FA
                                                mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                                                movi @t0, 0xECDDE3EC
                                                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                                                movi @t0, 0x80000000
                                                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                                            end
                                            t0 = 0
                                            mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                                            a0 := dst_s
                                            invoke surface.draw_bordered_box
                                        end
                                    end
                                end
                            end
                        end
                        a2 = mem64[stack + frame.cur_s]
                        a2 += 1
                    end

                    addr_stack @a1, frame.box_spec
                    a0 = mem64[stack + frame.tx]
                    mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                    a0 = mem64[stack + frame.gy]
                    mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                    a0 = mem64[stack + frame.ws_cw]
                    mem32[a1 + surface.RoundedBoxSpec.width] = a0:32
                    a0 = mem64[stack + frame.aux0]
                    mem32[a1 + surface.RoundedBoxSpec.height] = a0:32
                    t0 = 6
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    if idx == act_ws then
                        movi @t0, 0x58FFFFFF
                    else
                        movi @t0, 0x24FFFFFF
                    end
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    invoke surface.draw_bordered_box

                    idx += 1
                end

                // 3. `+` Add Workspace card when workspace_count < 4
                if cols <u 4 then
                    t0 = mem64[stack + frame.ws_cw]
                    t1 = mem64[stack + frame.ws_gap]
                    t0 += t1
                    t0 *= cols
                    a0 = mem64[stack + frame.gx]
                    t0 += a0
                    mem64[stack + frame.tx] = t0

                    addr_stack @a1, frame.box_spec
                    mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                    a0 = mem64[stack + frame.gy]
                    mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                    a0 = mem64[stack + frame.ws_addw]
                    mem32[a1 + surface.RoundedBoxSpec.width] = a0:32
                    a0 = mem64[stack + frame.ws_ch]
                    mem32[a1 + surface.RoundedBoxSpec.height] = a0:32
                    t0 = 6
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t0, 0x881A2230
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    movi @t0, 0x88121822
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    movi @t0, 0x2EFFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    movi @t0, 0x14B0B0B0
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    invoke surface.draw_bordered_box

                    addr_stack @a1, frame.box_spec
                    a0 = mem64[stack + frame.tx]
                    t1 = mem64[stack + frame.ws_addw]
                    t1 >>= 1
                    a0 += t1
                    a0 -= 8
                    mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                    a0 = mem64[stack + frame.gy]
                    t1 = mem64[stack + frame.ws_ch]
                    t1 >>= 1
                    a0 += t1
                    a0 -= 1
                    mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                    t0 = 16
                    mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = 2
                    mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                    t0 = 1
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    movi @t0, 0xEEFFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    invoke surface.draw_rounded_box

                    addr_stack @a1, frame.box_spec
                    a0 = mem64[stack + frame.tx]
                    t1 = mem64[stack + frame.ws_addw]
                    t1 >>= 1
                    a0 += t1
                    a0 -= 1
                    mem32[a1 + surface.RoundedBoxSpec.x] = a0:32
                    a0 = mem64[stack + frame.gy]
                    t1 = mem64[stack + frame.ws_ch]
                    t1 >>= 1
                    a0 += t1
                    a0 -= 8
                    mem32[a1 + surface.RoundedBoxSpec.y] = a0:32
                    t0 = 2
                    mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                    t0 = 16
                    mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                    a0 := dst_s
                    invoke surface.draw_rounded_box
                end
            end
            ret
        end

    // composite_overview(dst_surf_ptr) — 3-Phase Gala Multitasking View:
    //   Phase 1 (Main): build overview_blur_va (parallel blur + parallel scrim), compute grid & overview_x/y/w/h
    //   Phase 2 (Parallel bands when cached_ok != 0): copy/crossfade backdrop + shadows, hover rings, thumbnails, close pills
    //   Phase 3 (Main): hovered title pill + FontService label -> miniature workspace strip
    align 4
    composite_overview:
        do
            let dst_s @ abi.s0, rx @ abi.s1, ry @ abi.s2, rw @ abi.s3, rh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(box_spec: u8[surface.RoundedBoxSpec.SIZE]), align 16
                dst_s := a0
                rx = smem32[dst_s + blit.BlitSurface.clip_x0]
                ry = smem32[dst_s + blit.BlitSurface.clip_y0]
                a2 = smem32[dst_s + blit.BlitSurface.clip_x1]
                a3 = smem32[dst_s + blit.BlitSurface.clip_y1]
                if a2 <=s rx then
                    goto .done
                end
                if a3 <=s ry then
                    goto .done
                end
                rw := a2
                rw -= rx
                rh := a3
                rh -= ry

                // Phase 1: Main thread sequential prep
                a0 := rx
                a1 := ry
                a2 := rw
                a3 := rh
                invoke prepare_overview_phase1

                // Phase 2: Parallel horizontal bands when cached overview_blur_va is valid;
                //          strictly sequential (no band-split!) on fallback blur path to avoid seams.
                addr @t0, ov_plan
                t1:32 = mem32[t0 + OverviewPlan.cached_ok]
                if t1:32 ~= 0 then
                    a0 := rw
                    a1 := rh
                    invoke pstate.should_parallel_bands
                    if r0 ~= 0 then
                        addr @a0, pstate.porygon_pool
                        a1 := rh
                        addr @a2, overview_band_cb
                        addr @a3, ov_plan
                        invoke workers.parallel_for
                    else
                        a0 = 0
                        a1 := rh
                        a2 = 0
                        addr @a3, ov_plan
                        invoke overview_band_cb
                    end
                else
                    // Fallback: restore wallpaper rect, blur directly on main thread, draw animated scrim, draw cards
                    a0 := rx
                    a1 := ry
                    a2 := rw
                    a3 := rh
                    invoke restore_wallpaper_rect

                    t0:32 = mem32[dst_s + blit.BlitSurface.stride_px]
                    t1 := ry
                    t1 *= t0
                    t1 += rx
                    t1 <<= 2
                    a0 = mem64[dst_s + blit.BlitSurface.pixels]
                    a0 += t1
                    a1 := rw
                    a2 := rh
                    a3 := t0
                    a4 = 10
                    addr @a5, blur_scratch
                    invoke effects.blur_backdrop_linear

                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.overview_anim_q16]
                    movi @t1, math.SCALE_ONE
                    if a0:32 >u t1:32 then
                        a0 := t1
                    end
                    a1 = 0xC4
                    a1 *= a0
                    a1 >>= 16
                    a1 <<= 24
                    movi @a5, 0x000B1018
                    a5 |= a1
                    addr_stack @a1, frame.box_spec
                    t0 = 0
                    mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                    addr @t1, ov_plan
                    a2:32 = mem32[t1 + OverviewPlan.sw]
                    mem32[a1 + surface.RoundedBoxSpec.width] = a2:32
                    a2:32 = mem32[t1 + OverviewPlan.sh]
                    mem32[a1 + surface.RoundedBoxSpec.height] = a2:32
                    mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = a5:32
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = a5:32
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                    a0 := dst_s
                    invoke surface.draw_rounded_box

                    a0 := dst_s
                    addr @a1, ov_plan
                    invoke overview_draw_cards_in_band
                end

                // Phase 3: Main thread hovered title pill (FontService) -> miniature workspace strip
                a0 := dst_s
                invoke render_overview_phase3

            .done:
            end
            ret
        end

    // draw_snap_preview(dst_surf_ptr) — translucent Aqua-accented rounded edge-snap ghost behind dragged window
    // Smoothly modulates fill/border/highlight alpha via comp.snap_anim_q16 (95 ms fade in/out).
    align 4
    draw_snap_preview:
        do
            let dst_s @ abi.s0, mode @ abi.s1, sc_q @ abi.s2, sx @ abi.s3, sy @ abi.s4, sw @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.snap_preview_mode]
            if t1:32 == pstate.SNAP_NONE then
                t1:32 = mem32[t0 + pstate.CompositorState.snap_last_zone]
                if t1:32 == pstate.SNAP_NONE then
                    ret
                end
            end
            a2:32 = mem32[t0 + pstate.CompositorState.snap_anim_q16]
            a3 = 255
            a2 *= a3
            a2 >>= 16
            if a2 == 0 then
                ret
            end
            if a2 >u 255 then
                a2 = 255
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sh: u64, snap_alpha: u64, acc_rgb: u64, box: u8[surface.RoundedBoxSpec.SIZE]), align 16
                dst_s := a0
                mode := t1
                mem64[stack + frame.snap_alpha] = a2
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                sx:32 = mem32[t0 + pstate.CompositorState.work_x]
                sy:32 = mem32[t0 + pstate.CompositorState.work_y]
                sw:32 = mem32[t0 + pstate.CompositorState.work_w]
                a2:32 = mem32[t0 + pstate.CompositorState.work_h]

                if mode == pstate.SNAP_LEFT then
                    sw >>= 1
                elseif mode == pstate.SNAP_RIGHT then
                    t1 := sw
                    t1 >>= 1
                    sx += t1
                    sw -= t1
                end

                // Inset by 4 pt on all sides so rounded Aqua border sits crisply inside screen edges
                if sw >u 16 then
                    sx += 4
                    sw -= 8
                end
                if a2 >u 16 then
                    sy += 4
                    a2 -= 8
                end
                mem64[stack + frame.sh] = a2

                // Scale logical rect to physical px
                a0 := sx
                a1 := sc_q
                invoke math.scale_q16
                sx := r0
                a0 := sy
                a1 := sc_q
                invoke math.scale_q16
                sy := r0
                a0 := sw
                a1 := sc_q
                invoke math.scale_q16_min1
                sw := r0
                a0 = mem64[stack + frame.sh]
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.sh] = r0

                a0 = 8
                a1 := sc_q
                invoke math.scale_q16_min1
                addr_stack @a1, frame.box
                mem32[a1 + surface.RoundedBoxSpec.x] = sx:32
                mem32[a1 + surface.RoundedBoxSpec.y] = sy:32
                mem32[a1 + surface.RoundedBoxSpec.width] = sw:32
                t0 = mem64[stack + frame.sh]
                mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = r0:32
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.prev_accent]
                a1:32 = mem32[t0 + pstate.CompositorState.accent]
                a2 = color.SHADE_500
                a3:32 = mem32[t0 + pstate.CompositorState.accent_fade_q16]
                invoke color.lerp_accent_shade
                t0 := r0
                movi @t1, 0x00FFFFFF
                t0 &= t1
                mem64[stack + frame.acc_rgb] = t0

                // Translucent Aqua fill (~27%), crisp Aqua border & subtle top highlight scaled by snap_alpha
                a0 := t0
                movi @t1, 0x44000000
                a0 |= t1
                a1 = mem64[stack + frame.snap_alpha]
                invoke color.scale_alpha
                addr_stack @t0, frame.box
                mem32[t0 + surface.RoundedBoxSpec.fill_top] = r0:32
                mem32[t0 + surface.RoundedBoxSpec.fill_bottom] = r0:32

                a0 = mem64[stack + frame.acc_rgb]
                movi @t1, 0xDD000000
                a0 |= t1
                a1 = mem64[stack + frame.snap_alpha]
                invoke color.scale_alpha
                addr_stack @t0, frame.box
                mem32[t0 + surface.RoundedBoxSpec.border_color] = r0:32

                movi @a0, 0x30FFFFFF
                a1 = mem64[stack + frame.snap_alpha]
                invoke color.scale_alpha
                addr_stack @a1, frame.box
                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = r0:32

                a0 := dst_s
                invoke surface.draw_bordered_box
            end
            ret
        end

    // draw_alttab_overlay(dst_surf_ptr) — centered frosted-glass Alt+Tab switcher card + live tiles
    align 4
    draw_alttab_overlay:
        do
            let dst_s @ abi.s0, shown @ abi.s1, idx @ abi.s2, sc_q @ abi.s3, slotp @ abi.s4, acc_c @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
            if t1:32 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.alttab_count]
            if t1:32 == 0 then
                ret
            end
            a2:32 = mem32[t0 + pstate.CompositorState.alttab_anim_q16]
            a3 = 255
            a2 *= a3
            a2 >>= 16
            if a2 == 0 then
                ret
            end
            if a2 >u 255 then
                a2 = 255
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tw: u64, th: u64, gap: u64, pad: u64, cx: u64, cy: u64, cw: u64, ch: u64, tx: u64, ty: u64, sel_i: u64, win_start: u64, footer_h: u64, rad: u64, sv_cx0: u64, sv_cx1: u64, at_alpha: u64, sh_spec: u8[effects.ElevationSpec.SIZE], box: u8[surface.RoundedBoxSpec.SIZE], bl_spec: u8[surface.RetinaBlitSpec.SIZE]), align 16
                dst_s := a0
                mem64[stack + frame.at_alpha] = a2
                addr @t0, pstate.comp
                shown:32 = mem32[t0 + pstate.CompositorState.alttab_count]
                if shown >u 6 then
                    shown = 6
                end
                t1:32 = mem32[t0 + pstate.CompositorState.alttab_index]
                mem64[stack + frame.sel_i] = t1
                // Paginate 6 visible slots around alttab_index so sel_i >= 6 is always visible!
                if t1 <u 6 then
                    a0 = 0
                else
                    a0 := t1
                    a0 -= 5
                end
                mem64[stack + frame.win_start] = a0
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                a0:32 = mem32[t0 + pstate.CompositorState.prev_accent]
                a1:32 = mem32[t0 + pstate.CompositorState.accent]
                a2 = color.SHADE_500
                a3:32 = mem32[t0 + pstate.CompositorState.accent_fade_q16]
                invoke color.lerp_accent_shade
                acc_c := r0

                // Scaled tile & card metrics (132x88 pt cards for crisp aspect-preserving previews)
                a0 = 132
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tw] = r0
                a0 = 88
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.th] = r0
                a0 = 14
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.gap] = r0
                a0 = 18
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.pad] = r0
                a0 = 12
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.rad] = r0
                a0 = 24
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.footer_h] = r0

                // card_w = shown * tw + (shown - 1) * gap + 2 * pad
                a0 = mem64[stack + frame.tw]
                a0 *= shown
                a1 := shown
                a1 -= 1
                a2 = mem64[stack + frame.gap]
                a1 *= a2
                a0 += a1
                a2 = mem64[stack + frame.pad]
                a2 <<= 1
                a0 += a2
                mem64[stack + frame.cw] = a0

                // card_h = th + 2 * pad + footer_h (24pt title strip)
                a1 = mem64[stack + frame.th]
                a1 += a2
                a2 = mem64[stack + frame.footer_h]
                a1 += a2
                mem64[stack + frame.ch] = a1

                addr @t0, pstate.comp
                a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                if a2 >u a0 then
                    a2 -= a0
                    a2 >>= 1
                else
                    a2 = 0
                end
                mem64[stack + frame.cx] = a2

                a3:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if a3 >u a1 then
                    a3 -= a1
                    a3 >>= 1
                else
                    a3 = 0
                end
                mem64[stack + frame.cy] = a3

                // 1. Canonical two-layer elevation shadow behind switcher card (alpha scaled by at_alpha)
                t1 = mem64[stack + frame.at_alpha]
                if t1 >u 0 then
                    addr_stack @a1, frame.sh_spec
                    t0 = mem64[stack + frame.cx]
                    mem32[a1 + effects.ElevationSpec.x] = t0:32
                    t0 = mem64[stack + frame.cy]
                    mem32[a1 + effects.ElevationSpec.y] = t0:32
                    t0 = mem64[stack + frame.cw]
                    mem32[a1 + effects.ElevationSpec.width] = t0:32
                    t0 = mem64[stack + frame.ch]
                    mem32[a1 + effects.ElevationSpec.height] = t0:32
                    t0 = mem64[stack + frame.rad]
                    mem32[a1 + effects.ElevationSpec.corner_radius] = t0:32
                    t0 = effects.SHADOW_TIER_POPOVER
                    mem32[a1 + effects.ElevationSpec.tier] = t0:32
                    mem32[a1 + effects.ElevationSpec.scale_q16] = sc_q:32
                    mem32[a1 + effects.ElevationSpec.alpha_u8] = t1:32
                    t0 = 0
                    mem32[a1 + effects.ElevationSpec.focus_q16] = t0:32
                    a0 := dst_s
                    invoke effects.draw_elevation_tier
                end

                // 2. Frosted 2-pass DPI-scaled SDF-masked rounded backdrop blur inside card bounds
                t0 = mem64[stack + frame.at_alpha]
                if t0 >=u 128 then
                    a0 := dst_s
                    a1 = mem64[stack + frame.cx]
                    a2 = mem64[stack + frame.cy]
                    a3 := a1
                    t0 = mem64[stack + frame.cw]
                    a3 += t0
                    a4 := a2
                    t0 = mem64[stack + frame.ch]
                    a4 += t0
                    a5 = mem64[stack + frame.rad]
                    invoke blur_rounded_rect
                end

                // 3. Frosted-glass rounded container card (modulated by at_alpha)
                addr_stack @a1, frame.box
                t0 = mem64[stack + frame.cx]
                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                t0 = mem64[stack + frame.cy]
                mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                t0 = mem64[stack + frame.cw]
                mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                t0 = mem64[stack + frame.ch]
                mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                t0 = mem64[stack + frame.rad]
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.theme]
                if t1:32 == color.THEME_DARK then
                    movi @a0, 0xCC1E242E
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @t0, frame.box
                    mem32[t0 + surface.RoundedBoxSpec.fill_top] = r0:32

                    movi @a0, 0xCC161B22
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @t0, frame.box
                    mem32[t0 + surface.RoundedBoxSpec.fill_bottom] = r0:32

                    movi @a0, 0xB8000000
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @t0, frame.box
                    mem32[t0 + surface.RoundedBoxSpec.border_color] = r0:32

                    movi @a0, 0x14B0B0B0
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @a1, frame.box
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = r0:32
                else
                    movi @a0, 0xCCF5F7FA
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @t0, frame.box
                    mem32[t0 + surface.RoundedBoxSpec.fill_top] = r0:32

                    movi @a0, 0xCCE8ECF2
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @t0, frame.box
                    mem32[t0 + surface.RoundedBoxSpec.fill_bottom] = r0:32

                    movi @a0, 0x80000000
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @t0, frame.box
                    mem32[t0 + surface.RoundedBoxSpec.border_color] = r0:32

                    movi @a0, 0xCCFFFFFF
                    a1 = mem64[stack + frame.at_alpha]
                    invoke color.scale_alpha
                    addr_stack @a1, frame.box
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = r0:32
                end
                a0 := dst_s
                invoke surface.draw_bordered_box

                // 4. Draw window tiles + Aqua highlight pill around selected tile
                idx = 0
                while idx <u shown do
                    a0 = mem64[stack + frame.tw]
                    a1 = mem64[stack + frame.gap]
                    a0 += a1
                    a0 *= idx
                    a1 = mem64[stack + frame.cx]
                    a2 = mem64[stack + frame.pad]
                    a0 += a1
                    a0 += a2
                    mem64[stack + frame.tx] = a0

                    a0 = mem64[stack + frame.cy]
                    a0 += a2
                    mem64[stack + frame.ty] = a0

                    t0 = mem64[stack + frame.sel_i]
                    t1 = mem64[stack + frame.win_start]
                    t1 += idx
                    if t1 == t0 then
                        addr_stack @a1, frame.box
                        t0 = mem64[stack + frame.tx]
                        mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                        t0 = mem64[stack + frame.ty]
                        mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                        t0 = mem64[stack + frame.tw]
                        mem32[a1 + surface.RoundedBoxSpec.width] = t0:32
                        t0 = mem64[stack + frame.th]
                        mem32[a1 + surface.RoundedBoxSpec.height] = t0:32
                        t0 = 8
                        mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                        t0 = 0
                        mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                        t0 := acc_c
                        movi @t1, 0x00FFFFFF
                        t0 &= t1
                        movi @t1, 0x55000000
                        t0 |= t1
                        a0 := t0
                        a1 = mem64[stack + frame.at_alpha]
                        invoke color.scale_alpha
                        addr_stack @t0, frame.box
                        mem32[t0 + surface.RoundedBoxSpec.fill_top] = r0:32
                        mem32[t0 + surface.RoundedBoxSpec.fill_bottom] = r0:32

                        a0 := acc_c
                        a1 = mem64[stack + frame.at_alpha]
                        invoke color.scale_alpha
                        addr_stack @t0, frame.box
                        mem32[t0 + surface.RoundedBoxSpec.border_color] = r0:32

                        movi @a0, 0x24FFFFFF
                        a1 = mem64[stack + frame.at_alpha]
                        invoke color.scale_alpha
                        addr_stack @a1, frame.box
                        mem32[a1 + surface.RoundedBoxSpec.highlight_color] = r0:32
                        a0 := dst_s
                        invoke surface.draw_bordered_box
                    end

                    // Blit live scaled window thumbnail inset by 6 px (paginated via win_start + idx)
                    addr @t0, pstate.alttab_slots
                    t1 = mem64[stack + frame.win_start]
                    t1 += idx
                    a0:32 = mem32[t0 + t1 * 4]
                    if a0 <u pstate.MAX_SURFACES then
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0 = mem64[slotp + pstate.SurfaceSlot.act_va]
                            if t0 ~= 0 then
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                                if t1 ~= 0 then
                                    a0 = mem64[slotp + pstate.SurfaceSlot.act_slot_stride]
                                    t1 *= a0
                                    t0 += t1
                                end
                                // Preserve window true aspect ratio (letterbox/fit centered inside inset tile box)
                                a0 = mem64[stack + frame.tw]
                                if a0 >u 12 then
                                    a0 -= 12
                                end                                     // max_w
                                a1 = mem64[stack + frame.th]
                                if a1 >u 12 then
                                    a1 -= 12
                                end                                     // max_h
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                                if t0 == 0 then
                                    t0 = 320
                                end
                                if t1 == 0 then
                                    t1 = 240
                                end
                                a2 := a0
                                a2 *= t1                                // max_w * src_h
                                a3 := a1
                                a3 *= t0                                // max_h * src_w
                                if a2 <=u a3 then
                                    // Width-bound: fit_w = max_w, fit_h = (max_w * src_h) / src_w
                                    addr_stack @a5, frame.bl_spec
                                    mem32[a5 + surface.RetinaBlitSpec.dst_width] = a0:32
                                    a0 := a2
                                    a1 := t0
                                    invoke math.divide_unsigned_64
                                    if r0 == 0 then
                                        r0 = 1
                                    end
                                    addr_stack @a5, frame.bl_spec
                                    mem32[a5 + surface.RetinaBlitSpec.dst_height] = r0:32
                                else
                                    // Height-bound: fit_h = max_h, fit_w = (max_h * src_w) / src_h
                                    addr_stack @a5, frame.bl_spec
                                    mem32[a5 + surface.RetinaBlitSpec.dst_height] = a1:32
                                    a0 := a3
                                    a1 := t1
                                    invoke math.divide_unsigned_64
                                    if r0 == 0 then
                                        r0 = 1
                                    end
                                    addr_stack @a5, frame.bl_spec
                                    mem32[a5 + surface.RetinaBlitSpec.dst_width] = r0:32
                                end

                                addr_stack @a1, frame.bl_spec
                                a4:32 = mem32[a1 + surface.RetinaBlitSpec.dst_width]
                                a5:32 = mem32[a1 + surface.RetinaBlitSpec.dst_height]
                                t0 = mem64[slotp + pstate.SurfaceSlot.act_va]
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                                if t1 ~= 0 then
                                    a0 = mem64[slotp + pstate.SurfaceSlot.act_slot_stride]
                                    t1 *= a0
                                    t0 += t1
                                end
                                mem64[a1 + surface.RetinaBlitSpec.src_pixels] = t0
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.act_width]
                                mem32[a1 + surface.RetinaBlitSpec.src_width] = t0:32
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.act_height]
                                mem32[a1 + surface.RetinaBlitSpec.src_height] = t0:32
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.act_stride_bytes]
                                t0 >>= 2
                                mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = t0:32

                                // Center (fit_w=a4, fit_h=a5) inside tile [tx..tx+tw) x [ty..ty+th)
                                t0 = mem64[stack + frame.tw]
                                if t0 >u a4 then
                                    t0 -= a4
                                    t0 >>= 1
                                else
                                    t0 = 0
                                end
                                t1 = mem64[stack + frame.tx]
                                t0 += t1
                                mem32[a1 + surface.RetinaBlitSpec.dst_x] = t0:32

                                t0 = mem64[stack + frame.th]
                                if t0 >u a5 then
                                    t0 -= a5
                                    t0 >>= 1
                                else
                                    t0 = 0
                                end
                                t1 = mem64[stack + frame.ty]
                                t0 += t1
                                mem32[a1 + surface.RetinaBlitSpec.dst_y] = t0:32
                                mem32[a1 + surface.RetinaBlitSpec.dst_width] = a4:32
                                mem32[a1 + surface.RetinaBlitSpec.dst_height] = a5:32
                                t0 = 6
                                mem32[a1 + surface.RetinaBlitSpec.corner_radius] = t0:32
                                t0 = surface.BLIT_FLAG_BILINEAR
                                a0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                                a0 &= proto.FLAG_PREMUL_ALPHA
                                if a0 ~= 0 then
                                    t0 |= surface.BLIT_FLAG_PREMUL
                                else
                                    a0:32 = mem32[slotp + pstate.SurfaceSlot.act_pixel_fmt]
                                    if a0:32 == proto.PIXEL_ARGB8888_PREMUL then
                                        t0 |= surface.BLIT_FLAG_PREMUL
                                    end
                                end
                                t1 = mem64[stack + frame.at_alpha]
                                if t1 <u 255 then
                                    t1 <<= surface.BLIT_ALPHA_SHIFT
                                    t0 |= surface.BLIT_FLAG_GLOBAL_ALPHA
                                    t0 |= t1
                                end
                                mem32[a1 + surface.RetinaBlitSpec.flags] = t0:32
                                t0 = 0
                                mem32[a1 + surface.RetinaBlitSpec._pad] = t0:32
                                a0 := dst_s
                                invoke surface.blit_retina
                            end
                        end
                    end

                    idx += 1
                end

                // 5. Render selected window's real SurfaceSlot.title centered in the 24pt footer strip
                t0 = mem64[stack + frame.sel_i]
                addr @t1, pstate.alttab_slots
                a0:32 = mem32[t1 + t0 * 4]
                if a0 <u pstate.MAX_SURFACES then
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        a4:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                        if a4 >u 0 then
                            // Clip footer label strictly to [card_x + pad, card_x + card_w - pad)
                            a2 = mem64[stack + frame.cx]
                            a3 := a2
                            t0 = mem64[stack + frame.cw]
                            a3 += t0
                            t0 = mem64[stack + frame.pad]
                            a2 += t0
                            a3 -= t0
                            t0 = smem32[dst_s + blit.BlitSurface.clip_x0]
                            t1 = smem32[dst_s + blit.BlitSurface.clip_x1]
                            mem64[stack + frame.sv_cx0] = t0
                            mem64[stack + frame.sv_cx1] = t1
                            if a2 <s t0 then
                                a2 := t0
                            end
                            if a3 >s t1 then
                                a3 := t1
                            end
                            if a3 >s a2 then
                                mem32[dst_s + blit.BlitSurface.clip_x0] = a2:32
                                mem32[dst_s + blit.BlitSurface.clip_x1] = a3:32
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.theme]
                                if t1:32 == color.THEME_DARK then
                                    movi @a0, 0xFFFFFFFF
                                else
                                    movi @a0, 0xFF1A1A1A
                                end
                                a1 = mem64[stack + frame.at_alpha]
                                if a1 <u 255 then
                                    invoke color.scale_alpha
                                    a5 := r0
                                else
                                    a5 := a0
                                end
                                a0 := dst_s
                                a1 = mem64[stack + frame.cw]
                                a1 >>= 1
                                t0 = mem64[stack + frame.cx]
                                a1 += t0                            // cx
                                a2 = mem64[stack + frame.cy]
                                t0 = mem64[stack + frame.pad]
                                a2 += t0
                                t0 = mem64[stack + frame.th]
                                a2 += t0
                                t0 = mem64[stack + frame.pad]
                                t1 = mem64[stack + frame.footer_h]
                                t0 += t1
                                t0 >>= 1
                                a2 += t0                            // cy (vertically centered in footer)
                                a3 := slotp
                                a3 += pstate.SurfaceSlot.title
                                a4:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                invoke draw_label_centered
                                t0 = mem64[stack + frame.sv_cx0]
                                t1 = mem64[stack + frame.sv_cx1]
                                mem32[dst_s + blit.BlitSurface.clip_x0] = t0:32
                                mem32[dst_s + blit.BlitSurface.clip_x1] = t1:32
                            end
                        end
                    end
                end
            end
            ret
        end

    // prepare_night_light_luts() — Phase 1 main-thread pre-warm of 12-bit linear-light Night Light LUTs
    // Ensures workers ONLY read comp.nl_g_lut / comp.nl_b_lut with zero concurrent writes!
    align 4
    prepare_night_light_luts:
        do
            let g_lut @ abi.s0, b_lut @ abi.s1, strength @ abi.s2, gmul @ abi.s3, bmul @ abi.s4, idx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.night_light]
            if t1:32 == 0 then
                ret
            end
            if t1 >u 100 then
                t1 = 100
            end
            a0:32 = mem32[t0 + pstate.CompositorState.nl_cached_strength]
            if a0:32 == t1:32 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                strength := t1
                addr @g_lut, pstate.comp
                b_lut := g_lut
                g_lut += pstate.CompositorState.nl_g_lut
                b_lut += pstate.CompositorState.nl_b_lut

                // gmul_lin = 256 - ((strength * 108) / 100)
                a0 := strength
                a1 = 108
                a0 *= a1
                a1 = 100
                invoke math.divide_unsigned_64
                gmul = 256
                gmul -= r0

                // bmul_lin = 256 - ((strength * 212) / 100)
                a0 := strength
                a1 = 212
                a0 *= a1
                a1 = 100
                invoke math.divide_unsigned_64
                bmul = 256
                bmul -= r0

                idx = 0
                while idx <u 256 do
                    a0 := idx
                    invoke color.to_linear12
                    t1 := r0

                    a0 := t1
                    a0 *= gmul
                    a0 += 128
                    a0 >>= 8
                    invoke color.from_linear12
                    mem8[g_lut + idx] = r0

                    a0 := t1
                    a0 *= bmul
                    a0 += 128
                    a0 >>= 8
                    invoke color.from_linear12
                    mem8[b_lut + idx] = r0

                    idx += 1
                end

                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.nl_cached_strength] = strength:32
            end
            ret
        end

    // night_light_band_cb(y0_rel, y1_rel, worker_id, rect_ptr:*RectU32) -> ret0 = 0
    // 100% re-entrant read-only LUT pass over scanlines [rect.y + y0_rel .. rect.y + y1_rel).
    align 4
    night_light_band_cb:
        do
            let rx @ abi.s0, ry @ abi.s1, rw @ abi.s2, rh @ abi.s3, g_lut @ abi.s4, b_lut @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <=u a0 then
                r0 = 0
                ret
            end
            if a3 == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                rx:32 = mem32[a3 + devt.RectU32.x]
                ry:32 = mem32[a3 + devt.RectU32.y]
                ry += a0
                rw:32 = mem32[a3 + devt.RectU32.w]
                rh := a1
                rh -= a0

                addr @g_lut, pstate.comp
                a4:32 = mem32[g_lut + pstate.CompositorState.screen_stride_bytes]
                a0 = mem64[g_lut + pstate.CompositorState.scanout_va]
                b_lut := g_lut
                g_lut += pstate.CompositorState.nl_g_lut
                b_lut += pstate.CompositorState.nl_b_lut

                a1 := ry
                a1 *= a4
                a2 := rx
                a2 <<= 2
                a1 += a2
                a0 += a1

                movi @t1, 0xFFFF0000
                a5 = 0
                while a5 <u rh do
                    a1 = 0
                    while a1 <u rw do
                        a2:32 = mem32[a0 + a1 * 4]
                        a3 := a2
                        a3 &= t1

                        t0 := a2
                        t0 >>= 8
                        t0 &= 0xFF
                        t0 = mem8[g_lut + t0]
                        t0 <<= 8
                        a3 |= t0

                        t0 := a2
                        t0 &= 0xFF
                        t0 = mem8[b_lut + t0]
                        a3 |= t0

                        mem32[a0 + a1 * 4] = a3:32
                        a1 += 1
                    end
                    a0 += a4
                    a5 += 1
                end
                r0 = 0
            end
            ret
        end

    // apply_night_light_rect(rx, ry, rw, rh) — 12-bit linear-light Night Light via cached G/B LUTs
    align 4
    apply_night_light_rect:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.night_light]
            if t1:32 == 0 then
                ret
            end
            if a2 == 0 then
                ret
            end
            if a3 == 0 then
                ret
            end

            frame save abi.lr, locals(r: u8[devt.RectU32.SIZE]), align 16
                addr_stack @t0, frame.r
                mem32[t0 + devt.RectU32.x] = a0:32
                mem32[t0 + devt.RectU32.y] = a1:32
                mem32[t0 + devt.RectU32.w] = a2:32
                mem32[t0 + devt.RectU32.h] = a3:32
                invoke prepare_night_light_luts
                a0 = 0
                addr_stack @a3, frame.r
                a1:32 = mem32[a3 + devt.RectU32.h]
                a2 = 0
                invoke night_light_band_cb
            end
            ret
        end

    // draw_modal_scrim(dst_s:*BlitSurface, dialog_slot_idx: u32)
    // 100% re-entrant helper rendering modal scrim over a dialog's parent window (modulated by dialog open_anim_q16).
    align 4
    draw_modal_scrim:
        do
            let dst_s @ abi.s0, sc_q @ abi.s1, alpha_u8 @ abi.s2, parp @ abi.s3, px_x @ abi.s4, px_y @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(px_w: u64, box_spec: u8[surface.RoundedBoxSpec.SIZE]), align 16
                dst_s := a0
                a0 := a1
                invoke pstate.slot_ptr
                a2:32 = mem32[r0 + pstate.SurfaceSlot.open_anim_q16]
                a3 = 255
                a2 *= a3
                a2 >>= 16
                if a2 >u 255 then
                    a2 = 255
                end
                if a2 == 0 then
                    goto .done
                end
                alpha_u8 := a2

                a0:32 = mem32[r0 + pstate.SurfaceSlot.parent_id]
                if a0 == 0 then
                    goto .done
                end
                invoke pstate.find_slot_by_id
                if r0 <s 0 then
                    goto .done
                end
                a0 := r0
                invoke pstate.slot_ptr
                parp := r0

                addr @t0, pstate.comp
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                a0 = smem32[parp + pstate.SurfaceSlot.x]
                a1 := sc_q
                invoke math.scale_q16
                addr @t0, pstate.comp
                t1 = smem32[t0 + pstate.CompositorState.ws_slide_px]
                if t1 ~= 0 then
                    a2:32 = mem32[parp + pstate.SurfaceSlot.workspace]
                    a3:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                    r0 += t1
                    if a2:32 ~= a3:32 then
                        a4:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        if t1 >s 0 then
                            r0 -= a4
                        else
                            r0 += a4
                        end
                    end
                end
                px_x := r0

                a0 = smem32[parp + pstate.SurfaceSlot.y]
                a1 := sc_q
                invoke math.scale_q16
                px_y := r0

                a0:32 = mem32[parp + pstate.SurfaceSlot.width]
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.px_w] = r0

                a0:32 = mem32[parp + pstate.SurfaceSlot.height]
                a1 := sc_q
                invoke math.scale_q16_min1
                a4 := r0

                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.x] = px_x:32
                mem32[a1 + surface.RoundedBoxSpec.y] = px_y:32
                a2 = mem64[stack + frame.px_w]
                mem32[a1 + surface.RoundedBoxSpec.width] = a2:32
                mem32[a1 + surface.RoundedBoxSpec.height] = a4:32

                a2 = 0
                t0:32 = mem32[parp + pstate.SurfaceSlot.states]
                movi @t1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                t0 &= t1
                if t0 == 0 then
                    a0:32 = mem32[parp + pstate.SurfaceSlot.corner_radius]
                    if a0:32 >u 0 then
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        a2 := r0
                    end
                end
                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = a2:32
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32

                movi @a0, 0x8C000000
                if alpha_u8 <u 255 then
                    a1 := alpha_u8
                    invoke color.scale_alpha
                    a5 := r0
                else
                    a5 := a0
                end
                addr_stack @a1, frame.box_spec
                mem32[a1 + surface.RoundedBoxSpec.fill_top] = a5:32
                mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = a5:32
                a0 := dst_s
                invoke surface.draw_rounded_box
            .done:
            end
            ret
        end

    // build_frame_plan(rx, ry, rw, rh) — Phase 1 (Main Thread, sequential):
    // Flattens desktop painter passes 0..4 (including snap preview & modal scrims) in exact Z order into
    // read-only frame_plan and computes split_idx = first item intersecting dirty rect with FLAG_BACKDROP_BLUR.
    align 4
    build_frame_plan:
        do
            let rx @ abi.s0, ry @ abi.s1, rw @ abi.s2, rh @ abi.s3, pcnt @ abi.s4, cnt @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pass: u64, i: u64, j: u64, act_ws: u64, sc_q: u64, snap_drawn: u64, split_idx: u64, cur_s: u64, slotp: u64, px_x: u64, px_y: u64, px_w: u64, px_h: u64, bbox: u64[5]), align 16
                rx = sext32(a0)
                ry = sext32(a1)
                rw:32 := a2:32
                rh:32 := a3:32

                addr @t0, frame_plan
                mem32[t0 + FramePlan.rx] = rx:32
                mem32[t0 + FramePlan.ry] = ry:32
                mem32[t0 + FramePlan.rw] = rw:32
                mem32[t0 + FramePlan.rh] = rh:32

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                mem64[stack + frame.act_ws] = a0
                a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a0

                pcnt = 0
                t0 = 0
                mem64[stack + frame.snap_drawn] = t0
                movi @t0, FRAME_PLAN_MAX
                mem64[stack + frame.split_idx] = t0

                t0 = 0
                mem64[stack + frame.pass] = t0
                while t0 <u 5 do
                    cnt = 0
                    a0 = 0
                    mem64[stack + frame.i] = a0
                    while a0 <u pstate.MAX_SURFACES do
                        invoke pstate.slot_ptr
                        t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        if t1:32 >=u 2 then
                            a1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            a2 = mem64[stack + frame.pass]
                            a3 = 0
                            if a2 == 0 then
                                if a1:32 == proto.ROLE_WINDOW then
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                    a4 = mem64[stack + frame.act_ws]
                                    a5 = 0
                                    if t1:32 == a4:32 then
                                        a5 = 1
                                    else
                                        addr @a4, pstate.comp
                                        t0 = smem32[a4 + pstate.CompositorState.ws_slide_px]
                                        if t0 ~= 0 then
                                            a4:32 = mem32[a4 + pstate.CompositorState.prev_workspace]
                                            if t1:32 == a4:32 then
                                                a5 = 1
                                            end
                                        end
                                    end
                                    if a5 ~= 0 then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                        t1 &= proto.STATE_MINIMIZED
                                        if t1 == 0 then
                                            a3 = 1
                                        end
                                    end
                                end
                            elseif a2 == 1 then
                                if a1:32 == proto.ROLE_DIALOG then
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                    a4 = mem64[stack + frame.act_ws]
                                    if t1:32 == a4:32 then
                                        a3 = 1
                                    else
                                        addr @a4, pstate.comp
                                        t0 = smem32[a4 + pstate.CompositorState.ws_slide_px]
                                        if t0 ~= 0 then
                                            a4:32 = mem32[a4 + pstate.CompositorState.prev_workspace]
                                            if t1:32 == a4:32 then
                                                a3 = 1
                                            end
                                        end
                                    end
                                end
                            elseif a2 == 2 then
                                if a1:32 == proto.ROLE_PANEL then
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.panel_visible]
                                    if t1:32 ~= 0 then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.anchor]
                                        if t1:32 == proto.ANCHOR_TOP then
                                            a3 = 1
                                        elseif t1:32 == proto.ANCHOR_BOTTOM then
                                            a3 = 1
                                        end
                                    end
                                end
                            elseif a2 == 3 then
                                if a1:32 == proto.ROLE_POPOVER then
                                    a3 = 1
                                end
                            else
                                if a1:32 == proto.ROLE_PANEL then
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.panel_visible]
                                    if t1:32 ~= 0 then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.anchor]
                                        if t1:32 == proto.ANCHOR_OVERLAY then
                                            a3 = 1
                                        end
                                    end
                                end
                            end
                            if a3 ~= 0 then
                                addr @t1, z_order_list
                                a4 = mem64[stack + frame.i]
                                mem32[t1 + cnt * 4] = a4:32
                                cnt += 1
                            end
                        end
                        a0 = mem64[stack + frame.i]
                        a0 += 1
                        mem64[stack + frame.i] = a0
                    end

                    // Insertion sort z_order_list[0..cnt) ascending by SurfaceSlot.z_order
                    a0 = 1
                    while a0 <u cnt do
                        mem64[stack + frame.i] = a0
                        addr @a1, z_order_list
                        a2:32 = mem32[a1 + a0 * 4]
                        a3 := a2
                        movi @t0, pstate.SurfaceSlot.SIZE
                        a3 *= t0
                        addr @t0, pstate.surfaces
                        a3 += t0
                        a3:32 = mem32[a3 + pstate.SurfaceSlot.z_order]

                        a4 := a0
                        while a4 >u 0 do
                            a5 := a4
                            a5 -= 1
                            t0:32 = mem32[a1 + a5 * 4]
                            t1 := t0
                            movi @a0, pstate.SurfaceSlot.SIZE
                            t1 *= a0
                            addr @a0, pstate.surfaces
                            t1 += a0
                            t1:32 = mem32[t1 + pstate.SurfaceSlot.z_order]
                            if t1:32 <=u a3:32 then
                                break
                            end
                            mem32[a1 + a4 * 4] = t0:32
                            a4 -= 1
                        end
                        mem32[a1 + a4 * 4] = a2:32
                        a0 = mem64[stack + frame.i]
                        a0 += 1
                    end

                    // Append sorted pass items into frame_plan.items
                    a0 = 0
                    mem64[stack + frame.j] = a0
                    while a0 <u cnt do
                        addr @t1, z_order_list
                        a0:32 = mem32[t1 + a0 * 4]
                        mem64[stack + frame.cur_s] = a0

                        t0 = mem64[stack + frame.pass]
                        if t0 == 0 then
                            // Pass 0: insert snap preview ghost right behind dragged window
                            addr @t1, pstate.comp
                            a1:32 = mem32[t1 + pstate.CompositorState.grab_mode]
                            if a1:32 == pstate.GRAB_MOVE then
                                a1:32 = mem32[t1 + pstate.CompositorState.snap_preview_mode]
                                if a1:32 == pstate.SNAP_NONE then
                                    a1:32 = mem32[t1 + pstate.CompositorState.snap_last_zone]
                                end
                                if a1:32 ~= pstate.SNAP_NONE then
                                    a1:32 = mem32[t1 + pstate.CompositorState.snap_anim_q16]
                                    if a1:32 ~= 0 then
                                        a1:32 = mem32[t1 + pstate.CompositorState.grab_slot]
                                        if a1:32 == a0:32 then
                                            movi @t1, FRAME_PLAN_MAX
                                            if pcnt <u t1 then
                                                addr @t0, frame_plan
                                                t0 += FramePlan.items
                                                a2 := pcnt
                                                a2 <<= 3
                                                t0 += a2
                                                t1 = PLAN_ITEM_SNAP_PREVIEW
                                                mem32[t0 + FramePlanItem.kind] = t1:32
                                                t1 = 0
                                                mem32[t0 + FramePlanItem.slot_idx] = t1:32
                                                pcnt += 1
                                                t1 = 1
                                                mem64[stack + frame.snap_drawn] = t1
                                            end
                                        end
                                    end
                                end
                            end
                        elseif t0 == 1 then
                            // Pass 1: insert modal scrim item right before dialog
                            movi @t1, FRAME_PLAN_MAX
                            if pcnt <u t1 then
                                addr @t0, frame_plan
                                t0 += FramePlan.items
                                a2 := pcnt
                                a2 <<= 3
                                t0 += a2
                                t1 = PLAN_ITEM_MODAL_SCRIM
                                mem32[t0 + FramePlanItem.kind] = t1:32
                                a0 = mem64[stack + frame.cur_s]
                                mem32[t0 + FramePlanItem.slot_idx] = a0:32
                                pcnt += 1
                            end
                        end

                        // Detect split_idx = first visible FLAG_BACKDROP_BLUR item needing a cache rebuild (or animating).
                        // Unconditionally splits BEFORE any cache rebuild so Phase 2 workers NEVER race on blur_scratch
                        // or read uncomposited lower layers. Clean-cached surfaces safely run in parallel in Phase 2!
                        t0 = mem64[stack + frame.split_idx]
                        movi @t1, FRAME_PLAN_MAX
                        if t0 == t1 then
                            a0 = mem64[stack + frame.cur_s]
                            invoke pstate.slot_ptr
                            mem64[stack + frame.slotp] = r0
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.surface_flags]
                            t0 &= proto.FLAG_BACKDROP_BLUR
                            if t0 ~= 0 then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.has_presented]
                                if t0:32 ~= 0 then
                                    t0 = mem64[r0 + pstate.SurfaceSlot.act_va]
                                    if t0 ~= 0 then
                                        // Any active geometry/open/resize animation or workspace slide forces sequential Phase 3
                                        a4 = 0
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.geom_anim_q16]
                                        movi @t1, math.SCALE_ONE
                                        if t0 <u t1 then
                                            a4 = 1
                                        end
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.open_anim_q16]
                                        if t0 <u t1 then
                                            a4 = 1
                                        end
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                        t0 &= proto.STATE_RESIZING
                                        if t0 ~= 0 then
                                            a4 = 1
                                        end
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.resize_settle]
                                        if t0:32 ~= 0 then
                                            a4 = 1
                                        end
                                        addr @t1, pstate.comp
                                        t0 = smem32[t1 + pstate.CompositorState.ws_slide_px]
                                        if t0 ~= 0 then
                                            a4 = 1
                                        end
                                        if a4 == 0 then
                                            a0 = mem64[stack + frame.cur_s]
                                            invoke pstate.blur_subrect_ptr
                                            if r0 ~= 0 then
                                                t0:32 = mem32[r0 + pstate.BlurSubrect.w_pt]
                                                t1:32 = mem32[r0 + pstate.BlurSubrect.h_pt]
                                                if t0:32 ~= 0 then
                                                    if t1:32 ~= 0 then
                                                        a4 = 1
                                                    end
                                                end
                                            end
                                            r0 = mem64[stack + frame.slotp]
                                        end
                                        if a4 ~= 0 then
                                            mem64[stack + frame.split_idx] = pcnt
                                        else
                                            // Compute canonical blur box & check whether this surface's backdrop cache needs rebuild
                                            a0 = smem32[r0 + pstate.SurfaceSlot.x]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16
                                            mem64[stack + frame.px_x] = r0

                                            a5 = mem64[stack + frame.slotp]
                                            a0 = smem32[a5 + pstate.SurfaceSlot.y]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16
                                            mem64[stack + frame.px_y] = r0

                                            a5 = mem64[stack + frame.slotp]
                                            a0:32 = mem32[a5 + pstate.SurfaceSlot.width]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16_min1
                                            mem64[stack + frame.px_w] = r0

                                            a5 = mem64[stack + frame.slotp]
                                            a0:32 = mem32[a5 + pstate.SurfaceSlot.height]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16_min1
                                            mem64[stack + frame.px_h] = r0

                                            // If backing buffer size differs from scaled logical size (e.g. non-stretch ROLE_PANEL),
                                            // composite_surface_slot clamps to act_width/act_height -> force sequential Phase 3.
                                            a5 = mem64[stack + frame.slotp]
                                            t0:32 = mem32[a5 + pstate.SurfaceSlot.act_width]
                                            t1 = mem64[stack + frame.px_w]
                                            if t0 ~= t1 then
                                                mem64[stack + frame.split_idx] = pcnt
                                            else
                                                t0:32 = mem32[a5 + pstate.SurfaceSlot.act_height]
                                                t1 = mem64[stack + frame.px_h]
                                                if t0 ~= t1 then
                                                    mem64[stack + frame.split_idx] = pcnt
                                                else
                                                    t0:32 = mem32[a5 + pstate.SurfaceSlot.role]
                                                    if t0:32 == proto.ROLE_PANEL then
                                                        t0:32 = mem32[a5 + pstate.SurfaceSlot.anchor]
                                                        if t0:32 == proto.ANCHOR_BOTTOM then
                                                            addr @t1, pstate.comp
                                                            a0 = smem32[t1 + pstate.CompositorState.dock_slide_px]
                                                            t0 = mem64[stack + frame.px_y]
                                                            t0 += a0
                                                            mem64[stack + frame.px_y] = t0
                                                        end
                                                    end

                                                    a0 := a5
                                                    a1 = mem64[stack + frame.px_x]
                                                    a2 = mem64[stack + frame.px_y]
                                                    a3 = mem64[stack + frame.px_w]
                                                    a4 = mem64[stack + frame.px_h]
                                                    addr_stack @a5, frame.bbox
                                                    invoke compute_surface_blur_box

                                                    a0 = mem64[stack + frame.slotp]
                                                    addr_stack @a1, frame.bbox
                                                    invoke surface_backdrop_needs_rebuild
                                                    if r0 ~= 0 then
                                                        mem64[stack + frame.split_idx] = pcnt
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end

                        // Append PLAN_ITEM_SURFACE
                        movi @t1, FRAME_PLAN_MAX
                        if pcnt <u t1 then
                            addr @t0, frame_plan
                            t0 += FramePlan.items
                            a2 := pcnt
                            a2 <<= 3
                            t0 += a2
                            t1 = PLAN_ITEM_SURFACE
                            mem32[t0 + FramePlanItem.kind] = t1:32
                            a0 = mem64[stack + frame.cur_s]
                            mem32[t0 + FramePlanItem.slot_idx] = a0:32
                            pcnt += 1
                        end

                        a0 = mem64[stack + frame.j]
                        a0 += 1
                        mem64[stack + frame.j] = a0
                    end

                    // End of Pass 0: append fallback snap preview if active & not yet drawn, then record pass0_end
                    t0 = mem64[stack + frame.pass]
                    if t0 == 0 then
                        t1 = mem64[stack + frame.snap_drawn]
                        if t1 == 0 then
                            addr @t1, pstate.comp
                            a1:32 = mem32[t1 + pstate.CompositorState.snap_preview_mode]
                            if a1:32 == pstate.SNAP_NONE then
                                a1:32 = mem32[t1 + pstate.CompositorState.snap_last_zone]
                            end
                            if a1:32 ~= pstate.SNAP_NONE then
                                a1:32 = mem32[t1 + pstate.CompositorState.snap_anim_q16]
                                if a1:32 ~= 0 then
                                    movi @t1, FRAME_PLAN_MAX
                                    if pcnt <u t1 then
                                        addr @t0, frame_plan
                                        t0 += FramePlan.items
                                        a2 := pcnt
                                        a2 <<= 3
                                        t0 += a2
                                        t1 = PLAN_ITEM_SNAP_PREVIEW
                                        mem32[t0 + FramePlanItem.kind] = t1:32
                                        t1 = 0
                                        mem32[t0 + FramePlanItem.slot_idx] = t1:32
                                        pcnt += 1
                                    end
                                end
                            end
                        end
                        addr @t0, frame_plan
                        mem32[t0 + FramePlan.pass0_end] = pcnt:32
                    end

                    t0 = mem64[stack + frame.pass]
                    t0 += 1
                    mem64[stack + frame.pass] = t0
                end

                t0 = mem64[stack + frame.split_idx]
                movi @t1, FRAME_PLAN_MAX
                if t0 == t1 then
                    t0 := pcnt
                end
                addr @t1, frame_plan
                mem32[t1 + FramePlan.count] = pcnt:32
                mem32[t1 + FramePlan.split_idx] = t0:32
            end
            ret
        end

    // render_plan_range(dst_s:*BlitSurface, start_idx: u32, end_idx: u32)
    // Renders frame_plan.items[start_idx .. end_idx) in exact Z order (re-entrant when no FLAG_BACKDROP_BLUR in range).
    align 4
    render_plan_range:
        do
            let dst_s @ abi.s0, cur @ abi.s1, lim @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 >=u a2 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dst_s := a0
                cur:32 := a1:32
                lim:32 := a2:32

                while cur <u lim do
                    addr @t0, frame_plan
                    t0 += FramePlan.items
                    t1 := cur
                    t1 <<= 3
                    t0 += t1
                    a0:32 = mem32[t0 + FramePlanItem.kind]
                    a1:32 = mem32[t0 + FramePlanItem.slot_idx]

                    if a0:32 == PLAN_ITEM_SURFACE then
                        a0 := a1
                        invoke pstate.slot_ptr
                        a1 := r0
                        a0 := dst_s
                        invoke composite_surface_slot
                    elseif a0:32 == PLAN_ITEM_SNAP_PREVIEW then
                        a0 := dst_s
                        invoke draw_snap_preview
                    elseif a0:32 == PLAN_ITEM_MODAL_SCRIM then
                        a0 := dst_s
                        invoke draw_modal_scrim
                    end

                    cur += 1
                end
            end
            ret
        end

    // desktop_band_cb(y0_rel, y1_rel, worker_id, plan_ptr:*const FramePlan) -> ret0 = 0
    // Phase 2 parallel horizontal band worker for Desktop mode:
    //   1. Per-band opaque window occlusion check over [0 .. min(pass0_end, split_idx))
    //   2. Wallpaper restore/crossfade (skipped if occluded)
    //   3. render_plan_range(&band_surf, start_k, split_idx)
    align 4
    desktop_band_cb:
        do
            let planp @ abi.s0, rx @ abi.s1, by0 @ abi.s2, rw @ abi.s3, band_h @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <=u a0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u8[blit.BlitSurface.SIZE], by1: u64, k_idx: u64, top_occ: u64, slotp: u64, px_x: u64, px_y: u64, px_w: u64, px_h: u64), align 16
                planp := a3
                rx = smem32[planp + FramePlan.rx]
                rw:32 = mem32[planp + FramePlan.rw]
                by0 = smem32[planp + FramePlan.ry]
                by0 += a0
                band_h := a1
                band_h -= a0
                t0 := by0
                t0 += band_h
                mem64[stack + frame.by1] = t0

                // Init stack-local BlitSurface clipped strictly to [rx, by0, rx + rw, by1)
                addr @t0, pstate.comp
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                addr_stack @a0, frame.surf
                a1 = mem64[t0 + pstate.CompositorState.scanout_va]
                a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                a3:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a4 := a2
                invoke blit.surface_init

                addr_stack @a0, frame.surf
                a1 := rx
                a2 := by0
                a3 := rx
                a3 += rw
                a4 = mem64[stack + frame.by1]
                invoke blit.set_clip

                // Per-band top-down opaque occlusion culling over [0 .. min(pass0_end, split_idx))
                t0 = pstate.SLOT_NONE
                mem64[stack + frame.top_occ] = t0
                addr @t0, pstate.comp
                t1 = smem32[t0 + pstate.CompositorState.ws_slide_px]
                if t1 == 0 then
                    a0:32 = mem32[planp + FramePlan.pass0_end]
                    a1:32 = mem32[planp + FramePlan.split_idx]
                    if a1 <u a0 then
                        a0 := a1
                    end
                    while a0 >u 0 do
                        a0 -= 1
                        mem64[stack + frame.k_idx] = a0
                        t0 := planp
                        t0 += FramePlan.items
                        t1 := a0
                        t1 <<= 3
                        t0 += t1
                        a1:32 = mem32[t0 + FramePlanItem.kind]
                        if a1:32 ~= PLAN_ITEM_SURFACE then
                            goto .next_occ
                        end
                        a0:32 = mem32[t0 + FramePlanItem.slot_idx]
                        invoke pstate.slot_ptr
                        a5 := r0

                        t0:32 = mem32[a5 + pstate.SurfaceSlot.surface_flags]
                        t0 &= proto.FLAG_PREMUL_ALPHA
                        if t0 ~= 0 then
                            goto .next_occ
                        end
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.states]
                        movi @t1, proto.STATE_RESIZING | proto.STATE_MINIMIZED
                        t0 &= t1
                        if t0 ~= 0 then
                            goto .next_occ
                        end
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.resize_settle]
                        if t0:32 ~= 0 then
                            goto .next_occ
                        end
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.closing]
                        if t0:32 ~= 0 then
                            goto .next_occ
                        end
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.has_presented]
                        if t0:32 == 0 then
                            goto .next_occ
                        end
                        t0 = mem64[a5 + pstate.SurfaceSlot.act_va]
                        if t0 == 0 then
                            goto .next_occ
                        end
                        movi @t1, math.SCALE_ONE
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.open_anim_q16]
                        if t0:32 <u t1:32 then
                            goto .next_occ
                        end
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.geom_anim_q16]
                        if t0:32 <u t1:32 then
                            goto .next_occ
                        end

                        mem64[stack + frame.slotp] = a5
                        a0 = smem32[a5 + pstate.SurfaceSlot.x]
                        a1 := sc_q
                        invoke math.scale_q16
                        mem64[stack + frame.px_x] = r0

                        a5 = mem64[stack + frame.slotp]
                        a0 = smem32[a5 + pstate.SurfaceSlot.y]
                        a1 := sc_q
                        invoke math.scale_q16
                        mem64[stack + frame.px_y] = r0

                        a5 = mem64[stack + frame.slotp]
                        a0:32 = mem32[a5 + pstate.SurfaceSlot.width]
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.px_w] = r0

                        a5 = mem64[stack + frame.slotp]
                        a0:32 = mem32[a5 + pstate.SurfaceSlot.height]
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.px_h] = r0

                        a5 = mem64[stack + frame.slotp]
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.act_width]
                        t1 = mem64[stack + frame.px_w]
                        if t0 <u t1 then
                            goto .next_occ
                        end
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.act_height]
                        t1 = mem64[stack + frame.px_h]
                        if t0 <u t1 then
                            goto .next_occ
                        end

                        t0:32 = mem32[a5 + pstate.SurfaceSlot.states]
                        movi @t1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                        t0 &= t1
                        if t0 ~= 0 then
                            a4 = 0
                        else
                            a0:32 = mem32[a5 + pstate.SurfaceSlot.corner_radius]
                            if a0:32 >u 0 then
                                a1 := sc_q
                                invoke math.scale_q16
                                a4 := r0
                                if a4 >s 0 then
                                    a4 += 1
                                end
                            else
                                a4 = 0
                            end
                        end

                        a0 = mem64[stack + frame.px_x]
                        a1 = mem64[stack + frame.px_y]
                        a2 = mem64[stack + frame.px_w]
                        a3 = mem64[stack + frame.px_h]
                        a2 += a0
                        a3 += a1
                        t0 := rx
                        t0 += rw
                        t1 = mem64[stack + frame.by1]

                        // Horizontal strip coverage of [rx, by0, rx+rw, by1)
                        if rx >=s a0 then
                            if t0 <=s a2 then
                                a5 := a1
                                a5 += a4
                                if by0 >=s a5 then
                                    a5 := a3
                                    a5 -= a4
                                    if t1 <=s a5 then
                                        a0 = mem64[stack + frame.k_idx]
                                        mem64[stack + frame.top_occ] = a0
                                        break
                                    end
                                end
                            end
                        end

                        // Vertical strip coverage of [rx, by0, rx+rw, by1)
                        if a4 >s 0 then
                            a5 := a0
                            a5 += a4
                            if rx >=s a5 then
                                a5 := a2
                                a5 -= a4
                                if t0 <=s a5 then
                                    if by0 >=s a1 then
                                        if t1 <=s a3 then
                                            a0 = mem64[stack + frame.k_idx]
                                            mem64[stack + frame.top_occ] = a0
                                            break
                                        end
                                    end
                                end
                            end
                        end

                    .next_occ:
                        a0 = mem64[stack + frame.k_idx]
                    end
                end

                a1 = mem64[stack + frame.top_occ]
                if a1 <s 0 then
                    a0 := rx
                    a1 := by0
                    a2 := rw
                    a3 := band_h
                    invoke restore_wallpaper_rect
                    a1 = 0
                end

                addr_stack @a0, frame.surf
                a2:32 = mem32[planp + FramePlan.split_idx]
                invoke render_plan_range

                r0 = 0
            end
            ret
        end

    // composite_dirty_rect(rect_ptr: *RectU32)
    // 3-Phase Race-Free Compositor Pipeline:
    //   Phase 1 (Main): pre-warm Night Light LUTs, build Z-sorted FramePlan (or OverviewPlan)
    //   Phase 2 (Parallel horizontal bands when >= 32768 px & >= (workers+1)*16 rows):
    //                   wallpaper + items[0..split_idx) (Desktop) OR backdrop + cards (Overview)
    //   Phase 3 (Main): items[split_idx..count) + Alt+Tab + drag ghost + cursor (Desktop),
    //                   title pill + workspace strip + Wingull + cursor (Overview), then parallel Night Light!
    align 4
    composite_dirty_rect:
        do
            let rptr @ abi.s0, rx @ abi.s1, ry @ abi.s2, rw @ abi.s3, rh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(surf: u8[blit.BlitSurface.SIZE], bl_spec: u8[surface.RetinaBlitSpec.SIZE], box_spec: u8[surface.RoundedBoxSpec.SIZE], i: u64), align 16
                rptr := a0
                rx:32 = mem32[rptr + devt.RectU32.x]
                ry:32 = mem32[rptr + devt.RectU32.y]
                rw:32 = mem32[rptr + devt.RectU32.w]
                rh:32 = mem32[rptr + devt.RectU32.h]
                if rw == 0 then
                    goto .done
                end
                if rh == 0 then
                    goto .done
                end

                // 1. Init main-thread BlitSurface clipped to [rx, ry, rx+rw, ry+rh)
                addr @t0, pstate.comp
                addr_stack @a0, frame.surf
                a1 = mem64[t0 + pstate.CompositorState.scanout_va]
                a2:32 = mem32[t0 + pstate.CompositorState.screen_w]
                a3:32 = mem32[t0 + pstate.CompositorState.screen_h]
                a4:32 = mem32[t0 + pstate.CompositorState.screen_w]
                invoke blit.surface_init

                addr_stack @a0, frame.surf
                a1 := rx
                a2 := ry
                a3 := rx
                a3 += rw
                a4 := ry
                a4 += rh
                invoke blit.set_clip

                // Phase 1a: Pre-warm Night Light LUTs once on main thread (workers ONLY read LUTs!)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.capture_clean]
                if t1:32 == 0 then
                    invoke prepare_night_light_luts
                end

                // Fail-closed LOCKED mode: skip ALL desktop passes, overview, Alt+Tab & drag ghost!
                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.locked]
                if a1:32 ~= 0 then
                    a0 := rx
                    a1 := ry
                    a2 := rw
                    a3 := rh
                    invoke lock.composite_lock_screen
                    goto .draw_cursor
                end

                // Multitasking View (Overview) 3-Phase pipeline
                a1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                if a1:32 ~= 0 then
                    addr_stack @a0, frame.surf
                    invoke composite_overview
                    // Keep Wingull top bar (visible ANCHOR_TOP ROLE_PANEL) rendered on top of Multitasking View!
                    a0 = 0
                    mem64[stack + frame.i] = a0
                    while a0 <u pstate.MAX_SURFACES do
                        invoke pstate.slot_ptr
                        t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        if t1:32 >=u 2 then
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t1:32 == proto.ROLE_PANEL then
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.panel_visible]
                                if t1:32 ~= 0 then
                                    t1:32 = mem32[r0 + pstate.SurfaceSlot.anchor]
                                    if t1:32 == proto.ANCHOR_TOP then
                                        a1 := r0
                                        addr_stack @a0, frame.surf
                                        invoke composite_surface_slot
                                    end
                                end
                            end
                        end
                        a0 = mem64[stack + frame.i]
                        a0 += 1
                        mem64[stack + frame.i] = a0
                    end
                    goto .draw_cursor
                end

                // Desktop Mode Phase 1: Build read-only Z-sorted FramePlan & find backdrop-blur split_idx
                a0 := rx
                a1 := ry
                a2 := rw
                a3 := rh
                invoke build_frame_plan

                // Desktop Mode Phase 2: Parallel horizontal bands (or zero-overhead inline when single-core/small)
                a0 := rw
                a1 := rh
                invoke pstate.should_parallel_bands
                if r0 ~= 0 then
                    addr @a0, pstate.porygon_pool
                    a1 := rh
                    addr @a2, desktop_band_cb
                    addr @a3, frame_plan
                    invoke workers.parallel_for
                else
                    a0 = 0
                    a1 := rh
                    a2 = 0
                    addr @a3, frame_plan
                    invoke desktop_band_cb
                end

                // Desktop Mode Phase 3 (Main Thread, sequential after barrier):
                // Render items[split_idx .. count) in exact Z order (Pelipper FLAG_BACKDROP_BLUR + popovers/overlays)
                addr @t0, frame_plan
                a1:32 = mem32[t0 + FramePlan.split_idx]
                a2:32 = mem32[t0 + FramePlan.count]
                if a1:32 <u a2:32 then
                    addr_stack @a0, frame.surf
                    invoke render_plan_range
                end

                // 3b. Alt+Tab frosted-glass window switcher overlay (on top of desktop & panels)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                if t1:32 ~= 0 then
                    addr_stack @a0, frame.surf
                    invoke draw_alttab_overlay
                end

                // 3c. Inter-process Drag-and-Drop ghost pill under CURSOR_COPY (skipped during clean screenshot capture)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.capture_clean]
                if t1:32 ~= 0 then
                    goto .done
                end
                t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                if t1:32 == pstate.GRAB_DRAG then
                    addr_stack @a0, frame.surf
                    invoke draw_drag_ghost
                end

            .draw_cursor:
                // Skip software cursor sprite & Night Light filter during clean screenshot capture
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.capture_clean]
                if t1:32 ~= 0 then
                    goto .done
                end
                // Skip software cursor blit when hardware cursor plane is active
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                if t1:32 ~= 0 then
                    goto .night_light
                end
                // 4. Composite active cached VEX vector cursor (hotspot-adjusted)
                t1 = mem64[t0 + pstate.CompositorState.active_cursor_ptr]
                if t1 ~= 0 then
                    addr_stack @a1, frame.bl_spec
                    mem64[a1 + surface.RetinaBlitSpec.src_pixels] = t1
                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                    mem32[a1 + surface.RetinaBlitSpec.src_width] = t1:32
                    mem32[a1 + surface.RetinaBlitSpec.dst_width] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                    mem32[a1 + surface.RetinaBlitSpec.src_height] = t1:32
                    mem32[a1 + surface.RetinaBlitSpec.dst_height] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_active_stride]
                    if t1 == 0 then
                        t1 = pstate.CURSOR_MAX_PX
                    end
                    mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = t1:32

                    a2 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a3 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                    a2 -= a3
                    mem32[a1 + surface.RetinaBlitSpec.dst_x] = a2:32

                    a2 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a3 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                    a2 -= a3
                    mem32[a1 + surface.RetinaBlitSpec.dst_y] = a2:32

                    t1 = 0
                    mem32[a1 + surface.RetinaBlitSpec.corner_radius] = t1:32
                    t1 = surface.BLIT_FLAG_PREMUL
                    mem32[a1 + surface.RetinaBlitSpec.flags] = t1:32
                    t1 = 0
                    mem32[a1 + surface.RetinaBlitSpec._pad] = t1:32
                    addr_stack @a0, frame.surf
                    invoke surface.blit_retina
                end

            .night_light:
                // 5. Night Light warmth filter (parallel horizontal bands when large, zero double-tinting)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.night_light]
                if t1:32 ~= 0 then
                    a0 := rw
                    a1 := rh
                    invoke pstate.should_parallel_bands
                    if r0 ~= 0 then
                        addr @a0, pstate.porygon_pool
                        a1 := rh
                        addr @a2, night_light_band_cb
                        a3 := rptr
                        invoke workers.parallel_for
                    else
                        a0 = 0
                        a1 := rh
                        a2 = 0
                        a3 := rptr
                        invoke night_light_band_cb
                    end
                end
            .done:
            end
            ret
        end

    // flush_client_frame_events() — sends EVENT_FRAME_SHOWN + EVENT_BUFFER_RELEASED strictly AFTER compose
    align 4
    flush_client_frame_events:
        do
            let i @ abi.s0, slotp @ abi.s1, now_ns @ abi.s2, rel_mask @ abi.s3, bit_idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fev: u8[proto.FrameEvent.SIZE], retry_bit: u64), align 16
                invoke usys.u_clock_monotonic
                now_ns := r0

                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.pending_notify]
                            if t0:32 ~= 0 then
                                t1 = 0
                                mem32[slotp + pstate.SurfaceSlot.pending_notify] = t1:32

                                addr_stack @t0, frame.fev
                                t1 = proto.EVENT_FRAME_SHOWN
                                mem16[t0 + proto.Header.kind] = t1
                                t1 = 0
                                mem16[t0 + proto.Header.flags] = t1
                                t1 = proto.FrameEvent.SIZE
                                mem32[t0 + proto.Header.size] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.last_frame_serial]
                                mem32[t0 + proto.Header.serial] = t1:32
                                t1:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                                mem32[t0 + proto.Header.aux] = t1:32
                                mem64[t0 + proto.FrameEvent.timestamp_ns] = now_ns

                                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                addr_stack @a1, frame.fev
                                a2 = proto.FrameEvent.SIZE
                                invoke pstate.send_channel_bytes

                                rel_mask:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                                t1 = 0
                                mem32[slotp + pstate.SurfaceSlot.release_mask] = t1:32

                                // Promote queued_slot_idx -> front_slot_idx and retire old front ONLY AFTER sampling!
                                a0 := i
                                invoke pstate.swap_slot_ptr
                                a1 = smem8[r0 + pstate.SurfaceSwapSlot.front_slot_idx]
                                a2:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                                mem8[r0 + pstate.SurfaceSwapSlot.front_slot_idx] = a2
                                t1 = 0xFF
                                mem8[r0 + pstate.SurfaceSwapSlot.queued_slot_idx] = t1
                                if a1 >=s 0 then
                                    if a1 ~= a2 then
                                        if a1 <u 32 then
                                            a0 = 1
                                            invoke math.shift_left_var_64
                                            rel_mask |= r0
                                        end
                                    end
                                end

                                t0:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                                if t0:32 <u 32 then
                                    a0 = 1
                                    a1 := t0
                                    invoke math.shift_left_var_64
                                    r0 = ~r0
                                    rel_mask &= r0
                                end
                                bit_idx = 0
                                while rel_mask:32 ~= 0 do
                                    t0 := rel_mask
                                    t0 &= 1
                                    if t0 ~= 0 then
                                        addr_stack @t0, frame.fev
                                        t1 = proto.EVENT_BUFFER_RELEASED
                                        mem16[t0 + proto.Header.kind] = t1
                                        t1 = 0
                                        mem16[t0 + proto.Header.flags] = t1
                                        mem32[t0 + proto.Header.aux] = bit_idx:32
                                        a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                        addr_stack @a1, frame.fev
                                        a2 = proto.FrameEvent.SIZE
                                        invoke pstate.send_channel_bytes
                                        if r0 ~= 0 then
                                            // Backpressure (ERR_AGAIN): re-set bit in release_mask so it is retried!
                                            a0 = 1
                                            a1 := bit_idx
                                            invoke math.shift_left_var_64
                                            t1:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                                            t1 |= r0
                                            mem32[slotp + pstate.SurfaceSlot.release_mask] = t1:32
                                        end
                                    end
                                    rel_mask >>= 1
                                    bit_idx += 1
                                end
                            else
                                // Retry any unsent EVENT_BUFFER_RELEASED bits left over from prior ERR_AGAIN backpressure
                                rel_mask:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                                if rel_mask:32 ~= 0 then
                                    t1 = 0
                                    mem32[slotp + pstate.SurfaceSlot.release_mask] = t1:32
                                    t0:32 = mem32[slotp + pstate.SurfaceSlot.act_slot_idx]
                                    if t0:32 <u 32 then
                                        a0 = 1
                                        a1 := t0
                                        invoke math.shift_left_var_64
                                        r0 = ~r0
                                        rel_mask &= r0
                                    end
                                    addr_stack @t0, frame.fev
                                    t1 = 0
                                    mem16[t0 + proto.Header.flags] = t1
                                    t1 = proto.FrameEvent.SIZE
                                    mem32[t0 + proto.Header.size] = t1:32
                                    t1:32 = mem32[slotp + pstate.SurfaceSlot.last_frame_serial]
                                    mem32[t0 + proto.Header.serial] = t1:32
                                    mem64[t0 + proto.FrameEvent.timestamp_ns] = now_ns
                                    bit_idx = 0
                                    while rel_mask:32 ~= 0 do
                                        t0 := rel_mask
                                        t0 &= 1
                                        if t0 ~= 0 then
                                            addr_stack @t0, frame.fev
                                            t1 = proto.EVENT_BUFFER_RELEASED
                                            mem16[t0 + proto.Header.kind] = t1
                                            mem32[t0 + proto.Header.aux] = bit_idx:32
                                            a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                            addr_stack @a1, frame.fev
                                            a2 = proto.FrameEvent.SIZE
                                            invoke pstate.send_channel_bytes
                                            if r0 ~= 0 then
                                                a0 = 1
                                                a1 := bit_idx
                                                invoke math.shift_left_var_64
                                                t1:32 = mem32[slotp + pstate.SurfaceSlot.release_mask]
                                                t1 |= r0
                                                mem32[slotp + pstate.SurfaceSlot.release_mask] = t1:32
                                            end
                                        end
                                        rel_mask >>= 1
                                        bit_idx += 1
                                    end
                                end
                            end

                            // Also promote & flush underlay 3D subsurface frame events strictly AFTER compose!
                            a0 := i
                            invoke pstate.swap_slot_ptr
                            t0 = mem8[r0 + pstate.SurfaceSwapSlot.sub_pending_notify]
                            if t0 ~= 0 then
                                t1 = 0
                                mem8[r0 + pstate.SurfaceSwapSlot.sub_pending_notify] = t1

                                rel_mask:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask]
                                mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32

                                a1 = smem8[r0 + pstate.SurfaceSwapSlot.sub_front_slot]
                                a2:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_act_slot_idx]
                                mem8[r0 + pstate.SurfaceSwapSlot.sub_front_slot] = a2
                                t1 = 0xFF
                                mem8[r0 + pstate.SurfaceSwapSlot.sub_queued_slot] = t1

                                // Emit EVENT_FRAME_SHOWN for underlay 3D subsurface
                                addr_stack @t0, frame.fev
                                t1 = proto.EVENT_FRAME_SHOWN
                                mem16[t0 + proto.Header.kind] = t1
                                t1 = proto.SWAP_FLAG_SUBSURFACE_3D
                                mem16[t0 + proto.Header.flags] = t1
                                t1 = proto.FrameEvent.SIZE
                                mem32[t0 + proto.Header.size] = t1:32
                                t1:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_last_serial]
                                mem32[t0 + proto.Header.serial] = t1:32
                                mem32[t0 + proto.Header.aux] = a2:32
                                mem64[t0 + proto.FrameEvent.timestamp_ns] = now_ns

                                // Promote old sub_front_slot into rel_mask before send clobbers registers
                                if a1 >=s 0 then
                                    if a1 ~= a2 then
                                        if a1 <u 32 then
                                            a0 = 1
                                            invoke math.shift_left_var_64
                                            rel_mask |= r0
                                        end
                                    end
                                end
                                a0 := i
                                invoke pstate.swap_slot_ptr
                                t0:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_act_slot_idx]
                                if t0:32 <u 32 then
                                    a0 = 1
                                    a1 := t0
                                    invoke math.shift_left_var_64
                                    r0 = ~r0
                                    rel_mask &= r0
                                end

                                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                addr_stack @a1, frame.fev
                                a2 = proto.FrameEvent.SIZE
                                invoke pstate.send_channel_bytes

                                bit_idx = 0
                                while rel_mask:32 ~= 0 do
                                    t0 := rel_mask
                                    t0 &= 1
                                    if t0 ~= 0 then
                                        addr_stack @t0, frame.fev
                                        t1 = proto.EVENT_BUFFER_RELEASED
                                        mem16[t0 + proto.Header.kind] = t1
                                        t1 = proto.SWAP_FLAG_SUBSURFACE_3D
                                        mem16[t0 + proto.Header.flags] = t1
                                        mem32[t0 + proto.Header.aux] = bit_idx:32
                                        a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                        addr_stack @a1, frame.fev
                                        a2 = proto.FrameEvent.SIZE
                                        invoke pstate.send_channel_bytes
                                        if r0 ~= 0 then
                                            // Backpressure (ERR_AGAIN): re-set bit in sub_release_mask so it is retried!
                                            a0 = 1
                                            a1 := bit_idx
                                            invoke math.shift_left_var_64
                                            mem64[stack + frame.retry_bit] = r0
                                            a0 := i
                                            invoke pstate.swap_slot_ptr
                                            t0 = mem64[stack + frame.retry_bit]
                                            t1:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask]
                                            t1 |= t0
                                            mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32
                                        end
                                    end
                                    rel_mask >>= 1
                                    bit_idx += 1
                                end
                            else
                                // Retry any unsent subsurface EVENT_BUFFER_RELEASED bits from prior ERR_AGAIN
                                rel_mask:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask]
                                if rel_mask:32 ~= 0 then
                                    t1 = 0
                                    mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32
                                    t1:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_last_serial]
                                    addr_stack @t0, frame.fev
                                    mem32[t0 + proto.Header.serial] = t1:32
                                    t1 = proto.FrameEvent.SIZE
                                    mem32[t0 + proto.Header.size] = t1:32
                                    mem64[t0 + proto.FrameEvent.timestamp_ns] = now_ns
                                    t0:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_act_slot_idx]
                                    if t0:32 <u 32 then
                                        a0 = 1
                                        a1 := t0
                                        invoke math.shift_left_var_64
                                        r0 = ~r0
                                        rel_mask &= r0
                                    end
                                    bit_idx = 0
                                    while rel_mask:32 ~= 0 do
                                        t0 := rel_mask
                                        t0 &= 1
                                        if t0 ~= 0 then
                                            addr_stack @t0, frame.fev
                                            t1 = proto.EVENT_BUFFER_RELEASED
                                            mem16[t0 + proto.Header.kind] = t1
                                            t1 = proto.SWAP_FLAG_SUBSURFACE_3D
                                            mem16[t0 + proto.Header.flags] = t1
                                            mem32[t0 + proto.Header.aux] = bit_idx:32
                                            a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                            addr_stack @a1, frame.fev
                                            a2 = proto.FrameEvent.SIZE
                                            invoke pstate.send_channel_bytes
                                            if r0 ~= 0 then
                                                a0 = 1
                                                a1 := bit_idx
                                                invoke math.shift_left_var_64
                                                mem64[stack + frame.retry_bit] = r0
                                                a0 := i
                                                invoke pstate.swap_slot_ptr
                                                t0 = mem64[stack + frame.retry_bit]
                                                t1:32 = mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask]
                                                t1 |= t0
                                                mem32[r0 + pstate.SurfaceSwapSlot.sub_release_mask] = t1:32
                                            end
                                        end
                                        rel_mask >>= 1
                                        bit_idx += 1
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // absorb_dirty_region(rx0, ry0, rx1, ry1) -> ret0 = 1 if absorbed, 0 otherwise
    // If any dirty rect intersects [rx0, ry0, rx1, ry1) and no single dirty rect already contains it,
    // drops smaller dirty rects absorbed by it and appends it.
    align 4
    absorb_dirty_region:
        do
            let rx0 @ abi.s0, ry0 @ abi.s1, rx1 @ abi.s2, ry1 @ abi.s3, cnt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                rx0 = sext32(a0)
                ry0 = sext32(a1)
                rx1 = sext32(a2)
                ry1 = sext32(a3)

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.full_repaint]
                if t1:32 ~= 0 then
                    goto .done_zero
                end
                cnt:32 = mem32[t0 + pstate.CompositorState.dirty_count]
                if cnt == 0 then
                    goto .done_zero
                end

                // Clamp region to [0, screen_w) x [0, screen_h)
                if rx0 <s 0 then
                    rx0 = 0
                end
                if ry0 <s 0 then
                    ry0 = 0
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                if rx1 >s t1 then
                    rx1 := t1
                end
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if ry1 >s t1 then
                    ry1 := t1
                end
                if rx1 <=s rx0 then
                    goto .done_zero
                end
                if ry1 <=s ry0 then
                    goto .done_zero
                end

                // Pass 1: check if already fully contained (skip) or intersecting (hit=1)
                a4 = 0
                a5 = 0
                t0 += pstate.CompositorState.dirty_rects
                while a5 <u cnt do
                    a0 = smem32[t0 + devt.RectU32.x]
                    a1 = smem32[t0 + devt.RectU32.y]
                    a2:32 = mem32[t0 + devt.RectU32.w]
                    a3:32 = mem32[t0 + devt.RectU32.h]
                    a2 += a0
                    a3 += a1
                    if a0 <=s rx0 then
                        if a1 <=s ry0 then
                            if a2 >=s rx1 then
                                if a3 >=s ry1 then
                                    r0 = 1
                                    goto .done
                                end
                            end
                        end
                    end
                    if a0 <s rx1 then
                        if a2 >s rx0 then
                            if a1 <s ry1 then
                                if a3 >s ry0 then
                                    a4 = 1
                                end
                            end
                        end
                    end
                    t0 += devt.RectU32.SIZE
                    a5 += 1
                end

                if a4 == 0 then
                    goto .done_zero
                end

                // Pass 2: compact dirty_rects in-place, dropping rects completely inside [rx0, ry0, rx1, ry1)
                a4 = 0                                      // write_idx
                a5 = 0                                      // read_idx
                addr @t0, pstate.comp
                t0 += pstate.CompositorState.dirty_rects
                while a5 <u cnt do
                    t1 := a5
                    t1 <<= 4
                    t1 += t0
                    a0 = smem32[t1 + devt.RectU32.x]
                    a1 = smem32[t1 + devt.RectU32.y]
                    a2:32 = mem32[t1 + devt.RectU32.w]
                    a3:32 = mem32[t1 + devt.RectU32.h]
                    a2 += a0
                    a3 += a1
                    // Check if completely absorbed inside [rx0, ry0, rx1, ry1)
                    if a0 >=s rx0 then
                        if a1 >=s ry0 then
                            if a2 <=s rx1 then
                                if a3 <=s ry1 then
                                    goto .skip_copy
                                end
                            end
                        end
                    end
                    if a4 ~= a5 then
                        a2:32 = mem32[t1 + devt.RectU32.w]
                        a3:32 = mem32[t1 + devt.RectU32.h]
                        t1 := a4
                        t1 <<= 4
                        t1 += t0
                        mem32[t1 + devt.RectU32.x] = a0:32
                        mem32[t1 + devt.RectU32.y] = a1:32
                        mem32[t1 + devt.RectU32.w] = a2:32
                        mem32[t1 + devt.RectU32.h] = a3:32
                    end
                    a4 += 1
                .skip_copy:
                    a5 += 1
                end

                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.dirty_count] = a4:32

                a0 := rx0
                a1 := ry0
                a2 := rx1
                a2 -= rx0
                a3 := ry1
                a3 -= ry0
                invoke pstate.add_dirty_px
                r0 = 1
                goto .done
            .done_zero:
                r0 = 0
            .done:
            end
            ret
        end

    // expand_blur_panel_dirty() — escalates Multitasking View partial damage to full repaint,
    // expands Alt+Tab partial damage to full switcher card + shadow margin, and expands any
    // dirty rect intersecting a visible ROLE_PANEL with FLAG_BACKDROP_BLUR to cover the full panel.
    align 4
    expand_blur_panel_dirty:
        do
            let s @ abi.s0, px0 @ abi.s1, py0 @ abi.s2, px1 @ abi.s3, py1 @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.full_repaint]
            if t1:32 ~= 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.dirty_count]
            if t1:32 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.locked]
            if t1:32 ~= 0 then
                ret
            end

            // Multitasking View: once settled with cached blurred+scrimmed backdrop, keep partial dirty rects
            // (and skip Pelipper's FLAG_BACKDROP_BLUR panel expansion). Otherwise escalate to full repaint.
            t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
            if t1:32 ~= 0 then
                t1:32 = mem32[t0 + pstate.CompositorState.overview_blur_valid]
                if t1:32 == pstate.OVERVIEW_BLUR_OVERVIEW then
                    t1 = mem64[t0 + pstate.CompositorState.overview_blur_va]
                    if t1 ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.wallpaper_fade_u8]
                        if t1:32 >=u 255 then
                            t1:32 = mem32[t0 + pstate.CompositorState.overview_anim_q16]
                            movi @a0, math.SCALE_ONE
                            if t1:32 >=u a0:32 then
                                ret
                            end
                        end
                    end
                end
                tail_invoke pstate.mark_full_repaint
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(slotp: u64, tw: u64, th: u64, gap: u64, pad: u64, ftr: u64, bcnt: u64, bi: u64, bj: u64, bbox: u64[5]), align 16
                addr @t0, pstate.comp
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                // Alt+Tab overlay runs rounded backdrop blur across card bounds -> expand intersecting dirty rects
                t1:32 = mem32[t0 + pstate.CompositorState.alttab_active]
                if t1:32 ~= 0 then
                    s:32 = mem32[t0 + pstate.CompositorState.alttab_count]
                    if s >u 0 then
                        if s >u 6 then
                            s = 6
                        end
                        a0 = 132
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.tw] = r0
                        a0 = 88
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.th] = r0
                        a0 = 14
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.gap] = r0
                        a0 = 18
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.pad] = r0
                        a0 = 24
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        mem64[stack + frame.ftr] = r0

                        // card_w = shown * tw + (shown - 1) * gap + 2 * pad
                        a0 = mem64[stack + frame.tw]
                        a0 *= s
                        a1 := s
                        a1 -= 1
                        a2 = mem64[stack + frame.gap]
                        a1 *= a2
                        a0 += a1
                        a2 = mem64[stack + frame.pad]
                        a2 <<= 1
                        a0 += a2
                        px1 := a0                           // card_w

                        // card_h = th + 2 * pad + footer_h
                        a1 = mem64[stack + frame.th]
                        a1 += a2
                        a2 = mem64[stack + frame.ftr]
                        a1 += a2
                        py1 := a1                           // card_h

                        addr @t0, pstate.comp
                        px0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        if px0 >u px1 then
                            px0 -= px1
                            px0 >>= 1
                        else
                            px0 = 0
                        end
                        py0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        if py0 >u py1 then
                            py0 -= py1
                            py0 >>= 1
                        else
                            py0 = 0
                        end
                        px1 += px0
                        py1 += py0

                        // Expand by scaled shadow margin (24 pt = 18 spread + 6 offset_y)
                        a0 = 24
                        a1 := sc_q
                        invoke math.scale_q16_min1
                        px0 -= r0
                        py0 -= r0
                        px1 += r0
                        py1 += r0

                        a0 := px0
                        a1 := py0
                        a2 := px1
                        a3 := py1
                        invoke absorb_dirty_region
                    end
                end

                // Collect all visible FLAG_BACKDROP_BLUR surfaces into z_order_list[0..bcnt),
                // sort bottom-to-top by surface_render_rank, and expand ONLY surfaces that need a cache rebuild!
                // Clean-cached surfaces NEVER expand dirty_rect (zero cost on self-damage / hover / SW cursor).
                t0 = 0
                mem64[stack + frame.bcnt] = t0
                s = 0
                while s <u pstate.MAX_SURFACES do
                    a0 := s
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.surface_flags]
                        t0 &= proto.FLAG_BACKDROP_BLUR
                        if t0 ~= 0 then
                            a4 = 1
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_PANEL then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.panel_visible]
                                if t0:32 == 0 then
                                    a4 = 0
                                else
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.anchor]
                                    if t0:32 == proto.ANCHOR_BOTTOM then
                                        addr @t1, pstate.comp
                                        a0 = smem32[t1 + pstate.CompositorState.dock_slide_px]
                                        a1 = smem32[t1 + pstate.CompositorState.dock_slide_target]
                                        if a1 >s 0 then
                                            if a0 >=s a1 then
                                                a4 = 0
                                            end
                                        end
                                    end
                                end
                            elseif t0:32 == proto.ROLE_WINDOW then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                t0 &= proto.STATE_MINIMIZED
                                if t0 ~= 0 then
                                    a4 = 0
                                else
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                    addr @t1, pstate.comp
                                    a0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                    if t0:32 ~= a0:32 then
                                        a4 = 0
                                    end
                                end
                            elseif t0:32 == proto.ROLE_DIALOG then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                t0 &= proto.STATE_MINIMIZED
                                if t0 ~= 0 then
                                    a4 = 0
                                else
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                    addr @t1, pstate.comp
                                    a0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                    if t0:32 ~= a0:32 then
                                        a4 = 0
                                    end
                                end
                            end
                            if a4 ~= 0 then
                                t0 = mem64[stack + frame.bcnt]
                                addr @t1, z_order_list
                                mem32[t1 + t0 * 4] = s:32
                                t0 += 1
                                mem64[stack + frame.bcnt] = t0
                            end
                        end
                    end
                    s += 1
                end

                // Insertion sort z_order_list[0..bcnt) ascending by surface_render_rank (bottom-to-top)
                a0 = 1
                t1 = mem64[stack + frame.bcnt]
                while a0 <u t1 do
                    mem64[stack + frame.bi] = a0
                    addr @t0, z_order_list
                    px0:32 = mem32[t0 + a0 * 4]                 // key_slot
                    a0 := px0
                    invoke pstate.slot_ptr
                    a0 := r0
                    invoke pstate.surface_render_rank
                    py0 := r0                                   // key_rank
                    a0 = mem64[stack + frame.bi]
                    mem64[stack + frame.bj] = a0
                    while a0 >u 0 do
                        a1 := a0
                        a1 -= 1
                        addr @t0, z_order_list
                        px1:32 = mem32[t0 + a1 * 4]             // prev_slot
                        a0 := px1
                        invoke pstate.slot_ptr
                        a0 := r0
                        invoke pstate.surface_render_rank
                        if r0 <=u py0 then
                            break
                        end
                        a0 = mem64[stack + frame.bj]
                        addr @t0, z_order_list
                        mem32[t0 + a0 * 4] = px1:32
                        a0 -= 1
                        mem64[stack + frame.bj] = a0
                    end
                    a0 = mem64[stack + frame.bj]
                    addr @t0, z_order_list
                    mem32[t0 + a0 * 4] = px0:32
                    a0 = mem64[stack + frame.bi]
                    a0 += 1
                    t1 = mem64[stack + frame.bcnt]
                end

                // Bottom-to-top pass: absorb dirty region ONLY for surfaces needing a cache rebuild,
                // and mark any higher-Z FLAG_BACKDROP_BLUR surface intersecting that expanded rect dirty=1.
                t0 = 0
                mem64[stack + frame.bi] = t0
                t1 = mem64[stack + frame.bcnt]
                while t0 <u t1 do
                    addr @t1, pstate.comp
                    a0:32 = mem32[t1 + pstate.CompositorState.full_repaint]
                    if a0:32 ~= 0 then
                        break
                    end

                    addr @t1, z_order_list
                    s:32 = mem32[t1 + t0 * 4]
                    a0 := s
                    invoke pstate.slot_ptr
                    mem64[stack + frame.slotp] = r0

                    a5 := r0
                    a0 = smem32[a5 + pstate.SurfaceSlot.x]
                    a1 := sc_q
                    invoke math.scale_q16
                    px0 := r0

                    a5 = mem64[stack + frame.slotp]
                    a0 = smem32[a5 + pstate.SurfaceSlot.y]
                    a1 := sc_q
                    invoke math.scale_q16
                    py0 := r0

                    a5 = mem64[stack + frame.slotp]
                    t0:32 = mem32[a5 + pstate.SurfaceSlot.role]
                    if t0:32 == proto.ROLE_PANEL then
                        t0:32 = mem32[a5 + pstate.SurfaceSlot.anchor]
                        if t0:32 == proto.ANCHOR_BOTTOM then
                            addr @t1, pstate.comp
                            a0 = smem32[t1 + pstate.CompositorState.dock_slide_px]
                            py0 += a0
                        end
                    end

                    a5 = mem64[stack + frame.slotp]
                    a0:32 = mem32[a5 + pstate.SurfaceSlot.width]
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    px1 := r0                                   // px_w

                    a5 = mem64[stack + frame.slotp]
                    a0:32 = mem32[a5 + pstate.SurfaceSlot.height]
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    py1 := r0                                   // px_h

                    a0 = mem64[stack + frame.slotp]
                    a1 := px0
                    a2 := py0
                    a3 := px1
                    a4 := py1
                    mem64[stack + frame.tw] = px0               // save surface physical origin X
                    mem64[stack + frame.th] = py0               // save surface physical origin Y
                    addr_stack @a5, frame.bbox
                    invoke compute_surface_blur_box

                    a0 = mem64[stack + frame.slotp]
                    addr_stack @a1, frame.bbox
                    invoke surface_backdrop_needs_rebuild
                    if r0 ~= 0 then
                        // Screen-clipped blur rect -> absorb into dirty region & invalidate higher-Z backdrops
                        addr_stack @t1, frame.bbox
                        px0 = mem64[t1 + 0]
                        py0 = mem64[t1 + 8]
                        px1 = mem64[t1 + 16]
                        py1 = mem64[t1 + 24]
                        a0 := px0
                        a1 := py0
                        a2 := px1
                        a3 := py1
                        invoke absorb_dirty_region
                        if r0 ~= 0 then
                            a0 := s
                            a1 := px0
                            a2 := py0
                            a3 := px1
                            a4 := py1
                            invoke pstate.invalidate_backdrops_above
                        end
                    end

                    // Secondary blur sub-rect (Wingull popovers/menus, Pelipper context menu):
                    // absorb screen-clipped subrect into dirty region whenever dirty intersects it
                    // (zero Hall-of-Mirrors self-feedback when hovering items inside frosted glass popovers!)
                    addr @t1, pstate.comp
                    a0:32 = mem32[t1 + pstate.CompositorState.full_repaint]
                    if a0:32 == 0 then
                        a0 := s
                        invoke pstate.blur_subrect_ptr
                        if r0 ~= 0 then
                            t0:32 = mem32[r0 + pstate.BlurSubrect.w_pt]
                            t1:32 = mem32[r0 + pstate.BlurSubrect.h_pt]
                            if t0:32 ~= 0 then
                                if t1:32 ~= 0 then
                                    mem64[stack + frame.gap] = r0
                                    a0 = smem32[r0 + pstate.BlurSubrect.x_pt]
                                    a1 := sc_q
                                    invoke math.scale_q16
                                    px0 = mem64[stack + frame.tw]
                                    px0 += r0

                                    a4 = mem64[stack + frame.gap]
                                    a0 = smem32[a4 + pstate.BlurSubrect.y_pt]
                                    a1 := sc_q
                                    invoke math.scale_q16
                                    py0 = mem64[stack + frame.th]
                                    py0 += r0

                                    a4 = mem64[stack + frame.gap]
                                    a0:32 = mem32[a4 + pstate.BlurSubrect.w_pt]
                                    a1 := sc_q
                                    invoke math.scale_q16_min1
                                    px1 := px0
                                    px1 += r0

                                    a4 = mem64[stack + frame.gap]
                                    a0:32 = mem32[a4 + pstate.BlurSubrect.h_pt]
                                    a1 := sc_q
                                    invoke math.scale_q16_min1
                                    py1 := py0
                                    py1 += r0

                                    addr @t0, pstate.comp
                                    t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                                    if px0 <s 0 then
                                        px0 = 0
                                    end
                                    if px1 >s t1 then
                                        px1 := t1
                                    end
                                    t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                                    if py0 <s 0 then
                                        py0 = 0
                                    end
                                    if py1 >s t1 then
                                        py1 := t1
                                    end
                                    if px1 >s px0 then
                                        if py1 >s py0 then
                                            a0 := px0
                                            a1 := py0
                                            a2 := px1
                                            a3 := py1
                                            invoke absorb_dirty_region
                                            if r0 ~= 0 then
                                                a0 := s
                                                a1 := px0
                                                a2 := py0
                                                a3 := px1
                                                a4 := py1
                                                invoke pstate.invalidate_backdrops_above
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end

                    t0 = mem64[stack + frame.bi]
                    t0 += 1
                    mem64[stack + frame.bi] = t0
                    t1 = mem64[stack + frame.bcnt]
                end
            end
            ret
        end

    // coalesce_dirty_rects(rects_ptr, count) -> ret0 = new_count (<= count)
    // Deduplicates contained rects, merges all strictly overlapping rects into disjoint unions,
    // and merges touching rects when union_area <= area(A) + area(B) + 8192 so no pixel is
    // composited or transferred to VRAM twice in the same frame.
    align 4
    coalesce_dirty_rects:
        do
            let rptr @ abi.s0, n @ abi.s1, i @ abi.s2, j @ abi.s3, merged @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <=u 1 then
                r0 := a1
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ax0: u64, ay0: u64, ax1: u64, ay1: u64, bx0: u64, by0: u64, bx1: u64, by1: u64, ux0: u64, uy0: u64, ux1: u64, uy1: u64), align 16
                rptr := a0
                n := a1
                merged = 1

                while merged ~= 0 do
                    if n <=u 1 then
                        break
                    end
                    merged = 0
                    i = 0
                    while i <u n do
                        t0 := i
                        t0 <<= 4
                        t0 += rptr
                        a0 = smem32[t0 + devt.RectU32.x]
                        a1 = smem32[t0 + devt.RectU32.y]
                        a2:32 = mem32[t0 + devt.RectU32.w]
                        a3:32 = mem32[t0 + devt.RectU32.h]
                        a2 += a0
                        a3 += a1
                        mem64[stack + frame.ax0] = a0
                        mem64[stack + frame.ay0] = a1
                        mem64[stack + frame.ax1] = a2
                        mem64[stack + frame.ay1] = a3

                        j := i
                        j += 1
                        while j <u n do
                            t0 := j
                            t0 <<= 4
                            t0 += rptr
                            a0 = smem32[t0 + devt.RectU32.x]
                            a1 = smem32[t0 + devt.RectU32.y]
                            a2:32 = mem32[t0 + devt.RectU32.w]
                            a3:32 = mem32[t0 + devt.RectU32.h]
                            a2 += a0
                            a3 += a1
                            mem64[stack + frame.bx0] = a0
                            mem64[stack + frame.by0] = a1
                            mem64[stack + frame.bx1] = a2
                            mem64[stack + frame.by1] = a3

                            // 1. If A completely contains B -> drop B
                            a4 = mem64[stack + frame.ax0]
                            a5 = mem64[stack + frame.ay0]
                            t0 = mem64[stack + frame.ax1]
                            t1 = mem64[stack + frame.ay1]
                            if a4 <=s a0 then
                                if a5 <=s a1 then
                                    if t0 >=s a2 then
                                        if t1 >=s a3 then
                                            goto .drop_b
                                        end
                                    end
                                end
                            end

                            // 2. If B completely contains A -> copy B into A, drop B
                            if a0 <=s a4 then
                                if a1 <=s a5 then
                                    if a2 >=s t0 then
                                        if a3 >=s t1 then
                                            mem64[stack + frame.ax0] = a0
                                            mem64[stack + frame.ay0] = a1
                                            mem64[stack + frame.ax1] = a2
                                            mem64[stack + frame.ay1] = a3
                                            t0 := i
                                            t0 <<= 4
                                            t0 += rptr
                                            mem32[t0 + devt.RectU32.x] = a0:32
                                            mem32[t0 + devt.RectU32.y] = a1:32
                                            a2 -= a0
                                            a3 -= a1
                                            mem32[t0 + devt.RectU32.w] = a2:32
                                            mem32[t0 + devt.RectU32.h] = a3:32
                                            goto .drop_b
                                        end
                                    end
                                end
                            end

                            // 3. Check overlap or touching: ax0 <= bx1 && ax1 >= bx0 && ay0 <= by1 && ay1 >= by0
                            if a4 <=s a2 then
                                if t0 >=s a0 then
                                    if a5 <=s a3 then
                                        if t1 >=s a1 then
                                            // Compute bounding union
                                            if a4 <s a0 then
                                                mem64[stack + frame.ux0] = a4
                                            else
                                                mem64[stack + frame.ux0] = a0
                                            end
                                            if a5 <s a1 then
                                                mem64[stack + frame.uy0] = a5
                                            else
                                                mem64[stack + frame.uy0] = a1
                                            end
                                            if t0 >s a2 then
                                                mem64[stack + frame.ux1] = t0
                                            else
                                                mem64[stack + frame.ux1] = a2
                                            end
                                            if t1 >s a3 then
                                                mem64[stack + frame.uy1] = t1
                                            else
                                                mem64[stack + frame.uy1] = a3
                                            end

                                            // Strictly overlapping rects ALWAYS merge (guarantees disjoint output)
                                            if a4 <s a2 then
                                                if t0 >s a0 then
                                                    if a5 <s a3 then
                                                        if t1 >s a1 then
                                                            goto .commit_union
                                                        end
                                                    end
                                                end
                                            end

                                            // Merely touching rects merge if union_area <= area(A) + area(B) + 8192
                                            t0 -= a4
                                            t1 -= a5
                                            t0 *= t1                        // area(A)
                                            a2 -= a0
                                            a3 -= a1
                                            a2 *= a3                        // area(B)
                                            t0 += a2
                                            movi @t1, 8192
                                            t0 += t1                        // budget = area(A) + area(B) + 8192

                                            a0 = mem64[stack + frame.ux1]
                                            a1 = mem64[stack + frame.ux0]
                                            a0 -= a1
                                            a2 = mem64[stack + frame.uy1]
                                            a3 = mem64[stack + frame.uy0]
                                            a2 -= a3
                                            a0 *= a2                        // area(union)
                                            if a0 <=u t0 then
                                            .commit_union:
                                                a0 = mem64[stack + frame.ux0]
                                                a1 = mem64[stack + frame.uy0]
                                                a2 = mem64[stack + frame.ux1]
                                                a3 = mem64[stack + frame.uy1]
                                                mem64[stack + frame.ax0] = a0
                                                mem64[stack + frame.ay0] = a1
                                                mem64[stack + frame.ax1] = a2
                                                mem64[stack + frame.ay1] = a3
                                                t0 := i
                                                t0 <<= 4
                                                t0 += rptr
                                                mem32[t0 + devt.RectU32.x] = a0:32
                                                mem32[t0 + devt.RectU32.y] = a1:32
                                                a2 -= a0
                                                a3 -= a1
                                                mem32[t0 + devt.RectU32.w] = a2:32
                                                mem32[t0 + devt.RectU32.h] = a3:32
                                                goto .drop_b
                                            end
                                        end
                                    end
                                end
                            end

                            j += 1
                            continue

                        .drop_b:
                            n -= 1
                            if j <u n then
                                t0 := n
                                t0 <<= 4
                                t0 += rptr
                                t1 := j
                                t1 <<= 4
                                t1 += rptr
                                a0 = mem64[t0]
                                a1 = mem64[t0 + 8]
                                mem64[t1] = a0
                                mem64[t1 + 8] = a1
                            end
                            merged = 1
                        end
                        i += 1
                    end
                end

                r0 := n
            end
            ret
        end

    // present_secondary_outputs() — composites & presents enabled secondary outputs k = 1..output_count-1.
    // Never called on single-monitor boots (output_count <= 1). Enforces fail-closed lock backdrop across ALL outputs.
    align 4
    present_secondary_outputs:
        do
            let k @ abi.s0, outp @ abi.s1, ow @ abi.s2, oh @ abi.s3, ox @ abi.s4, oy @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u8[blit.BlitSurface.SIZE], bl_spec: u8[surface.RetinaBlitSpec.SIZE], ocnt: u64, act_ws: u64, pass: u64, i: u64, cnt: u64), align 16
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.output_count]
                if a0 <=u 1 then
                    goto .done
                end
                if a0 >u devt.DISP_MAX_OUTPUTS then
                    a0 = devt.DISP_MAX_OUTPUTS
                end
                mem64[stack + frame.ocnt] = a0
                a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                mem64[stack + frame.act_ws] = a0

                k = 1
                t0 = mem64[stack + frame.ocnt]
                while k <u t0 do
                    outp := k
                    movi @t0, pstate.OutputSlot.SIZE
                    outp *= t0
                    addr @t0, pstate.comp
                    outp += t0
                    outp += pstate.CompositorState.outputs

                    t0:32 = mem32[outp + pstate.OutputSlot.enabled]
                    if t0:32 == 0 then
                        goto .next_out
                    end
                    a1 = mem64[outp + pstate.OutputSlot.scanout_va]
                    if a1 == 0 then
                        goto .next_out
                    end
                    t0 = mem64[outp + pstate.OutputSlot.scanout_backing_id]
                    if t0 == 0 then
                        goto .next_out
                    end
                    t0:32 = mem32[outp + pstate.OutputSlot.in_flight]
                    if t0:32 ~= 0 then
                        goto .next_out
                    end

                    ox = smem32[outp + pstate.OutputSlot.origin_x_px]
                    oy = smem32[outp + pstate.OutputSlot.origin_y_px]
                    ow:32 = mem32[outp + pstate.OutputSlot.width_px]
                    oh:32 = mem32[outp + pstate.OutputSlot.height_px]

                    addr_stack @a0, frame.surf
                    a2 := ow
                    a3 := oh
                    a4 := ow
                    invoke blit.surface_init

                    addr_stack @a0, frame.surf
                    a1 = 0
                    a2 = 0
                    a3 := ow
                    a4 := oh
                    invoke blit.set_clip

                    // Fail-closed LOCKED mode: solid dark lock backdrop across ALL secondary outputs!
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.locked]
                    if t1:32 ~= 0 then
                        addr_stack @a0, frame.surf
                        a1 = 0
                        a2 = 0
                        a3 := ow
                        a4 := oh
                        movi @a5, 0xFF0D111A
                        invoke blit.fill_rect
                        goto .draw_sec_cursor
                    end

                    // Clean theme-calibrated secondary desktop backdrop
                    t1:32 = mem32[t0 + pstate.CompositorState.theme]
                    if t1:32 == color.THEME_DARK then
                        movi @a5, 0xFF1A2230
                    else
                        movi @a5, 0xFF283A52
                    end
                    addr_stack @a0, frame.surf
                    a1 = 0
                    a2 = 0
                    a3 := ow
                    a4 := oh
                    invoke blit.fill_rect

                    // Set translation offset for composite_surface_slot
                    addr @t0, out_off_x_px
                    mem32[t0] = ox:32
                    addr @t0, out_off_y_px
                    mem32[t0] = oy:32

                    // Composite ROLE_WINDOW (pass 0), ROLE_DIALOG (pass 1), ROLE_POPOVER (pass 2)
                    // sorted ascending by z_order (matching primary output) and translated by (-ox, -oy)
                    t0 = 0
                    mem64[stack + frame.pass] = t0
                    while t0 <u 3 do
                        a0 = 0
                        mem64[stack + frame.cnt] = a0
                        mem64[stack + frame.i] = a0
                        while a0 <u pstate.MAX_SURFACES do
                            invoke pstate.slot_ptr
                            t1:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            if t1:32 >=u 2 then
                                a1:32 = mem32[r0 + pstate.SurfaceSlot.role]
                                a2 = mem64[stack + frame.pass]
                                a3 = 0
                                if a2 == 0 then
                                    if a1:32 == proto.ROLE_WINDOW then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                        a4 = mem64[stack + frame.act_ws]
                                        if t1:32 == a4:32 then
                                            t1:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                            t1 &= proto.STATE_MINIMIZED
                                            if t1 == 0 then
                                                a3 = 1
                                            end
                                        end
                                    end
                                elseif a2 == 1 then
                                    if a1:32 == proto.ROLE_DIALOG then
                                        t1:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                                        a4 = mem64[stack + frame.act_ws]
                                        if t1:32 == a4:32 then
                                            a3 = 1
                                        end
                                    end
                                else
                                    if a1:32 == proto.ROLE_POPOVER then
                                        a3 = 1
                                    end
                                end
                                if a3 ~= 0 then
                                    a1 = mem64[stack + frame.cnt]
                                    a2 = mem64[stack + frame.i]
                                    addr @t1, z_order_list
                                    mem32[t1 + a1 * 4] = a2:32
                                    a1 += 1
                                    mem64[stack + frame.cnt] = a1
                                end
                            end
                            a0 = mem64[stack + frame.i]
                            a0 += 1
                            mem64[stack + frame.i] = a0
                        end

                        // Insertion sort z_order_list[0..cnt) ascending by z_order
                        a0 = 1
                        a1 = mem64[stack + frame.cnt]
                        while a0 <u a1 do
                            mem64[stack + frame.i] = a0
                            addr @a1, z_order_list
                            a2:32 = mem32[a1 + a0 * 4]
                            a0 := a2
                            invoke pstate.slot_ptr
                            a3:32 = mem32[r0 + pstate.SurfaceSlot.z_order]
                            a4 = mem64[stack + frame.i]
                            while a4 >u 0 do
                                a5 := a4
                                a5 -= 1
                                t0:32 = mem32[a1 + a5 * 4]
                                t1 := t0
                                movi @a0, pstate.SurfaceSlot.SIZE
                                t1 *= a0
                                addr @a0, pstate.surfaces
                                t1 += a0
                                t1:32 = mem32[t1 + pstate.SurfaceSlot.z_order]
                                if t1:32 <=u a3:32 then
                                    break
                                end
                                mem32[a1 + a4 * 4] = t0:32
                                a4 -= 1
                            end
                            mem32[a1 + a4 * 4] = a2:32
                            a0 = mem64[stack + frame.i]
                            a0 += 1
                            a1 = mem64[stack + frame.cnt]
                        end

                        // Composite sorted slots for this pass
                        a0 = 0
                        mem64[stack + frame.i] = a0
                        a1 = mem64[stack + frame.cnt]
                        while a0 <u a1 do
                            addr @t1, z_order_list
                            a0:32 = mem32[t1 + a0 * 4]
                            invoke pstate.slot_ptr
                            a1 := r0
                            addr_stack @a0, frame.surf
                            invoke composite_surface_slot
                            a0 = mem64[stack + frame.i]
                            a0 += 1
                            mem64[stack + frame.i] = a0
                            a1 = mem64[stack + frame.cnt]
                        end

                        t0 = mem64[stack + frame.pass]
                        t0 += 1
                        mem64[stack + frame.pass] = t0
                    end

                    // Restore zero translation offset immediately
                    t1 = 0
                    addr @t0, out_off_x_px
                    mem32[t0] = t1:32
                    addr @t0, out_off_y_px
                    mem32[t0] = t1:32

                .draw_sec_cursor:
                    // Draw hardware cursor translated by (-ox, -oy) if pointer overlaps this secondary output
                    addr @t0, pstate.comp
                    t1 = mem64[t0 + pstate.CompositorState.active_cursor_ptr]
                    if t1 ~= 0 then
                        a2 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        a3 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                        a2 -= a3
                        a2 -= ox
                        a4 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                        a5 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                        a4 -= a5
                        a4 -= oy
                        addr_stack @a1, frame.bl_spec
                        mem64[a1 + surface.RetinaBlitSpec.src_pixels] = t1
                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                        mem32[a1 + surface.RetinaBlitSpec.src_width] = t1:32
                        mem32[a1 + surface.RetinaBlitSpec.dst_width] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                        mem32[a1 + surface.RetinaBlitSpec.src_height] = t1:32
                        mem32[a1 + surface.RetinaBlitSpec.dst_height] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_active_stride]
                        if t1 == 0 then
                            t1 = pstate.CURSOR_MAX_PX
                        end
                        mem32[a1 + surface.RetinaBlitSpec.src_stride_px] = t1:32
                        mem32[a1 + surface.RetinaBlitSpec.dst_x] = a2:32
                        mem32[a1 + surface.RetinaBlitSpec.dst_y] = a4:32
                        t1 = 0
                        mem32[a1 + surface.RetinaBlitSpec.corner_radius] = t1:32
                        t1 = surface.BLIT_FLAG_PREMUL
                        mem32[a1 + surface.RetinaBlitSpec.flags] = t1:32
                        t1 = 0
                        mem32[a1 + surface.RetinaBlitSpec._pad] = t1:32
                        addr_stack @a0, frame.surf
                        invoke surface.blit_retina
                    end

                    // Submit IO_OP_PRESENT for secondary output k (PresentReq.surf_flags = k)
                    addr @a0, sec_damage_rect
                    t0 = 0
                    mem32[a0 + devt.RectU32.x] = t0:32
                    mem32[a0 + devt.RectU32.y] = t0:32
                    mem32[a0 + devt.RectU32.w] = ow:32
                    mem32[a0 + devt.RectU32.h] = oh:32

                    addr @a0, present_req
                    a1 = 0
                    t0 = 0
                    while a1 <u devt.PresentReq.SIZE do
                        mem64[a0 + a1] = t0
                        a1 += 8
                    end
                    t1 = mem64[outp + pstate.OutputSlot.scanout_backing_id]
                    mem64[a0 + devt.PresentReq.backing_id] = t1
                    mem32[a0 + devt.PresentReq.width] = ow:32
                    mem32[a0 + devt.PresentReq.height] = oh:32
                    t1:32 = mem32[outp + pstate.OutputSlot.stride_bytes]
                    mem32[a0 + devt.PresentReq.stride_bytes] = t1:32
                    t1 = devt.FMT_XRGB8888
                    mem16[a0 + devt.PresentReq.format] = t1
                    mem16[a0 + devt.PresentReq.surf_flags] = k

                    addr @t0, pstate.comp
                    t1 = mem64[t0 + pstate.CompositorState.present_seq]
                    t1 += 1
                    mem64[t0 + pstate.CompositorState.present_seq] = t1
                    mem64[a0 + devt.PresentReq.present_id] = t1
                    addr @t1, sec_damage_rect
                    mem64[a0 + devt.PresentReq.damage_ptr] = t1
                    t1 = 1
                    mem32[a0 + devt.PresentReq.damage_count] = t1:32

                    addr @a1, present_sqe
                    a2 = 0
                    t1 = 0
                    while a2 <u ipc.IoSubmitEntry.SIZE do
                        mem64[a1 + a2] = t1
                        a2 += 8
                    end
                    t1 = pstate.KEY_PRESENT_SEC
                    t1 += k
                    mem64[a1 + ipc.IoSubmitEntry.user_key] = t1
                    movi @t1, pstate.HANDLE_DISPLAY
                    mem64[a1 + ipc.IoSubmitEntry.target] = t1
                    t1 = ipc.IO_OP_PRESENT
                    mem16[a1 + ipc.IoSubmitEntry.opcode] = t1
                    mem64[a1 + ipc.IoSubmitEntry.buf_off] = a0

                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    addr @t0, pstate.comp
                    a1 = mem64[t0 + pstate.CompositorState.port_h]
                    addr @a2, present_sqe
                    a3 = 1
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        t1 = 1
                        mem32[outp + pstate.OutputSlot.in_flight] = t1:32
                    end

                .next_out:
                    k += 1
                    t0 = mem64[stack + frame.ocnt]
                end
            .done:
            end
            ret
        end

    // remote_accum_rect(x: u32, y: u32, w: u32, h: u32) — unions rect into comp.remote_accum_* (0-alloc)
    align 4
    remote_accum_rect:
        do
            let rx @ abi.arg0, ry @ abi.arg1, rw @ abi.arg2, rh @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            if rw == 0 then
                ret
            end
            if rh == 0 then
                ret
            end
            rx = sext32(rx)
            ry = sext32(ry)
            rw = sext32(rw)
            rh = sext32(rh)
            rw += rx                                    // x1 = x + w
            rh += ry                                    // y1 = y + h
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.remote_accum_valid]
            if t1:32 == 0 then
                mem32[t0 + pstate.CompositorState.remote_accum_x0] = rx:32
                mem32[t0 + pstate.CompositorState.remote_accum_y0] = ry:32
                mem32[t0 + pstate.CompositorState.remote_accum_x1] = rw:32
                mem32[t0 + pstate.CompositorState.remote_accum_y1] = rh:32
                t1 = 1
                mem32[t0 + pstate.CompositorState.remote_accum_valid] = t1:32
            else
                t1 = smem32[t0 + pstate.CompositorState.remote_accum_x0]
                if rx <s t1 then
                    mem32[t0 + pstate.CompositorState.remote_accum_x0] = rx:32
                end
                t1 = smem32[t0 + pstate.CompositorState.remote_accum_y0]
                if ry <s t1 then
                    mem32[t0 + pstate.CompositorState.remote_accum_y0] = ry:32
                end
                t1 = smem32[t0 + pstate.CompositorState.remote_accum_x1]
                if rw >s t1 then
                    mem32[t0 + pstate.CompositorState.remote_accum_x1] = rw:32
                end
                t1 = smem32[t0 + pstate.CompositorState.remote_accum_y1]
                if rh >s t1 then
                    mem32[t0 + pstate.CompositorState.remote_accum_y1] = rh:32
                end
            end
            ret
        end

    // send_remote_frame_damage(rects_ptr, rect_cnt, dmg_flags) — sends REMOTE_FRAME_DAMAGE if credits > 0,
    // else unions rects into comp.remote_accum_* (never blocks local 60 Hz scanout!).
    align 4
    send_remote_frame_damage:
        do
            let rptr @ abi.s0, rcnt @ abi.s1, dflg @ abi.s2, outn @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1 = mem64[t0 + pstate.CompositorState.remote_h]
            if t1 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
            t1 &= proto.REMOTE_CAP_VIEW
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(msg: u8[proto.RemoteFrameDamage.SIZE + proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE]), align 16
                rptr := a0
                rcnt := a1
                dflg := a2
                if rcnt >u proto.MAX_DAMAGE_RECTS then
                    rcnt = proto.MAX_DAMAGE_RECTS
                end

                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.remote_credits]
                if t1:32 == 0 then
                    // No credits: accumulate damage union without blocking local scanout
                    i = 0
                    while i <u rcnt do
                        a0 := i
                        a0 <<= 4
                        a0 += rptr
                        a1:32 = mem32[a0 + devt.RectU32.y]
                        a2:32 = mem32[a0 + devt.RectU32.w]
                        a3:32 = mem32[a0 + devt.RectU32.h]
                        a0:32 = mem32[a0 + devt.RectU32.x]
                        invoke remote_accum_rect
                        i += 1
                    end
                    goto .done
                end

                // Consume 1 credit
                t1 -= 1
                mem32[t0 + pstate.CompositorState.remote_credits] = t1:32

                // Copy incoming rects into msg payload
                outn := rcnt
                if outn >u 0 then
                    addr_stack @a0, frame.msg
                    a0 += proto.RemoteFrameDamage.SIZE
                    a1 := rptr
                    a2 := outn
                    a2 <<= 4
                    invoke mem.copy
                end

                // Merge any prior accumulated damage rect
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.remote_accum_valid]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.remote_accum_valid] = t1:32
                    a0 = smem32[t0 + pstate.CompositorState.remote_accum_x0]
                    a1 = smem32[t0 + pstate.CompositorState.remote_accum_y0]
                    a2 = smem32[t0 + pstate.CompositorState.remote_accum_x1]
                    a3 = smem32[t0 + pstate.CompositorState.remote_accum_y1]
                    if a2 >s a0 then
                        if a3 >s a1 then
                            a2 -= a0                    // aw
                            a3 -= a1                    // ah
                            if outn <u proto.MAX_DAMAGE_RECTS then
                                addr_stack @t0, frame.msg
                                t0 += proto.RemoteFrameDamage.SIZE
                                t1 := outn
                                t1 <<= 4
                                t0 += t1
                                mem32[t0 + proto.DamageRect.x] = a0:32
                                mem32[t0 + proto.DamageRect.y] = a1:32
                                mem32[t0 + proto.DamageRect.width] = a2:32
                                mem32[t0 + proto.DamageRect.height] = a3:32
                                outn += 1
                            else
                                // Collapse into full screen rect if 16 rects already full
                                addr @t1, pstate.comp
                                addr_stack @t0, frame.msg
                                t0 += proto.RemoteFrameDamage.SIZE
                                a0 = 0
                                mem32[t0 + proto.DamageRect.x] = a0:32
                                mem32[t0 + proto.DamageRect.y] = a0:32
                                a0:32 = mem32[t1 + pstate.CompositorState.screen_w]
                                mem32[t0 + proto.DamageRect.width] = a0:32
                                a0:32 = mem32[t1 + pstate.CompositorState.screen_h]
                                mem32[t0 + proto.DamageRect.height] = a0:32
                                outn = 1
                                dflg |= proto.REMOTE_DMG_FULL_FRAME
                            end
                        end
                    end
                end

                // Build RemoteFrameDamage header
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    dflg |= proto.REMOTE_DMG_LOCKED
                end

                a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.px_to_pt
                i := r0                                 // cursor_x_pt

                addr @t0, pstate.comp
                a0 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                invoke math.px_to_pt
                a3 := r0                                // cursor_y_pt (preserve across a0 clobber on aapcs64)

                addr @t1, pstate.comp
                addr_stack @t0, frame.msg
                a0 = proto.REMOTE_FRAME_DAMAGE
                mem16[t0 + proto.Header.kind] = a0
                a0 = 0
                mem16[t0 + proto.Header.flags] = a0
                a2 := outn
                a2 <<= 4
                a2 += proto.RemoteFrameDamage.SIZE
                mem32[t0 + proto.Header.size] = a2:32
                a0 = mem64[t1 + pstate.CompositorState.present_seq]
                mem32[t0 + proto.Header.serial] = a0:32
                a0:32 = mem32[t1 + pstate.CompositorState.remote_scanout_gen]
                mem32[t0 + proto.Header.aux] = a0:32
                mem32[t0 + proto.RemoteFrameDamage.flags] = dflg:32
                mem16[t0 + proto.RemoteFrameDamage.cursor_x_pt] = i
                mem16[t0 + proto.RemoteFrameDamage.cursor_y_pt] = a3
                a0:32 = mem32[t1 + pstate.CompositorState.rendered_cursor_kind]
                if a0:32 >=u pstate.CURSOR_KIND_COUNT then
                    a0 = proto.CURSOR_DEFAULT
                end
                mem16[t0 + proto.RemoteFrameDamage.cursor_kind] = a0
                mem16[t0 + proto.RemoteFrameDamage.rect_count] = outn

                a0 = mem64[t1 + pstate.CompositorState.remote_h]
                addr_stack @a1, frame.msg
                invoke pstate.send_channel_bytes
            .done:
            end
            ret
        end

    // flush_remote_damage_accum() — immediately sends accumulated remote damage when REMOTE_FRAME_ACK restores credits
    align 4
    flush_remote_damage_accum:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1 = mem64[t0 + pstate.CompositorState.remote_h]
            if t1 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.remote_credits]
            if t1:32 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.remote_accum_valid]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, locals(r: u8[devt.RectU32.SIZE]), align 16
                addr @t0, pstate.comp
                t1 = 0
                mem32[t0 + pstate.CompositorState.remote_accum_valid] = t1:32
                a0 = smem32[t0 + pstate.CompositorState.remote_accum_x0]
                a1 = smem32[t0 + pstate.CompositorState.remote_accum_y0]
                a2 = smem32[t0 + pstate.CompositorState.remote_accum_x1]
                a3 = smem32[t0 + pstate.CompositorState.remote_accum_y1]
                if a2 >s a0 then
                    if a3 >s a1 then
                        a2 -= a0
                        a3 -= a1
                        addr_stack @t0, frame.r
                        mem32[t0 + devt.RectU32.x] = a0:32
                        mem32[t0 + devt.RectU32.y] = a1:32
                        mem32[t0 + devt.RectU32.w] = a2:32
                        mem32[t0 + devt.RectU32.h] = a3:32
                        addr_stack @a0, frame.r
                        a1 = 1
                        a2 = 0
                        invoke send_remote_frame_damage
                    end
                end
            end
            ret
        end

    // compose_and_present() — composites dirty regions at <=60 Hz cadence, submits 2-credit IO_OP_PRESENT,
    // and notifies clients strictly AFTER submit succeeds.
    align 4
    compose_and_present:
        do
            let rcnt @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.dpms_blanked]
            if t1:32 ~= 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.needs_compose]
            if t1:32 == 0 then
                ret
            end
            t1:32 = mem32[t0 + pstate.CompositorState.present_in_flight]
            if t1:32 ~= 0 then
                ret
            end
            t1 = mem64[t0 + pstate.CompositorState.scanout_va]
            if t1 == 0 then
                ret
            end
            t1 = mem64[t0 + pstate.CompositorState.wallpaper_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(start_ns: u64, rem_flags: u64), align 16
                // 60 Hz compositor frame pacing (0 ms idle latency, 0% idle CPU when settled)
                invoke usys.u_clock_monotonic
                a3 := r0
                mem64[stack + frame.start_ns] = a3
                addr @t0, pstate.comp
                a0 = mem64[t0 + pstate.CompositorState.last_present_ns]
                if a0 ~= 0 then
                    if a3 >=u a0 then
                        a1 := a3
                        a1 -= a0
                        movi @t1, PACE_MIN_INTERVAL_NS
                        if a1 <u t1 then
                            t1:32 = mem32[t0 + pstate.CompositorState.pace_timer_armed]
                            if t1:32 ~= 0 then
                                goto .done
                            end
                            a2 := a0
                            movi @t1, PACE_TARGET_NS
                            a2 += t1
                            a0 = sc.SYS_PORT_TIMER
                            a1 = mem64[t0 + pstate.CompositorState.port_h]
                            a3 = pstate.KEY_PACE_TIMER
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                addr @t0, pstate.comp
                                t1 = 1
                                mem32[t0 + pstate.CompositorState.pace_timer_armed] = t1:32
                                goto .done
                            end
                            // SYS_PORT_TIMER failed -> present immediately rather than dropping the frame!
                        end
                    end
                end

                // Ensure active dynamic VEX cursor sprite matches current hover/grab state & scale
                invoke pstate.resolve_effective_cursor
                a0 := r0
                invoke ensure_cursor_rendered

                // Include previous & new cursor (only when SW cursor moved/changed!) and drag ghost rects if not doing full repaint
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.full_repaint]
                if t1:32 == 0 then
                    t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                    if t1:32 ~= 0 then
                        // HW cursor active: skip old/new cursor dirty rects (clear stale SW cursor once on 0->1 transition)
                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_valid]
                        if t1:32 ~= 0 then
                            a0:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_x]
                            a1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_y]
                            a2:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_w]
                            a3:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_h]
                            t1 = 0
                            mem32[t0 + pstate.CompositorState.cursor_drawn_valid] = t1:32
                            invoke pstate.add_dirty_px
                        end
                    else
                        a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        a4 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                        a0 -= a4                                    // cur_x
                        a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                        a4 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                        a1 -= a4                                    // cur_y

                        a5 = 0
                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_dirty]
                        if t1:32 ~= 0 then
                            a5 = 1
                        else
                            t1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_valid]
                            if t1:32 == 0 then
                                a5 = 1
                            else
                                t1 = smem32[t0 + pstate.CompositorState.cursor_drawn_x]
                                if a0 ~= t1 then
                                    a5 = 1
                                else
                                    t1 = smem32[t0 + pstate.CompositorState.cursor_drawn_y]
                                    if a1 ~= t1 then
                                        a5 = 1
                                    else
                                        a2:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                                        t1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_w]
                                        if a2:32 ~= t1:32 then
                                            a5 = 1
                                        else
                                            a3:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                                            t1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_h]
                                            if a3:32 ~= t1:32 then
                                                a5 = 1
                                            end
                                        end
                                    end
                                end
                            end
                        end

                        if a5 ~= 0 then
                            t1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_valid]
                            if t1:32 ~= 0 then
                                a0:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_x]
                                a1:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_y]
                                a2:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_w]
                                a3:32 = mem32[t0 + pstate.CompositorState.cursor_drawn_h]
                                invoke pstate.add_dirty_px
                            end
                            addr @t0, pstate.comp
                            a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                            a4 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                            a0 -= a4
                            a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                            a4 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                            a1 -= a4
                            a2:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                            a3:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                            invoke pstate.add_dirty_px
                        end
                    end

                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.drag_ghost_valid]
                    if t1:32 ~= 0 then
                        a0 = 96
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.scale_q16_min1
                        a2 := r0
                        a3 := r0
                        addr @t0, pstate.comp
                        a0 = smem32[t0 + pstate.CompositorState.drag_ghost_x]
                        a1 = smem32[t0 + pstate.CompositorState.drag_ghost_y]
                        invoke pstate.add_dirty_px
                    end
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if t1:32 == pstate.GRAB_DRAG then
                        a0 = 4
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.scale_q16
                        idx := r0
                        a0 = 96
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.scale_q16_min1
                        a2 := r0
                        a3 := r0
                        addr @t0, pstate.comp
                        a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                        a0 -= idx
                        a1 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                        a1 -= idx
                        invoke pstate.add_dirty_px
                    end

                    // Expand any dirty rect intersecting overview, Alt+Tab, or a frosted backdrop-blur panel
                    invoke expand_blur_panel_dirty
                end

                // Build final present_rects[0..rcnt)
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.full_repaint]
                if t1:32 ~= 0 then
                    rcnt = 1
                    addr @a0, present_rects
                    t1 = 0
                    mem32[a0 + devt.RectU32.x] = t1:32
                    mem32[a0 + devt.RectU32.y] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                    mem32[a0 + devt.RectU32.w] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                    mem32[a0 + devt.RectU32.h] = t1:32
                else
                    rcnt:32 = mem32[t0 + pstate.CompositorState.dirty_count]
                    if rcnt == 0 then
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                        mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.output_count]
                        if t1:32 >u 1 then
                            invoke present_secondary_outputs
                        end
                        invoke flush_client_frame_events
                        goto .done
                    end
                    if rcnt >u pstate.MAX_DIRTY_RECTS then
                        rcnt = 1
                        addr @a0, present_rects
                        t1 = 0
                        mem32[a0 + devt.RectU32.x] = t1:32
                        mem32[a0 + devt.RectU32.y] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        mem32[a0 + devt.RectU32.w] = t1:32
                        t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        mem32[a0 + devt.RectU32.h] = t1:32
                    else
                        addr @a0, present_rects
                        a1 := t0
                        a1 += pstate.CompositorState.dirty_rects
                        a2 := rcnt
                        a2 <<= 4
                        invoke mem.copy
                        if rcnt >u 1 then
                            addr @a0, present_rects
                            a1 := rcnt
                            invoke coalesce_dirty_rects
                            rcnt := r0
                        end
                    end
                end

                // Composite each disjoint dirty rect into scanout_va
                idx = 0
                while idx <u rcnt do
                    a0 := idx
                    a0 <<= 4
                    addr @t0, present_rects
                    a0 += t0
                    invoke composite_dirty_rect
                    idx += 1
                end

                // Record hotspot-adjusted drawn software cursor rect (only when SW cursor was blitted) & drag ghost rect
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.hw_cursor_active]
                if t1:32 == 0 then
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a1 = smem32[t0 + pstate.CompositorState.cursor_hot_x]
                    a0 -= a1
                    mem32[t0 + pstate.CompositorState.cursor_drawn_x] = a0:32

                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a1 = smem32[t0 + pstate.CompositorState.cursor_hot_y]
                    a0 -= a1
                    mem32[t0 + pstate.CompositorState.cursor_drawn_y] = a0:32

                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_w]
                    mem32[t0 + pstate.CompositorState.cursor_drawn_w] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_h]
                    mem32[t0 + pstate.CompositorState.cursor_drawn_h] = t1:32
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.cursor_drawn_valid] = t1:32
                else
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.cursor_drawn_valid] = t1:32
                end

                t1:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                if t1:32 == pstate.GRAB_DRAG then
                    a0 = 4
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    invoke math.scale_q16
                    addr @t0, pstate.comp
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_x]
                    a0 -= r0
                    mem32[t0 + pstate.CompositorState.drag_ghost_x] = a0:32
                    a0 = smem32[t0 + pstate.CompositorState.pointer_px_y]
                    a0 -= r0
                    mem32[t0 + pstate.CompositorState.drag_ghost_y] = a0:32
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.drag_ghost_valid] = t1:32
                else
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.drag_ghost_valid] = t1:32
                end

                // Build PresentReq & IoSubmitEntry for 2-credit IO_OP_PRESENT
                addr @a0, present_req
                a1 = 0
                t0 = 0
                while a1 <u devt.PresentReq.SIZE do
                    mem64[a0 + a1] = t0
                    a1 += 8
                end
                addr @t0, pstate.comp
                t1 = mem64[t0 + pstate.CompositorState.scanout_backing_id]
                mem64[a0 + devt.PresentReq.backing_id] = t1
                t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                mem32[a0 + devt.PresentReq.width] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                mem32[a0 + devt.PresentReq.height] = t1:32
                t1:32 = mem32[t0 + pstate.CompositorState.screen_stride_bytes]
                mem32[a0 + devt.PresentReq.stride_bytes] = t1:32
                t1 = devt.FMT_XRGB8888
                mem16[a0 + devt.PresentReq.format] = t1

                t1 = mem64[t0 + pstate.CompositorState.present_seq]
                t1 += 1
                mem64[t0 + pstate.CompositorState.present_seq] = t1
                mem64[a0 + devt.PresentReq.present_id] = t1
                addr @t1, present_rects
                mem64[a0 + devt.PresentReq.damage_ptr] = t1
                mem32[a0 + devt.PresentReq.damage_count] = rcnt:32

                addr @a1, present_sqe
                a2 = 0
                t1 = 0
                while a2 <u ipc.IoSubmitEntry.SIZE do
                    mem64[a1 + a2] = t1
                    a2 += 8
                end
                t1 = pstate.KEY_PRESENT
                mem64[a1 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, pstate.HANDLE_DISPLAY
                mem64[a1 + ipc.IoSubmitEntry.target] = t1
                t1 = ipc.IO_OP_PRESENT
                mem16[a1 + ipc.IoSubmitEntry.opcode] = t1
                mem64[a1 + ipc.IoSubmitEntry.buf_off] = a0

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t0, pstate.comp
                a1 = mem64[t0 + pstate.CompositorState.port_h]
                addr @a2, present_sqe
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r0 == 1 then
                    addr @t0, pstate.comp
                    a4 = 0
                    t1:32 = mem32[t0 + pstate.CompositorState.cursor_dirty]
                    if t1:32 ~= 0 then
                        a4 |= proto.REMOTE_DMG_CURSOR_MOVED
                    end
                    t1:32 = mem32[t0 + pstate.CompositorState.full_repaint]
                    if t1:32 ~= 0 then
                        a4 |= proto.REMOTE_DMG_FULL_FRAME
                    end
                    mem64[stack + frame.rem_flags] = a4
                    t1 = 1
                    mem32[t0 + pstate.CompositorState.present_in_flight] = t1:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.needs_compose] = t1:32
                    mem32[t0 + pstate.CompositorState.full_repaint] = t1:32
                    mem32[t0 + pstate.CompositorState.dirty_count] = t1:32
                    mem32[t0 + pstate.CompositorState.cursor_dirty] = t1:32
                    t1 = mem64[stack + frame.start_ns]
                    mem64[t0 + pstate.CompositorState.last_present_ns] = t1
                    // Send EVENT_FRAME_SHOWN + EVENT_BUFFER_RELEASED strictly AFTER IO_OP_PRESENT submit succeeds
                    invoke flush_client_frame_events
                    // Composite & present enabled secondary outputs (zero overhead on single-monitor!)
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.output_count]
                    if t1:32 >u 1 then
                        invoke present_secondary_outputs
                    end
                    // Notify optional HANDLE_REMOTE subscriber (2-credit paced, never blocks local 60 Hz scanout!)
                    addr @t0, pstate.comp
                    t1 = mem64[t0 + pstate.CompositorState.remote_h]
                    if t1 ~= 0 then
                        t1:32 = mem32[t0 + pstate.CompositorState.remote_caps]
                        t1 &= proto.REMOTE_CAP_VIEW
                        if t1 ~= 0 then
                            addr @a0, present_rects
                            a1 := rcnt
                            a2 = mem64[stack + frame.rem_flags]
                            invoke send_remote_frame_damage
                        end
                    end
                else
                    // Backpressure (e.g. ERR_AGAIN when < 2 CQ credits): arm 8 ms retry timer
                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.retry_timer_armed]
                    if t1:32 == 0 then
                        invoke usys.u_clock_monotonic
                        a2 := r0
                        movi @t1, RETRY_DELAY_NS
                        a2 += t1
                        a0 = sc.SYS_PORT_TIMER
                        addr @t0, pstate.comp
                        a1 = mem64[t0 + pstate.CompositorState.port_h]
                        a3 = pstate.KEY_RETRY_TIMER
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, pstate.comp
                            t1 = 1
                            mem32[t0 + pstate.CompositorState.retry_timer_armed] = t1:32
                        end
                    end
                end
            .done:
            end
            ret
        end

    // capture_screenshot(window_mode: u32) — clean lock-gated non-cursor, non-drag-ghost, non-Night-Light capture.
    // Composites wallpaper + windows + panels into a fresh VmObj, compacts focused-window bounds in-place if requested,
    // unmaps, seals permanently RO+NX, and sends SHELL_SCREENSHOT_READY + moved RO VmObj to Emerald over HANDLE_SHELL.
    align 4
    capture_screenshot:
        do
            let cap_x @ abi.s0, cap_y @ abi.s1, cap_w @ abi.s2, cap_h @ abi.s3, cap_vmo @ abi.s4, cap_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rect: u8[devt.RectU32.SIZE], msg: u8[proto.ScreenshotReadyMsg.SIZE], wmode: u64, sw: u64, sh: u64, cap_flags: u64, full_bytes: u64, saved_scan: u64, sc_q: u64, slotp: u64), align 16
                mem64[stack + frame.wmode] = a0
                cap_vmo = 0
                cap_va = 0
                t0 = 0
                mem64[stack + frame.full_bytes] = t0
                mem64[stack + frame.cap_flags] = t0

                // Fail-closed security & precondition gates
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.locked]
                if t1:32 ~= 0 then
                    goto .cleanup
                end
                t1:32 = mem32[t0 + pstate.CompositorState.lock_mode]
                if t1:32 ~= 0 then
                    goto .cleanup
                end
                t1:32 = mem32[t0 + pstate.CompositorState.has_shell]
                if t1:32 == 0 then
                    goto .cleanup
                end
                a1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                a2:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if a1 == 0 then
                    goto .cleanup
                end
                if a2 == 0 then
                    goto .cleanup
                end
                movi @t1, 7680
                if a1 >u t1 then
                    goto .cleanup
                end
                movi @t1, 4320
                if a2 >u t1 then
                    goto .cleanup
                end
                mem64[stack + frame.sw] = a1
                mem64[stack + frame.sh] = a2
                a3:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a3

                // Default to full-screen bounds [0, 0, screen_w, screen_h)
                cap_x = 0
                cap_y = 0
                cap_w := a1
                cap_h := a2

                // Optional focused-window bounds clipped to display
                a0 = mem64[stack + frame.wmode]
                if a0 ~= 0 then
                    addr @t0, pstate.comp
                    a0 = smem32[t0 + pstate.CompositorState.focused_slot]
                    if a0 >=s 0 then
                        if a0 <s pstate.MAX_SURFACES then
                            invoke pstate.slot_ptr
                            mem64[stack + frame.slotp] = r0
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                            if t0:32 >=u 2 then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.closing]
                                if t0:32 == 0 then
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.has_presented]
                                    if t0:32 ~= 0 then
                                        t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                        t0 &= proto.STATE_MINIMIZED
                                        if t0 == 0 then
                                            a0 = smem32[r0 + pstate.SurfaceSlot.x]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16
                                            cap_x := r0

                                            a2 = mem64[stack + frame.slotp]
                                            a0 = smem32[a2 + pstate.SurfaceSlot.y]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16
                                            cap_y := r0

                                            a2 = mem64[stack + frame.slotp]
                                            a0:32 = mem32[a2 + pstate.SurfaceSlot.width]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16_min1
                                            cap_w := r0

                                            a2 = mem64[stack + frame.slotp]
                                            a0:32 = mem32[a2 + pstate.SurfaceSlot.height]
                                            a1 = mem64[stack + frame.sc_q]
                                            invoke math.scale_q16_min1
                                            cap_h := r0

                                            // Clip [cap_x, cap_y, cap_x+cap_w, cap_y+cap_h) to [0, 0, sw, sh)
                                            a0 := cap_x
                                            a0 += cap_w             // x1
                                            a1 := cap_y
                                            a1 += cap_h             // y1
                                            if cap_x <s 0 then
                                                cap_x = 0
                                            end
                                            if cap_y <s 0 then
                                                cap_y = 0
                                            end
                                            t0 = mem64[stack + frame.sw]
                                            if a0 >s t0 then
                                                a0 := t0
                                            end
                                            t1 = mem64[stack + frame.sh]
                                            if a1 >s t1 then
                                                a1 := t1
                                            end
                                            if a0 >s cap_x then
                                                if a1 >s cap_y then
                                                    cap_w := a0
                                                    cap_w -= cap_x
                                                    cap_h := a1
                                                    cap_h -= cap_y
                                                    t0 = proto.SCREENSHOT_FLAG_WINDOW
                                                    mem64[stack + frame.cap_flags] = t0
                                                    goto .rect_ready
                                                end
                                            end
                                            // Clipped empty -> fall back to full screen
                                            cap_x = 0
                                            cap_y = 0
                                            cap_w = mem64[stack + frame.sw]
                                            cap_h = mem64[stack + frame.sh]
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

            .rect_ready:
                // Allocate fresh RW VmObj with full-screen stride backing (aligned to 4 KiB)
                a1 = mem64[stack + frame.sw]
                a2 = mem64[stack + frame.sh]
                a1 *= a2
                a1 <<= 2
                a1 += 4095
                movi @t0, 4095
                t0 = ~t0
                a1 &= t0
                mem64[stack + frame.full_bytes] = a1

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, pstate.HANDLE_SELF_JOB
                a2 = mem64[stack + frame.full_bytes]
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                cap_vmo := r0

                movi @a0, pstate.HANDLE_SELF_SPACE
                a1 = 0
                a2 := cap_vmo
                a3 = 0
                a4 = mem64[stack + frame.full_bytes]
                movi @a5, mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                cap_va := r0

                // Clean composite [cap_x, cap_y, cap_w, cap_h) into cap_va (skipping cursor, drag ghost & Night Light)
                addr @t0, pstate.comp
                t1 = mem64[t0 + pstate.CompositorState.scanout_va]
                mem64[stack + frame.saved_scan] = t1
                mem64[t0 + pstate.CompositorState.scanout_va] = cap_va
                t1 = 1
                mem32[t0 + pstate.CompositorState.capture_clean] = t1:32

                addr_stack @a0, frame.rect
                mem32[a0 + devt.RectU32.x] = cap_x:32
                mem32[a0 + devt.RectU32.y] = cap_y:32
                mem32[a0 + devt.RectU32.w] = cap_w:32
                mem32[a0 + devt.RectU32.h] = cap_h:32
                invoke composite_dirty_rect

                // Always restore scanout_va & capture_clean immediately
                addr @t0, pstate.comp
                t1 = mem64[stack + frame.saved_scan]
                mem64[t0 + pstate.CompositorState.scanout_va] = t1
                t1 = 0
                mem32[t0 + pstate.CompositorState.capture_clean] = t1:32

                // If capturing a sub-rectangle, compact rows in-place (dst <= src for every pixel!)
                a0 = mem64[stack + frame.sw]
                a1 = 0
                if cap_x ~= 0 then
                    a1 = 1
                elseif cap_y ~= 0 then
                    a1 = 1
                elseif cap_w ~= a0 then
                    a1 = 1
                end
                if a1 ~= 0 then
                    a2 = 0                              // row = 0..cap_h-1
                    while a2 <u cap_h do
                        a3 := cap_y
                        a3 += a2
                        a3 *= a0                        // (cap_y + row) * sw
                        a3 += cap_x
                        a3 <<= 2
                        a3 += cap_va                    // src_row

                        a4 := a2
                        a4 *= cap_w
                        a4 <<= 2
                        a4 += cap_va                    // dst_row

                        a5 = 0                          // col = 0..cap_w-1
                        while a5 <u cap_w do
                            t0:32 = mem32[a3 + a5 * 4]
                            mem32[a4 + a5 * 4] = t0:32
                            a5 += 1
                        end
                        a2 += 1
                    end
                end

                // Unmap cap_va from Porygon before sealing RO+NX
                a0 = sc.SYS_VM_UNMAP
                movi @a1, pstate.HANDLE_SELF_SPACE
                a2 := cap_va
                a3 = mem64[stack + frame.full_bytes]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                cap_va = 0

                // Seal cap_vmo permanently RO+NX
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := cap_vmo
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end

                // Build ScreenshotReadyMsg & send with moved RO VmObj over HANDLE_SHELL to emerald.exe
                addr_stack @t0, frame.msg
                t1 = proto.SHELL_SCREENSHOT_READY
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.ScreenshotReadyMsg.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32
                mem32[t0 + proto.ScreenshotReadyMsg.width_px] = cap_w:32
                mem32[t0 + proto.ScreenshotReadyMsg.height_px] = cap_h:32
                t1 := cap_w
                t1 <<= 2
                mem32[t0 + proto.ScreenshotReadyMsg.stride_bytes] = t1:32
                t1 = mem64[stack + frame.cap_flags]
                mem32[t0 + proto.ScreenshotReadyMsg.flags] = t1:32

                movi @a0, pstate.HANDLE_SHELL
                addr_stack @a1, frame.msg
                a2 = proto.ScreenshotReadyMsg.SIZE
                a3 := cap_vmo
                movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                invoke pstate.send_channel_bytes_move_rights
                if r0 == err.OK then
                    cap_vmo = 0                         // moved to emerald.exe!
                end

            .cleanup:
                if cap_va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, pstate.HANDLE_SELF_SPACE
                    a2 := cap_va
                    a3 = mem64[stack + frame.full_bytes]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if cap_vmo ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cap_vmo
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

end
