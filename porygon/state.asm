// user/emerald/porygon/state.asm — Porygon Compositor State, Surface Table & Core Helpers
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
import "user/lib/system_calls.asm" as usys
import "user/lib/workers.asm" as workers
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/runtime.asm" as rt

// ============================================================================
// Pre-Wired Porygon Handle Slots & Port Correlation Keys
// ============================================================================

HANDLE_SELF_PROC       = (1 << 16) | 0
HANDLE_SELF_SPACE      = (1 << 16) | 1
HANDLE_SELF_JOB        = (1 << 16) | 2
HANDLE_DISPLAY         = (1 << 16) | 3
HANDLE_INPUT           = (1 << 16) | 4
HANDLE_SHELL           = (1 << 16) | 5
HANDLE_ASSETS          = (1 << 16) | 6
HANDLE_SERIAL          = (1 << 16) | 7

KEY_SHELL              = 1
KEY_INPUT              = 2
KEY_PRESENT            = 3
KEY_RETRY_TIMER        = 4
KEY_ANIM_TIMER         = 5
KEY_CURSOR_ANIM_TIMER  = 6
KEY_DISPLAY            = 7
KEY_PACE_TIMER         = 8
KEY_IDLE_LOCK_TIMER    = 10
KEY_DPMS_TIMER         = 11
KEY_PRESENT_SEC        = 12
KEY_REMOTE             = 16
KEY_CLIENT_BASE        = 0x100

MAX_SURFACES           = proto.MAX_SURFACES
MAX_WORKSPACES         = proto.MAX_WORKSPACES
DEFAULT_WORKSPACES     = 2
MAX_DIRTY_RECTS        = 16
CURSOR_LOGICAL_PT      = 24
CURSOR_MAX_PX          = 96
CURSOR_KIND_COUNT      = 24
SHADOW_MARGIN_PT       = 36
DOCK_CLEARANCE_PT      = 76
OVERVIEW_BLUR_INVALID  = 0
OVERVIEW_BLUR_OVERVIEW = 1              // r=10 blur + baked 0xC40B1018 scrim
OVERVIEW_BLUR_LOCK     = 2              // r=12 raw blur (no overview scrim)
CLIPBOARD_MAX_BYTES    = ipc.CHAN_MAX_MSG_BYTES - proto.Header.SIZE
MAX_DELIVERED_OFFERS   = 8
DROP_OFFER_TTL_NS      = 10000000000    // 10 s TTL for delivered drop offers
DROP_OFFER_MAX_REQS    = 4              // max MSG_DATA_REQUEST attempts per drop offer
CLIP_REQS_PER_SEC_MAX  = 16             // DoS cap on clipboard MSG_DATA_REQUEST / sec
NS_PER_SEC             = 1000000000

GRAB_NONE              = 0
GRAB_MOVE              = 1
GRAB_RESIZE            = 2
GRAB_DRAG              = 3

SNAP_NONE              = 0
SNAP_LEFT              = 1
SNAP_RIGHT             = 2
SNAP_MAXIMIZE          = 3

HOT_CORNER_DEFAULT     = 0x00010000     // Bottom-left = Multitasking View (action 1)

SLOT_NONE              = -1
CLIP_SOURCE_SYSTEM     = 0xFFFFFFFF     // Sentinel DataOfferSlot.source_slot for compositor-owned clipboard VmObj

MAX_WORKERS            = 7              // Up to 7 worker threads + 1 main thread = 8 total threads
WORKER_BLUR_SCRATCH_PX = 8192           // 32 KiB per-worker blur scratch row (8 * 32 KiB = 256 KiB BSS)
PARALLEL_MIN_PIXELS    = 32768          // Minimum pixel area to engage multi-core parallel dispatch

// ============================================================================
// Frozen Internal State Layouts (Compile-Time Verified)
// ============================================================================

struct SurfaceSlot, layout=c
    in_use:              u32        // +0x000  0=free, 1=channel bound, 2=MSG_OPEN complete
    surface_id:          u32        // +0x004  unique monotonic surface id (>= 1)
    role:                u32        // +0x008  proto.ROLE_*
    anchor:              u32        // +0x00C  ANCHOR_* (panel) or anchor_x (popover)
    exclusive_zone:      u32        // +0x010  reserved pt (panel) or anchor_y (popover)
    corner_radius:       u32        // +0x014  logical corner radius pt
    surface_flags:       u32        // +0x018  proto.FLAG_*
    states:              u32        // +0x01C  proto.STATE_*
    workspace:           u32        // +0x020  0..MAX_WORKSPACES-1
    parent_id:           u32        // +0x024  parent surface_id (popover/dialog)
    z_order:             u32        // +0x028  monotonic stacking rank
    config_serial:       u32        // +0x02C  last sent ConfigureEvent serial
    x:                   i32        // +0x030  logical X (pt)
    y:                   i32        // +0x034  logical Y (pt)
    width:               i32        // +0x038  logical width (pt)
    height:              i32        // +0x03C  logical height (pt)
    min_width:           i32        // +0x040  minimum logical width (pt)
    min_height:          i32        // +0x044  minimum logical height (pt)
    saved_x:             i32        // +0x048  pre-maximize/tile X (pt)
    saved_y:             i32        // +0x04C  pre-maximize/tile Y (pt)
    saved_width:         i32        // +0x050  pre-maximize/tile width (pt)
    saved_height:        i32        // +0x054  pre-maximize/tile height (pt)
    panel_visible:       u32        // +0x058  1=visible, 0=hidden (ROLE_PANEL)
    press_serial:        u32        // +0x05C  live left-button press serial on this surface
    channel:             u64        // +0x060  private client ChannelEnd handle
    act_vmo:             u64        // +0x068  active RO VmObj handle
    act_va:              u64        // +0x070  mapped active pool VA
    act_map_bytes:       u64        // +0x078  mapped active pool byte length (page-aligned)
    act_slot_stride:     u64        // +0x080  byte stride between buffer slot 0 & slot 1
    act_width:           u32        // +0x088  active physical width (px)
    act_height:          u32        // +0x08C  active physical height (px)
    act_stride_bytes:    u32        // +0x090  active row stride (bytes)
    act_buf_count:       u32        // +0x094  1..4 (up to SWAP_MAX_SLOTS)
    act_pixel_fmt:       u32        // +0x098  proto.PIXEL_*
    act_slot_idx:        u32        // +0x09C  currently presented slot (0 or 1)
    pend_vmo:            u64        // +0x0A0  pending staged RO VmObj handle
    pend_va:             u64        // +0x0A8  mapped pending pool VA
    pend_map_bytes:      u64        // +0x0B0  mapped pending pool byte length
    pend_slot_stride:    u64        // +0x0B8  pending slot stride
    pend_width:          u32        // +0x0C0
    pend_height:         u32        // +0x0C4
    pend_stride_bytes:   u32        // +0x0C8
    pend_buf_count:      u32        // +0x0CC
    pend_pixel_fmt:      u32        // +0x0D0
    pend_ready:          u32        // +0x0D4  1 if pending pool is waiting for MSG_PRESENT
    last_frame_serial:   u32        // +0x0D8  frame serial from latest MSG_PRESENT
    has_presented:       u32        // +0x0DC  1 once at least one frame was presented
    pending_notify:      u32        // +0x0E0  1 while awaiting post-compose FRAME_SHOWN + BUFFER_RELEASED
    title_len:           u32        // +0x0E4  0..47
    app_id_len:          u32        // +0x0E8  0..47
    cursor_kind:         u32        // +0x0EC  proto.CURSOR_* requested by this surface
    overview_x:          i32        // +0x0F0  thumbnail physical X in Multitasking View
    overview_y:          i32        // +0x0F4  thumbnail physical Y in Multitasking View
    overview_w:          i32        // +0x0F8  thumbnail physical W in Multitasking View
    overview_h:          i32        // +0x0FC  thumbnail physical H in Multitasking View
    title:               u8[48]     // +0x100
    app_id:              u8[48]     // +0x130
    open_anim_q16:       u32        // +0x160  0..65536 window open/close animation progress
    shadow_focus_q16:    u32        // +0x164  0..65536 elevation shadow focus progress
    closing:             u32        // +0x168  0=live, 1=closing ghost fading out
    geom_anim_q16:       u32        // +0x16C  0..65536 maximize/restore/tile geometry morph
    geom_start_x:        i32        // +0x170  morph start logical X (pt)
    geom_start_y:        i32        // +0x174  morph start logical Y (pt)
    geom_start_w:        i32        // +0x178  morph start logical width (pt)
    geom_start_h:        i32        // +0x17C  morph start logical height (pt)
    pend_geom_ready:     u32        // +0x180  1 when new geometry is staged waiting for matching MSG_PRESENT
    pend_x:              i32        // +0x184  staged logical X (pt)
    pend_y:              i32        // +0x188  staged logical Y (pt)
    pend_w:              i32        // +0x18C  staged logical width (pt)
    pend_h:              i32        // +0x190  staged logical height (pt)
    pend_excl_zone:      u32        // +0x194  staged exclusive_zone (panel)
    pend_sflags:         u32        // +0x198  staged surface_flags
    pend_has_sflags:     u32        // +0x19C  1 when pend_sflags promotes with staged geometry
    prev_slot_idx:       u32        // +0x1A0  previously active buffer slot (retired on present)
    resize_settle:       u32        // +0x1A4  1 after GRAB_RESIZE mouse-up until next matching MSG_PRESENT
    resize_settle_edges: u32        // +0x1A8  grab_edges retained during resize_settle for edge pinning
    release_mask:        u32        // +0x1AC  bitmask of buffer slots (s < 32) pending EVENT_BUFFER_RELEASED
end
assert SurfaceSlot.SIZE == 432
assert SurfaceSlot.ALIGN == 8
assert SurfaceSlot.channel == 0x60
assert SurfaceSlot.act_vmo == 0x68
assert SurfaceSlot.pend_vmo == 0xA0
assert SurfaceSlot.title == 0x100
assert SurfaceSlot.shadow_focus_q16 == 0x164
assert SurfaceSlot.closing == 0x168
assert SurfaceSlot.geom_anim_q16 == 0x16C
assert SurfaceSlot.pend_geom_ready == 0x180
assert SurfaceSlot.prev_slot_idx == 0x1A0
assert SurfaceSlot.resize_settle == 0x1A4
assert SurfaceSlot.release_mask == 0x1AC

// Parallel per-surface 3D swapchain, tear-free Mailbox & underlay 3D subsurface metadata
// (keeps SurfaceSlot.SIZE == 432 & CompositorState offsets 100% intact for VOPR!)
struct SurfaceSwapSlot, layout=c
    act_present_mode:   u8          // +0x00  0=VSYNC, 1=MAILBOX
    pend_present_mode:  u8          // +0x01  0=VSYNC, 1=MAILBOX
    act_swap_flags:     u8          // +0x02  proto.SWAP_FLAG_*
    pend_swap_flags:    u8          // +0x03  proto.SWAP_FLAG_*
    front_slot_idx:     i8          // +0x04  last composited/sampled slot (-1 if none)
    queued_slot_idx:    i8          // +0x05  latest uncomposited presented slot (-1 if none)
    sub_present_mode:   u8          // +0x06  underlay 3D present mode (0=VSYNC, 1=MAILBOX)
    sub_swap_flags:     u8          // +0x07  underlay 3D proto.SWAP_FLAG_*
    sub_front_slot:     i8          // +0x08  underlay 3D last composited slot (-1 if none)
    sub_queued_slot:    i8          // +0x09  underlay 3D latest uncomposited slot (-1 if none)
    sub_active:         u8          // +0x0A  1 if underlay 3D subsurface is attached
    sub_pending_notify: u8          // +0x0B  1 while awaiting post-compose FRAME_SHOWN + BUFFER_RELEASED
    sub_release_mask:   u32         // +0x0C  bitmask of underlay 3D slots pending EVENT_BUFFER_RELEASED
    sub_vmo:            u64         // +0x10  underlay 3D RO VmObj handle
    sub_va:             u64         // +0x18  underlay 3D mapped VA
    sub_map_bytes:      u64         // +0x20  underlay 3D mapped pool byte length (page-aligned)
    sub_slot_stride:    u64         // +0x28  underlay 3D byte stride between consecutive slots
    sub_width:          u32         // +0x30  underlay 3D physical width (px)
    sub_height:         u32         // +0x34  underlay 3D physical height (px)
    sub_stride_bytes:   u32         // +0x38  underlay 3D row stride (bytes)
    sub_buf_count:      u32         // +0x3C  underlay 3D slot count (2..4)
    sub_pixel_fmt:      u32         // +0x40  underlay 3D proto.PIXEL_* (0..4)
    sub_act_slot_idx:   u32         // +0x44  underlay 3D active slot index (0..3)
    sub_last_serial:    u32         // +0x48  underlay 3D latest frame serial
    sub_has_presented:  u32         // +0x4C  1 once underlay 3D presented at least one frame
    sub_vp_x:           i32         // +0x50  underlay 3D viewport X (relative to window origin, px)
    sub_vp_y:           i32         // +0x54  underlay 3D viewport Y (relative to window origin, px)
    sub_vp_w:           u32         // +0x58  underlay 3D viewport width (px)
    sub_vp_h:           u32         // +0x5C  underlay 3D viewport height (px)
end
assert SurfaceSwapSlot.SIZE == 96
assert SurfaceSwapSlot.ALIGN == 8
assert SurfaceSwapSlot.sub_vmo == 0x10
assert SurfaceSwapSlot.sub_vp_x == 0x50

// Parallel per-surface cached downsampled linear12 u16[4] backdrop pyramid
// (keeps SurfaceSlot.SIZE == 432 & CompositorState offsets 100% intact for VAPOR!)
struct SurfaceBackdropCache, layout=c
    vmo_h:      u64         // +0x00  RW VmObj handle (0 = unallocated)
    va:         u64         // +0x08  mapped linear12 u16[4] coarse pyramid VA (0 = unallocated)
    cap_bytes:  u64         // +0x10  allocated VMO capacity in bytes (page-aligned)
    cached_x0:  i32         // +0x18  screen-clipped downsample origin x (px)
    cached_y0:  i32         // +0x1C  screen-clipped downsample origin y (px)
    cached_w:   u32         // +0x20  screen-clipped downsample width (px)
    cached_h:   u32         // +0x24  screen-clipped downsample height (px)
    dw:         u32         // +0x28  coarse pyramid width (texels)
    dh:         u32         // +0x2C  coarse pyramid height (texels)
    shift_d:    u32         // +0x30  downsample shift (0..5)
    sigma_px:   u32         // +0x34  cached CSS blur sigma (px)
    dirty:      u32         // +0x38  non-zero = backdrop cache needs rebuild
    _pad:       u32         // +0x3C
end
assert SurfaceBackdropCache.SIZE      == 64
assert SurfaceBackdropCache.ALIGN     == 8
assert SurfaceBackdropCache.vmo_h     == 0x00
assert SurfaceBackdropCache.va        == 0x08
assert SurfaceBackdropCache.cap_bytes == 0x10
assert SurfaceBackdropCache.cached_x0 == 0x18
assert SurfaceBackdropCache.cached_y0 == 0x1C
assert SurfaceBackdropCache.cached_w  == 0x20
assert SurfaceBackdropCache.cached_h  == 0x24
assert SurfaceBackdropCache.dw        == 0x28
assert SurfaceBackdropCache.dh        == 0x2C
assert SurfaceBackdropCache.shift_d   == 0x30
assert SurfaceBackdropCache.sigma_px  == 0x34
assert SurfaceBackdropCache.dirty     == 0x38

// Parallel per-surface secondary frosted-glass blur sub-rect (e.g. Wingull popovers, Pelipper context menu)
// (keeps SurfaceSlot.SIZE == 432 & CompositorState offsets 100% intact for VAPOR!)
struct BlurSubrect, layout=c
    x_pt:       i32         // +0x00  surface-local logical X (pt)
    y_pt:       i32         // +0x04  surface-local logical Y (pt)
    w_pt:       u32         // +0x08  logical width (pt; 0 = inactive)
    h_pt:       u32         // +0x0C  logical height (pt; 0 = inactive)
    radius_pt:  u32         // +0x10  corner radius (pt)
    sigma_pt:   u32         // +0x14  packed: bits 0..7=sigma_pt (0=default), bits 8..19=sat_q8, bits 20..31=bri_q8
end
assert BlurSubrect.SIZE  == 24
assert BlurSubrect.ALIGN == 4

SPATIAL_CAP = 64

// Parallel Spatial Memory record by (app_id, window_role) — keeps SurfaceSlot.SIZE == 432 intact!
struct SpatialRecord, layout=c
    key_hash:   u64         // +0x00  FNV-1a hash of (app_id/title, role, utility/resizable bucket)
    x:          i32         // +0x08  last logical X (pt)
    y:          i32         // +0x0C  last logical Y (pt)
    w:          u32         // +0x10  last logical width (pt)
    h:          u32         // +0x14  last logical height (pt)
    lru_tick:   u32         // +0x18  monotonic LRU sequence tick
    valid:      u32         // +0x1C  1 = populated, 0 = empty
end
assert SpatialRecord.SIZE  == 32
assert SpatialRecord.ALIGN == 8

struct OutputSlot, layout=c
    origin_x_px:        i32         // +0x00  virtual desktop X origin (px)
    origin_y_px:        i32         // +0x04  virtual desktop Y origin (px)
    width_px:           u32         // +0x08  active output width (px)
    height_px:          u32         // +0x0C  active output height (px)
    stride_bytes:       u32         // +0x10  scanout row stride (bytes)
    enabled:            u32         // +0x14  1 if output is active and has backing
    scanout_vmo:        u64         // +0x18  scanout RW VmObj handle (output 0 mirrors comp.scanout_vmo)
    scanout_va:         u64         // +0x20  mapped scanout VA (output 0 mirrors comp.scanout_va)
    scanout_bytes:      u64         // +0x28  scanout byte size
    scanout_backing_id: u64         // +0x30  imported Display backing_id
    in_flight:          u32         // +0x38  1 while secondary IO_OP_PRESENT is in flight
    _pad:               u32         // +0x3C  reserved
end
assert OutputSlot.SIZE == 0x40
assert OutputSlot.ALIGN == 8

struct CompositorState, layout=c
    // 64-bit handles, pointers & counters
    port_h:              u64        // +0x000
    scanout_vmo:         u64        // +0x008
    scanout_va:          u64        // +0x010
    scanout_bytes:       u64        // +0x018
    scanout_backing_id:  u64        // +0x020
    wallpaper_vmo:       u64        // +0x028
    wallpaper_va:        u64        // +0x030
    wallpaper_bytes:     u64        // +0x038
    assets_va:           u64        // +0x040
    assets_bytes:        u64        // +0x048
    present_seq:         u64        // +0x050
    // 32-bit display & capability flags
    screen_w:            u32        // +0x058
    screen_h:            u32        // +0x05C
    screen_stride_bytes: u32        // +0x060
    has_input:           u32        // +0x064
    has_shell:           u32        // +0x068
    has_assets:          u32        // +0x06C
    has_serial:          u32        // +0x070
    present_in_flight:   u32        // +0x074
    retry_timer_armed:   u32        // +0x078
    // Appearance, workspaces & counters
    theme:               u32        // +0x07C
    accent:              u32        // +0x080
    scale_q16:           u32        // +0x084
    active_workspace:    u32        // +0x088
    workspace_count:     u32        // +0x08C
    overview_active:     u32        // +0x090
    has_maximized:       u32        // +0x094
    next_surface_id:     u32        // +0x098
    next_config_serial:  u32        // +0x09C
    next_z_order:        u32        // +0x0A0
    next_press_serial:   u32        // +0x0A4
    // Usable work area (logical pt)
    work_x:              i32        // +0x0A8
    work_y:              i32        // +0x0AC
    work_w:              i32        // +0x0B0
    work_h:              i32        // +0x0B4
    // Focus, pointer & grab state
    focused_slot:        i32        // +0x0B8
    hover_slot:          i32        // +0x0BC
    pointer_px_x:        i32        // +0x0C0
    pointer_px_y:        i32        // +0x0C4
    cursor_w:            u32        // +0x0C8
    cursor_h:            u32        // +0x0CC
    cursor_drawn_x:      i32        // +0x0D0
    cursor_drawn_y:      i32        // +0x0D4
    cursor_drawn_w:      u32        // +0x0D8
    cursor_drawn_h:      u32        // +0x0DC
    cursor_drawn_valid:  u32        // +0x0E0
    btn_mask:            u32        // +0x0E4
    key_mods:            u32        // +0x0E8
    grab_mode:           u32        // +0x0EC
    grab_slot:           i32        // +0x0F0
    grab_edges:          u32        // +0x0F4
    grab_serial:         u32        // +0x0F8
    grab_start_px_x:     i32        // +0x0FC
    grab_start_px_y:     i32        // +0x100
    grab_orig_x:         i32        // +0x104
    grab_orig_y:         i32        // +0x108
    grab_orig_w:         i32        // +0x10C
    grab_orig_h:         i32        // +0x110
    // Dirty tracking
    needs_compose:       u32        // +0x114
    full_repaint:        u32        // +0x118
    dirty_count:         u32        // +0x11C
    dirty_rects:         u8[MAX_DIRTY_RECTS * devt.RectU32.SIZE] // +0x120 (256 B)
    // Plan 06: Animations, Dynamic VEX Cursors, Snap Ghosts, Alt+Tab, Prefs, Clipboard & DnD
    hot_corner_last_ns:  u64        // +0x220  monotonic ns of last hot-corner trigger
    drag_handle:         u64        // +0x228  optional transferred capability handle during GRAB_DRAG
    active_cursor_ptr:   u64        // +0x230  pointer to active cached cursor pixel buffer
    rendered_cursor_scale: u32      // +0x238  scale_q16 for which cursor cache is valid
    rendered_cursor_kind:  u32      // +0x23C  currently active rendered CURSOR_* (0xFFFFFFFF = none)
    cursor_hot_x:        i32        // +0x240  scaled hotspot X in physical px
    cursor_hot_y:        i32        // +0x244  scaled hotspot Y in physical px
    anim_active:         u32        // +0x248  1 while any animation track is running
    anim_timer_armed:    u32        // +0x24C  1 while 16ms KEY_ANIM_TIMER is armed
    ws_slide_px:         i32        // +0x250  horizontal workspace slide offset (px)
    overview_anim_q16:   u32        // +0x254  0..65536 Multitasking View transition progress
    snap_preview_mode:   u32        // +0x258  SNAP_NONE / SNAP_LEFT / SNAP_RIGHT / SNAP_MAXIMIZE
    alttab_active:       u32        // +0x25C  1 while Alt+Tab switcher overlay is open
    alttab_count:        u32        // +0x260  number of windows in alttab_slots
    alttab_index:        u32        // +0x264  currently highlighted index in alttab_slots
    night_light:         u32        // +0x268  0..100 warmth tint strength
    hot_corners:         u32        // +0x26C  packed 4x u8 (TL|TR<<8|BL<<16|BR<<24)
    dock_intellihide:    u32        // +0x270  0/1 dock intellihide preference
    hot_corner_inside:   u32        // +0x274  1 while pointer stays inside hot corner
    drag_kind:           u32        // +0x278  active drag kind (1=app, 2=file, 3=text)
    drag_payload_len:    u32        // +0x27C  active drag payload length (0..255)
    clipboard_len:       u32        // +0x280  valid UTF-8 bytes in clipboard_buf (0..4080)
    drag_ghost_x:        i32        // +0x284  last drawn drag ghost physical X
    drag_ghost_y:        i32        // +0x288  last drawn drag ghost physical Y
    drag_ghost_valid:    u32        // +0x28C  1 if drag ghost was drawn in last frame
    dock_slide_px:       i32        // +0x290  0 = visible, >0 = slid downward off bottom edge (px)
    dock_slide_target:   i32        // +0x294  target slide offset (px) for PROP_DOCK_SLIDE
    // Wave P3-B: Outgoing workspace slide, overview exit/drag/kbd, resize halo cursor, FontService
    prev_workspace:      u32        // +0x298  outgoing workspace during PROP_WS_SLIDE
    overview_exiting:    u32        // +0x29C  1 while symmetric overview exit zoom is running
    halo_cursor:         u32        // +0x2A0  resize cursor when hovering 8pt outer CSD halo (0 = none)
    overview_hover_slot: i32        // +0x2A4  hovered or keyboard-selected slot in overview (-1 = none)
    overview_drag_slot:  i32        // +0x2A8  slot being dragged onto workspace card in overview (-1 = none)
    overview_drag_start_x: i32      // +0x2AC  pointer px X when overview drag began
    overview_drag_start_y: i32      // +0x2B0  pointer px Y when overview drag began
    overview_dragging:   u32        // +0x2B4  1 once overview drag exceeded threshold
    font_ready:          u32        // +0x2B8  1 once FontService initialized from fonts.glyf
    cursor_anim_armed:   u32        // +0x2BC  1 while one-shot KEY_CURSOR_ANIM_TIMER is armed
    cursor_anim_timer_id: u64       // +0x2C0  timer ID from SYS_PORT_TIMER (for immediate cancel on static switch)
    cursor_active_stride: u32       // +0x2C8  src_stride_px for active cursor (CURSOR_MAX_PX static, cpx animated)
    cursor_active_anim:  u32        // +0x2CC  1 while active cursor is animated (frame_count > 1)
    // Wave 4A: Permanent default fallback font + live-swapped custom GLYF VMO tracking
    default_font_ptr:    u64        // +0x2D0  pointer to bundled fonts.glyf inside assets_va (kept forever)
    default_font_len:    u64        // +0x2D8  byte length of bundled fonts.glyf
    custom_font_vmo:     u64        // +0x2E0  active live-swapped custom GLYF RO VmObj handle (0 if default)
    custom_font_va:      u64        // +0x2E8  mapped RO VA of custom_font_vmo
    custom_font_map_len: u64        // +0x2F0  page-aligned mapped length of custom_font_vmo
    // Cached 12-bit linear-light Night Light LUTs (rebuilt only when strength changes)
    nl_cached_strength:  u32        // +0x2F8  cached night_light strength (1..100; 0 = uninitialized)
    resize_pending:      u32        // +0x2FC  1 when display hotplug resize deferred until present_in_flight clears
    nl_g_lut:            u8[256]    // +0x300  sRGB green -> linear-attenuated sRGB green LUT
    nl_b_lut:            u8[256]    // +0x400  sRGB blue  -> linear-attenuated sRGB blue LUT
    // Wave H4-B: Real hardware EDID display telemetry
    edid_flags:          u32        // +0x500  bit0=proto.DISPLAY_FLAG_HAS_EDID
    refresh_mhz:         u32        // +0x504  preferred/first mode refresh rate (mHz; 0 if unknown)
    phys_w_mm:           u32        // +0x508  physical width (mm; 0 if unknown)
    phys_h_mm:           u32        // +0x50C  physical height (mm; 0 if unknown)
    ppi:                 u32        // +0x510  computed pixels per inch (0 if unknown)
    model_len:           u32        // +0x514  0..31 bytes in model
    scale_override:      u32        // +0x518  1 once scale explicitly overridden via SHELL_SET_APPEARANCE
    text_scale:          u32        // +0x51C  0=Default(100%), 1=Large(115%), 2=Larger(130%)
    model:               u8[32]     // +0x520  NUL-terminated EDID model / manufacturer string
    // Wave 2: Crisp transitions, wallpaper crossfade, accent morph, natural scroll & reduce_motion
    wallpaper_prev_vmo:  u64        // +0x540  previous wallpaper RW VmObj handle (lazy alloc)
    wallpaper_prev_va:   u64        // +0x548  mapped previous wallpaper VA
    wallpaper_prev_bytes: u64       // +0x550  mapped previous wallpaper byte size
    natural_scroll:      u32        // +0x558  0=classic [default], 1=natural
    reduce_motion:       u32        // +0x55C  0=smooth [default], 1=reduce motion
    wallpaper_fade_u8:   u32        // +0x560  0..255 wallpaper crossfade progress (255=settled)
    wallpaper_loaded:    u32        // +0x564  0 before first boot wallpaper, 1 after
    prev_accent:         u32        // +0x568  outgoing ACCENT_* for accent morph
    accent_fade_q16:     u32        // +0x56C  0..65536 accent morph progress (65536=settled)
    alttab_anim_q16:     u32        // +0x570  0..65536 Alt+Tab card fade progress
    alttab_exiting:      u32        // +0x574  1 while Alt+Tab overlay is fading out
    snap_anim_q16:       u32        // +0x578  0..65536 snap preview fade progress
    snap_last_zone:      u32        // +0x57C  last SNAP_* zone held during fade-out
    // 60 Hz frame pacing & stationary cursor optimization
    last_present_ns:     u64        // +0x580  monotonic ns of last submitted scanout present
    pace_timer_armed:    u32        // +0x588  1 while one-shot KEY_PACE_TIMER is armed
    cursor_dirty:        u32        // +0x58C  1 when cursor moved, changed shape, or advanced anim frame
    // Milestone 3: Implicit pointer capture, wallpaper kind & cached overview blur
    capture_slot:        i32        // +0x590  implicit pointer-capture slot during button press (SLOT_NONE = -1)
    wallpaper_kind:      u32        // +0x594  0=auto theme, 1=day, 2=night, 3=solid accent, 4=solid rgb, 5=custom VMO
    overview_blur_vmo:   u64        // +0x598  cached blurred wallpaper RW VmObj handle (lazy alloc)
    overview_blur_va:    u64        // +0x5A0  mapped cached blurred wallpaper VA
    overview_blur_bytes: u64        // +0x5A8  mapped cached blurred wallpaper byte size
    overview_blur_valid: u32        // +0x5B0  0=invalid, 1=overview r=10+scrim, 2=lock r=12 raw blur
    // Initiative 2 M2: Fail-closed lock/greeter mode & tickless idle auto-lock
    locked:              u32        // +0x5B4  0 = unlocked, 1 = locked
    lock_mode:           u32        // +0x5B8  0 = lock, 1 = greeter
    lock_flags:          u32        // +0x5BC  bit0 = passwordless_ok, bit1 = submitting, bit2 = error_visible
    lock_pass_len:       u32        // +0x5C0  0..71
    lock_user_len:       u32        // +0x5C4  0..31
    lock_display_len:    u32        // +0x5C8  0..63
    lock_hover_btn:      u32        // +0x5CC  0 = none, 1 = unlock, 2 = logout/switch, 3 = power
    lock_idle_sec:       u32        // +0x5D0  0 = disabled
    super_solo:          u32        // +0x5D4  bare Super tap tracker (cleared on lock entry)
    lock_idle_timer_id:  u64        // +0x5D8  0 = disarmed
    lock_last_input_ns:  u64        // +0x5E0  monotonic ns of last idle timer arm
    lock_cooldown_until_ns: u64     // +0x5E8  monotonic ns until rate-limit cooldown expires
    lock_font_svc_ptr:   u64        // +0x5F0  pointer to porygon_font_svc
    lock_blur_scratch_ptr: u64      // +0x5F8  pointer to blur_scratch
    // Phase 3 Pillar 2: Switchable Keymaps & Dead-Key Compose
    active_keymap:       u32        // +0x600  proto.KEYMAP_* (0..6)
    pending_dead_utf32:  u32        // +0x604  pending dead-key accent (0 = none; 5-point zeroed!)
    lock_pass_chars:     u32        // +0x608  UTF-8 codepoint count in lock_password
    // Phase 3 Pillar 1: Clean Screenshot Capture & System Clipboard VmObj
    capture_clean:       u32        // +0x60C  1 during clean screenshot composite (skip cursor, drag ghost & Night Light)
    clip_sys_vmo:        u64        // +0x610  compositor-owned RO VmObj for system image/png clipboard DataOffer
    clip_sys_len:        u32        // +0x618  byte length of clip_sys_vmo payload
    screenshot_req:      u32        // +0x61C  0=none, 1=full-screen, 2=focused-window
    // Phase 3 Desktop Polish: Idle DPMS Blanking & Multi-Monitor Outputs
    dpms_blanked:        u32        // +0x620  1 while all outputs are DPMS-blanked (skip compose_and_present)
    output_count:        u32        // +0x624  active output count (1..devt.DISP_MAX_OUTPUTS)
    dpms_timer_h:        u64        // +0x628  one-shot KEY_DPMS_TIMER timer_id (0 = disarmed)
    desktop_w_px:        u32        // +0x630  virtual desktop bounding width across all enabled outputs
    desktop_h_px:        u32        // +0x634  virtual desktop bounding height across all enabled outputs
    outputs:             u8[devt.DISP_MAX_OUTPUTS * OutputSlot.SIZE] // +0x638  4 x 64 B = 256 B
    // Wave 3 M3.2: Remote Desktop & Control subscriber (HANDLE_REMOTE)
    remote_h:                u64    // +0x738  active remote ChannelEnd handle (0 = none)
    remote_caps:             u32    // +0x740  REMOTE_CAP_* bitmask granted by Emerald
    remote_scanout_gen:      u32    // +0x744  monotonic scanout VMO generation
    remote_credits:          u32    // +0x748  2-credit pacing counter (0..2)
    remote_accum_valid:      u32    // +0x74C  1 when unacked damage union is pending
    remote_accum_x0:         i32    // +0x750  accumulated damage union left (px)
    remote_accum_y0:         i32    // +0x754  accumulated damage union top (px)
    remote_accum_x1:         i32    // +0x758  accumulated damage union right (px)
    remote_accum_y1:         i32    // +0x75C  accumulated damage union bottom (px)
    remote_btn_mask:         u32    // +0x760  buttons currently held via REMOTE_INJECT_INPUT
    remote_wait_idle_serial: u32    // +0x764  Header.serial of pending REMOTE_WAIT_IDLE_REQ
    remote_wait_idle_active: u32    // +0x768  1 when waiting for idle to reply
    _pad_remote:             u32    // +0x76C  8-byte alignment tail
    // Milestone G2B: Hardware cursor plane (VirtIO-GPU cursorq / Intel pipe cursor)
    hw_cursor_caps:          u32    // +0x770  1 when output 0 advertises devt.DISP_OUT_F_HW_CURSOR
    hw_cursor_active:        u32    // +0x774  1 while HW cursor plane is active & owns cursor rendering
    hw_cursor_uploaded_kind: u32    // +0x778  last uploaded CURSOR_* kind (0xFFFFFFFF = none)
    hw_cursor_uploaded_w:    u32    // +0x77C  last uploaded cursor width (px; 0 = none)
    // Milestone P1A: Retained custom wallpaper VMO, solid RGB, fit mode & dark dimming (APPEND-ONLY for VOPR!)
    custom_wp_vmo:           u64    // +0x780  retained RO VmObj handle for custom wallpaper (0 = none)
    custom_wp_bytes:         u64    // +0x788  byte length of custom_wp_vmo payload
    wallpaper_solid_argb:    u32    // +0x790  explicit 0xFFRRGGBB when wallpaper_kind == 4
    wallpaper_fit:           u8     // +0x794  proto.WP_FIT_* (0=Zoom, 1=Centered, 2=Spanned)
    dim_wallpaper:           u8     // +0x795  0=off, 1=dim wallpaper in Dark style
    win_ctrl_side:           u8     // +0x796  0=Left (default), 1=Right
    win_ctrl_order:          u8     // +0x797  proto.WINCTRL_ORDER_* (0..5, default 0=CMM)
    // Multi-window client groups & Global Menu state (APPEND-ONLY for VOPR!)
    next_client_group_id:    u32    // +0x798  monotonic client process group id (>= 1)
    active_app_slot:         i32    // +0x79C  last focused ROLE_WINDOW/ROLE_DIALOG (preserved during panel key-grab!)
    active_app_surface_id:   u32    // +0x7A0  surface_id of active_app_slot (0 if none)
    last_pushed_menu_surface: u32   // +0x7A4  dedup: last surface_id sent via SHELL_ACTIVE_MENU
    last_pushed_menu_gen:    u32    // +0x7A8  dedup: last menu_gen sent via SHELL_ACTIVE_MENU
    next_menu_gen:           u32    // +0x7AC  monotonic menu generation (>= 1)
    menu_store_vmo:          u64    // +0x7B0  lazy RW VmObj holding validated per-surface GMNU copies
    menu_store_va:           u64    // +0x7B8  mapped VA of menu_store_vmo
    menu_store_bytes:        u64    // +0x7C0  byte size of menu_store_vmo
    // Milestone 1B: Fanned multi-item drag count & spring-loaded hover-drag tracking (APPEND-ONLY for VOPR!)
    drag_count:              u32    // +0x7C8  active drag item count (0=none, 1..999 during GRAB_DRAG)
    drag_hover_slot:         i32    // +0x7CC  surface slot currently hovered during GRAB_DRAG (SLOT_NONE = -1)
end
assert CompositorState.SIZE == 0x7D0
assert CompositorState.ALIGN == 8
assert CompositorState.drag_count == 0x7C8
assert CompositorState.drag_hover_slot == 0x7CC
assert CompositorState.remote_h == 0x738
assert CompositorState.hw_cursor_caps == 0x770
assert CompositorState.custom_wp_vmo == 0x780
assert CompositorState.custom_wp_bytes == 0x788
assert CompositorState.wallpaper_solid_argb == 0x790
assert CompositorState.wallpaper_fit == 0x794
assert CompositorState.dim_wallpaper == 0x795
assert CompositorState.win_ctrl_side == 0x796
assert CompositorState.win_ctrl_order == 0x797
assert CompositorState.nl_cached_strength == 0x2F8
assert CompositorState.resize_pending == 0x2FC
assert CompositorState.nl_g_lut == 0x300
assert CompositorState.nl_b_lut == 0x400
assert CompositorState.edid_flags == 0x500
assert CompositorState.model == 0x520
assert CompositorState.wallpaper_prev_vmo == 0x540
assert CompositorState.natural_scroll == 0x558
assert CompositorState.reduce_motion == 0x55C
assert CompositorState.wallpaper_fade_u8 == 0x560
assert CompositorState.accent_fade_q16 == 0x56C
assert CompositorState.alttab_anim_q16 == 0x570
assert CompositorState.snap_anim_q16 == 0x578
assert CompositorState.last_present_ns == 0x580
assert CompositorState.pace_timer_armed == 0x588
assert CompositorState.cursor_dirty == 0x58C
assert CompositorState.capture_slot == 0x590
assert CompositorState.wallpaper_kind == 0x594
assert CompositorState.overview_blur_vmo == 0x598
assert CompositorState.overview_blur_valid == 0x5B0
assert CompositorState.locked == 0x5B4
assert CompositorState.lock_idle_timer_id == 0x5D8
assert CompositorState.lock_cooldown_until_ns == 0x5E8
assert CompositorState.capture_clean == 0x60C
assert CompositorState.clip_sys_vmo == 0x610
assert CompositorState.clip_sys_len == 0x618
assert CompositorState.screenshot_req == 0x61C

struct DataOfferSlot, layout=c
    offer_id:            u64        // +0x000  0 = empty, >= 1 monotonic offer id
    deadline_ns:         u64        // +0x008  0 for clipboard, now + 10s for delivered drop
    source_slot:         i32        // +0x010  originating surface slot index
    source_surface_id:   u32        // +0x014  originating surface_id
    target_slot:         i32        // +0x018  drop target slot index (-1 for clipboard / in-flight drag)
    target_surface_id:   u32        // +0x01C  drop target surface_id (0 for clipboard / in-flight drag)
    offer_kind:          u16        // +0x020  proto.OFFER_CLIPBOARD / OFFER_DRAG
    type_count:          u16        // +0x022  1..proto.MAX_OFFER_TYPES (8)
    remaining_reqs:      u16        // +0x024  remaining request budget for drop offers
    _pad:                u16        // +0x026  0
    types:               u8[256]    // +0x028  8 x 32-byte NUL-padded ASCII MIME strings
end
assert DataOfferSlot.SIZE == 296
assert DataOfferSlot.ALIGN == 8

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract log_bytes
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract hw_cursor_move
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract log_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract log_u64_dec
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract log_i64_dec
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 224
    stack_net 0
end

contract slot_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract swap_slot_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract swap_slot_for_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract blur_sigma_for_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract blur_sat_for_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract blur_bri_for_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract surface_render_rank
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract backdrop_cache_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract backdrop_cache_for_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract free_backdrop_cache
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract blur_subrect_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract blur_subrect_for_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract clear_blur_subrect
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract invalidate_all_backdrop_caches
    inputs    none
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract invalidate_backdrops_above
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract invalidate_backdrops_above_logical
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract init_swap_slot
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract send_buffer_released
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract find_slot_by_id
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract add_dirty_px
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract add_dirty_logical
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract mark_full_repaint
    inputs    none
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract recompute_work_area
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract send_channel_bytes_handle
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract send_channel_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 224
    stack_net 0
end

contract send_channel_bytes_move_rights
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract send_data_offer_event
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract invalidate_offers_for_surface
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract close_drag_handle
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract close_clip_sys_vmo
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract release_custom_wp_vmo
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract resolve_effective_cursor
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract send_header
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 288
    stack_net 0
end

contract send_configure
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 352
    stack_net 0
end

contract broadcast_window_list
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 352
    stack_net 0
end

contract unmap_and_close_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract release_wallpaper_prev
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract release_overview_blur
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract cleanup_surface
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract detach_closing_surface
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract finalize_closing_surface
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract find_topmost_window
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract dock_clearance_pt
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract init_workers
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract should_parallel_bands
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract blur_horiz_cb
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract blur_vert_cb
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 2304
    stack_net 0
end

contract parallel_blur_backdrop
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8768
    stack_net 0
end

contract ensure_menu_store
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract resolve_slot_menu
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract broadcast_active_menu
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract spatial_key_hash
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract spatial_record_save
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract spatial_record_lookup
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract clamp_window_to_work_area
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

// ============================================================================
// Global State Regions (Emitted by porygon.asm)
// ============================================================================

region rodata, align=8
    str_minus: byte "-", 0
end

region bss, nobits, align=16
    comp:          reserve u8[CompositorState.SIZE]
    surfaces:      reserve u8[MAX_SURFACES * SurfaceSlot.SIZE]
    winlist_buf:   reserve u8[proto.WindowListHeader.SIZE + proto.MAX_WINDOW_LIST * proto.WindowSummary.SIZE]
    alttab_slots:  reserve u32[MAX_SURFACES]
    drag_payload:  reserve u8[256]
    clipboard_buf:        reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    clip_tx_buf:          reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    clip_offer:           reserve u8[DataOfferSlot.SIZE]
    active_drag_offer:    reserve u8[DataOfferSlot.SIZE]
    delivered_offers:     reserve u8[MAX_DELIVERED_OFFERS * DataOfferSlot.SIZE]
    next_offer_id:        reserve u64
    clip_req_window_ns:   reserve u64
    delivered_offer_head: reserve u32
    clip_req_count:       reserve u32
    lock_username:        reserve u8[32]
    lock_display_name:    reserve u8[64]
    lock_password:        reserve u8[72]
    lock_error_msg:       reserve u8[64]
    lock_error_len:       reserve u32[1]
    lock_pressed_btn:     reserve u32[1]
    porygon_pool:         reserve u8[workers.WorkerPool.SIZE]
    worker_blur_scratch:  reserve u32[8 * WORKER_BLUR_SCRATCH_PX]
    // Parallel per-surface metadata (keeps SurfaceSlot.SIZE == 432 for VOPR)
    surface_group:          reserve u32[MAX_SURFACES]
    surface_client_created: reserve u32[MAX_SURFACES]
    surface_allow_panel:    reserve u32[MAX_SURFACES]
    surface_menu_len:       reserve u32[MAX_SURFACES]
    surface_menu_gen:       reserve u32[MAX_SURFACES]
    surface_blur_sigma:     reserve u16[MAX_SURFACES]
    surface_blur_sat_q8:    reserve u16[MAX_SURFACES]
    surface_blur_bri_q8:    reserve u16[MAX_SURFACES]
    surface_swap:           reserve u8[MAX_SURFACES * SurfaceSwapSlot.SIZE]
    surface_backdrop_cache: reserve u8[MAX_SURFACES * SurfaceBackdropCache.SIZE]
    surface_blur_subrect:   reserve u8[MAX_SURFACES * BlurSubrect.SIZE]
    active_menu_tx_buf:     reserve u8[proto.ActiveMenuHeader.SIZE + proto.GLOBAL_MENU_INLINE_MAX]
    spatial_records:        reserve u8[SPATIAL_CAP * SpatialRecord.SIZE]
    spatial_lru_clock:      reserve u32
    pending_ptr_flags:      reserve u32
end

// ============================================================================
// Executable Helpers
// ============================================================================

region text, align=16

    // log_bytes(ptr, len) — writes bytes to HANDLE_SERIAL if available via rt.log_bytes
    align 4
    log_bytes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            addr @t0, comp
            t0:32 = mem32[t0 + CompositorState.has_serial]
            if t0:32 == 0 then
                ret
            end
            a2 := a1
            a1 := a0
            movi @a0, HANDLE_SERIAL
            tail_invoke rt.log_bytes
        end

    // log_cstr(cstr_ptr) — writes NUL-terminated string to HANDLE_SERIAL via rt.log_cstr
    align 4
    log_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            addr @t0, comp
            t0:32 = mem32[t0 + CompositorState.has_serial]
            if t0:32 == 0 then
                ret
            end
            a1 := a0
            movi @a0, HANDLE_SERIAL
            tail_invoke rt.log_cstr
        end

    // log_u64_dec(val)
    align 4
    log_u64_dec:
        do
            let v @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(digits: u8[32]), align 16
                v := a0
                idx = 31
                if v == 0 then
                    addr_stack @t0, frame.digits
                    t1 = '0'
                    mem8[t0 + idx] = t1
                    idx -= 1
                else
                    while v ~= 0 do
                        a0 := v
                        a1 = 10
                        invoke math.divide_unsigned_64
                        // rem = v - quot * 10
                        t0 := r0
                        t1 = 10
                        t0 *= t1
                        t1 := v
                        t1 -= t0
                        t1 += '0'
                        addr_stack @t0, frame.digits
                        mem8[t0 + idx] = t1
                        idx -= 1
                        v := r0
                    end
                end
                idx += 1
                addr_stack @a0, frame.digits
                a0 += idx
                a1 = 32
                a1 -= idx
                invoke log_bytes
            end
            ret
        end

    // log_i64_dec(val)
    align 4
    log_i64_dec:
        do
            let v @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, abi.s0, align 16
                v := a0
                if v <s 0 then
                    addr @a0, str_minus
                    a1 = 1
                    invoke log_bytes
                    a0 = 0
                    a0 -= v
                else
                    a0 := v
                end
                invoke log_u64_dec
            end
            ret
        end

    // slot_ptr(slot_idx) -> *SurfaceSlot
    align 4
    slot_ptr:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            r0 := a0
            movi @t0, SurfaceSlot.SIZE
            r0 *= t0
            addr @t0, surfaces
            r0 += t0
            ret
        end

    // swap_slot_ptr(slot_idx) -> *SurfaceSwapSlot
    align 4
    swap_slot_ptr:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            r0 := a0
            movi @t0, SurfaceSwapSlot.SIZE
            r0 *= t0
            addr @t0, surface_swap
            r0 += t0
            ret
        end

    // swap_slot_for_ptr(slot_ptr) -> *SurfaceSwapSlot (or 0 if out of range)
    align 4
    swap_slot_for_ptr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, surfaces
            if a0 <u t0 then
                r0 = 0
                ret
            end
            a0 -= t0
            frame save abi.lr, align 16
                movi @a1, SurfaceSlot.SIZE
                invoke math.divide_unsigned_64
                if r0 >=u MAX_SURFACES then
                    r0 = 0
                else
                    a0 := r0
                    invoke swap_slot_ptr
                end
            end
            ret
        end

    // blur_sigma_for_ptr(slot_ptr) -> u32 (requested CSS backdrop-blur sigma in pt, or 0 for default)
    align 4
    blur_sigma_for_ptr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, surfaces
            if a0 <u t0 then
                r0 = 0
                ret
            end
            a0 -= t0
            frame save abi.lr, align 16
                movi @a1, SurfaceSlot.SIZE
                invoke math.divide_unsigned_64
                if r0 >=u MAX_SURFACES then
                    r0 = 0
                else
                    addr @t0, surface_blur_sigma
                    r0 = mem16[t0 + r0 * 2]
                end
            end
            ret
        end

    // blur_sat_for_ptr(slot_ptr) -> u32 (requested linear12 backdrop saturation in Q8; 256 if unset/0)
    align 4
    blur_sat_for_ptr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, surfaces
            if a0 <u t0 then
                r0 = 256
                ret
            end
            a0 -= t0
            frame save abi.lr, align 16
                movi @a1, SurfaceSlot.SIZE
                invoke math.divide_unsigned_64
                if r0 >=u MAX_SURFACES then
                    r0 = 256
                else
                    addr @t0, surface_blur_sat_q8
                    r0 = mem16[t0 + r0 * 2]
                    if r0 == 0 then
                        r0 = 256
                    end
                end
            end
            ret
        end

    // blur_bri_for_ptr(slot_ptr) -> u32 (requested linear12 backdrop brightness in Q8; 256 if unset/0)
    align 4
    blur_bri_for_ptr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, surfaces
            if a0 <u t0 then
                r0 = 256
                ret
            end
            a0 -= t0
            frame save abi.lr, align 16
                movi @a1, SurfaceSlot.SIZE
                invoke math.divide_unsigned_64
                if r0 >=u MAX_SURFACES then
                    r0 = 256
                else
                    addr @t0, surface_blur_bri_q8
                    r0 = mem16[t0 + r0 * 2]
                    if r0 == 0 then
                        r0 = 256
                    end
                end
            end
            ret
        end

    // surface_render_rank(slot_ptr) -> ret0 = (layer_pass << 32) | z_order
    // Canonical render-order rank matching build_frame_plan passes (0=window, 1=dialog, 2=panel, 3=popover, 4=overlay).
    align 4
    surface_render_rank:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0:32 = mem32[a0 + SurfaceSlot.role]
            t1 = 0
            if t0:32 == proto.ROLE_DIALOG then
                t1 = 1
            elseif t0:32 == proto.ROLE_PANEL then
                t1 = 2
                t0:32 = mem32[a0 + SurfaceSlot.anchor]
                if t0:32 == proto.ANCHOR_OVERLAY then
                    t1 = 4
                end
            elseif t0:32 == proto.ROLE_POPOVER then
                t1 = 3
            end
            t1 <<= 32
            r0:32 = mem32[a0 + SurfaceSlot.z_order]
            r0 |= t1
            ret
        end

    // backdrop_cache_ptr(slot_idx) -> *SurfaceBackdropCache (or 0 if out of range)
    align 4
    backdrop_cache_ptr:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if a0 >=u MAX_SURFACES then
                r0 = 0
                ret
            end
            r0 := a0
            r0 <<= 6
            addr @t0, surface_backdrop_cache
            r0 += t0
            ret
        end

    // backdrop_cache_for_ptr(slot_ptr) -> *SurfaceBackdropCache (or 0 if out of range)
    align 4
    backdrop_cache_for_ptr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, surfaces
            if a0 <u t0 then
                r0 = 0
                ret
            end
            a0 -= t0
            frame save abi.lr, align 16
                movi @a1, SurfaceSlot.SIZE
                invoke math.divide_unsigned_64
                if r0 >=u MAX_SURFACES then
                    r0 = 0
                else
                    r0 <<= 6
                    addr @t0, surface_backdrop_cache
                    r0 += t0
                end
            end
            ret
        end

    // free_backdrop_cache(slot_idx) — zeroes SurfaceBackdropCache BEFORE unmapping & closing RW VMO
    align 4
    free_backdrop_cache:
        do
            let old_vmo @ abi.s0, old_va @ abi.s1, old_cap @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            if a0 >=u MAX_SURFACES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                invoke backdrop_cache_ptr
                if r0 ~= 0 then
                    old_vmo = mem64[r0 + SurfaceBackdropCache.vmo_h]
                    old_va = mem64[r0 + SurfaceBackdropCache.va]
                    old_cap = mem64[r0 + SurfaceBackdropCache.cap_bytes]
                    a0 := r0
                    a1 = SurfaceBackdropCache.SIZE
                    invoke mem.zero
                    if old_vmo ~= 0 then
                        a0 := old_vmo
                        a1 := old_va
                        a2 := old_cap
                        invoke unmap_and_close_vmo
                    elseif old_va ~= 0 then
                        a0 := old_vmo
                        a1 := old_va
                        a2 := old_cap
                        invoke unmap_and_close_vmo
                    end
                end
            end
            ret
        end

    // blur_subrect_ptr(slot_idx) -> *BlurSubrect (or 0 if out of range)
    align 4
    blur_subrect_ptr:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if a0 >=u MAX_SURFACES then
                r0 = 0
                ret
            end
            r0 := a0
            movi @t0, BlurSubrect.SIZE
            r0 *= t0
            addr @t0, surface_blur_subrect
            r0 += t0
            ret
        end

    // blur_subrect_for_ptr(slot_ptr) -> *BlurSubrect (or 0 if out of range)
    align 4
    blur_subrect_for_ptr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, surfaces
            if a0 <u t0 then
                r0 = 0
                ret
            end
            a0 -= t0
            frame save abi.lr, align 16
                movi @a1, SurfaceSlot.SIZE
                invoke math.divide_unsigned_64
                if r0 >=u MAX_SURFACES then
                    r0 = 0
                else
                    a0 := r0
                    invoke blur_subrect_ptr
                end
            end
            ret
        end

    // clear_blur_subrect(slot_idx) — zeroes BlurSubrect[slot_idx]
    align 4
    clear_blur_subrect:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 >=u MAX_SURFACES then
                ret
            end
            r0 := a0
            movi @t0, BlurSubrect.SIZE
            r0 *= t0
            addr @t0, surface_blur_subrect
            r0 += t0
            t1 = 0
            mem64[r0 + 0] = t1
            mem64[r0 + 8] = t1
            mem64[r0 + 16] = t1
            ret
        end

    // invalidate_all_backdrop_caches() — marks all backdrop caches dirty (clobbers only t0, t1, flags; stack_max 0)
    align 4
    invalidate_all_backdrop_caches:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, surface_backdrop_cache
            t1 = MAX_SURFACES
            while t1 ~= 0 do
                mem32[t0 + SurfaceBackdropCache.dirty] = t1:32
                t0 += SurfaceBackdropCache.SIZE
                t1 -= 1
            end
            ret
        end

    // invalidate_backdrops_above(src_slot: i64, x0: i32, y0: i32, x1: i32, y1: i32)
    // Marks dirty=1 on every visible FLAG_BACKDROP_BLUR surface S on active_workspace where
    // src_slot == SLOT_NONE OR (S != src_slot && render_rank(S) > render_rank(src_slot)),
    // whenever [x0..x1) x [y0..y1) intersects S's halo-expanded screen rect (or S.geom_anim_q16 < SCALE_ONE).
    // NEVER invalidates src_slot itself!
    align 4
    invalidate_backdrops_above:
        do
            let src_s @ abi.s0, s_idx @ abi.s1, slotp @ abi.s2, src_rank @ abi.s3, sc_q @ abi.s4, halo_px @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            a0 = sext32(a0)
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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rx0: u64, ry0: u64, rx1: u64, ry1: u64, act_ws: u64, sx0: u64, sy0: u64, sx1: u64, sy1: u64), align 16
                src_s := a0
                mem64[stack + frame.rx0] = a1
                mem64[stack + frame.ry0] = a2
                mem64[stack + frame.rx1] = a3
                mem64[stack + frame.ry1] = a4

                src_rank = 0
                if src_s >=s 0 then
                    if src_s <s MAX_SURFACES then
                        a0 := src_s
                        invoke slot_ptr
                        a0 := r0
                        invoke surface_render_rank
                        src_rank := r0
                    else
                        src_s = SLOT_NONE
                    end
                else
                    src_s = SLOT_NONE
                end

                addr @t0, comp
                sc_q:32 = mem32[t0 + CompositorState.scale_q16]
                t1:32 = mem32[t0 + CompositorState.active_workspace]
                mem64[stack + frame.act_ws] = t1

                a0 = SHADOW_MARGIN_PT
                a1 := sc_q
                invoke math.scale_q16_min1
                halo_px := r0

                s_idx = 0
                while s_idx <u MAX_SURFACES do
                    if src_s >=s 0 then
                        if s_idx == src_s then
                            goto .next_s
                        end
                    end

                    a0 := s_idx
                    invoke slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + SurfaceSlot.in_use]
                    if t0:32 <u 2 then
                        goto .next_s
                    end
                    t0:32 = mem32[slotp + SurfaceSlot.surface_flags]
                    t0 &= proto.FLAG_BACKDROP_BLUR
                    if t0 == 0 then
                        goto .next_s
                    end

                    // Check visibility on active workspace
                    t0:32 = mem32[slotp + SurfaceSlot.role]
                    if t0:32 == proto.ROLE_PANEL then
                        t1:32 = mem32[slotp + SurfaceSlot.panel_visible]
                        if t1:32 == 0 then
                            goto .next_s
                        end
                        t1:32 = mem32[slotp + SurfaceSlot.anchor]
                        if t1:32 == proto.ANCHOR_BOTTOM then
                            addr @t0, comp
                            a0 = smem32[t0 + CompositorState.dock_slide_px]
                            a1 = smem32[t0 + CompositorState.dock_slide_target]
                            if a1 >s 0 then
                                if a0 >=s a1 then
                                    goto .next_s
                                end
                            end
                        end
                    elseif t0:32 == proto.ROLE_WINDOW then
                        t1:32 = mem32[slotp + SurfaceSlot.states]
                        t1 &= proto.STATE_MINIMIZED
                        if t1 ~= 0 then
                            goto .next_s
                        end
                        t1:32 = mem32[slotp + SurfaceSlot.workspace]
                        a0 = mem64[stack + frame.act_ws]
                        if t1:32 ~= a0:32 then
                            goto .next_s
                        end
                    elseif t0:32 == proto.ROLE_DIALOG then
                        t1:32 = mem32[slotp + SurfaceSlot.states]
                        t1 &= proto.STATE_MINIMIZED
                        if t1 ~= 0 then
                            goto .next_s
                        end
                        t1:32 = mem32[slotp + SurfaceSlot.workspace]
                        a0 = mem64[stack + frame.act_ws]
                        if t1:32 ~= a0:32 then
                            goto .next_s
                        end
                    end

                    // Check render-order rank: only invalidate surfaces strictly ABOVE src_slot
                    if src_s >=s 0 then
                        a0 := slotp
                        invoke surface_render_rank
                        if r0 <=u src_rank then
                            goto .next_s
                        end
                    end

                    // Unconditionally mark dirty if S is mid-geometry-animation
                    t0:32 = mem32[slotp + SurfaceSlot.geom_anim_q16]
                    movi @t1, math.SCALE_ONE
                    if t0 <u t1 then
                        a0 := s_idx
                        invoke backdrop_cache_ptr
                        t1 = 1
                        mem32[r0 + SurfaceBackdropCache.dirty] = t1:32
                        goto .next_s
                    end

                    // Compute S's halo-expanded physical screen rect and test intersection
                    a0 = smem32[slotp + SurfaceSlot.x]
                    a1 := sc_q
                    invoke math.scale_q16
                    mem64[stack + frame.sx0] = r0

                    a0 = smem32[slotp + SurfaceSlot.y]
                    a1 := sc_q
                    invoke math.scale_q16
                    t0:32 = mem32[slotp + SurfaceSlot.role]
                    if t0:32 == proto.ROLE_PANEL then
                        t0:32 = mem32[slotp + SurfaceSlot.anchor]
                        if t0:32 == proto.ANCHOR_BOTTOM then
                            addr @t1, comp
                            a2 = smem32[t1 + CompositorState.dock_slide_px]
                            r0 += a2
                        end
                    end
                    mem64[stack + frame.sy0] = r0

                    a0:32 = mem32[slotp + SurfaceSlot.width]
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    t0 = mem64[stack + frame.sx0]
                    t0 += r0
                    mem64[stack + frame.sx1] = t0

                    a0:32 = mem32[slotp + SurfaceSlot.height]
                    a1 := sc_q
                    invoke math.scale_q16_min1
                    t0 = mem64[stack + frame.sy0]
                    t0 += r0
                    mem64[stack + frame.sy1] = t0

                    // Expand by halo_px & test intersection with [rx0..rx1) x [ry0..ry1)
                    a0 = mem64[stack + frame.sx0]
                    a0 -= halo_px
                    a1 = mem64[stack + frame.sx1]
                    a1 += halo_px
                    t0 = mem64[stack + frame.rx0]
                    t1 = mem64[stack + frame.rx1]
                    if a1 >s t0 then
                        if a0 <s t1 then
                            a2 = mem64[stack + frame.sy0]
                            a2 -= halo_px
                            a3 = mem64[stack + frame.sy1]
                            a3 += halo_px
                            t0 = mem64[stack + frame.ry0]
                            t1 = mem64[stack + frame.ry1]
                            if a3 >s t0 then
                                if a2 <s t1 then
                                    a0 := s_idx
                                    invoke backdrop_cache_ptr
                                    t1 = 1
                                    mem32[r0 + SurfaceBackdropCache.dirty] = t1:32
                                end
                            end
                        end
                    end

                .next_s:
                    s_idx += 1
                end
            end
            ret
        end

    // invalidate_backdrops_above_logical(src_slot, lx, ly, lw, lh, margin_pt)
    // Scales logical rect expanded by margin_pt to physical px and calls invalidate_backdrops_above.
    align 4
    invalidate_backdrops_above_logical:
        do
            let src_s @ abi.s0, sc_q @ abi.s1, px0 @ abi.s2, py0 @ abi.s3, px1 @ abi.s4, py1 @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0
            a3 = sext32(a3)
            a4 = sext32(a4)
            if a3 <=s 0 then
                ret
            end
            if a4 <=s 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(lx: u64, ly: u64, lw: u64, lh: u64, mpt: u64), align 16
                src_s := a0
                a1 = sext32(a1)
                a2 = sext32(a2)
                a5 = sext32(a5)
                mem64[stack + frame.lx] = a1
                mem64[stack + frame.ly] = a2
                mem64[stack + frame.lw] = a3
                mem64[stack + frame.lh] = a4
                mem64[stack + frame.mpt] = a5

                addr @t0, comp
                sc_q:32 = mem32[t0 + CompositorState.scale_q16]

                a0 = mem64[stack + frame.lx]
                t0 = mem64[stack + frame.mpt]
                a0 -= t0
                a1 := sc_q
                invoke math.scale_q16
                px0 := r0

                a0 = mem64[stack + frame.ly]
                t0 = mem64[stack + frame.mpt]
                a0 -= t0
                a1 := sc_q
                invoke math.scale_q16
                py0 := r0

                a0 = mem64[stack + frame.lx]
                t0 = mem64[stack + frame.lw]
                a0 += t0
                t0 = mem64[stack + frame.mpt]
                a0 += t0
                a1 := sc_q
                invoke math.scale_q16
                px1 := r0

                a0 = mem64[stack + frame.ly]
                t0 = mem64[stack + frame.lh]
                a0 += t0
                t0 = mem64[stack + frame.mpt]
                a0 += t0
                a1 := sc_q
                invoke math.scale_q16
                py1 := r0

                a0 := src_s
                a1 := px0
                a2 := py0
                a3 := px1
                a4 := py1
                invoke invalidate_backdrops_above
            end
            ret
        end

    // init_swap_slot(slot_idx) — zeroes SurfaceSwapSlot and initializes signed front/queued indices to -1
    align 4
    init_swap_slot:
        do
            let swp @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            if a0 >=u MAX_SURFACES then
                ret
            end
            frame save abi.lr, abi.s0, align 16
                invoke swap_slot_ptr
                swp := r0
                a0 := swp
                a1 = SurfaceSwapSlot.SIZE
                invoke mem.zero
                t0 = 0xFF
                mem8[swp + SurfaceSwapSlot.front_slot_idx] = t0
                mem8[swp + SurfaceSwapSlot.queued_slot_idx] = t0
                mem8[swp + SurfaceSwapSlot.sub_front_slot] = t0
                mem8[swp + SurfaceSwapSlot.sub_queued_slot] = t0
            end
            ret
        end

    // send_buffer_released(chan_h, frame_serial, slot_idx, hdr_flags) -> err
    // Immediately emits EVENT_BUFFER_RELEASED (used for Mailbox superseded slots & post-compose release).
    align 4
    send_buffer_released:
        do
            let ch_s @ abi.s0, ser_s @ abi.s1, sl_s @ abi.s2, flg_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(fev: u8[proto.FrameEvent.SIZE]), align 16
                ch_s := a0
                ser_s:32 := a1:32
                sl_s:32 := a2:32
                flg_s:32 := a3:32

                invoke usys.u_clock_monotonic
                addr_stack @t0, frame.fev
                t1 = proto.EVENT_BUFFER_RELEASED
                mem16[t0 + proto.Header.kind] = t1
                mem16[t0 + proto.Header.flags] = flg_s
                t1 = proto.FrameEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.serial] = ser_s:32
                mem32[t0 + proto.Header.aux] = sl_s:32
                mem64[t0 + proto.FrameEvent.timestamp_ns] = r0

                a0 := ch_s
                a1 := t0
                a2 = proto.FrameEvent.SIZE
                invoke send_channel_bytes
            end
            ret
        end

    // find_slot_by_id(surface_id) -> slot_idx or SLOT_NONE (-1)
    align 4
    find_slot_by_id:
        do
            let want_id @ abi.arg0, i @ abi.arg1, ptr @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if want_id == 0 then
                r0 = SLOT_NONE
                ret
            end
            addr @ptr, surfaces
            i = 0
            while i <u MAX_SURFACES do
                t0:32 = mem32[ptr + SurfaceSlot.in_use]
                if t0:32 >=u 2 then
                    t0:32 = mem32[ptr + SurfaceSlot.closing]
                    if t0:32 == 0 then
                        t1:32 = mem32[ptr + SurfaceSlot.surface_id]
                        if t1:32 == want_id:32 then
                            r0 := i
                            ret
                        end
                    end
                end
                ptr += SurfaceSlot.SIZE
                i += 1
            end
            r0 = SLOT_NONE
            ret
        end

    // mark_full_repaint()
    align 4
    mark_full_repaint:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            t1 = 1
            mem32[t0 + CompositorState.needs_compose] = t1:32
            mem32[t0 + CompositorState.full_repaint] = t1:32
            t1 = 0
            mem32[t0 + CompositorState.dirty_count] = t1:32
            tail_invoke invalidate_all_backdrop_caches
        end

    // add_dirty_px(x: i32, y: i32, w: i32, h: i32)
    // Clamps to [0..screen_w) x [0..screen_h), appends to dirty_rects or escalates to full_repaint.
    align 4
    add_dirty_px:
        do
            let rx0 @ abi.arg0, ry0 @ abi.arg1, rw @ abi.arg2, rh @ abi.arg3
            let rx1 @ abi.arg4, ry1 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            // Sign-extend 32-bit inputs cleanly
            rx0 = sext32(rx0)
            ry0 = sext32(ry0)
            rw = sext32(rw)
            rh = sext32(rh)

            if rw <=s 0 then
                ret
            end
            if rh <=s 0 then
                ret
            end

            addr @t0, comp
            t1 = 1
            mem32[t0 + CompositorState.needs_compose] = t1:32
            t1:32 = mem32[t0 + CompositorState.full_repaint]
            if t1:32 ~= 0 then
                ret
            end

            rx1 := rx0
            rx1 += rw
            ry1 := ry0
            ry1 += rh
            if rx0 <s 0 then
                rx0 = 0
            end
            if ry0 <s 0 then
                ry0 = 0
            end
            t1:32 = mem32[t0 + CompositorState.screen_w]
            if rx1 >s t1 then
                rx1 := t1
            end
            t1:32 = mem32[t0 + CompositorState.screen_h]
            if ry1 >s t1 then
                ry1 := t1
            end
            if rx1 <=s rx0 then
                ret
            end
            if ry1 <=s ry0 then
                ret
            end

            rw := rx1
            rw -= rx0
            rh := ry1
            rh -= ry0

            // If dirty_count == MAX_DIRTY_RECTS, escalate to full_repaint
            t1:32 = mem32[t0 + CompositorState.dirty_count]
            if t1 >=u MAX_DIRTY_RECTS then
                t1 = 1
                mem32[t0 + CompositorState.full_repaint] = t1:32
                t1 = 0
                mem32[t0 + CompositorState.dirty_count] = t1:32
                ret
            end

            // Append rect
            rx1 := t1
            rx1 <<= 4                        // RectU32.SIZE == 16
            rx1 += CompositorState.dirty_rects
            rx1 += t0
            mem32[rx1 + devt.RectU32.x] = rx0:32
            mem32[rx1 + devt.RectU32.y] = ry0:32
            mem32[rx1 + devt.RectU32.w] = rw:32
            mem32[rx1 + devt.RectU32.h] = rh:32
            t1 += 1
            mem32[t0 + CompositorState.dirty_count] = t1:32
            ret
        end

    // add_dirty_logical(lx: i32, ly: i32, lw: i32, lh: i32, margin_pt: i32)
    align 4
    add_dirty_logical:
        do
            let lx @ abi.s0, ly @ abi.s1, lw @ abi.s2, lh @ abi.s3, sc_q @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                lx = sext32(a0)
                ly = sext32(a1)
                lw = sext32(a2)
                lh = sext32(a3)
                t0 = sext32(a4)
                lx -= t0
                ly -= t0
                t0 <<= 1
                lw += t0
                lh += t0

                addr @t0, comp
                sc_q:32 = mem32[t0 + CompositorState.scale_q16]

                a0 := lx
                a1 := sc_q
                invoke math.scale_q16
                lx := r0

                a0 := ly
                a1 := sc_q
                invoke math.scale_q16
                ly := r0

                a0 := lw
                a1 := sc_q
                invoke math.scale_q16_min1
                lw := r0
                lw += 2

                a0 := lh
                a1 := sc_q
                invoke math.scale_q16_min1
                lh := r0
                lh += 2

                a0 := lx
                a1 := ly
                a2 := lw
                a3 := lh
                invoke add_dirty_px
            end
            ret
        end

    // recompute_work_area() — updates comp.work_x/y/w/h from screen size, scale_q16 & panel exclusive zones
    align 4
    recompute_work_area:
        do
            let log_w @ abi.s0, log_h @ abi.s1, top_z @ abi.s2, bot_z @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, comp
                a0:32 = mem32[t0 + CompositorState.screen_w]
                a1:32 = mem32[t0 + CompositorState.scale_q16]
                invoke math.px_to_pt
                log_w := r0
                if log_w <s 64 then
                    log_w = 64
                end

                addr @t0, comp
                a0:32 = mem32[t0 + CompositorState.screen_h]
                a1:32 = mem32[t0 + CompositorState.scale_q16]
                invoke math.px_to_pt
                log_h := r0
                if log_h <s 64 then
                    log_h = 64
                end

                top_z = 0
                bot_z = 0
                i = 0
                while i <u MAX_SURFACES do
                    a0 := i
                    invoke slot_ptr
                    t0:32 = mem32[r0 + SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[r0 + SurfaceSlot.role]
                            if t0:32 == proto.ROLE_PANEL then
                                t0:32 = mem32[r0 + SurfaceSlot.panel_visible]
                                if t0:32 ~= 0 then
                                    t0:32 = mem32[r0 + SurfaceSlot.anchor]
                                    t1:32 = mem32[r0 + SurfaceSlot.exclusive_zone]
                                    if t0:32 == proto.ANCHOR_TOP then
                                        if t1 >u top_z then
                                            top_z := t1
                                        end
                                    elseif t0:32 == proto.ANCHOR_BOTTOM then
                                        if t1 >u bot_z then
                                            bot_z := t1
                                        end
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end

                addr @t0, comp
                t1 = 0
                mem32[t0 + CompositorState.work_x] = t1:32
                mem32[t0 + CompositorState.work_y] = top_z:32
                mem32[t0 + CompositorState.work_w] = log_w:32
                t1 := log_h
                t1 -= top_z
                t1 -= bot_z
                if t1 <s 64 then
                    t1 = 64
                end
                mem32[t0 + CompositorState.work_h] = t1:32

                // Contract C5: ensure all active floating ROLE_WINDOW and ROLE_DIALOG slots remain reachable inside work area
                i = 0
                while i <u MAX_SURFACES do
                    a0 := i
                    invoke slot_ptr
                    t0:32 = mem32[r0 + SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[r0 + SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                                t1:32 = mem32[r0 + SurfaceSlot.states]
                                movi @t0, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                                t1 &= t0
                                if t1 == 0 then
                                    a0 := r0
                                    invoke clamp_window_to_work_area
                                end
                            elseif t0:32 == proto.ROLE_DIALOG then
                                a0 := r0
                                invoke clamp_window_to_work_area
                            end
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // send_channel_bytes_handle(chan_h, bytes_ptr, bytes_len, opt_move_handle) -> err
    // Moves optional capability handle (if non-zero) atomically via GRANT_MOVE with RIGHT_ALL;
    // delegates byte-only sends directly to window.send_raw.
    align 4
    send_channel_bytes_handle:
        do
            let chan @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                tail_invoke window.send_raw
            end
            frame save abi.lr, abi.s0, locals(desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE]), align 16
                chan := a0
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = a1
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = a2:32
                addr_stack @a0, frame.grant
                mem64[a0 + st.HandleGrant.src_handle] = a3
                t1 = 0
                mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[a0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[a0 + st.HandleGrant.pad] = t1:32
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := chan
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // send_channel_bytes(chan_h, bytes_ptr, bytes_len) -> err
    align 4
    send_channel_bytes:
        do
            let a0 @ abi.arg0, a3 @ abi.arg3, r0 @ abi.ret0
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            a3 = 0
            tail_invoke window.send_raw
        end

    // hw_cursor_move(x: i32, y: i32, visible: u32)
    // Zero-copy register-packed DEV_OP_DISPLAY_CURSOR_MOVE on output 0 (no-op if hw_cursor_caps == 0).
    align 4
    hw_cursor_move:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            t1:32 = mem32[t0 + CompositorState.hw_cursor_caps]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0:32 := a0:32
                a1:32 := a1:32
                a1 <<= 32
                a3 := a0
                a3 |= a1
                a4 := a2
                a4 &= 1
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, HANDLE_DISPLAY
                a2 = devt.DEV_OP_DISPLAY_CURSOR_MOVE
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // send_channel_bytes_move_rights(chan_h, bytes_ptr, bytes_len, move_handle, rights_mask) -> err
    // Moves move_handle atomically via GRANT_MOVE attenuated to rights_mask.
    align 4
    send_channel_bytes_move_rights:
        do
            let chan @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            frame save abi.lr, abi.s0, locals(desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE]), align 16
                chan := a0
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = a1
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = a2:32
                addr_stack @a0, frame.grant
                mem64[a0 + st.HandleGrant.src_handle] = a3
                t1 = 0
                mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                mem32[a0 + st.HandleGrant.rights_mask] = a4:32
                t1 = st.GRANT_MOVE
                mem32[a0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[a0 + st.HandleGrant.pad] = t1:32
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := chan
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // send_data_offer_event(chan_h, offer_ptr, x_q8, y_q8) -> err
    // Builds EVENT_DATA_OFFER from DataOfferSlot and sends it over chan_h.
    align 4
    send_data_offer_event:
        do
            let chan @ abi.s0, offp @ abi.s1, xq8 @ abi.s2, yq8 @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ev: u8[proto.DataOfferEvent.SIZE]), align 16
                chan := a0
                offp := a1
                xq8:32 := a2:32
                yq8:32 := a3:32

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_DATA_OFFER
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.DataOfferEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                t1 = mem16[offp + DataOfferSlot.offer_kind]
                mem32[t0 + proto.Header.aux] = t1:32

                t1 = mem64[offp + DataOfferSlot.offer_id]
                mem64[t0 + proto.DataOfferEvent.offer_id] = t1
                mem32[t0 + proto.DataOfferEvent.x_q8] = xq8:32
                mem32[t0 + proto.DataOfferEvent.y_q8] = yq8:32
                t1 = mem16[offp + DataOfferSlot.type_count]
                mem32[t0 + proto.DataOfferEvent.type_count] = t1:32
                t1:32 = mem32[offp + DataOfferSlot.source_surface_id]
                mem32[t0 + proto.DataOfferEvent.source_surface_id] = t1:32

                a0 := t0
                a0 += proto.DataOfferEvent.types
                a1 := offp
                a1 += DataOfferSlot.types
                a2 = 256
                invoke mem.copy

                a0 := chan
                addr_stack @a1, frame.ev
                a2 = proto.DataOfferEvent.SIZE
                invoke send_channel_bytes
            end
            ret
        end

    // invalidate_offers_for_surface(sidx: i32, surf_id: u32)
    // Clears clip_offer, active_drag_offer, and delivered_offers[0..7] owned by (sidx, surf_id).
    align 4
    invalidate_offers_for_surface:
        do
            let sidx @ abi.arg0, sid @ abi.arg1, i @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1

            // 1. clip_offer
            addr @t0, clip_offer
            t1 = mem64[t0 + DataOfferSlot.offer_id]
            if t1 ~= 0 then
                t1:32 = mem32[t0 + DataOfferSlot.source_slot]
                if t1:32 == sidx:32 then
                    t1:32 = mem32[t0 + DataOfferSlot.source_surface_id]
                    if t1:32 == sid:32 then
                        t1 = 0
                        mem64[t0 + DataOfferSlot.offer_id] = t1
                    end
                end
            end

            // 2. active_drag_offer
            addr @t0, active_drag_offer
            t1 = mem64[t0 + DataOfferSlot.offer_id]
            if t1 ~= 0 then
                t1:32 = mem32[t0 + DataOfferSlot.source_slot]
                if t1:32 == sidx:32 then
                    t1:32 = mem32[t0 + DataOfferSlot.source_surface_id]
                    if t1:32 == sid:32 then
                        t1 = 0
                        mem64[t0 + DataOfferSlot.offer_id] = t1
                    end
                end
            end

            // 3. delivered_offers[0..MAX_DELIVERED_OFFERS-1]
            addr @t0, delivered_offers
            i = 0
            while i <u MAX_DELIVERED_OFFERS do
                t1 = mem64[t0 + DataOfferSlot.offer_id]
                if t1 ~= 0 then
                    t1:32 = mem32[t0 + DataOfferSlot.source_slot]
                    if t1:32 == sidx:32 then
                        t1:32 = mem32[t0 + DataOfferSlot.source_surface_id]
                        if t1:32 == sid:32 then
                            t1 = 0
                            mem64[t0 + DataOfferSlot.offer_id] = t1
                        end
                    end
                end
                t1 = mem64[t0 + DataOfferSlot.offer_id]
                if t1 ~= 0 then
                    t1:32 = mem32[t0 + DataOfferSlot.target_slot]
                    if t1:32 == sidx:32 then
                        t1:32 = mem32[t0 + DataOfferSlot.target_surface_id]
                        if t1:32 == sid:32 then
                            t1 = 0
                            mem64[t0 + DataOfferSlot.offer_id] = t1
                        end
                    end
                end
                t0 += DataOfferSlot.SIZE
                i += 1
            end
            ret
        end

    // close_drag_handle() — clears any active lazy drag offer & closes unconsumed drag capability handle
    align 4
    close_drag_handle:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, active_drag_offer
            t1 = 0
            mem64[t0 + DataOfferSlot.offer_id] = t1
            addr @t0, comp
            t1 = 0
            mem32[t0 + CompositorState.drag_count] = t1:32
            t1 = SLOT_NONE
            mem32[t0 + CompositorState.drag_hover_slot] = t1:32
            a1 = mem64[t0 + CompositorState.drag_handle]
            if a1 == 0 then
                ret
            end
            t1 = 0
            mem64[t0 + CompositorState.drag_handle] = t1
            frame save abi.lr, align 16
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // close_clip_sys_vmo() — closes & zeroes compositor-owned system clipboard VmObj (if any)
    align 4
    close_clip_sys_vmo:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            a1 = mem64[t0 + CompositorState.clip_sys_vmo]
            t1 = 0
            mem64[t0 + CompositorState.clip_sys_vmo] = t1
            mem32[t0 + CompositorState.clip_sys_len] = t1:32
            if a1 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // release_custom_wp_vmo() — closes & zeroes retained custom wallpaper VmObj (if any)
    align 4
    release_custom_wp_vmo:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            a1 = mem64[t0 + CompositorState.custom_wp_vmo]
            t1 = 0
            mem64[t0 + CompositorState.custom_wp_vmo] = t1
            mem64[t0 + CompositorState.custom_wp_bytes] = t1
            if a1 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // resolve_effective_cursor() -> ret0 = proto.CURSOR_*
    // Automatic WM cursor overrides (move/resize/drag) take priority over hover surface cursor.
    align 4
    resolve_effective_cursor:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            // Fail-closed lock mode: never leak hidden desktop window geometry via resize/I-beam cursors
            a0:32 = mem32[t0 + CompositorState.locked]
            if a0:32 ~= 0 then
                a0:32 = mem32[t0 + CompositorState.lock_hover_btn]
                if a0:32 ~= 0 then
                    r0 = proto.CURSOR_POINTER
                else
                    r0 = proto.CURSOR_DEFAULT
                end
                ret
            end
            a0:32 = mem32[t0 + CompositorState.grab_mode]
            if a0:32 == GRAB_MOVE then
                r0 = proto.CURSOR_GRABBING
                ret
            elseif a0:32 == GRAB_DRAG then
                r0 = proto.CURSOR_COPY
                ret
            elseif a0:32 == GRAB_RESIZE then
                a1:32 = mem32[t0 + CompositorState.grab_edges]
                // Check diagonal corners first: NW/SE -> NWSE, NE/SW -> NESW
                movi @t0, proto.EDGE_LEFT | proto.EDGE_TOP
                t1 := a1
                t1 &= t0
                if t1 == t0 then
                    r0 = proto.CURSOR_NWSE_RESIZE
                    ret
                end
                movi @t0, proto.EDGE_RIGHT | proto.EDGE_BOTTOM
                t1 := a1
                t1 &= t0
                if t1 == t0 then
                    r0 = proto.CURSOR_NWSE_RESIZE
                    ret
                end
                movi @t0, proto.EDGE_RIGHT | proto.EDGE_TOP
                t1 := a1
                t1 &= t0
                if t1 == t0 then
                    r0 = proto.CURSOR_NESW_RESIZE
                    ret
                end
                movi @t0, proto.EDGE_LEFT | proto.EDGE_BOTTOM
                t1 := a1
                t1 &= t0
                if t1 == t0 then
                    r0 = proto.CURSOR_NESW_RESIZE
                    ret
                end
                movi @t0, proto.EDGE_LEFT | proto.EDGE_RIGHT
                t1 := a1
                t1 &= t0
                if t1 ~= 0 then
                    r0 = proto.CURSOR_EW_RESIZE
                    ret
                end
                r0 = proto.CURSOR_NS_RESIZE
                ret
            end

            // Overview or Alt+Tab overlay always uses default arrow
            a0:32 = mem32[t0 + CompositorState.overview_active]
            if a0:32 ~= 0 then
                r0 = proto.CURSOR_DEFAULT
                ret
            end
            a0:32 = mem32[t0 + CompositorState.alttab_active]
            if a0:32 ~= 0 then
                a0:32 = mem32[t0 + CompositorState.alttab_exiting]
                if a0:32 == 0 then
                    r0 = proto.CURSOR_DEFAULT
                    ret
                end
            end

            // Otherwise use hover surface's requested cursor_kind, or 8pt outer resize halo cursor
            a0 = smem32[t0 + CompositorState.hover_slot]
            if a0 >=s 0 then
                if a0 <s MAX_SURFACES then
                    movi @t1, SurfaceSlot.SIZE
                    a0 *= t1
                    addr @t1, surfaces
                    a0 += t1
                    t1:32 = mem32[a0 + SurfaceSlot.in_use]
                    if t1:32 >=u 2 then
                        t1:32 = mem32[a0 + SurfaceSlot.closing]
                        if t1:32 == 0 then
                            r0:32 = mem32[a0 + SurfaceSlot.cursor_kind]
                            if r0 <u CURSOR_KIND_COUNT then
                                ret
                            end
                        end
                    end
                end
            else
                r0:32 = mem32[t0 + CompositorState.halo_cursor]
                if r0 ~= 0 then
                    if r0 <u CURSOR_KIND_COUNT then
                        ret
                    end
                end
            end
            r0 = proto.CURSOR_DEFAULT
            ret
        end

    // send_header(chan_h, kind, serial, aux) -> err
    align 4
    send_header:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            tail_invoke window.send_header
        end

    // send_configure(slot_ptr) — computes exact native_width/height and sends EVENT_CONFIGURED
    align 4
    send_configure:
        do
            let slotp @ abi.s0, sc_q @ abi.s1, nw @ abi.s2, nh @ abi.s3, ser @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[proto.ConfigureEvent.SIZE]), align 16
                slotp := a0
                t0:32 = mem32[slotp + SurfaceSlot.closing]
                if t0:32 ~= 0 then
                    goto .done
                end
                t0 = mem64[slotp + SurfaceSlot.channel]
                if t0 == 0 then
                    goto .done
                end

                addr @t0, comp
                sc_q:32 = mem32[t0 + CompositorState.scale_q16]
                ser:32 = mem32[t0 + CompositorState.next_config_serial]
                t1 := ser
                t1 += 1
                mem32[t0 + CompositorState.next_config_serial] = t1:32
                mem32[slotp + SurfaceSlot.config_serial] = ser:32

                t0:32 = mem32[slotp + SurfaceSlot.pend_geom_ready]
                if t0:32 ~= 0 then
                    a0:32 = mem32[slotp + SurfaceSlot.pend_w]
                else
                    a0:32 = mem32[slotp + SurfaceSlot.width]
                end
                addr_stack @t0, frame.ev
                mem32[t0 + proto.ConfigureEvent.width] = a0:32
                a1 := sc_q
                invoke math.scale_q16_min1
                nw := r0

                t0:32 = mem32[slotp + SurfaceSlot.pend_geom_ready]
                if t0:32 ~= 0 then
                    a0:32 = mem32[slotp + SurfaceSlot.pend_h]
                else
                    a0:32 = mem32[slotp + SurfaceSlot.height]
                end
                addr_stack @t0, frame.ev
                mem32[t0 + proto.ConfigureEvent.height] = a0:32
                a1 := sc_q
                invoke math.scale_q16_min1
                nh := r0

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_CONFIGURED
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.ConfigureEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.serial] = ser:32
                t1:32 = mem32[slotp + SurfaceSlot.surface_id]
                mem32[t0 + proto.Header.aux] = t1:32

                mem32[t0 + proto.ConfigureEvent.scale_q16] = sc_q:32
                mem32[t0 + proto.ConfigureEvent.native_width] = nw:32
                mem32[t0 + proto.ConfigureEvent.native_height] = nh:32

                addr @a1, comp
                t1:32 = mem32[a1 + CompositorState.theme]
                mem32[t0 + proto.ConfigureEvent.theme] = t1:32
                t1:32 = mem32[a1 + CompositorState.accent]
                mem32[t0 + proto.ConfigureEvent.accent] = t1:32

                t1:32 = mem32[slotp + SurfaceSlot.states]
                a2:32 = mem32[a1 + CompositorState.overview_active]
                if a2:32 ~= 0 then
                    t1 |= proto.STATE_OVERVIEW
                end
                mem32[t0 + proto.ConfigureEvent.states] = t1:32

                t1:32 = mem32[a1 + CompositorState.active_workspace]
                mem32[t0 + proto.ConfigureEvent.workspace] = t1:32
                t1:32 = mem32[a1 + CompositorState.reduce_motion]
                if t1:32 ~= 0 then
                    t1 = proto.CFG_FLAG_REDUCE_MOTION
                else
                    t1 = 0
                end
                a2:32 = mem32[a1 + CompositorState.text_scale]
                a2 &= 3
                a2 <<= proto.CFG_FLAG_TEXT_SCALE_SHIFT
                t1 |= a2
                a2 = mem8[a1 + CompositorState.win_ctrl_side]
                a2 &= 1
                if a2 ~= 0 then
                    t1 |= proto.CFG_FLAG_WINCTRL_RIGHT
                end
                a2 = mem8[a1 + CompositorState.win_ctrl_order]
                if a2 >u 5 then
                    a2 = 0
                end
                a2 <<= proto.CFG_FLAG_WINCTRL_ORDER_SHIFT
                t1 |= a2
                mem32[t0 + proto.ConfigureEvent.flags] = t1:32

                a0 = mem64[slotp + SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.ConfigureEvent.SIZE
                invoke send_channel_bytes
            .done:
            end
            ret
        end

    // broadcast_window_list() — computes has_maximized & sends SHELL_WINDOW_LIST over HANDLE_SHELL
    align 4
    broadcast_window_list:
        do
            let i @ abi.s0, wcnt @ abi.s1, has_max @ abi.s2, act_ws @ abi.s3, dst @ abi.s4, slotp @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @t0, comp
                act_ws:32 = mem32[t0 + CompositorState.active_workspace]
                wcnt = 0
                has_max = 0

                addr @dst, winlist_buf
                dst += proto.WindowListHeader.SIZE

                i = 0
                while i <u MAX_SURFACES do
                    a0 := i
                    invoke slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + SurfaceSlot.closing]
                        if t0:32 == 0 then
                            t0:32 = mem32[slotp + SurfaceSlot.role]
                            if t0:32 == proto.ROLE_WINDOW then
                            // Check has_maximized on active workspace (visible & not minimized)
                            t0:32 = mem32[slotp + SurfaceSlot.workspace]
                            if t0:32 == act_ws:32 then
                                t1:32 = mem32[slotp + SurfaceSlot.states]
                                a0 := t1
                                a0 &= proto.STATE_MINIMIZED
                                if a0 == 0 then
                                    a0 := t1
                                    a0 &= proto.STATE_MAXIMIZED
                                    if a0 ~= 0 then
                                        has_max = 1
                                    end
                                end
                            end

                            if wcnt <u proto.MAX_WINDOW_LIST then
                                // Zero 80B WindowSummary
                                a0 := dst
                                a1 = proto.WindowSummary.SIZE
                                invoke mem.zero
                                t0:32 = mem32[slotp + SurfaceSlot.surface_id]
                                mem32[dst + proto.WindowSummary.surface_id] = t0:32
                                t0:32 = mem32[slotp + SurfaceSlot.workspace]
                                mem32[dst + proto.WindowSummary.workspace] = t0:32
                                t0:32 = mem32[slotp + SurfaceSlot.states]
                                mem32[dst + proto.WindowSummary.states] = t0:32

                                a2:32 = mem32[slotp + SurfaceSlot.title_len]
                                if a2 >u 31 then
                                    a2 = 31
                                end
                                mem16[dst + proto.WindowSummary.title_len] = a2
                                a0 := dst
                                a0 += proto.WindowSummary.title
                                a1 := slotp
                                a1 += SurfaceSlot.title
                                invoke mem.copy

                                a2:32 = mem32[slotp + SurfaceSlot.app_id_len]
                                if a2 >u 31 then
                                    a2 = 31
                                end
                                mem16[dst + proto.WindowSummary.app_id_len] = a2
                                a0 := dst
                                a0 += proto.WindowSummary.app_id
                                a1 := slotp
                                a1 += SurfaceSlot.app_id
                                invoke mem.copy

                                dst += proto.WindowSummary.SIZE
                                wcnt += 1
                            end
                        end
                        end
                    end
                    i += 1
                end

                addr @t0, comp
                mem32[t0 + CompositorState.has_maximized] = has_max:32
                t1:32 = mem32[t0 + CompositorState.has_shell]
                if t1:32 == 0 then
                    goto .done
                end

                // Fill WindowListHeader
                addr @dst, winlist_buf
                a2 := wcnt
                movi @t1, proto.WindowSummary.SIZE
                a2 *= t1
                a2 += proto.WindowListHeader.SIZE

                t1 = proto.SHELL_WINDOW_LIST
                mem16[dst + proto.Header.kind] = t1
                t1 = 0
                mem16[dst + proto.Header.flags] = t1
                mem32[dst + proto.Header.size] = a2:32
                mem32[dst + proto.Header.serial] = t1:32
                mem32[dst + proto.Header.aux] = wcnt:32

                mem32[dst + proto.WindowListHeader.window_count] = wcnt:32
                mem32[dst + proto.WindowListHeader.active_workspace] = act_ws:32
                t1:32 = mem32[t0 + CompositorState.workspace_count]
                mem32[dst + proto.WindowListHeader.workspace_count] = t1:32
                mem32[dst + proto.WindowListHeader.has_maximized] = has_max:32
                t1:32 = mem32[t0 + CompositorState.overview_active]
                mem32[dst + proto.WindowListHeader.overview_active] = t1:32
                t1:32 = mem32[t0 + CompositorState.theme]
                mem32[dst + proto.WindowListHeader.theme] = t1:32
                t1:32 = mem32[t0 + CompositorState.accent]
                mem32[dst + proto.WindowListHeader.accent] = t1:32
                t1:32 = mem32[t0 + CompositorState.scale_q16]
                mem32[dst + proto.WindowListHeader.scale_q16] = t1:32

                movi @a0, HANDLE_SHELL
                addr @a1, winlist_buf
                invoke send_channel_bytes
            .done:
            end
            ret
        end

    // unmap_and_close_vmo(vmo_h, va, bytes)
    align 4
    unmap_and_close_vmo:
        do
            tail_invoke rt.free_vmo
        end

    // release_wallpaper_prev() — zeroes wallpaper_prev_* fields BEFORE unmapping & closing VMO
    align 4
    release_wallpaper_prev:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            a0 = mem64[t0 + CompositorState.wallpaper_prev_vmo]
            a1 = mem64[t0 + CompositorState.wallpaper_prev_va]
            a2 = mem64[t0 + CompositorState.wallpaper_prev_bytes]
            t1 = 0
            mem64[t0 + CompositorState.wallpaper_prev_vmo] = t1
            mem64[t0 + CompositorState.wallpaper_prev_va] = t1
            mem64[t0 + CompositorState.wallpaper_prev_bytes] = t1
            if a0 ~= 0 then
                tail_invoke unmap_and_close_vmo
            elseif a1 ~= 0 then
                tail_invoke unmap_and_close_vmo
            end
            ret
        end

    // release_overview_blur() — zeroes overview_blur_* fields BEFORE unmapping & closing VMO
    align 4
    release_overview_blur:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            a0 = mem64[t0 + CompositorState.overview_blur_vmo]
            a1 = mem64[t0 + CompositorState.overview_blur_va]
            a2 = mem64[t0 + CompositorState.overview_blur_bytes]
            t1 = 0
            mem64[t0 + CompositorState.overview_blur_vmo] = t1
            mem64[t0 + CompositorState.overview_blur_va] = t1
            mem64[t0 + CompositorState.overview_blur_bytes] = t1
            mem32[t0 + CompositorState.overview_blur_valid] = t1:32
            if a0 ~= 0 then
                tail_invoke unmap_and_close_vmo
            elseif a1 ~= 0 then
                tail_invoke unmap_and_close_vmo
            end
            ret
        end

    // finalize_closing_surface(slot_idx) — frees remaining VMOs, dirties bounds & zeroes SurfaceSlot
    align 4
    finalize_closing_surface:
        do
            let slot_i @ abi.s0, slotp @ abi.s1, was_open @ abi.s2, was_dialog @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0
            if a0 >=u MAX_SURFACES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                slot_i := a0
                invoke slot_ptr
                slotp := r0

                was_open:32 = mem32[slotp + SurfaceSlot.in_use]
                if was_open:32 == 0 then
                    goto .done
                end
                was_dialog = 0
                t0:32 = mem32[slotp + SurfaceSlot.role]
                if t0:32 == proto.ROLE_DIALOG then
                    was_dialog = 1
                end

                // Save floating window geometry into Spatial Memory before tearing down the slot
                if was_open:32 >=u 2 then
                    a0 := slotp
                    invoke spatial_record_save
                end

                // Mark old rect dirty before clearing
                if was_open:32 >=u 2 then
                    if was_dialog ~= 0 then
                        invoke mark_full_repaint
                    else
                        a0 = smem32[slotp + SurfaceSlot.x]
                        a1 = smem32[slotp + SurfaceSlot.y]
                        a2:32 = mem32[slotp + SurfaceSlot.width]
                        a3:32 = mem32[slotp + SurfaceSlot.height]
                        a4 = SHADOW_MARGIN_PT
                        invoke add_dirty_logical
                        a0 := slot_i
                        a1 = smem32[slotp + SurfaceSlot.x]
                        a2 = smem32[slotp + SurfaceSlot.y]
                        a3:32 = mem32[slotp + SurfaceSlot.width]
                        a4:32 = mem32[slotp + SurfaceSlot.height]
                        a5 = SHADOW_MARGIN_PT
                        invoke invalidate_backdrops_above_logical
                    end
                end

                // Unmap & close cached backdrop blur VMO and clear secondary blur sub-rect
                a0 := slot_i
                invoke free_backdrop_cache
                a0 := slot_i
                invoke clear_blur_subrect

                // Unmap & close active VMO
                a0 = mem64[slotp + SurfaceSlot.act_vmo]
                a1 = mem64[slotp + SurfaceSlot.act_va]
                a2 = mem64[slotp + SurfaceSlot.act_map_bytes]
                invoke unmap_and_close_vmo

                // Unmap & close pending VMO
                a0 = mem64[slotp + SurfaceSlot.pend_vmo]
                a1 = mem64[slotp + SurfaceSlot.pend_va]
                a2 = mem64[slotp + SurfaceSlot.pend_map_bytes]
                invoke unmap_and_close_vmo

                // Unmap & close underlay 3D subsurface VMO (if attached) and reset SurfaceSwapSlot
                a0 := slot_i
                invoke swap_slot_ptr
                t0 := r0
                a0 = mem64[t0 + SurfaceSwapSlot.sub_vmo]
                a1 = mem64[t0 + SurfaceSwapSlot.sub_va]
                a2 = mem64[t0 + SurfaceSwapSlot.sub_map_bytes]
                invoke unmap_and_close_vmo
                a0 := slot_i
                invoke init_swap_slot

                // Close client channel if still open
                a1 = mem64[slotp + SurfaceSlot.channel]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // Zero entire SurfaceSlot & per-surface blur sigma/saturation/brightness
                a0 := slotp
                a1 = SurfaceSlot.SIZE
                invoke mem.zero
                t0 = 0
                addr @a0, surface_blur_sigma
                mem16[a0 + slot_i * 2] = t0
                addr @a0, surface_blur_sat_q8
                mem16[a0 + slot_i * 2] = t0
                addr @a0, surface_blur_bri_q8
                mem16[a0 + slot_i * 2] = t0
            .done:
            end
            ret
        end

    // detach_closing_surface(slot_idx) -> ret0 = newly auto-focused slot_idx (or SLOT_NONE)
    // Detaches interaction immediately (marks closing=1, closes channel, frees pending VMO,
    // clears dangling refs, focuses next topmost window & broadcasts window list) while keeping
    // act_vmo mapped for PROP_WIN_CLOSE fade-out.
    align 4
    detach_closing_surface:
        do
            let slot_i @ abi.s0, slotp @ abi.s1, new_foc @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 >=u MAX_SURFACES then
                r0 = SLOT_NONE
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                slot_i := a0
                new_foc = SLOT_NONE
                invoke slot_ptr
                slotp := r0

                t0:32 = mem32[slotp + SurfaceSlot.in_use]
                if t0:32 == 0 then
                    goto .done
                end

                // Mark closing immediately so hit-test, window list, focus & events skip this slot
                t1 = 1
                mem32[slotp + SurfaceSlot.closing] = t1:32
                // If this closing surface owns a validated Global Menu, migrate it to a surviving
                // window in the same client group (so closing Window 0 preserves Window 1+'s menu!)
                t0 := slot_i
                t0 <<= 2
                addr @a0, surface_menu_len
                a2:32 = mem32[a0 + t0]
                if a2:32 >u 0 then
                    addr @a0, surface_group
                    a3:32 = mem32[a0 + t0]
                    addr @a0, comp
                    a4 = mem64[a0 + CompositorState.menu_store_va]
                    if a3:32 ~= 0 then
                        if a4 ~= 0 then
                            a5 = 0
                            while a5 <u MAX_SURFACES do
                                if a5 ~= slot_i then
                                    t0 := a5
                                    t0 <<= 2
                                    addr @a1, surface_group
                                    t1:32 = mem32[a1 + t0]
                                    if t1:32 == a3:32 then
                                        addr @a1, surface_menu_len
                                        t1:32 = mem32[a1 + t0]
                                        if t1:32 == 0 then
                                            a0 := a5
                                            invoke slot_ptr
                                            t0:32 = mem32[r0 + SurfaceSlot.in_use]
                                            t1:32 = mem32[r0 + SurfaceSlot.closing]
                                            if t0:32 >=u 2 then
                                                if t1:32 == 0 then
                                                    // Copy validated menu slice from slot_i -> a5
                                                    t0 := a5
                                                    movi @t1, proto.GLOBAL_MENU_MAX_BYTES
                                                    t0 *= t1
                                                    a0 := a4
                                                    a0 += t0
                                                    t0 := slot_i
                                                    t0 *= t1
                                                    a1 := a4
                                                    a1 += t0
                                                    invoke mem.copy
                                                    t0 := slot_i
                                                    t0 <<= 2
                                                    addr @a1, surface_menu_gen
                                                    a3:32 = mem32[a1 + t0]
                                                    t0 := a5
                                                    t0 <<= 2
                                                    mem32[a1 + t0] = a3:32
                                                    addr @a1, surface_menu_len
                                                    mem32[a1 + t0] = a2:32
                                                    break
                                                end
                                            end
                                        end
                                    end
                                end
                                a5 += 1
                            end
                        end
                    end
                end
                // Clear parallel group/menu metadata for this surface slot
                t0 := slot_i
                t0 <<= 2
                t1 = 0
                addr @a0, surface_group
                mem32[a0 + t0] = t1:32
                addr @a0, surface_client_created
                mem32[a0 + t0] = t1:32
                addr @a0, surface_allow_panel
                mem32[a0 + t0] = t1:32
                addr @a0, surface_menu_len
                mem32[a0 + t0] = t1:32
                addr @a0, surface_menu_gen
                mem32[a0 + t0] = t1:32
                addr @a0, comp
                t1:32 = mem32[a0 + CompositorState.active_app_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[a0 + CompositorState.active_app_slot] = t1:32
                    t1 = 0
                    mem32[a0 + CompositorState.active_app_surface_id] = t1:32
                end
                a0 := slot_i
                a1:32 = mem32[slotp + SurfaceSlot.surface_id]
                invoke invalidate_offers_for_surface
                t1 = 0
                mem32[slotp + SurfaceSlot.pending_notify] = t1:32
                mem32[slotp + SurfaceSlot.release_mask] = t1:32
                mem32[slotp + SurfaceSlot.press_serial] = t1:32
                a0 := slot_i
                invoke swap_slot_ptr
                t1 = 0
                mem8[r0 + SurfaceSwapSlot.sub_pending_notify] = t1
                mem32[r0 + SurfaceSwapSlot.sub_release_mask] = t1:32
                t0:32 = mem32[slotp + SurfaceSlot.states]
                t1 = proto.STATE_FOCUSED
                t1 = ~t1
                t0 &= t1
                mem32[slotp + SurfaceSlot.states] = t0:32

                // Unmap & close pending VMO immediately (only act_vmo is needed for close ghost)
                a0 = mem64[slotp + SurfaceSlot.pend_vmo]
                a1 = mem64[slotp + SurfaceSlot.pend_va]
                a2 = mem64[slotp + SurfaceSlot.pend_map_bytes]
                t1 = 0
                mem64[slotp + SurfaceSlot.pend_vmo] = t1
                mem64[slotp + SurfaceSlot.pend_va] = t1
                mem64[slotp + SurfaceSlot.pend_map_bytes] = t1
                mem32[slotp + SurfaceSlot.pend_ready] = t1:32
                invoke unmap_and_close_vmo

                // Close client channel immediately
                a1 = mem64[slotp + SurfaceSlot.channel]
                if a1 ~= 0 then
                    t1 = 0
                    mem64[slotp + SurfaceSlot.channel] = t1
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // Clear dangling compositor references
                addr @t0, comp
                t1:32 = mem32[t0 + CompositorState.focused_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.focused_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.hover_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.hover_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.drag_hover_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.drag_hover_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.capture_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.capture_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.grab_slot]
                if t1:32 == slot_i:32 then
                    t1 = GRAB_NONE
                    mem32[t0 + CompositorState.grab_mode] = t1:32
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.grab_slot] = t1:32
                    t1 = SNAP_NONE
                    mem32[t0 + CompositorState.snap_preview_mode] = t1:32
                    mem32[t0 + CompositorState.snap_last_zone] = t1:32
                    t1 = 0
                    mem32[t0 + CompositorState.snap_anim_q16] = t1:32
                    invoke close_drag_handle
                end
                addr @t0, comp
                t1:32 = mem32[t0 + CompositorState.overview_hover_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.overview_hover_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.overview_drag_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.overview_drag_slot] = t1:32
                    t1 = 0
                    mem32[t0 + CompositorState.overview_dragging] = t1:32
                end
                t1 = 0
                mem32[t0 + CompositorState.alttab_active] = t1:32
                mem32[t0 + CompositorState.alttab_exiting] = t1:32
                mem32[t0 + CompositorState.alttab_anim_q16] = t1:32

                // Pick next highest-Z visible window on active workspace to focus if needed
                t1 = smem32[t0 + CompositorState.focused_slot]
                if t1 <s 0 then
                    a0:32 = mem32[t0 + CompositorState.active_workspace]
                    invoke find_topmost_window
                    if r0 >=s 0 then
                        new_foc := r0
                        addr @t0, comp
                        mem32[t0 + CompositorState.focused_slot] = r0:32
                        a0 := r0
                        invoke slot_ptr
                        slotp := r0
                        t1:32 = mem32[slotp + SurfaceSlot.role]
                        if t1:32 ~= proto.ROLE_PANEL then
                            addr @t0, comp
                            mem32[t0 + CompositorState.active_app_slot] = new_foc:32
                            t1:32 = mem32[slotp + SurfaceSlot.surface_id]
                            mem32[t0 + CompositorState.active_app_surface_id] = t1:32
                        end
                        t1:32 = mem32[slotp + SurfaceSlot.states]
                        t1 |= proto.STATE_FOCUSED
                        mem32[slotp + SurfaceSlot.states] = t1:32
                        a0 = mem64[slotp + SurfaceSlot.channel]
                        a1 = proto.EVENT_FOCUS
                        a2 = 0
                        a3 = 1
                        invoke send_header
                        a0 := slotp
                        invoke send_configure
                        addr @a1, clip_offer
                        t0 = mem64[a1 + DataOfferSlot.offer_id]
                        if t0 ~= 0 then
                            a0 = mem64[slotp + SurfaceSlot.channel]
                            a2 = 0
                            a3 = 0
                            invoke send_data_offer_event
                        end
                    end
                end

                invoke broadcast_window_list
                a0 = 0
                invoke broadcast_active_menu
            .done:
                r0 := new_foc
            end
            ret
        end

    // cleanup_surface(slot_idx) -> ret0 = newly auto-focused slot_idx (or SLOT_NONE)
    // Immediate full teardown: detaches interaction, frees active+pending VMOs, zeroes slot & updates work area.
    align 4
    cleanup_surface:
        do
            let slot_i @ abi.s0, was_panel @ abi.s1, new_foc @ abi.s2
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if a0 >=u MAX_SURFACES then
                r0 = SLOT_NONE
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                slot_i := a0
                new_foc = SLOT_NONE
                invoke slot_ptr
                t0:32 = mem32[r0 + SurfaceSlot.in_use]
                if t0:32 == 0 then
                    goto .done
                end
                was_panel = 0
                t0:32 = mem32[r0 + SurfaceSlot.role]
                if t0:32 == proto.ROLE_PANEL then
                    was_panel = 1
                end

                a0 := slot_i
                invoke detach_closing_surface
                new_foc := r0

                a0 := slot_i
                invoke finalize_closing_surface

                if was_panel ~= 0 then
                    invoke recompute_work_area
                end

                invoke mark_full_repaint
            .done:
                r0 := new_foc
            end
            ret
        end

    // find_topmost_window(workspace: u32) -> ret0 = slot_idx (or SLOT_NONE if none)
    // Scans MAX_SURFACES for the highest-Z focusable surface on workspace,
    // preferring any open non-closing ROLE_DIALOG over non-minimized ROLE_WINDOW.
    align 4
    find_topmost_window:
        do
            let ws @ abi.arg0, i @ abi.arg1, best_s @ abi.arg2, best_z @ abi.arg3, slotp @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            best_s = SLOT_NONE
            best_z = 0
            addr @slotp, surfaces
            i = 0
            while i <u MAX_SURFACES do
                t0:32 = mem32[slotp + SurfaceSlot.in_use]
                if t0:32 >=u 2 then
                    t0:32 = mem32[slotp + SurfaceSlot.closing]
                    if t0:32 == 0 then
                        t0:32 = mem32[slotp + SurfaceSlot.workspace]
                        if t0:32 == ws:32 then
                            t0:32 = mem32[slotp + SurfaceSlot.role]
                            if t0:32 == proto.ROLE_DIALOG then
                                t1:32 = mem32[slotp + SurfaceSlot.z_order]
                                movi @t0, 0x100000000
                                t1 |= t0
                                if best_s <s 0 then
                                    best_s := i
                                    best_z := t1
                                elseif t1 >=u best_z then
                                    best_s := i
                                    best_z := t1
                                end
                            elseif t0:32 == proto.ROLE_WINDOW then
                                t0:32 = mem32[slotp + SurfaceSlot.states]
                                t0 &= proto.STATE_MINIMIZED
                                if t0 == 0 then
                                    t1:32 = mem32[slotp + SurfaceSlot.z_order]
                                    if best_s <s 0 then
                                        best_s := i
                                        best_z := t1
                                    elseif t1 >=u best_z then
                                        best_s := i
                                        best_z := t1
                                    end
                                end
                            end
                        end
                    end
                end
                slotp += SurfaceSlot.SIZE
                i += 1
            end
            r0 := best_s
            ret
        end

    // dock_clearance_pt() -> ret0 = slot.exclusive_zone + 8 (fallback 82) if an ANCHOR_BOTTOM panel is active, else 0
    align 4
    dock_clearance_pt:
        do
            let i @ abi.t1, slotp @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @slotp, surfaces
            i = 0
            while i <u MAX_SURFACES do
                t0:32 = mem32[slotp + SurfaceSlot.in_use]
                if t0:32 >=u 2 then
                    t0:32 = mem32[slotp + SurfaceSlot.closing]
                    if t0:32 == 0 then
                        t0:32 = mem32[slotp + SurfaceSlot.role]
                        if t0:32 == proto.ROLE_PANEL then
                            t0:32 = mem32[slotp + SurfaceSlot.anchor]
                            if t0:32 == proto.ANCHOR_BOTTOM then
                                r0:32 = mem32[slotp + SurfaceSlot.exclusive_zone]
                                if r0:32 == 0 then
                                    r0 = 82
                                else
                                    r0 += 8
                                end
                                ret
                            end
                        end
                    end
                end
                slotp += SurfaceSlot.SIZE
                i += 1
            end
            r0 = 0
            ret
        end

    // init_workers() — initializes porygon_pool with min(max(0, u_cpu_count() - 1), MAX_WORKERS).
    // On 1-vCPU or vopr-porygon (u_cpu_count == 1): 0 syscalls, 0 workers, 100% inline!
    align 4
    init_workers:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, align 16
                invoke usys.u_cpu_count
                if r0 <=u 1 then
                    goto .done
                end
                a1 := r0
                a1 -= 1
                if a1 >u MAX_WORKERS then
                    a1 = MAX_WORKERS
                end
                addr @a0, porygon_pool
                invoke workers.init
            .done:
            end
            ret
        end

    // should_parallel_bands(rw: u32, rh: u32) -> ret0 = 1 if multi-core band split is worthwhile, else 0
    // Requires: worker_count > 0 && rw * rh >= 32768 && rh >= (worker_count + 1) * 16.
    align 4
    should_parallel_bands:
        do
            let rw @ abi.arg0, rh @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            rw:32 := rw:32
            rh:32 := rh:32
            addr @t0, porygon_pool
            t1:32 = mem32[t0 + workers.WorkerPool.num_workers]
            if t1:32 == 0 then
                r0 = 0
                ret
            end
            t0 := rw
            t0 *= rh
            movi @r0, PARALLEL_MIN_PIXELS
            if t0 <u r0 then
                r0 = 0
                ret
            end
            t1 += 1
            t1 <<= 4                        // (worker_count + 1) * 16
            if rh <u t1 then
                r0 = 0
                ret
            end
            r0 = 1
            ret
        end

    // blur_horiz_cb(y0, y1, worker_id, spec_ptr) -> ret0 = 0
    align 4
    blur_horiz_cb:
        do
            let y0 @ abi.arg0, y1 @ abi.arg1, wid @ abi.arg2, spec_p @ abi.arg3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 := wid
                t0 &= 7
                t0 <<= 15                   // 8192 * 4 = 32768 bytes per worker scratch row
                addr @t1, worker_blur_scratch
                t0 += t1

                // Reorder args: (spec_ptr, y0, y1, scratch_row)
                a2 := y1
                a1 := y0
                a0 := spec_p
                a3 := t0
                invoke effects.blur_backdrop_linear_horiz_band
                r0 = 0
            end
            ret
        end

    // blur_vert_cb(tile0, tile1, worker_id, spec_ptr) -> ret0 = 0
    // Maps 16-column L1-cacheline tile range [tile0..tile1) -> [tile0 << 4 .. tile1 << 4).
    align 4
    blur_vert_cb:
        do
            let tl0 @ abi.arg0, tl1 @ abi.arg1, wid @ abi.arg2, spec_p @ abi.arg3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 := wid
                t0 &= 7
                t0 <<= 15                   // 8192 * 4 = 32768 bytes per worker scratch row
                addr @t1, worker_blur_scratch
                t0 += t1

                a2 := tl1
                a2 <<= 4
                a1 := tl0
                a1 <<= 4
                a0 := spec_p
                a3 := t0
                invoke effects.blur_backdrop_linear_vert_band
                r0 = 0
            end
            ret
        end

    // parallel_blur_backdrop(pixels: *u32, w: u32, h: u32, stride_px: u32, radius: u32)
    // Inline fast path when worker_count == 0 or w*h < 32768; 2-pass parallel_for (rows -> 16-col tiles) otherwise.
    align 4
    parallel_blur_backdrop:
        do
            let pix @ abi.s0, w_s @ abi.s1, h_s @ abi.s2, str_s @ abi.s3, rad_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            a1:32 := a1:32
            a2:32 := a2:32
            a3:32 := a3:32
            a4:32 := a4:32
            if a1 == 0 then
                ret
            end
            if a2 == 0 then
                ret
            end
            movi @t0, WORKER_BLUR_SCRATCH_PX
            if a1 >u t0 then
                ret
            end
            if a2 >u t0 then
                ret
            end
            if a3 <u a1 then
                ret
            end
            if a4 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(spec: u8[effects.BlurBandSpec.SIZE]), align 16
                pix := a0
                w_s := a1
                h_s := a2
                str_s := a3
                rad_s := a4

                addr @a0, porygon_pool
                invoke workers.worker_count
                if r0 == 0 then
                    goto .inline_blur
                end
                t0 := w_s
                t0 *= h_s
                movi @t1, PARALLEL_MIN_PIXELS
                if t0 <u t1 then
                .inline_blur:
                    a0 := pix
                    a1 := w_s
                    a2 := h_s
                    a3 := str_s
                    a4 := rad_s
                    addr @a5, worker_blur_scratch
                    invoke effects.blur_backdrop_linear
                    goto .done
                end

                // Populate read-only BlurBandSpec shared across both parallel passes
                addr_stack @t0, frame.spec
                mem64[t0 + effects.BlurBandSpec.pixels] = pix
                mem32[t0 + effects.BlurBandSpec.width] = w_s:32
                mem32[t0 + effects.BlurBandSpec.height] = h_s:32
                mem32[t0 + effects.BlurBandSpec.stride_px] = str_s:32
                mem32[t0 + effects.BlurBandSpec.radius] = rad_s:32

                // Pass 1: horizontal blur over rows [0 .. h)
                addr @a0, porygon_pool
                a1 := h_s
                addr @a2, blur_horiz_cb
                addr_stack @a3, frame.spec
                invoke workers.parallel_for

                // Pass 2: vertical blur over 16-column L1-cacheline tiles [0 .. (w + 15) >> 4)
                addr @a0, porygon_pool
                a1 := w_s
                a1 += 15
                a1 >>= 4
                addr @a2, blur_vert_cb
                addr_stack @a3, frame.spec
                invoke workers.parallel_for

            .done:
            end
            ret
        end

    // ensure_menu_store() -> ret0 = mapped VA (0 on OOM)
    // Lazily allocates ONE shared RW VmObj (MAX_SURFACES * GLOBAL_MENU_MAX_BYTES = 1 MiB demand-paged)
    // so per-surface menus consume 0 persistent handles & 0 extra VMAs.
    align 4
    ensure_menu_store:
        do
            let vh @ abi.s0, alen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            addr @t0, comp
            r0 = mem64[t0 + CompositorState.menu_store_va]
            if r0 ~= 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                movi @alen, MAX_SURFACES * proto.GLOBAL_MENU_MAX_BYTES
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 := alen
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .ems_done
                end
                vh := r0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := alen
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    r0 = 0
                    goto .ems_done
                end
                addr @t0, comp
                mem64[t0 + CompositorState.menu_store_vmo] = vh
                mem64[t0 + CompositorState.menu_store_va] = r0
                mem64[t0 + CompositorState.menu_store_bytes] = alen
            .ems_done:
            end
            ret
        end

    // resolve_slot_menu(slot_idx) -> ret0 = slot_idx owning effective GMNU (or SLOT_NONE)
    // Uses slot_idx's own menu if set; otherwise inherits from another live window in the same client_group_id.
    align 4
    resolve_slot_menu:
        do
            let sidx @ abi.s0, grp @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 >=u MAX_SURFACES then
                r0 = SLOT_NONE
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                sidx := a0
                t0 := sidx
                t0 <<= 2
                addr @t1, surface_menu_len
                t1:32 = mem32[t1 + t0]
                if t1:32 >u 0 then
                    r0 := sidx
                    goto .rsm_done
                end
                addr @t1, surface_group
                grp:32 = mem32[t1 + t0]
                if grp:32 == 0 then
                    r0 = SLOT_NONE
                    goto .rsm_done
                end
                i = 0
                while i <u MAX_SURFACES do
                    t0 := i
                    t0 <<= 2
                    addr @t1, surface_group
                    t1:32 = mem32[t1 + t0]
                    if t1:32 == grp:32 then
                        addr @t1, surface_menu_len
                        t1:32 = mem32[t1 + t0]
                        if t1:32 >u 0 then
                            a0 := i
                            invoke slot_ptr
                            t0:32 = mem32[r0 + SurfaceSlot.in_use]
                            t1:32 = mem32[r0 + SurfaceSlot.closing]
                            if t0:32 >=u 2 then
                                if t1:32 == 0 then
                                    r0 := i
                                    goto .rsm_done
                                end
                            end
                        end
                    end
                    i += 1
                end
                r0 = SLOT_NONE
            .rsm_done:
            end
            ret
        end

    // broadcast_active_menu(force) — pushes SHELL_ACTIVE_MENU to Emerald -> Wingull for active_app_slot.
    // Inline fast-path (<= GLOBAL_MENU_INLINE_MAX = 3840 B, 0 VmObjs); sealed RO VmObj for > 3840 B.
    // Deduplicated by (target_surface_id, menu_gen) when force == 0.
    align 4
    broadcast_active_menu:
        do
            let force @ abi.s0, aslot @ abi.s1, slotp @ abi.s2, mslot @ abi.s3, mlen @ abi.s4, mgen @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tsid: u32, vh: u64, va: u64, alen: u64, desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE]), align 16
                force := a0
                slotp = 0
                mslot = SLOT_NONE
                mlen = 0
                mgen = 0
                addr_stack @t0, frame.tsid
                t1 = 0
                mem32[t0] = t1:32

                addr @t0, comp
                t1:32 = mem32[t0 + CompositorState.has_shell]
                if t1:32 == 0 then
                    goto .bam_done
                end
                t1:32 = mem32[t0 + CompositorState.locked]
                if t1:32 ~= 0 then
                    aslot = SLOT_NONE
                else
                    aslot = smem32[t0 + CompositorState.active_app_slot]
                end

                if aslot >=s 0 then
                    if aslot <s MAX_SURFACES then
                        a0 := aslot
                        invoke slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + SurfaceSlot.in_use]
                        t1:32 = mem32[slotp + SurfaceSlot.closing]
                        if t0:32 >=u 2 then
                            if t1:32 == 0 then
                                t0:32 = mem32[slotp + SurfaceSlot.role]
                                t1:32 = mem32[slotp + SurfaceSlot.states]
                                t1 &= proto.STATE_MINIMIZED
                                if t0:32 ~= proto.ROLE_PANEL then
                                    if t1:32 == 0 then
                                        t1:32 = mem32[slotp + SurfaceSlot.surface_id]
                                        addr_stack @t0, frame.tsid
                                        mem32[t0] = t1:32
                                        a0 := aslot
                                        invoke resolve_slot_menu
                                        mslot := r0
                                        if mslot >=s 0 then
                                            t0 := mslot
                                            t0 <<= 2
                                            addr @t1, surface_menu_len
                                            mlen:32 = mem32[t1 + t0]
                                            addr @t1, surface_menu_gen
                                            mgen:32 = mem32[t1 + t0]
                                        end
                                    else
                                        slotp = 0
                                    end
                                else
                                    slotp = 0
                                end
                            else
                                slotp = 0
                            end
                        else
                            slotp = 0
                        end
                    end
                end

                // Deduplicate unchanged active menu unless force != 0
                addr_stack @a0, frame.tsid
                a0:32 = mem32[a0]
                if force == 0 then
                    addr @t0, comp
                    t1:32 = mem32[t0 + CompositorState.last_pushed_menu_surface]
                    if t1:32 == a0:32 then
                        t1:32 = mem32[t0 + CompositorState.last_pushed_menu_gen]
                        if t1:32 == mgen:32 then
                            goto .bam_done
                        end
                    end
                end
                addr @t0, comp
                mem32[t0 + CompositorState.last_pushed_menu_surface] = a0:32
                mem32[t0 + CompositorState.last_pushed_menu_gen] = mgen:32

                // Build ActiveMenuHeader in active_menu_tx_buf
                addr @a0, active_menu_tx_buf
                a1 = proto.ActiveMenuHeader.SIZE
                invoke mem.zero

                addr @t0, active_menu_tx_buf
                t1 = proto.SHELL_ACTIVE_MENU
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                mem32[t0 + proto.Header.serial] = mgen:32
                mem32[t0 + proto.Header.aux] = mlen:32
                addr_stack @a1, frame.tsid
                a1:32 = mem32[a1]
                mem32[t0 + proto.ActiveMenuHeader.target_surface_id] = a1:32

                if slotp ~= 0 then
                    a2:32 = mem32[slotp + SurfaceSlot.title_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem16[t0 + proto.ActiveMenuHeader.app_name_len] = a2
                    if a2 >u 0 then
                        a0 := t0
                        a0 += proto.ActiveMenuHeader.app_name
                        a1 := slotp
                        a1 += SurfaceSlot.title
                        invoke mem.copy
                    end
                    addr @t0, active_menu_tx_buf
                    a2:32 = mem32[slotp + SurfaceSlot.app_id_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem16[t0 + proto.ActiveMenuHeader.app_id_len] = a2
                    if a2 >u 0 then
                        a0 := t0
                        a0 += proto.ActiveMenuHeader.app_id
                        a1 := slotp
                        a1 += SurfaceSlot.app_id
                        invoke mem.copy
                    end
                end

                // Check menu_store_va if mlen > 0
                if mlen >u 0 then
                    addr @t0, comp
                    t1 = mem64[t0 + CompositorState.menu_store_va]
                    if t1 == 0 then
                        mlen = 0
                        addr @t0, active_menu_tx_buf
                        mem32[t0 + proto.Header.aux] = mlen:32
                    end
                end

                // Fast path: 0 bytes or inline (<= GLOBAL_MENU_INLINE_MAX)
                movi @t1, proto.GLOBAL_MENU_INLINE_MAX
                if mlen <=u t1 then
                    if mlen >u 0 then
                        addr @a0, active_menu_tx_buf
                        a0 += proto.ActiveMenuHeader.SIZE
                        addr @t0, comp
                        a1 = mem64[t0 + CompositorState.menu_store_va]
                        t0 := mslot
                        movi @t1, proto.GLOBAL_MENU_MAX_BYTES
                        t0 *= t1
                        a1 += t0
                        a2 := mlen
                        invoke mem.copy
                    end
                    addr @t0, active_menu_tx_buf
                    t1 := mlen
                    t1 += proto.ActiveMenuHeader.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    movi @a0, HANDLE_SHELL
                    a1 := t0
                    a2 := t1
                    a3 = 0
                    invoke window.send_raw
                    goto .bam_done
                end

                // Large menu (> 3840 B): create fresh sealed RO VmObj and move via GRANT_MOVE
                t0 := mlen
                t0 += 4095
                t0 &= ~4095
                addr_stack @t1, frame.alen
                mem64[t1] = t0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .bam_done
                end
                addr_stack @t1, frame.vh
                mem64[t1] = r0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := r0
                a3 = 0
                addr_stack @a4, frame.alen
                a4 = mem64[a4]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    addr_stack @a1, frame.vh
                    a1 = mem64[a1]
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .bam_done
                end
                addr_stack @t1, frame.va
                mem64[t1] = r0

                a0 := r0
                addr @t0, comp
                a1 = mem64[t0 + CompositorState.menu_store_va]
                t0 := mslot
                movi @t1, proto.GLOBAL_MENU_MAX_BYTES
                t0 *= t1
                a1 += t0
                a2 := mlen
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                addr_stack @a2, frame.va
                a2 = mem64[a2]
                addr_stack @a3, frame.alen
                a3 = mem64[a3]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                addr_stack @a1, frame.vh
                a1 = mem64[a1]
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                addr @t0, active_menu_tx_buf
                t1 = proto.ActiveMenuHeader.SIZE
                mem32[t0 + proto.Header.size] = t1:32

                addr_stack @a0, frame.grant
                addr_stack @t1, frame.vh
                t1 = mem64[t1]
                mem64[a0 + st.HandleGrant.src_handle] = t1
                t1 = 0
                mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[a0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[a0 + st.HandleGrant.pad] = t1:32

                addr_stack @a1, frame.desc
                mem64[a1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                t1 = proto.ActiveMenuHeader.SIZE
                mem32[a1 + ipc.ChanMsgDesc.bytes_len] = t1:32
                mem64[a1 + ipc.ChanMsgDesc.handles_ptr] = a0
                t1 = 1
                mem32[a1 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[a1 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[a1 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, HANDLE_SHELL
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    addr_stack @a1, frame.vh
                    a1 = mem64[a1]
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .bam_done:
            end
            ret
        end

    // spatial_key_hash(slot_ptr) -> ret0 = FNV-1a 64-bit hash (0 if no key)
    // Hashes app_id (or title if app_id_len == 0) + role + (FLAG_UTILITY | FLAG_RESIZABLE) bucket.
    align 4
    spatial_key_hash:
        do
            let a0 @ abi.arg0, ptr @ abi.arg1, cnt @ abi.arg2, prime @ abi.arg3, slotp @ abi.arg4
            let h @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                h = 0
                ret
            end
            slotp := a0

            cnt:32 = mem32[slotp + SurfaceSlot.app_id_len]
            if cnt >u 0 then
                if cnt >u 47 then
                    cnt = 47
                end
                ptr := slotp
                ptr += SurfaceSlot.app_id
            else
                cnt:32 = mem32[slotp + SurfaceSlot.title_len]
                if cnt == 0 then
                    h = 0
                    ret
                end
                if cnt >u 47 then
                    cnt = 47
                end
                ptr := slotp
                ptr += SurfaceSlot.title
            end

            movi @h, 0xCBF29CE484222325
            movi @prime, 0x100000001B3
            while cnt >u 0 do
                t0 = mem8[ptr]
                h ^= t0
                h *= prime
                ptr += 1
                cnt -= 1
            end

            // Separator byte 0xFF
            t0 = 0xFF
            h ^= t0
            h *= prime

            // Mix role byte
            t0:32 = mem32[slotp + SurfaceSlot.role]
            t0 &= 0xFF
            h ^= t0
            h *= prime

            // Mix role bucket: bit 0 = FLAG_UTILITY, bit 1 = FLAG_RESIZABLE
            t1:32 = mem32[slotp + SurfaceSlot.surface_flags]
            t0 = 0
            cnt := t1
            cnt &= proto.FLAG_UTILITY
            if cnt ~= 0 then
                t0 |= 1
            end
            cnt := t1
            cnt &= proto.FLAG_RESIZABLE
            if cnt ~= 0 then
                t0 |= 2
            end
            h ^= t0
            h *= prime

            if h == 0 then
                h = 1
            end
            ret
        end

    // spatial_record_save(slot_ptr) — saves floating ROLE_WINDOW (x, y, w, h) into Spatial Memory
    align 4
    spatial_record_save:
        do
            let slotp @ abi.s0, khash @ abi.s1, free_p @ abi.s2, lru_p @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            t0:32 = mem32[a0 + SurfaceSlot.in_use]
            if t0:32 <u 2 then
                ret
            end
            t0:32 = mem32[a0 + SurfaceSlot.role]
            if t0:32 ~= proto.ROLE_WINDOW then
                ret
            end
            t0:32 = mem32[a0 + SurfaceSlot.states]
            movi @t1, proto.STATE_MAXIMIZED | proto.STATE_MINIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
            t0 &= t1
            if t0 ~= 0 then
                ret
            end
            t0:32 = mem32[a0 + SurfaceSlot.width]
            if t0:32 <u 64 then
                ret
            end
            t0:32 = mem32[a0 + SurfaceSlot.height]
            if t0:32 <u 24 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                slotp := a0
                invoke spatial_key_hash
                if r0 == 0 then
                    goto .done
                end
                khash := r0

                addr @t0, spatial_lru_clock
                a3:32 = mem32[t0]
                a3 += 1
                if a3:32 == 0 then
                    a3 = 1
                end
                mem32[t0] = a3:32

                free_p = 0
                lru_p = 0
                movi @a2, 0xFFFFFFFF
                addr @a0, spatial_records
                a1 = 0
                while a1 <u SPATIAL_CAP do
                    t0:32 = mem32[a0 + SpatialRecord.valid]
                    if t0:32 ~= 0 then
                        t1 = mem64[a0 + SpatialRecord.key_hash]
                        if t1 == khash then
                            t0:32 = mem32[slotp + SurfaceSlot.x]
                            mem32[a0 + SpatialRecord.x] = t0:32
                            t0:32 = mem32[slotp + SurfaceSlot.y]
                            mem32[a0 + SpatialRecord.y] = t0:32
                            t0:32 = mem32[slotp + SurfaceSlot.width]
                            mem32[a0 + SpatialRecord.w] = t0:32
                            t0:32 = mem32[slotp + SurfaceSlot.height]
                            mem32[a0 + SpatialRecord.h] = t0:32
                            mem32[a0 + SpatialRecord.lru_tick] = a3:32
                            goto .done
                        end
                        t0:32 = mem32[a0 + SpatialRecord.lru_tick]
                        if lru_p == 0 then
                            lru_p := a0
                            a2 := t0
                        elseif t0:32 <u a2:32 then
                            lru_p := a0
                            a2 := t0
                        end
                    else
                        if free_p == 0 then
                            free_p := a0
                        end
                    end
                    a0 += SpatialRecord.SIZE
                    a1 += 1
                end

                if free_p ~= 0 then
                    a0 := free_p
                else
                    a0 := lru_p
                end
                if a0 ~= 0 then
                    mem64[a0 + SpatialRecord.key_hash] = khash
                    t0:32 = mem32[slotp + SurfaceSlot.x]
                    mem32[a0 + SpatialRecord.x] = t0:32
                    t0:32 = mem32[slotp + SurfaceSlot.y]
                    mem32[a0 + SpatialRecord.y] = t0:32
                    t0:32 = mem32[slotp + SurfaceSlot.width]
                    mem32[a0 + SpatialRecord.w] = t0:32
                    t0:32 = mem32[slotp + SurfaceSlot.height]
                    mem32[a0 + SpatialRecord.h] = t0:32
                    mem32[a0 + SpatialRecord.lru_tick] = a3:32
                    t0 = 1
                    mem32[a0 + SpatialRecord.valid] = t0:32
                end
            .done:
            end
            ret
        end

    // spatial_record_lookup(slot_ptr, out_xywh: *u32) -> ret0 = 1 if found, 0 otherwise
    align 4
    spatial_record_lookup:
        do
            let outp @ abi.s0, khash @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                outp := a1
                invoke spatial_key_hash
                if r0 == 0 then
                    goto .miss
                end
                khash := r0

                addr @a0, spatial_records
                a1 = 0
                while a1 <u SPATIAL_CAP do
                    t0:32 = mem32[a0 + SpatialRecord.valid]
                    if t0:32 ~= 0 then
                        t1 = mem64[a0 + SpatialRecord.key_hash]
                        if t1 == khash then
                            t0:32 = mem32[a0 + SpatialRecord.x]
                            mem32[outp + 0] = t0:32
                            t0:32 = mem32[a0 + SpatialRecord.y]
                            mem32[outp + 4] = t0:32
                            t0:32 = mem32[a0 + SpatialRecord.w]
                            mem32[outp + 8] = t0:32
                            t0:32 = mem32[a0 + SpatialRecord.h]
                            mem32[outp + 12] = t0:32

                            addr @a2, spatial_lru_clock
                            t0:32 = mem32[a2]
                            t0 += 1
                            if t0:32 == 0 then
                                t0 = 1
                            end
                            mem32[a2] = t0:32
                            mem32[a0 + SpatialRecord.lru_tick] = t0:32
                            r0 = 1
                            goto .done
                        end
                    end
                    a0 += SpatialRecord.SIZE
                    a1 += 1
                end
            .miss:
                r0 = 0
            .done:
            end
            ret
        end

    // clamp_window_to_work_area(slot_ptr) — Contract C5: guarantees reachable titlebar inside work area
    align 4
    clamp_window_to_work_area:
        do
            let slotp @ abi.s0, wx @ abi.s1, wy @ abi.s2, ww @ abi.s3, wh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                slotp := a0
                addr @t0, comp
                wx = smem32[t0 + CompositorState.work_x]
                wy = smem32[t0 + CompositorState.work_y]
                ww = smem32[t0 + CompositorState.work_w]
                wh = smem32[t0 + CompositorState.work_h]

                if ww <=s 0 then
                    wx = 0
                    wy = 0
                    a0:32 = mem32[t0 + CompositorState.screen_w]
                    a1:32 = mem32[t0 + CompositorState.scale_q16]
                    invoke math.px_to_pt
                    ww := r0
                    if ww <s 64 then
                        ww = 64
                    end
                    addr @t0, comp
                    a0:32 = mem32[t0 + CompositorState.screen_h]
                    a1:32 = mem32[t0 + CompositorState.scale_q16]
                    invoke math.px_to_pt
                    wh := r0
                    if wh <s 64 then
                        wh = 64
                    end
                elseif wh <=s 0 then
                    wx = 0
                    wy = 0
                    a0:32 = mem32[t0 + CompositorState.screen_w]
                    a1:32 = mem32[t0 + CompositorState.scale_q16]
                    invoke math.px_to_pt
                    ww := r0
                    if ww <s 64 then
                        ww = 64
                    end
                    addr @t0, comp
                    a0:32 = mem32[t0 + CompositorState.screen_h]
                    a1:32 = mem32[t0 + CompositorState.scale_q16]
                    invoke math.px_to_pt
                    wh := r0
                    if wh <s 64 then
                        wh = 64
                    end
                end

                // Horizontal clamp: at least min(w, 80) pt of titlebar inside [wx, wx + ww)
                a0 = smem32[slotp + SurfaceSlot.x]
                a1 = smem32[slotp + SurfaceSlot.width]
                if a1 <s 1 then
                    a1 = 1
                end
                a2 = 80
                if a1 <s a2 then
                    a2 := a1
                end
                // min_x = wx + min_vis_x - w
                t0 := wx
                t0 += a2
                t0 -= a1
                // max_x = wx + ww - min_vis_x
                t1 := wx
                t1 += ww
                t1 -= a2
                if a0 <s t0 then
                    a0 := t0
                end
                if a0 <s wx then
                    if a1 <=s ww then
                        a0 := wx
                    end
                end
                if a0 >s t1 then
                    a0 := t1
                end
                mem32[slotp + SurfaceSlot.x] = a0:32

                // Vertical clamp: titlebar ALWAYS below Wingull (y >= wy) and inside bottom of work area
                a0 = smem32[slotp + SurfaceSlot.y]
                a1 = smem32[slotp + SurfaceSlot.height]
                if a1 <s 1 then
                    a1 = 1
                end
                a2 = 44
                if a1 <s a2 then
                    a2 := a1
                end
                // max_y = wy + wh - min(h, 44)
                t1 := wy
                t1 += wh
                t1 -= a2
                if t1 <s wy then
                    t1 := wy
                end
                if a0 >s t1 then
                    a0 := t1
                end
                if a0 <s wy then
                    a0 := wy
                end
                mem32[slotp + SurfaceSlot.y] = a0:32
            end
            ret
        end

end
