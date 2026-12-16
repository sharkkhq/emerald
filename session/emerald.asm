// user/emerald/session/emerald.asm — Emerald Desktop Session Coordinator (`emerald.exe`)
// Normative Spec: docs/spec/14-emerald-architecture.md §2, §5, §6
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X EXE_KIND_USER, 0% Idle CPU Single-Port Loop.
//
// Strict Single Responsibility (Anti-Systemd):
//   Runs in its own isolated child Job spawned by PID 1 `overseer.exe`.
//   Coordinates ONLY the graphical session:
//     - Carves/shares immutable RO VmObjs for fonts.glyf, icons.vpk, emerald.grd, and sealed exec milotic.exe
//     - Spawns porygon.exe, wingull.exe, pelipper.exe, and optional Terminal.app in isolated child Jobs
//     - Loads & persists /Settings/desktop.toml via std/toml.asm (zero custom config parsers!)
//     - Launches /Applications/*.app directory bundles & legacy GRD1 bundles (both runtime="exe" and isolated runtime="kahlua" on shared milotic.exe)
//       with strict least-privilege capability slots (Slots 3..6 + explicit app.toml Slot 7 & Slot 8 grants only)
//     - Handles SHELL_POWER_OFF by killing session child Jobs cleanly and sending "power off" to overseer.exe
//
// Pre-Wired Handles (from overseer.exe):
//   Slot 0..2: Self Proc / Self VmSpace / Self Job
//   Slot 3:    HANDLE_DISPLAY      (DEV_KIND_DISPLAY)
//   Slot 4:    HANDLE_INPUT        (optional DEV_KIND_INPUT)
//   Slot 5:    HANDLE_INITRD       (RO initrd GRD1 VmObj)
//   Slot 6:    HANDLE_GFS_ROOT     (optional Storage Protocol v1 ChannelEnd to storage.exe)
//   Slot 7:    HANDLE_SHELL_IO     (optional ByteStream console bridge for Terminal.app)
//   Slot 8:    HANDLE_OVERSEER_CTL (ChannelEnd to overseer.exe — ONLY for "power off")
//   Slot 9:    HANDLE_SERIAL       (optional serial log ByteStream)
//   Slot 10:   HANDLE_TELEMETRY    (optional read-only DEV_KIND_TELEMETRY)
//   Slot 11:   HANDLE_HTTP_CTL     (optional broker ChannelEnd to http.exe)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/syspage.asm" as spg
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/str.asm" as str
import "exe/abi/exe.asm" as exe_abi
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/toml.asm" as toml
import "user/lib/system_calls.asm" as usys
import "user/lib/grd1.asm" as grd1
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/storage.asm" as storage
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/runtime.asm" as rt
import "user/lib/http_messages.asm" as phttp
import "user/lib/audio_messages.asm" as paud
import "user/glyf/core/ipc_proto.asm" as glyf_proto
import "user/emerald/session/session_core.asm" as core

export _start

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract log_bytes
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract log_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract close_if_nonzero
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract drain_stale_channel
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract unbind_and_close
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract teardown_service
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract is_proc_terminated
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract scale_quota
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract create_bounded_job
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract send_chan_move
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract register_porygon_client
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract derive_app_storage_root
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract create_vmo_from_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract load_vmo_from_grd
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract load_gfs_child_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 6656
    stack_net 0
end

contract load_gfs_file_vmo
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 6656
    stack_net 0
end

contract load_gfs_exec_vmo_by_id
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract load_service_vmo_gfs_or_initrd
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract reload_milotic_vmo
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract load_manifest_from_dir
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 6912
    stack_net 0
end

contract send_appearance_to_porygon
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract send_wallpaper_to_porygon
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract send_prefs_to_all
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract send_keymap_to_all
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract handle_set_keymap
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

contract send_font_to_porygon
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract load_system_font_from_gfs
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 7680
    stack_net 0
end

contract discover_and_push_app_catalog
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

contract maybe_refresh_app_catalog
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8704
    stack_net 0
end

contract push_dock_pins_to_pelipper
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract load_desktop_toml
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7168
    stack_net 0
end

contract persist_desktop_toml
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7680
    stack_net 0
end

contract fill_grant
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract spawn_in_job
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract record_app_job
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract alloc_settings_chan
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract alloc_shell_broker_chan
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract overseer_spawn_shell_rpc
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract handle_shell_broker_channel
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8448
    stack_net 0
end

contract spawn_panel_service
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 7680
    stack_net 0
end

contract launch_bare_exe_from_initrd
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract sanitize_launch_arg
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract launch_app_bundle_with_arg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 8064
    stack_net 0
end

contract launch_app_bundle
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 8064
    stack_net 0
end

contract format_screenshot_path
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract handle_screenshot_ready
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8192
    stack_net 0
end

contract handle_porygon_messages
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8704
    stack_net 0
end

contract overseer_ctl_rpc
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract mint_http_client
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract mint_audio_client
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract query_overseer_user_info
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract send_lock_session_to_porygon
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract handle_unlock_attempt
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract handle_user_op
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1792
    stack_net 0
end

contract shutdown_session
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract handle_shell_client_channel
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8704
    stack_net 0
end

contract probe_optional_handles
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

contract send_audio_state_to_all
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract query_audio_state
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract handle_audio_set
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract spawn_porygon
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 7680
    stack_net 0
end

contract teardown_remote_service
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract spawn_remote_service
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 7680
    stack_net 0
end

contract handle_remote_exit
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 7936
    stack_net 0
end

contract handle_panel_exit
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 8704
    stack_net 0
end

contract handle_porygon_exit
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 8704
    stack_net 0
end

// ============================================================================
// Pre-Wired Handle Slots & Port Keys
// ============================================================================

HANDLE_SELF_PROC    = (1 << 16) | 0
HANDLE_SELF_SPACE   = (1 << 16) | 1
HANDLE_SELF_JOB     = (1 << 16) | 2
HANDLE_DISPLAY      = (1 << 16) | 3
HANDLE_INPUT        = (1 << 16) | 4
HANDLE_INITRD       = (1 << 16) | 5
HANDLE_GFS_ROOT     = (1 << 16) | 6
HANDLE_SHELL_IO     = (1 << 16) | 7
HANDLE_OVERSEER_CTL = (1 << 16) | 8
HANDLE_SERIAL       = (1 << 16) | 9
HANDLE_TELEMETRY    = (1 << 16) | 10
HANDLE_HTTP_CTL     = (1 << 16) | 11
HANDLE_AUDIO_CTL    = (1 << 16) | 12
HANDLE_VOLUMES_CTL  = (1 << 16) | 13
HANDLE_NET_LISTEN   = (1 << 16) | 14
HANDLE_GFS_APP_RO   = (1 << 16) | 15

KEY_PORYGON_CTL     = 1
KEY_WINGULL_CTL     = 2
KEY_PELIPPER_CTL    = 3
KEY_PROC_PORYGON    = 4
KEY_PROC_WINGULL    = 5
KEY_PROC_PELIPPER   = 6
KEY_PROC_REMOTE     = 7
KEY_SETTINGS_BASE     = 0x100
KEY_SHELL_BROKER_BASE = 0x200

MAX_APP_JOBS          = 32
MAX_SETTINGS_CHANS    = 16
MAX_SHELL_BROKERS     = 16
MAX_SERVICE_RESTARTS  = 5
MAX_SERVICE_EXE_BYTES = 16777216

// ============================================================================
// Session Coordinator State
// ============================================================================

struct SessionState, layout=c
    port_h:            u64      // +0x000 master session Port
    fs_port_h:         u64      // +0x008 private GFS CoW commit Port
    initrd_va:         u64      // +0x010 mapped RO initrd GRD1 VA
    initrd_bytes:      u64      // +0x018 initrd total byte length
    assets_vmo:        u64      // +0x020 emerald.grd RO VmObj (or HANDLE_INITRD fallback)
    assets_va:         u64      // +0x028 mapped RO emerald.grd VA (0 if using initrd)
    assets_bytes:      u64      // +0x030 emerald.grd byte length
    fonts_vmo:         u64      // +0x038 shared RO VmObj of fonts.glyf
    icons_vmo:         u64      // +0x040 shared RO VmObj of icons.vpk / core_icons.vpk
    milotic_vmo:       u64      // +0x048 shared sealed exec VmObj of milotic.exe
    porygon_job:       u64      // +0x050 Porygon child Job
    porygon_ctl:       u64      // +0x058 Emerald <-> Porygon privileged ShellControl channel
    wingull_job:       u64      // +0x060 Wingull child Job
    wingull_ctl:       u64      // +0x068 Emerald <-> Wingull shell channel
    pelipper_job:      u64      // +0x070 Pelipper child Job
    pelipper_ctl:      u64      // +0x078 Emerald <-> Pelipper shell channel
    has_input:         u32      // +0x080
    has_gfs:           u32      // +0x084
    has_shell_io:      u32      // +0x088
    has_overseer_ctl:  u32      // +0x08C
    has_serial:        u32      // +0x090
    serial_can_dup:    u32      // +0x094 1 if HANDLE_SERIAL has RIGHT_DUP | RIGHT_TRANSFER
    assets_owned:      u32      // +0x098 1 if assets_vmo is a carved VMO, 0 if HANDLE_INITRD
    should_exit:       u32      // +0x09C
    default_fonts_vmo: u64      // +0x0A0 permanent bundled RO VmObj of fonts.glyf
    default_fonts_len: u64      // +0x0A8 exact byte length of bundled fonts.glyf
    porygon_proc_h:    u64      // +0x0B0 Porygon Proc handle (bound for SIG_PROC_TERMINATED)
    wingull_proc_h:    u64      // +0x0B8 Wingull Proc handle (bound for SIG_PROC_TERMINATED)
    pelipper_proc_h:   u64      // +0x0C0 Pelipper Proc handle (bound for SIG_PROC_TERMINATED)
    milotic_oid:       u64      // +0x0C8 GeodeFS object_id of active /System/Services/milotic.exe (0 if initrd)
    milotic_gen:       u64      // +0x0D0 GeodeFS content_version of active /System/Services/milotic.exe (0 if initrd)
    porygon_restarts:  u32      // +0x0D8 bounded Porygon restart counter (<= MAX_SERVICE_RESTARTS)
    wingull_restarts:  u32      // +0x0DC bounded Wingull restart counter (<= MAX_SERVICE_RESTARTS)
    pelipper_restarts: u32      // +0x0E0 bounded Pelipper restart counter (<= MAX_SERVICE_RESTARTS)
    has_display_info:  u32      // +0x0E4 1 once Porygon has reported SHELL_DISPLAY_INFO
    display_info:      u8[proto.DisplayInfoMsg.SIZE] // +0x0E8 cached live DisplayInfoMsg (80 B)
    has_telemetry:     u32      // +0x138 1 if HANDLE_TELEMETRY (Slot 10) is valid & dupable
    telem_pad:         u32      // +0x13C alignment padding
    ctl_port_h:        u64      // +0x140 private Port bound to HANDLE_OVERSEER_CTL for RPCs
    session_locked:    u32      // +0x148 1 while screen is locked (fail-closed across compositor restarts)
    user_role:         u32      // +0x14C 0 = standard, 1 = admin
    user_has_pw:       u32      // +0x150 0 = passwordless, 1 = password required
    user_auto_login:   u32      // +0x154 1 = auto-login, 0 = start locked in greeter
    user_name_len:     u32      // +0x158 bytes in user_name (0..31)
    user_display_len:  u32      // +0x15C bytes in user_display (0..63)
    user_name:         u8[32]   // +0x160 active username
    user_display:      u8[64]   // +0x180 active display name
    has_http_ctl:      u32      // +0x1C0 1 if HANDLE_HTTP_CTL (Slot 11) is valid
    http_req_seq:      u32      // +0x1C4 monotonic req_id for HTTP_OP_OPEN_CLIENT
    http_port_h:       u64      // +0x1C8 private Port bound to HANDLE_HTTP_CTL for RPCs
    has_audio_ctl:     u32      // +0x1D0 1 if HANDLE_AUDIO_CTL (Slot 12) is valid
    has_volumes_ctl:   u32      // +0x1D4 1 if HANDLE_VOLUMES_CTL (Slot 13) is valid
    audio_port_h:      u64      // +0x1D8 private Port bound to HANDLE_AUDIO_CTL for RPCs
    audio_req_seq:     u64      // +0x1E0 monotonic seq for AUD1 RPCs
    audio_present:     u32      // +0x1E8 1 if audio.exe responded to AUD_OP_GET_STATE
    audio_vol:         u32      // +0x1EC cached master volume 0..100
    audio_muted:       u32      // +0x1F0 cached master mute 0|1
    _pad_audio:        u32      // +0x1F4 alignment padding
    vol_port_h:        u64      // +0x1F8 private Port for HANDLE_VOLUMES_CTL storage.derive_root
    has_net_listen:    u32      // +0x200 1 if HANDLE_NET_LISTEN (Slot 14) is valid & dupable
    remote_restarts:   u32      // +0x204 bounded remote.exe restart counter (<= MAX_SERVICE_RESTARTS)
    remote_job:        u64      // +0x208 isolated 32 MiB child Job for remote.exe
    remote_proc_h:     u64      // +0x210 remote.exe Proc handle (bound for SIG_PROC_TERMINATED)
    remote_dev_boot:   u32      // +0x218 1 if booted with --remote-dev / boot.toml remote_dev
    _pad_remote:       u32      // +0x21C alignment padding
    // Dynamic /Applications/ real-time change tracking, uncapped catalog VMO & active menu cache
    apps_dir_oid:       u64     // +0x220 GFS ObjectId of /Applications directory
    apps_dir_ver:       u64     // +0x228 cached ObjectInfo.content_version of /Applications
    apps_dir_children:  u64     // +0x230 cached ObjectInfo.direct_child_count of /Applications
    last_catalog_vmo:   u64     // +0x238 sealed RO VmObj of AppCatalogEntry[last_catalog_count]
    last_catalog_count: u32     // +0x240 count of entries in last_catalog_vmo
    last_catalog_bytes: u32     // +0x244 byte size of entries in last_catalog_vmo
    last_menu_vmo:      u64     // +0x248 cached RO VmObj for SHELL_ACTIVE_MENU (> 3840 B), or 0
    last_menu_hdr_len:  u32     // +0x250 cached bytes in last_active_menu_buf (0 = none)
    has_gfs_app_ro:     u32     // +0x254 1 if Slot 15 HANDLE_GFS_APP_RO (/Applications [RO]) is present
end
assert SessionState.SIZE == 0x258
assert SessionState.ALIGN == 8
assert SessionState.display_info == 0xE8

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    str_boot:             byte "[emerald] starting session\n", 0
    str_ready:            byte "[emerald] desktop session online\n", 0
    str_err_initrd:       byte "[emerald] ERROR: failed to map initrd\n", 0
    str_err_porygon:      byte "[emerald] ERROR: failed to spawn porygon\n", 0
    str_launch_pfx:       byte "[emerald] launching ", 0
    str_launch_fail:      byte "[emerald] launch failed\n", 0
    str_catalog_pfx:      byte "[emerald] catalog=", 0
    str_font_ok:          byte "[emerald] system font updated\n", 0
    str_font_fail:        byte "[emerald] system font load failed\n", 0
    str_panel_respawn:    byte "[emerald] panel exited; respawning...\n", 0
    str_panel_cap:        byte "[emerald] panel restart cap reached\n", 0
    str_porygon_respawn:  byte "[emerald] porygon exited; respawning compositor + panels...\n", 0
    str_porygon_cap:      byte "[emerald] porygon restart cap reached\n", 0
    str_milotic_reloaded: byte "[emerald] reloaded milotic.exe runtime\n", 0
    str_poweroff:         byte "[emerald] shutting down desktop session\n", 0
    str_lock_fail_logout: byte "[emerald] compositor cap reached while locked; forcing logout\n", 0
    str_verb_poff:        byte "power off", 0
    str_verb_reboot:      byte "reboot", 0
    str_verb_logout:      byte "logout", 0
    str_verb_user_info:   byte "user_info", 0
    str_verb_auth_pfx:    byte "auth ", 0
    str_verb_user_passwd: byte "user_passwd ", 0
    str_verb_user_create: byte "user_create ", 0
    str_verb_user_list:   byte "user_list", 0
    str_user_ok:          byte "ok", 0
    str_user_err:         byte "err", 0
    str_spawn_shell:      byte "spawn_shell", 0
    str_new_window:       byte "new_window", 0
    str_user_denied:      byte "denied", 0
    str_user_invalid:     byte "invalid", 0
    str_default_user:     byte "default", 0
    str_default_disp:     byte "Ruby User", 0
    str_nl:               byte "\n", 0

    str_porygon_exe:      byte "porygon.exe", 0
    str_wingull_exe:      byte "wingull.exe", 0
    str_pelipper_exe:     byte "pelipper.exe", 0
    str_remote_exe:       byte "remote.exe", 0
    str_remote_ok:        byte "[emerald] remote.exe online\n", 0
    str_remote_respawn:   byte "[emerald] remote.exe exited; respawning...\n", 0
    str_milotic_exe:      byte "milotic.exe", 0
    str_services_pfx:     byte "System/Services/", 0
    str_gfs_milotic:      byte "System/Services/milotic.exe", 0
    str_terminal_exe:   byte "terminal.exe", 0
    str_terminal_app:   byte "/Applications/Terminal.app", 0
    str_emerald_grd:    byte "emerald.grd", 0
    str_fonts_glyf:     byte "fonts.glyf", 0
    str_glyf_cmd:       byte "System/Commands/glyf.exe", 0
    str_icons_vpk:      byte "icons.vpk", 0
    str_core_icons:     byte "core_icons.vpk", 0
    str_app_toml:       byte "app.toml", 0
    str_settings_dir:   byte "Settings", 0
    str_desktop_path:   byte "Settings/desktop.toml", 0
    str_apps_dir:       byte "Applications", 0
    str_apps_pfx:       byte "Applications/", 0
    str_onboarding_app: byte "/Applications/Onboarding.app", 0
    str_home_dir:       byte "Home", 0
    str_trash_dir:      byte "Trash", 0
    str_temp_dir:       byte "Temp", 0
    str_volumes_dir:    byte "Volumes", 0
    str_system_dir:     byte "System", 0
    str_app_id_files:   byte "ruby.files", 0
    str_pictures_dir:   byte "Pictures", 0
    str_home_pictures:  byte "Home/Pictures", 0
    str_shot_pfx:       byte "Home/Pictures/Screenshot-", 0
    str_shot_ext:       byte ".png", 0
    str_shot_title:     byte "Screenshot Saved", 0
    str_shot_body:      byte "In Pictures and copied to clipboard", 0
    str_shot_icon:      byte "applets-screenshooter", 0

    emit deflate.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit core.rodata
end

// ============================================================================
// Zero-Initialized BSS State
// ============================================================================

region bss, write, nobits, align=16
    sst:            reserve u8[SessionState.SIZE]
    desktop_cfg:    reserve u8[core.DesktopConfig.SIZE]
    manifest_buf:   reserve u8[core.AppManifest.SIZE]
    grd_out_ptr:    reserve u64
    grd_out_len:    reserve u64
    app_jobs:       reserve u64[MAX_APP_JOBS]
    app_procs:      reserve u64[MAX_APP_JOBS]
    settings_chans:     reserve u64[MAX_SETTINGS_CHANS]
    settings_perms:     reserve u32[MAX_SETTINGS_CHANS]
    shell_broker_chans: reserve u64[MAX_SHELL_BROKERS]
    broker_rx_buf:      reserve u8[64]
    broker_rx_h:        reserve u64[8]
    broker_grants:      reserve u8[2 * st.HandleGrant.SIZE]

    quota_buf:      reserve u8[st.JobQuotaDesc.SIZE]
    spawn_desc:     reserve u8[st.ProcSpawnDesc.SIZE]
    spawn_name_ptr: reserve u64
    spawn_name_len: reserve u64
    grants_buf:     reserve u8[16 * st.HandleGrant.SIZE]
    chan_ends:      reserve u64[2]
    chan_desc:      reserve u8[ipc.ChanMsgDesc.SIZE]
    chan_grant:     reserve u8[st.HandleGrant.SIZE]
    toml_out_buf:   reserve u8[4096]
    screenshot_seq: reserve u64

    dir_entries_buf: reserve u8[3840]
    catalog_buf:    reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    app_scan_path:  reserve u8[256]
    last_active_menu_buf: reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    dock_pins_tx_buf:     reserve u8[proto.DockPinsHeader.SIZE + 2048]

    rel_path_buf:   reserve u8[128]
    base_name_buf:  reserve u8[128]
    font_path_buf:  reserve u8[128]
    font_req_path:  reserve u8[128]
    port_evs:       reserve u8[16 * ipc.PortEvent.SIZE]
    disp_info_buf:        reserve u8[devt.DevInfo.SIZE]
    rx_msg_buf:           reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle_buf:        reserve u64
    drain_msg_buf:        reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    last_window_list_buf: reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    last_window_list_len: reserve u64
    tx_msg_buf:           reserve u8[64]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // log_bytes(ptr, len) — writes to optional HANDLE_SERIAL (Slot 9) via rt.log_bytes
    align 4
    log_bytes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            addr @t0, sst
            t0:32 = mem32[t0 + SessionState.has_serial]
            if t0:32 == 0 then
                ret
            end
            a2 := a1
            a1 := a0
            movi @a0, HANDLE_SERIAL
            tail_invoke rt.log_bytes
        end

    // log_cstr(cstr) — writes NUL-terminated string to optional HANDLE_SERIAL via rt.log_cstr
    align 4
    log_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            addr @t0, sst
            t0:32 = mem32[t0 + SessionState.has_serial]
            if t0:32 == 0 then
                ret
            end
            a1 := a0
            movi @a0, HANDLE_SERIAL
            tail_invoke rt.log_cstr
        end

    // close_if_nonzero(handle)
    align 4
    close_if_nonzero:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // drain_stale_channel(chan_h) — non-blockingly drains queued stale replies & closes any moved handles
    align 4
    drain_stale_channel:
        do
            let chan @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, locals(rxh: u64), align 16
                chan := a0
            .loop:
                a0 = 0
                mem64[stack + frame.rxh] = a0
                a0 := chan
                addr @a1, drain_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                if r1 ~= err.OK then
                    goto .done
                end
                a0 = mem64[stack + frame.rxh]
                invoke close_if_nonzero
                goto .loop
            .done:
            end
            ret
        end

    // unbind_and_close(handle) — idempotently removes PortBindRec & refunds CQ credits before closing
    align 4
    unbind_and_close:
        do
            let h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, align 16
                h := a0
                addr @t0, sst
                a1 = mem64[t0 + SessionState.port_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_PORT_BIND
                    a2 := h
                    a3 = 0
                    a4 = 0
                    a5 = ipc.PORT_BIND_UNBIND
                    invoke usys.u_syscall5
                end
                a0 := h
                invoke close_if_nonzero
            end
            ret
        end

    // teardown_service(job_ptr, ctl_ptr, proc_ptr) — unbinds/closes Proc+Ctl and kills/closes Job cleanly
    align 4
    teardown_service:
        do
            let jp @ abi.s0, cp @ abi.s1, pp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                jp := a0
                cp := a1
                pp := a2

                a0 = mem64[pp]
                t0 = 0
                mem64[pp] = t0
                invoke unbind_and_close

                a0 = mem64[cp]
                t0 = 0
                mem64[cp] = t0
                invoke unbind_and_close

                a1 = mem64[jp]
                t0 = 0
                mem64[jp] = t0
                if a1 ~= 0 then
                    jp := a1
                    a0 = sc.SYS_JOB_KILL
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := jp
                    invoke close_if_nonzero
                end
            end
            ret
        end

    // is_proc_terminated(proc_h) -> ret0 = 1 if process has exited/faulted, 0 if still alive or invalid
    align 4
    is_proc_terminated:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            if a0 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, locals(frec: u8[64]), align 16
                a1 := a0
                a0 = sc.SYS_PROC_FAULT_INFO
                addr_stack @a2, frame.frec
                a3 = 0
                a4 = 0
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

    // scale_quota(min_bytes, ram_shift, max_bytes) -> ret0=page-aligned quota
    align 4
    scale_quota:
        do
            let in_min @ abi.arg0, in_sh @ abi.arg1, in_max @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, typ.SYSPAGE_VA
            t1 = mem64[t0 + spg.RubySysPage.mem_total_bytes]
            if_arch x86
                mov ecx, @in_sh:32
                shr @t1, cl
            elseif_arch aarch64
                lsr @t1, @t1, @in_sh
            end
            movi @t0, typ.PAGE_MASK
            t1 &= t0
            if t1 <u in_min then
                t1 := in_min
            end
            if t1 >u in_max then
                t1 := in_max
            end
            r0 := t1
            ret
        end

    // create_bounded_job(mem_limit, max_handles) -> ret0 = job_h (0 on fail)
    align 4
    create_bounded_job:
        do
            let mlim @ abi.s0, mhan @ abi.s1, jh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                mlim := a0
                mhan := a1
                a0 = sc.SYS_JOB_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                jh := r0

                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = mlim
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                mem32[t0 + st.JobQuotaDesc.max_handles] = mhan:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1

                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := jh
                addr @a2, quota_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := jh
            .done:
            end
            ret
        end

    // send_chan_move(chan_h, bytes_ptr, bytes_len, opt_move_handle, rights_mask) -> ret0 = err
    // Moves optional capability handle atomically with rights_mask via GRANT_MOVE;
    // delegates byte-only sends directly to window.send_raw.
    align 4
    send_chan_move:
        do
            let chan @ abi.s0, msg_p @ abi.s1, msg_len @ abi.s2, move_h @ abi.s3, rmask @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                tail_invoke window.send_raw
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                chan := a0
                msg_p := a1
                msg_len := a2
                move_h := a3
                rmask := a4

                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = msg_p
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = msg_len:32
                addr @t1, chan_grant
                mem64[t1 + st.HandleGrant.src_handle] = move_h
                a0 = 0
                mem32[t1 + st.HandleGrant.dst_slot] = a0:32
                mem32[t1 + st.HandleGrant.rights_mask] = rmask:32
                a0 = st.GRANT_MOVE
                mem32[t1 + st.HandleGrant.flags] = a0:32
                a0 = 0
                mem32[t1 + st.HandleGrant.pad] = a0:32
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                a0 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                a0 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := chan
                addr @a2, chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // register_porygon_client(porygon_end_h) -> ret0 = err (moves porygon_end_h to Porygon via SHELL_ADD_CLIENT!)
    // register_porygon_client(porygon_end_h, client_flags) -> ret0 = err (moves porygon_end_h to Porygon via SHELL_ADD_CLIENT!)
    align 4
    register_porygon_client:
        do
            let end_h @ abi.s0, cflags @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                end_h := a0
                cflags := a1
                addr @t0, tx_msg_buf
                t1 = proto.SHELL_ADD_CLIENT
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = cflags:32

                addr @t1, sst
                a0 = mem64[t1 + SessionState.porygon_ctl]
                a1 := t0
                a2 = proto.Header.SIZE
                a3 := end_h
                movi @a4, typ.RIGHT_ALL
                invoke send_chan_move
            end
            ret
        end

    // derive_app_storage_root(allow_apps_rw) -> ret0 = ChannelEnd (0 on fail), ret1 = err
    // Security invariant: ONLY Files.app (ruby.files) derives from Slot 6 HANDLE_GFS_ROOT (/Applications [RW]).
    // All other storage_folder apps derive from PID 1 overseer's pre-attenuated Slot 15 HANDLE_GFS_APP_RO
    // (/Applications [RO] and /System [RO]) so no unprivileged app can modify app.toml or overwrite bundles!
    align 4
    derive_app_storage_root:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            if a0 ~= 0 then
                movi @a0, HANDLE_GFS_ROOT
            else
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_gfs_app_ro]
                if t1:32 ~= 0 then
                    movi @a0, HANDLE_GFS_APP_RO
                else
                    movi @a0, HANDLE_GFS_ROOT
                end
            end
            addr @a1, sst
            a1 += SessionState.fs_port_h
            a2 = 0
            movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
            tail_invoke storage.derive_root
        end

    // create_vmo_from_bytes(src_ptr, src_len, seal_exec) -> ret0 = vmo_h (0 on fail)
    align 4
    create_vmo_from_bytes:
        do
            let src_p @ abi.s0, src_l @ abi.s1, do_seal @ abi.s2, psz @ abi.s3, vh @ abi.s4, dst_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                src_p := a0
                src_l := a1
                do_seal := a2
                vh = 0
                dst_va = 0

                if do_seal ~= 0 then
                    if src_l <u exe_abi.ExeHeader.SIZE then
                        goto .fail
                    end
                    t0:32 = mem32[src_p + exe_abi.ExeHeader.magic]
                    movi @t1, exe_abi.EXE_MAGIC
                    if t0:32 ~= t1:32 then
                        goto .fail
                    end
                end

                psz := src_l
                psz += 4095
                movi @t0, typ.PAGE_MASK
                psz &= t0

                a0 := psz
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .fail
                end
                dst_va := r0
                vh := r1

                a0 := dst_va
                a1 := src_p
                a2 := src_l
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 := dst_va
                a3 := psz
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                dst_va = 0

                if do_seal ~= 0 then
                    a0 = sc.SYS_VMOBJ_SEAL_EXEC
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .fail
                    end
                end

                r0 := vh
                goto .done
            .fail:
                a0 := vh
                a1 := dst_va
                a2 := psz
                invoke rt.free_vmo
                r0 = 0
            .done:
            end
            ret
        end

    // load_vmo_from_grd(archive_va, archive_len, name_cstr, seal_exec) -> ret0 = vmo_h (0 if not found)
    align 4
    load_vmo_from_grd:
        do
            let ava @ abi.s0, alen @ abi.s1, seal @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0
            if a0 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ava := a0
                alen := a1
                seal := a3

                a3 = 0
                while a3 <u 32 do
                    t0 = mem8[a2 + a3]
                    if t0 == 0 then
                        break
                    end
                    a3 += 1
                end

                a0 := ava
                a1 := alen
                addr @a4, grd_out_ptr
                addr @a5, grd_out_len
                invoke grd1.find
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, grd_out_ptr
                a0 = mem64[t0]
                addr @t0, grd_out_len
                a1 = mem64[t0]
                a2 := seal
                invoke create_vmo_from_bytes
            .done:
            end
            ret
        end

    // load_gfs_child_vmo(parent_oid, rel_ptr, rel_len) -> (ret0 = ro_vmo_h, ret1 = size_bytes)
    align 4
    load_gfs_child_vmo:
        do
            let fsz @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            addr @t0, sst
            t0:32 = mem32[t0 + SessionState.has_gfs]
            if t0:32 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            frame save abi.lr, abi.s0, locals(info: u8[sproto.ObjectInfo.SIZE], vmo_h: u64), align 16
                fsz = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0

                a4 := a2
                a3 := a1
                a2 := a0
                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .fail
                end

                addr_stack @t0, frame.info
                a2 = mem16[t0 + sproto.ObjectInfo.kind]
                if a2 ~= sproto.OBJECT_KIND_FILE then
                    goto .fail
                end
                fsz = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if fsz == 0 then
                    goto .fail
                end
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]

                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                addr_stack @a3, frame.vmo_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .fail
                end

                r0 = mem64[stack + frame.vmo_h]
                if r0 == 0 then
                    goto .fail
                end
                r1 := fsz
                goto .done
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // load_gfs_file_vmo(rel_ptr, rel_len) -> (ret0 = ro_vmo_h, ret1 = size_bytes)
    align 4
    load_gfs_file_vmo:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a2 := a1
            a1 := a0
            a0 = 0
            tail_invoke load_gfs_child_vmo
        end

    // load_gfs_exec_vmo_by_id(file_oid, file_size) -> ret0 = sealed_exec_vmo (0 on fail)
    // Maps a GeodeFS file object, validates EXE1 magic, copies into a fresh VMO, and seals VMO_F_SEALED_EXEC.
    align 4
    load_gfs_exec_vmo_by_id:
        do
            let foid @ abi.s0, fsz @ abi.s1, raw_vmo @ abi.s2, raw_va @ abi.s3, raw_mlen @ abi.s4, exec_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u exe_abi.ExeHeader.SIZE then
                r0 = 0
                ret
            end
            movi @t0, MAX_SERVICE_EXE_BYTES
            if a1 >u t0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(vmo_h: u64), align 16
                foid := a0
                fsz := a1
                raw_vmo = 0
                raw_va = 0
                raw_mlen = 0
                exec_h = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0

                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                a2 := foid
                addr_stack @a3, frame.vmo_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .done
                end
                raw_vmo = mem64[stack + frame.vmo_h]
                if raw_vmo == 0 then
                    goto .done
                end

                raw_mlen := fsz
                raw_mlen += 4095
                movi @t0, typ.PAGE_MASK
                raw_mlen &= t0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := raw_vmo
                a3 = 0
                a4 := raw_mlen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 == err.OK then
                    raw_va := r0
                    a0 := raw_va
                    a1 := fsz
                    a2 = 1                      // validate EXE1 magic & seal VMO_F_SEALED_EXEC
                    invoke create_vmo_from_bytes
                    exec_h := r0
                end

                a0 := raw_vmo
                a1 := raw_va
                a2 := raw_mlen
                invoke rt.free_vmo
            .done:
                r0 := exec_h
            end
            ret
        end

    // load_service_vmo_gfs_or_initrd(name_ptr, name_len) -> (ret0 = vmo_h, ret1 = err)
    // Probes /System/Services/<name> on GeodeFS first, loads & seals VMO_F_SEALED_EXEC,
    // and falls back cleanly to carving <name> from HANDLE_INITRD if absent or invalid on disk.
    align 4
    load_service_vmo_gfs_or_initrd:
        do
            let nptr @ abi.s0, nlen @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a1 >u 96 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            // Reject NUL, path separators, or ".." traversal in service basename
            t0 = 0
            while t0 <u a1 do
                t1 = mem8[a0 + t0]
                if t1 == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
                if t1 == 47 then                // '/'
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
                if t1 == 92 then                // '\\'
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
                if t1 == 46 then                // '.'
                    a2 := t0
                    a2 += 1
                    if a2 <u a1 then
                        t1 = mem8[a0 + a2]
                        if t1 == 46 then        // ".."
                            r0 = 0
                            r1 = err.ERR_INVAL
                            ret
                        end
                    end
                end
                t0 += 1
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(path_buf: u8[128], info: u8[sproto.ObjectInfo.SIZE]), align 16
                nptr := a0
                nlen := a1

                // 1. Probe /System/Services/<name> on GeodeFS when mounted
                addr @t0, sst
                t0:32 = mem32[t0 + SessionState.has_gfs]
                if t0:32 ~= 0 then
                    addr_stack @a0, frame.path_buf
                    addr @a1, str_services_pfx
                    a2 = 16
                    invoke mem.copy

                    addr_stack @a0, frame.path_buf
                    a0 += 16
                    a1 := nptr
                    a2 := nlen
                    invoke mem.copy

                    i := nlen
                    i += 16
                    addr_stack @t0, frame.path_buf
                    t1 = 0
                    mem8[t0 + i] = t1

                    movi @a0, HANDLE_GFS_ROOT
                    addr @a1, sst
                    a1 += SessionState.fs_port_h
                    a2 = 0
                    addr_stack @a3, frame.path_buf
                    a4 := i
                    addr_stack @a5, frame.info
                    invoke storage.open_path
                    if r0 == err.OK then
                        addr_stack @t0, frame.info
                        t1 = mem16[t0 + sproto.ObjectInfo.kind]
                        if t1 == sproto.OBJECT_KIND_FILE then
                            a0 = mem64[t0 + sproto.ObjectInfo.object_id]
                            a1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                            invoke load_gfs_exec_vmo_by_id
                            if r0 ~= 0 then
                                r1 = err.OK
                                goto .done
                            end
                        end
                    end
                end

                // 2. Fallback: carve & seal <name> from immutable HANDLE_INITRD
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                if a0 == 0 then
                    r0 = 0
                    r1 = err.ERR_NOT_FOUND
                    goto .done
                end
                a1 = mem64[t0 + SessionState.initrd_bytes]
                a2 := nptr
                a3 := nlen
                addr @a4, grd_out_ptr
                addr @a5, grd_out_len
                invoke grd1.find
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_NOT_FOUND
                    goto .done
                end

                addr @t0, grd_out_ptr
                a0 = mem64[t0]
                addr @t0, grd_out_len
                a1 = mem64[t0]
                a2 = 1                          // validate EXE1 magic & seal VMO_F_SEALED_EXEC
                invoke create_vmo_from_bytes
                if r0 ~= 0 then
                    r1 = err.OK
                else
                    r1 = err.ERR_NOT_FOUND
                end
            .done:
            end
            ret
        end

    // reload_milotic_vmo() -> ret0 = 1 if loaded/hot-swapped from GeodeFS, 0 if unchanged/unavailable
    // Uses a single O(1) Storage Protocol v1 open_path metadata check against cached (milotic_oid, milotic_gen)
    // so both in-place writes (content_version bump) and atomic RENAME_FLAG_REPLACE installs (new object_id)
    // are caught immediately with zero polling and 0% idle CPU.
    // Closing the old SessionState.milotic_vmo handle leaves existing Kahlua .app processes undisturbed via VMO refcounting.
    align 4
    reload_milotic_vmo:
        do
            let oid @ abi.s0, ver @ abi.s1, fsz @ abi.s2, new_vmo @ abi.s3, old_vmo @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, sst
            t0:32 = mem32[t0 + SessionState.has_gfs]
            if t0:32 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(info: u8[sproto.ObjectInfo.SIZE]), align 16
                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                a2 = 0
                addr @a3, str_gfs_milotic
                a4 = 27
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    r0 = 0
                    goto .done
                end
                oid = mem64[t0 + sproto.ObjectInfo.object_id]
                ver = mem64[t0 + sproto.ObjectInfo.content_version]
                fsz = mem64[t0 + sproto.ObjectInfo.size_bytes]

                // O(1) unchanged fast-path: skip map/copy/seal when active VMO matches disk object_id & content_version
                addr @t0, sst
                t1 = mem64[t0 + SessionState.milotic_vmo]
                if t1 ~= 0 then
                    a0 = mem64[t0 + SessionState.milotic_oid]
                    if a0 == oid then
                        a1 = mem64[t0 + SessionState.milotic_gen]
                        if a1 == ver then
                            r0 = 0
                            goto .done
                        end
                    end
                end

                a0 := oid
                a1 := fsz
                invoke load_gfs_exec_vmo_by_id
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                new_vmo := r0

                addr @t0, sst
                old_vmo = mem64[t0 + SessionState.milotic_vmo]
                mem64[t0 + SessionState.milotic_vmo] = new_vmo
                mem64[t0 + SessionState.milotic_oid] = oid
                mem64[t0 + SessionState.milotic_gen] = ver

                if old_vmo ~= 0 then
                    a0 := old_vmo
                    invoke close_if_nonzero
                    addr @a0, str_milotic_reloaded
                    invoke log_cstr
                end
                r0 = 1
            .done:
            end
            ret
        end

    // load_manifest_from_dir(dir_oid) -> ret0 = 1 ok, 0 fail (populates manifest_buf from <dir>/app.toml)
    align 4
    load_manifest_from_dir:
        do
            let vh @ abi.s0, fsz @ abi.s1, va @ abi.s2, mlen @ abi.s3, ok @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                vh = 0
                va = 0
                mlen = 0
                ok = 0

                addr @a1, str_app_toml
                a2 = 8
                invoke load_gfs_child_vmo
                if r0 == 0 then
                    goto .done
                end
                vh := r0
                fsz := r1
                mlen := fsz
                mlen += 4095
                movi @t0, typ.PAGE_MASK
                mlen &= t0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 == err.OK then
                    va := r0
                    a0 := va
                    a1 := fsz
                    addr @a2, manifest_buf
                    invoke core.parse_app_manifest
                    ok := r0
                end

                a0 := vh
                a1 := va
                a2 := mlen
                invoke rt.free_vmo
            .done:
                r0 := ok
            end
            ret
        end

    // send_appearance_to_porygon() — sends desktop_cfg as SHELL_SET_APPEARANCE via window.send_appearance
    align 4
    send_appearance_to_porygon:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t1, sst
            a0 = mem64[t1 + SessionState.porygon_ctl]
            if a0 == 0 then
                ret
            end
            addr @t0, desktop_cfg
            a1:32 = mem32[t0 + core.DesktopConfig.theme]
            a2:32 = mem32[t0 + core.DesktopConfig.accent]
            a3:32 = mem32[t0 + core.DesktopConfig.scale_explicit]
            if a3:32 ~= 0 then
                a3:32 = mem32[t0 + core.DesktopConfig.scale_q16]
            else
                a3 = 0
            end
            tail_invoke window.send_appearance
        end

    // send_wallpaper_to_porygon() — applies persisted desktop_cfg.wallpaper_spec & wallpaper_fit to Porygon
    align 4
    send_wallpaper_to_porygon:
        do
            let ctl @ abi.s0, fit @ abi.s1, vh @ abi.s2, fsz @ abi.s3, aux_v @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, sst
            a0 = mem64[t0 + SessionState.porygon_ctl]
            if a0 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(hdr: u8[proto.Header.SIZE]), align 16
                ctl := a0
                addr @t0, desktop_cfg
                fit = mem8[t0 + core.DesktopConfig.wallpaper_fit]
                if fit >u 2 then
                    fit = 0
                end
                a0 := t0
                a0 += core.DesktopConfig.wallpaper_spec
                a1:32 = mem32[t0 + core.DesktopConfig.wallpaper_spec_len]
                invoke core.classify_wallpaper_spec
                aux_v := r0

                movi @t0, 0xFD000000
                if aux_v:32 == t0:32 then
                    // GFS file path: strip any leading '/' before calling load_gfs_file_vmo
                    addr @a0, desktop_cfg
                    a1:32 = mem32[a0 + core.DesktopConfig.wallpaper_spec_len]
                    a0 += core.DesktopConfig.wallpaper_spec
                    while a1 >u 0 do
                        t1 = mem8[a0]
                        if t1 ~= '/' then
                            break
                        end
                        a0 += 1
                        a1 -= 1
                    end
                    if a1 >u 0 then
                        invoke load_gfs_file_vmo
                        vh := r0
                        fsz := r1
                        if vh ~= 0 then
                            if fsz ~= 0 then
                                addr_stack @t0, frame.hdr
                                t1 = proto.SHELL_SET_WALLPAPER
                                mem16[t0 + proto.Header.kind] = t1
                                mem16[t0 + proto.Header.flags] = fit
                                t1 = proto.Header.SIZE
                                mem32[t0 + proto.Header.size] = t1:32
                                t1 = 0
                                mem32[t0 + proto.Header.serial] = t1:32
                                mem32[t0 + proto.Header.aux] = fsz:32

                                a0 := ctl
                                addr_stack @a1, frame.hdr
                                a2 = proto.Header.SIZE
                                a3 := vh
                                movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                                invoke send_chan_move
                                if r0 ~= err.OK then
                                    a0 := vh
                                    invoke close_if_nonzero
                                end
                                goto .done
                            end
                            a0 := vh
                            invoke close_if_nonzero
                        end
                    end
                    // Graceful fallback to default:auto if GFS file is missing or unreadable
                    aux_v = proto.WP_AUX_AUTO
                end

                addr_stack @t0, frame.hdr
                t1 = proto.SHELL_SET_WALLPAPER
                mem16[t0 + proto.Header.kind] = t1
                mem16[t0 + proto.Header.flags] = fit
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = aux_v:32

                a0 := ctl
                addr_stack @a1, frame.hdr
                a2 = proto.Header.SIZE
                a3 = 0
                invoke window.send_raw
            .done:
            end
            ret
        end

    // send_prefs_to_all() — sends desktop_cfg as SHELL_SET_PREFS to Porygon, Wingull, Pelipper & all active settings_chans
    align 4
    send_prefs_to_all:
        do
            let i @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @a0, desktop_cfg
                addr @a1, tx_msg_buf
                invoke core.fill_prefs_req

                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 ~= 0 then
                    addr @a1, tx_msg_buf
                    a2 = proto.PrefsRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                addr @t0, sst
                a0 = mem64[t0 + SessionState.wingull_ctl]
                if a0 ~= 0 then
                    addr @a1, tx_msg_buf
                    a2 = proto.PrefsRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                addr @t0, sst
                a0 = mem64[t0 + SessionState.pelipper_ctl]
                if a0 ~= 0 then
                    addr @a1, tx_msg_buf
                    a2 = proto.PrefsRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                i = 0
                while i <u MAX_SETTINGS_CHANS do
                    addr @t0, settings_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 ~= 0 then
                        addr @a1, tx_msg_buf
                        a2 = proto.PrefsRequest.SIZE
                        a3 = 0
                        invoke window.send_raw
                    end
                    i += 1
                end
            end
            ret
        end

    // send_keymap_to_all() — sends desktop_cfg.keymap_id as SHELL_SET_KEYMAP to Porygon, Wingull & all active settings_chans
    align 4
    send_keymap_to_all:
        do
            let i @ abi.s0, km @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, desktop_cfg
                km:32 = mem32[t0 + core.DesktopConfig.keymap_id]

                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 ~= 0 then
                    a1 = proto.SHELL_SET_KEYMAP
                    a2 = 0
                    a3 := km
                    invoke window.send_header
                end

                addr @t0, sst
                a0 = mem64[t0 + SessionState.wingull_ctl]
                if a0 ~= 0 then
                    a1 = proto.SHELL_SET_KEYMAP
                    a2 = 0
                    a3 := km
                    invoke window.send_header
                end

                i = 0
                while i <u MAX_SETTINGS_CHANS do
                    addr @t0, settings_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 ~= 0 then
                        a1 = proto.SHELL_SET_KEYMAP
                        a2 = 0
                        a3 := km
                        invoke window.send_header
                    end
                    i += 1
                end
            end
            ret
        end

    // send_audio_state_to_all() — broadcasts SHELL_AUDIO_STATE to Wingull & all active settings_chans
    align 4
    send_audio_state_to_all:
        do
            let i @ abi.s0, aux @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, sst
                aux:32 = mem32[t0 + SessionState.audio_present]
                aux <<= 16
                t1:32 = mem32[t0 + SessionState.audio_muted]
                t1 &= 1
                t1 <<= 8
                aux |= t1
                t1:32 = mem32[t0 + SessionState.audio_vol]
                t1 &= 0xFF
                aux |= t1

                a0 = mem64[t0 + SessionState.wingull_ctl]
                if a0 ~= 0 then
                    a1 = proto.SHELL_AUDIO_STATE
                    a2 = 0
                    a3 := aux
                    invoke window.send_header
                end

                i = 0
                while i <u MAX_SETTINGS_CHANS do
                    addr @t0, settings_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 ~= 0 then
                        a1 = proto.SHELL_AUDIO_STATE
                        a2 = 0
                        a3 := aux
                        invoke window.send_header
                    end
                    i += 1
                end
            end
            ret
        end

    // query_audio_state() — queries AUD_OP_GET_STATE from HANDLE_AUDIO_CTL with bounded 1000 ms timeout
    align 4
    query_audio_state:
        do
            let pt @ abi.s0, seq @ abi.s1, ddl @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(req: u8[paud.AudReq.SIZE], resp: u8[paud.AudResp.SIZE], ev: u8[ipc.PortEvent.SIZE], rxh: u64), align 16
                t0 = 0
                mem64[stack + frame.rxh] = t0
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_audio_ctl]
                if t1:32 == 0 then
                    goto .done
                end
                pt = mem64[t0 + SessionState.audio_port_h]
                if pt == 0 then
                    goto .done
                end

                // Drain any stale leftover replies before sending a new synchronous request
                movi @a0, HANDLE_AUDIO_CTL
                invoke drain_stale_channel

                addr @t0, sst
                seq = mem64[t0 + SessionState.audio_req_seq]
                seq += 1
                mem64[t0 + SessionState.audio_req_seq] = seq

                addr_stack @t0, frame.req
                movi @t1, paud.AUD_MAGIC
                mem32[t0 + paud.AudReq.magic] = t1:32
                t1 = paud.AUD_PROTO_VERSION
                mem16[t0 + paud.AudReq.version] = t1
                t1 = paud.AUD_OP_GET_STATE
                mem16[t0 + paud.AudReq.op] = t1
                mem64[t0 + paud.AudReq.seq] = seq
                t1 = 0
                mem32[t0 + paud.AudReq.arg0] = t1:32
                mem32[t0 + paud.AudReq.arg1] = t1:32
                mem32[t0 + paud.AudReq.arg2] = t1:32
                mem32[t0 + paud.AudReq.arg3] = t1:32

                movi @a0, HANDLE_AUDIO_CTL
                addr_stack @a1, frame.req
                a2 = paud.AudReq.SIZE
                a3 = 0
                invoke window.send_raw
                if r0 ~= err.OK then
                    goto .done
                end

                invoke usys.u_clock_monotonic
                movi @ddl, 1000000000
                ddl += r0

            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt
                addr_stack @a2, frame.ev
                a3 = 1
                a4 := ddl
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end

            .recv_loop:
                t0 = 0
                mem64[stack + frame.rxh] = t0
                movi @a0, HANDLE_AUDIO_CTL
                addr_stack @a1, frame.resp
                a2 = paud.AudResp.SIZE
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .wait_loop
                end
                if r1 ~= err.OK then
                    goto .drop_h
                end
                if r0 <u paud.AudResp.SIZE then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end

                addr_stack @t0, frame.resp
                t1:32 = mem32[t0 + paud.AudResp.magic]
                movi @a0, paud.AUD_MAGIC
                if t1:32 ~= a0:32 then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1 = mem64[t0 + paud.AudResp.seq]
                if t1 ~= seq then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1 = smem32[t0 + paud.AudResp.status]
                if t1 ~= err.OK then
                    goto .drop_h
                end

                a0:32 = mem32[t0 + paud.AudResp.volume_pct]
                if a0:32 >u 100 then
                    a0 = 100
                end
                a1:32 = mem32[t0 + paud.AudResp.muted]
                if a1:32 ~= 0 then
                    a1 = 1
                end
                addr @t0, sst
                t1 = 1
                mem32[t0 + SessionState.audio_present] = t1:32
                mem32[t0 + SessionState.audio_vol] = a0:32
                mem32[t0 + SessionState.audio_muted] = a1:32

            .drop_h:
                a0 = mem64[stack + frame.rxh]
                invoke close_if_nonzero
            .done:
            end
            ret
        end

    // handle_audio_set(req_aux: u32) — relays AUD_OP_SET_VOLUME over HANDLE_AUDIO_CTL & broadcasts SHELL_AUDIO_STATE
    align 4
    handle_audio_set:
        do
            let vol @ abi.s0, muted @ abi.s1, pt @ abi.s2, seq @ abi.s3, ddl @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(req: u8[paud.AudReq.SIZE], resp: u8[paud.AudResp.SIZE], ev: u8[ipc.PortEvent.SIZE], rxh: u64), align 16
                t0 = 0
                mem64[stack + frame.rxh] = t0
                vol := a0
                vol &= 0xFF
                if vol >u 100 then
                    vol = 100
                end
                muted := a0
                muted >>= 8
                muted &= 1

                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_audio_ctl]
                if t1:32 == 0 then
                    goto .done
                end
                pt = mem64[t0 + SessionState.audio_port_h]
                if pt == 0 then
                    goto .done
                end

                // Drain any stale leftover replies before sending a new synchronous request
                movi @a0, HANDLE_AUDIO_CTL
                invoke drain_stale_channel

                addr @t0, sst
                seq = mem64[t0 + SessionState.audio_req_seq]
                seq += 1
                mem64[t0 + SessionState.audio_req_seq] = seq

                addr_stack @t0, frame.req
                movi @t1, paud.AUD_MAGIC
                mem32[t0 + paud.AudReq.magic] = t1:32
                t1 = paud.AUD_PROTO_VERSION
                mem16[t0 + paud.AudReq.version] = t1
                t1 = paud.AUD_OP_SET_VOLUME
                mem16[t0 + paud.AudReq.op] = t1
                mem64[t0 + paud.AudReq.seq] = seq
                mem32[t0 + paud.AudReq.arg0] = vol:32
                mem32[t0 + paud.AudReq.arg1] = muted:32
                t1 = 0
                mem32[t0 + paud.AudReq.arg2] = t1:32
                mem32[t0 + paud.AudReq.arg3] = t1:32

                movi @a0, HANDLE_AUDIO_CTL
                addr_stack @a1, frame.req
                a2 = paud.AudReq.SIZE
                a3 = 0
                invoke window.send_raw
                if r0 ~= err.OK then
                    goto .done
                end

                invoke usys.u_clock_monotonic
                movi @ddl, 1000000000
                ddl += r0

            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt
                addr_stack @a2, frame.ev
                a3 = 1
                a4 := ddl
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end

            .recv_loop:
                t0 = 0
                mem64[stack + frame.rxh] = t0
                movi @a0, HANDLE_AUDIO_CTL
                addr_stack @a1, frame.resp
                a2 = paud.AudResp.SIZE
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .wait_loop
                end
                if r1 ~= err.OK then
                    goto .drop_h
                end
                if r0 <u paud.AudResp.SIZE then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end

                addr_stack @t0, frame.resp
                t1:32 = mem32[t0 + paud.AudResp.magic]
                movi @a0, paud.AUD_MAGIC
                if t1:32 ~= a0:32 then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1 = mem64[t0 + paud.AudResp.seq]
                if t1 ~= seq then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1 = smem32[t0 + paud.AudResp.status]
                if t1 ~= err.OK then
                    goto .drop_h
                end

                a0:32 = mem32[t0 + paud.AudResp.volume_pct]
                if a0:32 >u 100 then
                    a0 = 100
                end
                a1:32 = mem32[t0 + paud.AudResp.muted]
                if a1:32 ~= 0 then
                    a1 = 1
                end
                addr @t0, sst
                t1 = 1
                mem32[t0 + SessionState.audio_present] = t1:32
                mem32[t0 + SessionState.audio_vol] = a0:32
                mem32[t0 + SessionState.audio_muted] = a1:32

                invoke send_audio_state_to_all

            .drop_h:
                a0 = mem64[stack + frame.rxh]
                invoke close_if_nonzero
            .done:
            end
            ret
        end

    // handle_set_keymap(req_aux: u32) — updates desktop_cfg.keymap_id, broadcasts SHELL_SET_KEYMAP & persists desktop.toml
    align 4
    handle_set_keymap:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, desktop_cfg
                movi @t1, proto.KEYMAP_CYCLE
                if a0:32 == t1:32 then
                    a0:32 = mem32[t0 + core.DesktopConfig.keymap_id]
                    a0 += 1
                    if a0 >=u proto.KEYMAP_COUNT then
                        a0 = 0
                    end
                    mem32[t0 + core.DesktopConfig.keymap_id] = a0:32
                elseif a0:32 <u proto.KEYMAP_COUNT then
                    mem32[t0 + core.DesktopConfig.keymap_id] = a0:32
                end
                invoke send_keymap_to_all
                invoke persist_desktop_toml
            end
            ret
        end

    // send_font_to_porygon() — pushes active SessionState.fonts_vmo to Porygon via SHELL_SET_FONT
    // Transfers an attenuated RO handle with READ|MAP|INSPECT|DUP|TRANSFER so Porygon can broadcast to clients.
    align 4
    send_font_to_porygon:
        do
            let dup_h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, locals(hdr: u8[proto.Header.SIZE]), align 16
                dup_h = 0
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 == 0 then
                    goto .done
                end
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 == 0 then
                    goto .done
                end

                a0 = sc.SYS_HANDLE_DUP
                movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                dup_h := r0

                addr_stack @t0, frame.hdr
                t1 = proto.SHELL_SET_FONT
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32

                addr @t1, sst
                a0 = mem64[t1 + SessionState.porygon_ctl]
                a1 := t0
                a2 = proto.Header.SIZE
                a3 := dup_h
                movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                invoke send_chan_move
                if r0 ~= err.OK then
                    a0 := dup_h
                    invoke close_if_nonzero
                end
            .done:
            end
            ret
        end

    // load_system_font_from_gfs(path_ptr, path_len, role_hint) -> (ret0 = ro_vmo_h, ret1 = ok)
    // Spawns a confined one-shot /System/Commands/glyf.exe worker (32 MiB Job, ONLY Slot 3 ChannelEnd)
    // with OP_CONVERT_SYSTEM + [input_vmo, default_fonts_vmo] to synthesize a verified 5-face sealed RO GLYF v2 pack.
    align 4
    load_system_font_from_gfs:
        do
            let in_p @ abi.s0, in_l @ abi.s1, rhint @ abi.s2, in_vmo @ abi.s3, worker_job @ abi.s4, out_vmo @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(in_len: u64, clean_len: u64, glyf_exec: u64, parent_end: u64, worker_end: u64, dup_def: u64, wait_port: u64, deadline: u64, rx_h: u64, ready_m: u64, raw_vmo: u64, raw_va: u64, raw_mlen: u64, req: u8[glyf_proto.GlyfRequest.SIZE], rep: u8[glyf_proto.GlyfReply.SIZE], desc: u8[ipc.ChanMsgDesc.SIZE], tx_grants: u8[2 * st.HandleGrant.SIZE], ev: u8[ipc.PortEvent.SIZE]), align 16
                in_p := a0
                in_l := a1
                rhint := a2
                in_vmo = 0
                worker_job = 0
                out_vmo = 0
                t0 = 0
                mem64[stack + frame.glyf_exec] = t0
                mem64[stack + frame.parent_end] = t0
                mem64[stack + frame.worker_end] = t0
                mem64[stack + frame.dup_def] = t0
                mem64[stack + frame.wait_port] = t0
                mem64[stack + frame.rx_h] = t0
                mem64[stack + frame.raw_vmo] = t0
                mem64[stack + frame.raw_va] = t0
                mem64[stack + frame.raw_mlen] = t0

                // Normalize role_hint to 0xFF (auto) if out of range
                if rhint ~= 0xFF then
                    if rhint >u 4 then
                        rhint = 0xFF
                    end
                end

                // 1. Default font fast-path ("", "default", "System/Fonts/default.glyf")
                a0 := in_p
                a1 := in_l
                invoke core.is_default_font_path
                if r0 ~= 0 then
                    addr @t0, sst
                    a1 = mem64[t0 + SessionState.default_fonts_vmo]
                    if a1 == 0 then
                        goto .cleanup
                    end
                    a0 = sc.SYS_HANDLE_DUP
                    movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        out_vmo := r0
                    end
                    goto .cleanup
                end

                // 2. Sanitize GFS path (strip leading '/', reject '..' traversal & control chars)
                a0 := in_p
                a1 := in_l
                addr @a2, font_path_buf
                a3 = 128
                invoke core.sanitize_font_path
                if r0 == 0 then
                    goto .cleanup
                end
                mem64[stack + frame.clean_len] = r0

                // Require GFS mount & bundled default_fonts_vmo
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_gfs]
                if t1:32 == 0 then
                    goto .cleanup
                end
                t1 = mem64[t0 + SessionState.default_fonts_vmo]
                if t1 == 0 then
                    goto .cleanup
                end
                t1 = mem64[t0 + SessionState.default_fonts_len]
                if t1 == 0 then
                    goto .cleanup
                end

                // 3. Load user font file from GFS (returns permanently sealed RO VmObj + exact size_bytes)
                addr @a0, font_path_buf
                a1 = mem64[stack + frame.clean_len]
                invoke load_gfs_file_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                in_vmo := r0
                mem64[stack + frame.in_len] = r1
                if r1 == 0 then
                    goto .cleanup
                end
                movi @t0, glyf_proto.MAX_INPUT_BYTES
                if r1 >u t0 then
                    goto .cleanup
                end

                // 4. Load & W^X seal /System/Commands/glyf.exe from GeodeFS
                addr @a0, str_glyf_cmd
                a1 = 24
                invoke load_gfs_file_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                mem64[stack + frame.raw_vmo] = r0
                t0 := r1                        // save exact file byte length
                t1 := r1
                t1 += 4095
                movi @a4, typ.PAGE_MASK
                t1 &= a4
                mem64[stack + frame.raw_mlen] = t1
                mem64[stack + frame.ready_m] = t0   // temporarily hold exact byte length

                a2 := r0
                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a3 = 0
                a4 := t1
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.raw_va] = r0

                a0 := r0
                a1 = mem64[stack + frame.ready_m]
                a2 = 1                          // seal as VMO_F_SEALED_EXEC
                invoke create_vmo_from_bytes
                mem64[stack + frame.glyf_exec] = r0

                // Immediately unmap & close raw GeodeFS file VMO
                a0 = mem64[stack + frame.raw_vmo]
                a1 = mem64[stack + frame.raw_va]
                a2 = mem64[stack + frame.raw_mlen]
                invoke rt.free_vmo
                t0 = 0
                mem64[stack + frame.raw_vmo] = t0
                mem64[stack + frame.raw_va] = t0
                mem64[stack + frame.raw_mlen] = t0

                t0 = mem64[stack + frame.glyf_exec]
                if t0 == 0 then
                    goto .cleanup
                end

                // 5. Create confined child Job (32 MiB memory quota, 32 max handles)
                movi @a0, 33554432
                a1 = 32
                invoke create_bounded_job
                if r0 == 0 then
                    goto .cleanup
                end
                worker_job := r0

                // 6. Create ChannelEnd pair (parent_end, worker_end)
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                mem64[stack + frame.parent_end] = a0
                a1 = mem64[t0 + 8]
                mem64[stack + frame.worker_end] = a1

                // 7. Spawn glyf.exe with ONLY Slot 3 (HANDLE_GLYF_CTL = worker_end)
                addr @a0, grants_buf
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant

                a0 := worker_job
                a1 = mem64[stack + frame.glyf_exec]
                a2 = 1
                invoke spawn_in_job
                if r0 == 0 then
                    goto .cleanup
                end
                // worker_end moved into child; close proc handle & glyf_exec immediately
                t0 = 0
                mem64[stack + frame.worker_end] = t0
                a0 := r0
                invoke close_if_nonzero
                a0 = mem64[stack + frame.glyf_exec]
                t0 = 0
                mem64[stack + frame.glyf_exec] = t0
                invoke close_if_nonzero

                // 8. Duplicate default_fonts_vmo for transfer (keeping permanent default_fonts_vmo intact)
                a0 = sc.SYS_HANDLE_DUP
                addr @t0, sst
                a1 = mem64[t0 + SessionState.default_fonts_vmo]
                movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.dup_def] = r0

                // 9. Build & send GlyfRequest(OP_CONVERT_SYSTEM) + [in_vmo, dup_def]
                addr_stack @a0, frame.req
                a1 = glyf_proto.GlyfRequest.SIZE
                invoke mem.zero

                addr_stack @t0, frame.req
                movi @t1, glyf_proto.GLYF_MAGIC
                mem32[t0 + glyf_proto.GlyfRequest.magic] = t1:32
                t1 = glyf_proto.OP_CONVERT_SYSTEM
                mem16[t0 + glyf_proto.GlyfRequest.op] = t1
                mem8[t0 + glyf_proto.GlyfRequest.role] = rhint
                t1 = 0xFF
                mem8[t0 + glyf_proto.GlyfRequest.slant] = t1
                t1 = 0
                mem16[t0 + glyf_proto.GlyfRequest.weight] = t1
                t1 = 1                          // REP_SYSTEM_UI
                mem16[t0 + glyf_proto.GlyfRequest.repertoire] = t1
                t1 = mem64[stack + frame.in_len]
                mem64[t0 + glyf_proto.GlyfRequest.in_len0] = t1
                addr @t1, sst
                a0 = mem64[t1 + SessionState.default_fonts_len]
                mem64[t0 + glyf_proto.GlyfRequest.in_len1] = a0

                // Populate 2 HandleGrants on stack
                addr_stack @a0, frame.tx_grants
                a1 := in_vmo
                a2 = 0
                movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                a4 = st.GRANT_MOVE
                invoke fill_grant

                addr_stack @a0, frame.tx_grants
                a0 += st.HandleGrant.SIZE
                a1 = mem64[stack + frame.dup_def]
                a2 = 0
                movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                a4 = st.GRANT_MOVE
                invoke fill_grant

                addr_stack @t0, frame.desc
                addr_stack @t1, frame.req
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = glyf_proto.GlyfRequest.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr_stack @t1, frame.tx_grants
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 2
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 = mem64[stack + frame.parent_end]
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                // Both handles moved atomically into kernel channel queue!
                in_vmo = 0
                t0 = 0
                mem64[stack + frame.dup_def] = t0

                // 10. Create scoped 2-slot Port & wait with 5-second absolute deadline (0% idle CPU, DoS-proof!)
                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.wait_port] = r0

                a1 := r0
                a0 = sc.SYS_PORT_BIND
                a2 = mem64[stack + frame.parent_end]
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end

                invoke usys.u_clock_monotonic
                movi @t0, 5000000000            // 5 second timeout
                r0 += t0
                mem64[stack + frame.deadline] = r0

            .recv_try:
                t0 = 0
                mem64[stack + frame.rx_h] = t0
                addr_stack @t0, frame.desc
                addr_stack @t1, frame.rep
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = glyf_proto.GlyfReply.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr_stack @t1, frame.rx_h
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 = mem64[stack + frame.parent_end]
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    goto .got_reply
                end
                movi @t0, err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .cleanup
                end

                a0 = sc.SYS_PORT_WAIT
                a1 = mem64[stack + frame.wait_port]
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = mem64[stack + frame.deadline]
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr_stack @t0, frame.ev
                t1 = mem64[t0 + ipc.PortEvent.result0]
                mem64[stack + frame.ready_m] = t1

                // Always re-attempt recv before checking SIG_PEER_CLOSED so final reply before exit is never lost!
                t0 = 0
                mem64[stack + frame.rx_h] = t0
                addr_stack @t0, frame.desc
                addr_stack @t1, frame.rep
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = glyf_proto.GlyfReply.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr_stack @t1, frame.rx_h
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 = mem64[stack + frame.parent_end]
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    goto .got_reply
                end
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    t0 = mem64[stack + frame.ready_m]
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 == 0 then
                        goto .recv_try
                    end
                end
                goto .cleanup

            .got_reply:
                // Validate GlyfReply: exact 32 B, 1 handle, magic=="GLYF", status==0,
                // 48 <= out_len <= MAX_INPUT_BYTES, face_count==5, and rx_h is OBJ_VMOBJ with required RO+DUP+TRANSFER rights.
                t0 := r0
                movi @t1, 0xFFFFFFFF
                t0 &= t1
                t1 := r0
                t1 >>= 32
                if t0 ~= glyf_proto.GlyfReply.SIZE then
                    goto .cleanup
                end
                if t1 ~= 1 then
                    goto .cleanup
                end
                addr_stack @t0, frame.rep
                a0:32 = mem32[t0 + glyf_proto.GlyfReply.magic]
                movi @a1, glyf_proto.GLYF_MAGIC
                if a0:32 ~= a1:32 then
                    goto .cleanup
                end
                a0:32 = mem32[t0 + glyf_proto.GlyfReply.status]
                if a0:32 ~= 0 then
                    goto .cleanup
                end
                a0 = mem64[t0 + glyf_proto.GlyfReply.out_len]
                if a0 <u 48 then
                    goto .cleanup
                end
                movi @a1, glyf_proto.MAX_INPUT_BYTES
                if a0 >u a1 then
                    goto .cleanup
                end
                a0:32 = mem32[t0 + glyf_proto.GlyfReply.face_count]
                if a0:32 ~= 5 then
                    goto .cleanup
                end

                a1 = mem64[stack + frame.rx_h]
                if a1 == 0 then
                    goto .cleanup
                end
                a0 = sc.SYS_HANDLE_INSPECT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                t0 := r0
                t0 &= 0xFFFF
                if t0 ~= typ.OBJ_VMOBJ then
                    goto .cleanup
                end
                r0 >>= 16
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                r0 &= t1
                if r0 ~= t1 then
                    goto .cleanup
                end

                out_vmo = mem64[stack + frame.rx_h]
                t0 = 0
                mem64[stack + frame.rx_h] = t0

            .cleanup:
                a0 = mem64[stack + frame.rx_h]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.wait_port]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.parent_end]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.worker_end]
                invoke close_if_nonzero
                a0 := in_vmo
                invoke close_if_nonzero
                a0 = mem64[stack + frame.dup_def]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.glyf_exec]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.raw_vmo]
                a1 = mem64[stack + frame.raw_va]
                a2 = mem64[stack + frame.raw_mlen]
                invoke rt.free_vmo
                if worker_job ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := worker_job
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := worker_job
                    invoke close_if_nonzero
                end

                r0 := out_vmo
                if out_vmo ~= 0 then
                    r1 = 1
                else
                    r1 = 0
                end
            end
            ret
        end

    // discover_and_push_app_catalog() -> ret0 = has_onboarding_app (0 or 1)
    // Scans GFS /Applications/*.app (both native macOS-style .app/ directory bundles and legacy GRD1 files)
    // discover_and_push_app_catalog() -> ret0 = 1 if Onboarding.app exists in /Applications/, else 0
    // Scans real /Applications/ on GeodeFS (or real *.app entries in HANDLE_INITRD when diskless),
    // builds a sealed RO VmObj of AppCatalogEntry[N], caches it for panel respawn, and
    // pushes SHELL_APP_CATALOG to Wingull & Pelipper. Zero hardcoded fake fallback apps!
    align 4
    discover_and_push_app_catalog:
        do
            let apps_id @ abi.s0, dcnt @ abi.s1, off @ abi.s2, ecnt @ abi.s3, has_onb @ abi.s4, bvmo @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bva: u64, btot: u64, bmlen: u64, plen: u64, nlen: u64, nptr: u64, next_off: u64, ekind: u64, eoid: u64, cat_vmo: u64, cat_va: u64, cat_cap_bytes: u64, cat_max_ent: u64, cursor: u8[sproto.DirectoryCursor.SIZE], dir_info: u8[sproto.ObjectInfo.SIZE]), align 16
                apps_id = 0
                dcnt = 0
                ecnt = 0
                has_onb = 0
                t0 = 0
                mem64[stack + frame.cat_vmo] = t0
                mem64[stack + frame.cat_va] = t0
                movi @t0, 65536
                mem64[stack + frame.cat_cap_bytes] = t0
                // 65536 / 200 = 327 entries (demand-paged: 10 apps touches only 1 4 KiB page)
                movi @t0, 327
                mem64[stack + frame.cat_max_ent] = t0

                // Allocate RW VmObj for uncapped catalog entries
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = mem64[stack + frame.cat_cap_bytes]
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .finish_catalog
                end
                mem64[stack + frame.cat_vmo] = r0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := r0
                a3 = 0
                a4 = mem64[stack + frame.cat_cap_bytes]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.cat_vmo]
                    invoke close_if_nonzero
                    t0 = 0
                    mem64[stack + frame.cat_vmo] = t0
                    goto .finish_catalog
                end
                mem64[stack + frame.cat_va] = r0

                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_gfs]
                if t1:32 == 0 then
                    // Diskless boot: scan real *.app GRD1 entries actually packed inside HANDLE_INITRD!
                    a0 = mem64[t0 + SessionState.initrd_va]
                    a1 = mem64[t0 + SessionState.initrd_bytes]
                    if a0 == 0 then
                        goto .finish_catalog
                    end
                    if a1 <u st.Grd1Header.SIZE then
                        goto .finish_catalog
                    end
                    dcnt:32 = mem32[a0 + st.Grd1Header.entry_count]
                    off = 0
                    while off <u dcnt do
                        t0 = mem64[stack + frame.cat_max_ent]
                        if ecnt >=u t0 then
                            break
                        end
                        addr @t0, sst
                        a2 = mem64[t0 + SessionState.initrd_va]
                        a3 = mem64[t0 + SessionState.initrd_bytes]
                        t0 := off
                        t1 = st.Grd1Entry.SIZE
                        t0 *= t1
                        t0 += st.Grd1Header.SIZE
                        t1 := t0
                        t1 += st.Grd1Entry.SIZE
                        if t1 >u a3 then
                            break
                        end
                        a2 += t0
                        mem64[stack + frame.nptr] = a2
                        // Compute NUL-terminated name len (0..31)
                        a1 = 0
                        while a1 <u 31 do
                            t0 = mem8[a2 + a1]
                            if t0 == 0 then
                                break
                            end
                            a1 += 1
                        end
                        mem64[stack + frame.nlen] = a1
                        a0 := a2
                        invoke core.is_app_bundle_name
                        if r0 ~= 0 then
                            a0 = mem64[stack + frame.nptr]
                            a1 = mem64[stack + frame.nlen]
                            invoke core.is_onboarding_app_name
                            if r0 ~= 0 then
                                has_onb = 1
                            end
                            // Extract inner GRD1 .app slice & parse its real app.toml
                            a2 = mem64[stack + frame.nptr]
                            a4 = mem64[a2 + st.Grd1Entry.data_off]
                            a5 = mem64[a2 + st.Grd1Entry.data_size]
                            addr @t0, sst
                            a0 = mem64[t0 + SessionState.initrd_va]
                            a1 = mem64[t0 + SessionState.initrd_bytes]
                            if a4 <=u a1 then
                                t0 := a1
                                t0 -= a4
                                if a5 <=u t0 then
                                    a0 += a4
                                    a1 := a5
                                    addr @a2, str_app_toml
                                    a3 = 8
                                    addr @a4, grd_out_ptr
                                    addr @a5, grd_out_len
                                    invoke grd1.find
                                    if r0 ~= 0 then
                                        addr @t0, grd_out_ptr
                                        a0 = mem64[t0]
                                        addr @t0, grd_out_len
                                        a1 = mem64[t0]
                                        addr @a2, manifest_buf
                                        invoke core.parse_app_manifest
                                        if r0 ~= 0 then
                                            // Build "Applications/<name>"
                                            addr @a0, app_scan_path
                                            addr @a1, str_apps_pfx
                                            a2 = 13
                                            invoke mem.copy
                                            addr @a0, app_scan_path
                                            a0 += 13
                                            a1 = mem64[stack + frame.nptr]
                                            a2 = mem64[stack + frame.nlen]
                                            t1 := a2
                                            t1 += 13
                                            mem64[stack + frame.plen] = t1
                                            invoke mem.copy
                                            a0 := ecnt
                                            movi @t0, proto.AppCatalogEntry.SIZE
                                            a0 *= t0
                                            t0 = mem64[stack + frame.cat_va]
                                            a0 += t0
                                            addr @a1, manifest_buf
                                            addr @a2, app_scan_path
                                            a3 = mem64[stack + frame.plen]
                                            addr @a4, desktop_cfg
                                            invoke core.fill_catalog_entry
                                            ecnt += 1
                                        end
                                    end
                                end
                            end
                        end
                        off += 1
                    end
                    goto .finish_catalog
                end

                // Check for updated /System/Services/milotic.exe whenever app catalog refreshes
                invoke reload_milotic_vmo

                // Open /Applications directory on storage.exe
                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                a2 = 0
                addr @a3, str_apps_dir
                a4 = 12
                addr_stack @a5, frame.dir_info
                invoke storage.open_path
                if r0 ~= err.OK then
                    addr @t0, sst
                    t1 = 0
                    mem64[t0 + SessionState.apps_dir_oid] = t1
                    mem64[t0 + SessionState.apps_dir_ver] = t1
                    mem64[t0 + SessionState.apps_dir_children] = t1
                    goto .finish_catalog
                end
                addr_stack @t0, frame.dir_info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                    goto .finish_catalog
                end
                apps_id = mem64[t0 + sproto.ObjectInfo.object_id]
                // Cache /Applications/ directory version & child count for O(1) change detection!
                addr @a0, sst
                mem64[a0 + SessionState.apps_dir_oid] = apps_id
                a1 = mem64[t0 + sproto.ObjectInfo.content_version]
                mem64[a0 + SessionState.apps_dir_ver] = a1
                a1 = mem64[t0 + sproto.ObjectInfo.direct_child_count]
                mem64[a0 + SessionState.apps_dir_children] = a1

                addr_stack @t0, frame.cursor
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1

            .list_page:
                t0 = mem64[stack + frame.cat_max_ent]
                if ecnt >=u t0 then
                    goto .finish_catalog
                end

                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                a2 := apps_id
                addr_stack @a3, frame.cursor
                addr @a4, dir_entries_buf
                movi @a5, 3824
                invoke storage.list_directory
                if r1 ~= err.OK then
                    goto .finish_catalog
                end
                if r0 == 0 then
                    goto .finish_catalog
                end
                dcnt := r0                  // bytes_written in this page
                off = 0
                while off <u dcnt do
                    t0 = mem64[stack + frame.cat_max_ent]
                    if ecnt >=u t0 then
                        goto .finish_catalog
                    end
                    t0 := dcnt
                    t0 -= off
                    if t0 <u sproto.DirectoryListEntry.SIZE then
                        break
                    end
                    addr @t1, dir_entries_buf
                    t1 += off
                    a1:32 = mem32[t1 + sproto.DirectoryListEntry.inline_name_bytes]
                    // 8-byte-aligned packed entry stride: DirectoryListEntry.SIZE + align_up_8(inline_name_bytes)
                    a2 := a1
                    a2 += 7
                    a2 >>= 3
                    a2 <<= 3
                    a2 += sproto.DirectoryListEntry.SIZE
                    if a2 >u t0 then
                        break
                    end
                    a2 += off
                    mem64[stack + frame.next_off] = a2

                    t0 = mem16[t1 + sproto.DirectoryListEntry.kind]
                    mem64[stack + frame.ekind] = t0
                    if t0 ~= sproto.OBJECT_KIND_DIRECTORY then
                        if t0 ~= sproto.OBJECT_KIND_FILE then
                            goto .next_ent
                        end
                    end
                    a0 = mem64[t1 + sproto.DirectoryListEntry.object_id]
                    mem64[stack + frame.eoid] = a0
                    t0 = mem16[t1 + sproto.DirectoryListEntry.flags]
                    t0 &= sproto.LIST_ENTRY_FLAG_NAME_TRUNCATED
                    if t0 ~= 0 then
                        goto .next_ent
                    end
                    if a1 == 0 then
                        goto .next_ent
                    end
                    a0 := t1
                    a0 += sproto.DirectoryListEntry.SIZE
                    mem64[stack + frame.nptr] = a0
                    mem64[stack + frame.nlen] = a1

                    invoke core.is_app_bundle_name
                    if r0 == 0 then
                        goto .next_ent
                    end

                    // Check for Onboarding.app
                    a0 = mem64[stack + frame.nptr]
                    a1 = mem64[stack + frame.nlen]
                    invoke core.is_onboarding_app_name
                    if r0 ~= 0 then
                        has_onb = 1
                    end

                    // Build relative path "Applications/<name>" into app_scan_path (256 B cap)
                    a2 = mem64[stack + frame.nlen]
                    if a2 >u 242 then
                        goto .next_ent
                    end
                    addr @a0, app_scan_path
                    addr @a1, str_apps_pfx
                    a2 = 13
                    invoke mem.copy
                    addr @a0, app_scan_path
                    a0 += 13
                    a1 = mem64[stack + frame.nptr]
                    a2 = mem64[stack + frame.nlen]
                    t1 := a2
                    t1 += 13
                    mem64[stack + frame.plen] = t1
                    invoke mem.copy
                    addr @t0, app_scan_path
                    a1 = mem64[stack + frame.plen]
                    t1 = 0
                    mem8[t0 + a1] = t1

                    // Case 1: Native macOS-style .app/ directory bundle
                    t0 = mem64[stack + frame.ekind]
                    if t0 == sproto.OBJECT_KIND_DIRECTORY then
                        a0 = mem64[stack + frame.eoid]
                        invoke load_manifest_from_dir
                        if r0 ~= 0 then
                            a0 := ecnt
                            movi @t0, proto.AppCatalogEntry.SIZE
                            a0 *= t0
                            t0 = mem64[stack + frame.cat_va]
                            a0 += t0
                            addr @a1, manifest_buf
                            addr @a2, app_scan_path
                            a3 = mem64[stack + frame.plen]
                            addr @a4, desktop_cfg
                            invoke core.fill_catalog_entry
                            ecnt += 1
                        end
                        goto .next_ent
                    end

                    // Case 2: Legacy GRD1 .app file fallback
                    addr @a0, app_scan_path
                    a1 = mem64[stack + frame.plen]
                    invoke load_gfs_file_vmo
                    if r0 == 0 then
                        goto .next_ent
                    end
                    bvmo := r0
                    t0 = 0
                    mem64[stack + frame.bva] = t0
                    mem64[stack + frame.bmlen] = t0

                    a0 := bvmo
                    movi @a1, rt.MAGIC_GRD1
                    a2 = st.Grd1Header.SIZE
                    a3 = 0
                    invoke rt.map_ro_asset_vmo
                    if r0 == 0 then
                        a0 := bvmo
                        invoke close_if_nonzero
                        goto .next_ent
                    end
                    mem64[stack + frame.bva] = r0
                    mem64[stack + frame.btot] = r1
                    t0 := r1
                    t0 += 4095
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    mem64[stack + frame.bmlen] = t0

                    a0 := r0
                    a1 := r1
                    addr @a2, str_app_toml
                    a3 = 8
                    addr @a4, grd_out_ptr
                    addr @a5, grd_out_len
                    invoke grd1.find
                    if r0 ~= 0 then
                        addr @t0, grd_out_ptr
                        a0 = mem64[t0]
                        addr @t0, grd_out_len
                        a1 = mem64[t0]
                        addr @a2, manifest_buf
                        invoke core.parse_app_manifest
                        if r0 ~= 0 then
                            a0 := ecnt
                            movi @t0, proto.AppCatalogEntry.SIZE
                            a0 *= t0
                            t0 = mem64[stack + frame.cat_va]
                            a0 += t0
                            addr @a1, manifest_buf
                            addr @a2, app_scan_path
                            a3 = mem64[stack + frame.plen]
                            addr @a4, desktop_cfg
                            invoke core.fill_catalog_entry
                            ecnt += 1
                        end
                    end

                    a0 := bvmo
                    a1 = mem64[stack + frame.bva]
                    a2 = mem64[stack + frame.bmlen]
                    invoke rt.free_vmo

                .next_ent:
                    off = mem64[stack + frame.next_off]
                end

                // Continue paging until DirectoryCursor is exhausted (primary == 0 and secondary == 0)
                addr_stack @t0, frame.cursor
                t1 = mem64[t0 + sproto.DirectoryCursor.primary]
                t0 = mem64[t0 + sproto.DirectoryCursor.secondary]
                t1 |= t0
                if t1 ~= 0 then
                    goto .list_page
                end

            .finish_catalog:
                // Unmap RW catalog builder VA
                a2 = mem64[stack + frame.cat_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, HANDLE_SELF_SPACE
                    a3 = mem64[stack + frame.cat_cap_bytes]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    t0 = 0
                    mem64[stack + frame.cat_va] = t0
                end

                // Replace cached sst.last_catalog_vmo
                addr @t0, sst
                a0 = mem64[t0 + SessionState.last_catalog_vmo]
                t1 = 0
                mem64[t0 + SessionState.last_catalog_vmo] = t1
                mem32[t0 + SessionState.last_catalog_count] = t1:32
                mem32[t0 + SessionState.last_catalog_bytes] = t1:32
                invoke close_if_nonzero

                dcnt := ecnt
                movi @t0, proto.AppCatalogEntry.SIZE
                dcnt *= t0

                a0 = mem64[stack + frame.cat_vmo]
                if ecnt >u 0 then
                    if a0 ~= 0 then
                        // Seal RO and cache in sst.last_catalog_vmo
                        a1 := a0
                        a0 = sc.SYS_VMOBJ_SEAL_EXEC
                        a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        a0 = mem64[stack + frame.cat_vmo]
                        addr @t0, sst
                        mem64[t0 + SessionState.last_catalog_vmo] = a0
                        mem32[t0 + SessionState.last_catalog_count] = ecnt:32
                        mem32[t0 + SessionState.last_catalog_bytes] = dcnt:32
                    end
                else
                    invoke close_if_nonzero
                    dcnt = 0
                end

                // Build AppCatalogHeader (24 B) + send duplicated sealed RO VmObj (or 0 if 0 apps!)
                addr @t0, catalog_buf
                t1 = proto.SHELL_APP_CATALOG
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.AppCatalogHeader.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = dcnt:32
                mem32[t0 + proto.AppCatalogHeader.entry_count] = ecnt:32
                t1 = 0
                mem32[t0 + proto.AppCatalogHeader._pad] = t1:32

                addr @t0, sst
                a0 = mem64[t0 + SessionState.wingull_ctl]
                if a0 ~= 0 then
                    addr @a1, catalog_buf
                    a2 = proto.AppCatalogHeader.SIZE
                    a3 = mem64[t0 + SessionState.last_catalog_vmo]
                    invoke window.send_raw
                end
                addr @t0, sst
                a0 = mem64[t0 + SessionState.pelipper_ctl]
                if a0 ~= 0 then
                    addr @a1, catalog_buf
                    a2 = proto.AppCatalogHeader.SIZE
                    a3 = mem64[t0 + SessionState.last_catalog_vmo]
                    invoke window.send_raw
                end

                // If persisted dock_pins exist in /Settings/desktop.toml, push exact order to Pelipper
                invoke push_dock_pins_to_pelipper

                // Telemetry beacon: [emerald] catalog=<ecnt>\n
                addr @a0, str_catalog_pfx
                invoke log_cstr
                addr @a1, catalog_buf
                a2 = 0
                a0 := ecnt
                if a0 == 0 then
                    t0 = 48
                    mem8[a1] = t0
                    a2 = 1
                else
                    while a0 >u 0 do
                        a4 = 0
                        while a0 >=u 10 do
                            a0 -= 10
                            a4 += 1
                        end
                        a0 += 48
                        mem8[a1 + a2] = a0
                        a2 += 1
                        a0 := a4
                    end
                    // reverse digits in-place
                    a3 = 0
                    a4 := a2
                    a4 -= 1
                    while a3 <u a4 do
                        t0 = mem8[a1 + a3]
                        t1 = mem8[a1 + a4]
                        mem8[a1 + a3] = t1
                        mem8[a1 + a4] = t0
                        a3 += 1
                        a4 -= 1
                    end
                end
                t0 = 10
                mem8[a1 + a2] = t0
                a2 += 1
                a0 := a1
                a1 := a2
                invoke log_bytes

                r0 := has_onb
            end
            ret
        end

    // push_dock_pins_to_pelipper() — sends persisted dock_pins order (flags=0, non-persist) to Pelipper
    align 4
    push_dock_pins_to_pelipper:
        do
            let plen @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, sst
            a0 = mem64[t0 + SessionState.pelipper_ctl]
            if a0 == 0 then
                ret
            end
            addr @t0, desktop_cfg
            t1:32 = mem32[t0 + core.DesktopConfig.dock_pins_set]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, align 16
                addr @t0, desktop_cfg
                plen:32 = mem32[t0 + core.DesktopConfig.dock_pins_len]
                if plen >u 2048 then
                    plen = 2048
                end
                addr @t1, dock_pins_tx_buf
                a0 = proto.SHELL_SET_DOCK_PINS
                mem16[t1 + proto.Header.kind] = a0
                a0 = 0
                mem16[t1 + proto.Header.flags] = a0
                a0 := plen
                a0 += proto.DockPinsHeader.SIZE
                mem32[t1 + proto.Header.size] = a0:32
                a0 = 0
                mem32[t1 + proto.Header.serial] = a0:32
                mem32[t1 + proto.Header.aux] = plen:32
                mem32[t1 + proto.DockPinsHeader.pin_count] = a0:32
                mem32[t1 + proto.DockPinsHeader.flags] = a0:32
                if plen >u 0 then
                    a0 := t1
                    a0 += proto.DockPinsHeader.SIZE
                    a1 := t0
                    a1 += core.DesktopConfig.dock_pins
                    a2 := plen
                    invoke mem.copy
                end
                addr @t0, sst
                a0 = mem64[t0 + SessionState.pelipper_ctl]
                addr @a1, dock_pins_tx_buf
                a2 := plen
                a2 += proto.DockPinsHeader.SIZE
                a3 = 0
                invoke window.send_raw
            end
            ret
        end

    // maybe_refresh_app_catalog(force) — O(1) zero-polling /Applications/ change detector!
    // When force == 0, issues a single storage.get_object_info(apps_dir_oid) and skips rescan if
    // (content_version, direct_child_count) are unchanged.
    align 4
    maybe_refresh_app_catalog:
        do
            let force @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.has_gfs]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, locals(dir_info: u8[sproto.ObjectInfo.SIZE]), align 16
                force := a0
                if force == 0 then
                    addr @t0, sst
                    a2 = mem64[t0 + SessionState.apps_dir_oid]
                    if a2 ~= 0 then
                        movi @a0, HANDLE_GFS_ROOT
                        addr @a1, sst
                        a1 += SessionState.fs_port_h
                        addr_stack @a3, frame.dir_info
                        invoke storage.get_object_info
                        if r0 == err.OK then
                            addr_stack @t0, frame.dir_info
                            addr @t1, sst
                            a0 = mem64[t0 + sproto.ObjectInfo.content_version]
                            a1 = mem64[t1 + SessionState.apps_dir_ver]
                            if a0 == a1 then
                                a0 = mem64[t0 + sproto.ObjectInfo.direct_child_count]
                                a1 = mem64[t1 + SessionState.apps_dir_children]
                                if a0 == a1 then
                                    goto .mrac_done
                                end
                            end
                        end
                    end
                end
                invoke discover_and_push_app_catalog
            .mrac_done:
            end
            ret
        end

    // load_desktop_toml() — reads /Settings/desktop.toml from GFS via std/toml.asm (no-op if absent)
    align 4
    load_desktop_toml:
        do
            let vh @ abi.s0, fsz @ abi.s1, va @ abi.s2, mlen @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vh = 0
                va = 0
                mlen = 0
                addr @a0, str_desktop_path
                a1 = 21
                invoke load_gfs_file_vmo
                if r0 == 0 then
                    goto .done
                end
                vh := r0
                fsz := r1
                mlen := fsz
                mlen += 4095
                movi @t0, typ.PAGE_MASK
                mlen &= t0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 == err.OK then
                    va := r0
                    a0 := va
                    a1 := fsz
                    addr @a2, desktop_cfg
                    invoke core.parse_desktop_toml
                end
                a0 := vh
                a1 := va
                a2 := mlen
                invoke rt.free_vmo
            .done:
            end
            ret
        end

    // persist_desktop_toml() — atomically writes /Settings/desktop.toml via Storage Protocol v1 when mounted
    align 4
    persist_desktop_toml:
        do
            let tlen @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.has_gfs]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, locals(dir_info: u8[sproto.ObjectInfo.SIZE]), align 16
                // Format TOML text via core.format_desktop_toml
                addr @a0, desktop_cfg
                addr @a1, toml_out_buf
                a2 = 4096
                invoke core.format_desktop_toml
                if r0 == 0 then
                    goto .done
                end
                tlen := r0

                // 1. Ensure /Settings directory exists
                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                a2 = 0
                addr @a3, str_settings_dir
                a4 = 8
                addr_stack @a5, frame.dir_info
                invoke storage.open_path
                if r0 ~= err.OK then
                    movi @a0, HANDLE_GFS_ROOT
                    addr @a1, sst
                    a1 += SessionState.fs_port_h
                    a2 = 0
                    a3 = sproto.OBJECT_KIND_DIRECTORY
                    addr @a4, str_settings_dir
                    a5 = 8
                    invoke storage.create_object
                    if r1 ~= err.OK then
                        movi @t0, err.ERR_EXISTS
                        if r1 ~= t0 then
                            goto .done
                        end
                    end
                else
                    addr_stack @t0, frame.dir_info
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                        goto .done
                    end
                end

                // 2. Atomically create/overwrite Settings/desktop.toml via MVCC transaction
                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                addr @a2, str_desktop_path
                a3 = 21
                addr @a4, toml_out_buf
                a5 := tlen
                invoke storage.write_path_atomic
            .done:
            end
            ret
        end

    // fill_grant(dst_ptr, src_handle, dst_slot, rights_mask, flags)
    align 4
    fill_grant:
        do
            let dst @ abi.arg0, sh @ abi.arg1, slot @ abi.arg2, rights @ abi.arg3, fl @ abi.arg4
            let t0 @ abi.t0
            mem64[dst + st.HandleGrant.src_handle] = sh
            mem32[dst + st.HandleGrant.dst_slot] = slot:32
            mem32[dst + st.HandleGrant.rights_mask] = rights:32
            mem32[dst + st.HandleGrant.flags] = fl:32
            t0 = 0
            mem32[dst + st.HandleGrant.pad] = t0:32
            ret
        end

    // spawn_in_job(job_h, exec_vmo_h, grant_count) -> ret0 = proc_h (0 on fail)
    align 4
    spawn_in_job:
        do
            let jh @ abi.s0, evmo @ abi.s1, gcnt @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                jh := a0
                evmo := a1
                gcnt := a2

                addr @a0, spawn_desc
                a1 = st.ProcSpawnDesc.SIZE
                invoke mem.zero
                addr @t0, spawn_desc
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.grants_len] = gcnt:32
                movi @t1, 65536                 // 64 KiB user stack (safe headroom for VEX + FontService + Kahlua)
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                addr @a0, spawn_name_ptr
                t1 = mem64[a0]
                if t1 ~= 0 then
                    mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                    addr @a1, spawn_name_len
                    t1 = mem64[a1]
                    mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                    t1 = 0
                    mem64[a0] = t1
                    mem64[a1] = t1
                end

                a0 = sc.SYS_PROC_SPAWN
                a1 := jh
                a2 := evmo
                addr @a3, spawn_desc
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                end
            end
            ret
        end

    // record_app_job(job_h, proc_h) — tracks spawned app Job for clean shutdown & reclaims exited slots
    align 4
    record_app_job:
        do
            let jh @ abi.s0, ph @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(frec: u8[64]), align 16
                jh := a0
                ph := a1
                i = 0
                while i <u MAX_APP_JOBS do
                    addr @t0, app_jobs
                    t1 = mem64[t0 + i * 8]
                    if t1 == 0 then
                        mem64[t0 + i * 8] = jh
                        addr @t0, app_procs
                        mem64[t0 + i * 8] = ph
                        goto .done
                    end
                    // Reclaim any already-terminated app slot
                    addr @t0, app_procs
                    a1 = mem64[t0 + i * 8]
                    if a1 ~= 0 then
                        a0 = sc.SYS_PROC_FAULT_INFO
                        addr_stack @a2, frame.frec
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            // Process has exited -> close old handles & reuse slot
                            addr @t0, app_procs
                            a0 = mem64[t0 + i * 8]
                            invoke close_if_nonzero
                            addr @t0, app_jobs
                            a0 = mem64[t0 + i * 8]
                            invoke close_if_nonzero
                            addr @t0, app_jobs
                            mem64[t0 + i * 8] = jh
                            addr @t0, app_procs
                            mem64[t0 + i * 8] = ph
                            goto .done
                        end
                    end
                    i += 1
                end
                // Table full -> close local proc handle, leave running
                a0 := ph
                invoke close_if_nonzero
                a0 := jh
                invoke close_if_nonzero
            .done:
            end
            ret
        end

    // alloc_settings_chan() -> (ret0 = app_end_h, ret1 = slot_idx) or (0, 0)
    align 4
    alloc_settings_chan:
        do
            let i @ abi.s0, ray_end @ abi.s1, app_end @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                i = 0
                while i <u MAX_SETTINGS_CHANS do
                    addr @t0, settings_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 == 0 then
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, HANDLE_SELF_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, chan_ends
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .fail
                        end
                        addr @t0, chan_ends
                        ray_end = mem64[t0 + 0]
                        app_end = mem64[t0 + 8]

                        a0 = sc.SYS_PORT_BIND
                        addr @t0, sst
                        a1 = mem64[t0 + SessionState.port_h]
                        a2 := ray_end
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 := i
                        a4 += KEY_SETTINGS_BASE
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 := ray_end
                            invoke close_if_nonzero
                            a0 := app_end
                            invoke close_if_nonzero
                            goto .fail
                        end
                        addr @t0, settings_chans
                        mem64[t0 + i * 8] = ray_end
                        r0 := app_end
                        r1 := i
                        goto .done
                    end
                    i += 1
                end
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // alloc_shell_broker_chan() -> (ret0 = app_end_h, ret1 = slot_idx) or (0, 0)
    align 4
    alloc_shell_broker_chan:
        do
            let i @ abi.s0, ray_end @ abi.s1, app_end @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                i = 0
                while i <u MAX_SHELL_BROKERS do
                    addr @t0, shell_broker_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 == 0 then
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, HANDLE_SELF_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, chan_ends
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .fail
                        end
                        addr @t0, chan_ends
                        ray_end = mem64[t0 + 0]
                        app_end = mem64[t0 + 8]

                        a0 = sc.SYS_PORT_BIND
                        addr @t0, sst
                        a1 = mem64[t0 + SessionState.port_h]
                        a2 := ray_end
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 := i
                        a4 += KEY_SHELL_BROKER_BASE
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 := ray_end
                            invoke close_if_nonzero
                            a0 := app_end
                            invoke close_if_nonzero
                            goto .fail
                        end
                        addr @t0, shell_broker_chans
                        mem64[t0 + i * 8] = ray_end
                        r0 := app_end
                        r1 := i
                        goto .done
                    end
                    i += 1
                end
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // overseer_spawn_shell_rpc(io_h, tctl_h) -> ret0 = 1 ("ok") or 0 ("err"); always consumes/closes io_h & tctl_h!
    align 4
    overseer_spawn_shell_rpc:
        do
            let io_h @ abi.s0, tctl_h @ abi.s1, pt @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(ev: u8[ipc.PortEvent.SIZE], rx_rep: u8[16], rxh: u64, deadline: u64), align 16
                io_h := a0
                tctl_h := a1
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_overseer_ctl]
                if t1:32 == 0 then
                    goto .fail
                end
                pt = mem64[t0 + SessionState.ctl_port_h]
                if pt == 0 then
                    goto .fail
                end

                movi @a0, HANDLE_OVERSEER_CTL
                invoke drain_stale_channel

                // Build 2 HandleGrants (GRANT_MOVE, RIGHT_ALL): [0]=io_h, [1]=tctl_h
                addr @t0, broker_grants
                mem64[t0 + st.HandleGrant.src_handle] = io_h
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = tctl_h
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, chan_desc
                addr @t1, str_spawn_shell
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = 11
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, broker_grants
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 2
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, HANDLE_OVERSEER_CTL
                addr @a2, chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                // Moved handles are now owned by overseer.exe!
                io_h = 0
                tctl_h = 0

                invoke usys.u_clock_monotonic
                movi @t1, 2000000000
                r0 += t1
                mem64[stack + frame.deadline] = r0

            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = mem64[stack + frame.deadline]
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

                t0 = 0
                mem64[stack + frame.rxh] = t0
                movi @a0, HANDLE_OVERSEER_CTL
                addr_stack @a1, frame.rx_rep
                a2 = 16
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .wait_loop
                end
                io_h := r0
                tctl_h := r1
                a0 = mem64[stack + frame.rxh]
                if a0 ~= 0 then
                    invoke close_if_nonzero
                end
                if tctl_h ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if io_h >=u 2 then
                    addr_stack @t0, frame.rx_rep
                    t1 = mem8[t0 + 0]
                    if t1 == 'o' then
                        t1 = mem8[t0 + 1]
                        if t1 == 'k' then
                            r0 = 1
                            goto .done
                        end
                    end
                end
                r0 = 0
                goto .done

            .fail:
                a0 := io_h
                invoke close_if_nonzero
                a0 := tctl_h
                invoke close_if_nonzero
                r0 = 0
            .done:
            end
            ret
        end

    // handle_shell_broker_channel(slot_idx) — services scoped "spawn_shell" RPCs from Terminal.app
    align 4
    handle_shell_broker_channel:
        do
            let sidx @ abi.s0, chan @ abi.s1, mlen @ abi.s2, hcnt @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sidx := a0
                if sidx >=u MAX_SHELL_BROKERS then
                    goto .done
                end
                addr @t0, shell_broker_chans
                chan = mem64[t0 + sidx * 8]
                if chan == 0 then
                    goto .done
                end

            .loop:
                addr @t0, chan_desc
                addr @t1, broker_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = 64
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr @t1, broker_rx_h
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := chan
                addr @a2, chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    addr @t0, shell_broker_chans
                    t1 = 0
                    mem64[t0 + sidx * 8] = t1
                    a0 := chan
                    invoke unbind_and_close
                    goto .done
                end

                mlen := r0
                movi @t1, 0xffffffff
                mlen &= t1
                hcnt := r0
                hcnt >>= 32
                if hcnt >u 8 then
                    hcnt = 8
                end

                // Strictly allowlist ONLY:
                //   1) exact 10-byte "new_window" with hcnt == 0 (fire-and-forget fresh Terminal.app window)
                //   2) exact 11-byte "spawn_shell" with hcnt == 2 (isolated shell.exe session)
                if mlen == 10 then
                    if hcnt == 0 then
                        addr @a0, broker_rx_buf
                        a1 = 10
                        addr @a2, str_new_window
                        a3 = 10
                        invoke str.span_eq
                        if r0 ~= 0 then
                            addr @a0, str_terminal_app
                            a1 = 26
                            invoke launch_app_bundle
                            goto .loop
                        end
                    end
                    goto .reject
                end

                if mlen ~= 11 then
                    goto .reject
                end
                if hcnt ~= 2 then
                    goto .reject
                end
                addr @a0, broker_rx_buf
                a1 = 11
                addr @a2, str_spawn_shell
                a3 = 11
                invoke str.span_eq
                if r0 == 0 then
                    goto .reject
                end

                // Inspect both received handles before forwarding to overseer
                addr @t0, broker_rx_h
                a1 = mem64[t0 + 0]
                a0 = sc.SYS_HANDLE_INSPECT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .reject
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_BYTE_STREAM then
                    goto .reject
                end

                addr @t0, broker_rx_h
                a1 = mem64[t0 + 8]
                a0 = sc.SYS_HANDLE_INSPECT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .reject
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_CHANNEL_END then
                    goto .reject
                end

                addr @t0, broker_rx_h
                a0 = mem64[t0 + 0]
                a1 = mem64[t0 + 8]
                invoke overseer_spawn_shell_rpc
                if r0 ~= 0 then
                    a0 := chan
                    addr @a1, str_user_ok
                    a2 = 2
                    a3 = 0
                    invoke window.send_raw
                else
                    a0 := chan
                    addr @a1, str_user_err
                    a2 = 3
                    a3 = 0
                    invoke window.send_raw
                end
                goto .loop

            .reject:
                i = 0
                while i <u hcnt do
                    addr @t0, broker_rx_h
                    a0 = mem64[t0 + i * 8]
                    invoke close_if_nonzero
                    i += 1
                end
                a0 := chan
                addr @a1, str_user_err
                a2 = 3
                a3 = 0
                invoke window.send_raw
                goto .loop

            .done:
            end
            ret
        end

    // spawn_panel_service(name_ptr, name_len, ctl_key, proc_key, out_job_ptr, out_ctl_ptr) -> ret0 = proc_h (0 on fail)
    // Spawns wingull.exe or pelipper.exe (from /System/Services/ or initrd fallback) in its own isolated child Job
    // with Slots 3..5 + Slot 7, and binds both ctl_key and proc_key (SIG_PROC_TERMINATED) on Emerald's master Port.
    align 4
    spawn_panel_service:
        do
            let ckey @ abi.s0, pkey @ abi.s1, ojob @ abi.s2, octl @ abi.s3, exec_h @ abi.s4, jh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pory_w: u64, app_w: u64, ray_c: u64, app_c: u64, proc_h: u64, gcnt: u64, nm_ptr: u64, nm_len: u64), align 16
                mem64[stack + frame.nm_ptr] = a0
                mem64[stack + frame.nm_len] = a1
                ckey := a2
                pkey := a3
                ojob := a4
                octl := a5
                exec_h = 0
                jh = 0
                t0 = 0
                mem64[stack + frame.pory_w] = t0
                mem64[stack + frame.app_w] = t0
                mem64[stack + frame.ray_c] = t0
                mem64[stack + frame.app_c] = t0
                mem64[stack + frame.proc_h] = t0

                // 1. Load & seal executable from GeodeFS /System/Services/<name> (or initrd fallback)
                invoke load_service_vmo_gfs_or_initrd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                // 2. Create bounded child Job (16..64 MiB)
                movi @a0, 16777216
                a1 = 4
                movi @a2, 67108864
                invoke scale_quota
                a0 := r0
                a1 = 64
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                // 3. Create window ChannelEnd pair & register Porygon's end via SHELL_ADD_CLIENT
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                mem64[stack + frame.pory_w] = a0
                a1 = mem64[t0 + 8]
                mem64[stack + frame.app_w] = a1

                a1 = proto.SHELL_CLIENT_FLAG_PANEL
                invoke register_porygon_client
                if r0 ~= err.OK then
                    goto .fail
                end
                t0 = 0
                mem64[stack + frame.pory_w] = t0        // moved to Porygon!

                // 4. Create shell-control ChannelEnd pair & bind Emerald's end to master Port
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a2 = mem64[t0 + 0]
                mem64[stack + frame.ray_c] = a2
                a1 = mem64[t0 + 8]
                mem64[stack + frame.app_c] = a1

                a0 = sc.SYS_PORT_BIND
                addr @t0, sst
                a1 = mem64[t0 + SessionState.port_h]
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 := ckey
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 5. Build grants: Slot 3 (window), Slot 4 (fonts RO), Slot 5 (icons RO), Slot 7 (shell_ctl)
                a0 = 0
                mem64[stack + frame.gcnt] = a0
                addr @a0, grants_buf
                a1 = mem64[stack + frame.app_w]
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = 1
                mem64[stack + frame.gcnt] = t0

                addr @t0, sst
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 4
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.icons_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 5
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                a0 = mem64[stack + frame.gcnt]
                movi @t0, st.HandleGrant.SIZE
                a0 *= t0
                addr @t0, grants_buf
                a0 += t0
                a1 = mem64[stack + frame.app_c]
                a2 = 7
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = mem64[stack + frame.gcnt]
                t0 += 1
                mem64[stack + frame.gcnt] = t0

                // Grant Slot 9 (HANDLE_TELEMETRY, RIGHT_INSPECT ONLY) to Wingull for AML-free battery telemetry
                if ckey == KEY_WINGULL_CTL then
                    addr @t0, sst
                    a1:32 = mem32[t0 + SessionState.has_telemetry]
                    if a1:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_TELEMETRY
                        a2 = 9
                        movi @a3, typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                end

                // 6. Spawn process in its isolated Job & retain Proc handle for supervision
                addr @t0, spawn_name_ptr
                a0 = mem64[stack + frame.nm_ptr]
                mem64[t0] = a0
                addr @t0, spawn_name_len
                a0 = mem64[stack + frame.nm_len]
                mem64[t0] = a0
                a0 := jh
                a1 := exec_h
                a2 = mem64[stack + frame.gcnt]
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                mem64[stack + frame.proc_h] = r0
                t0 = 0
                mem64[stack + frame.app_w] = t0         // moved into child!
                mem64[stack + frame.app_c] = t0         // moved into child!
                a0 := exec_h
                exec_h = 0
                invoke close_if_nonzero

                // 7. Bind child Proc handle to master Port for SIG_PROC_TERMINATED supervision
                a0 = sc.SYS_PORT_BIND
                addr @t0, sst
                a1 = mem64[t0 + SessionState.port_h]
                a2 = mem64[stack + frame.proc_h]
                a3 = ipc.SIG_PROC_TERMINATED
                a4 := pkey
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                mem64[ojob] = jh
                t0 = mem64[stack + frame.ray_c]
                mem64[octl] = t0
                r0 = mem64[stack + frame.proc_h]
                goto .done

            .fail:
                a0 = mem64[stack + frame.proc_h]
                invoke unbind_and_close
                a0 = mem64[stack + frame.pory_w]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.app_w]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.ray_c]
                invoke unbind_and_close
                a0 = mem64[stack + frame.app_c]
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // launch_bare_exe_from_initrd(name_cstr, grant_shell_io) -> ret0 = 1 ok, 0 fail
    // Fallback for bare native binaries in initrd (e.g. terminal.exe if Terminal.app not packed yet)
    align 4
    launch_bare_exe_from_initrd:
        do
            let gname @ abi.s0, want_io @ abi.s1, exec_h @ abi.s2, jh @ abi.s3, app_w @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(gcnt: u64, broker_ch: u64, broker_slot: u64), align 16
                gname := a0
                want_io := a1
                exec_h = 0
                jh = 0
                app_w = 0
                t0 = 0
                mem64[stack + frame.broker_ch] = t0
                mem64[stack + frame.broker_slot] = t0

                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                a2 := gname
                a3 = 1
                invoke load_vmo_from_grd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                movi @a0, 33554432              // 32..128 MiB bounded Job
                a1 = 3
                movi @a2, 134217728
                invoke scale_quota
                a0 := r0
                a1 = 64
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                app_w = mem64[t0 + 8]
                a1 = 0
                invoke register_porygon_client
                if r0 ~= err.OK then
                    addr @t0, chan_ends
                    a0 = mem64[t0 + 0]
                    invoke close_if_nonzero
                    goto .fail
                end

                // Grants: Slot 3 (window), Slot 4 (fonts), Slot 5 (icons), optional Slot 7 (HANDLE_SHELL_IO)
                addr @a0, grants_buf
                a1 := app_w
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = 1
                mem64[stack + frame.gcnt] = t0

                addr @t0, sst
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 4
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.icons_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 5
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                if want_io ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_shell_io]
                    if t0:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_SHELL_IO
                        a2 = 7
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_overseer_ctl]
                    if t0:32 ~= 0 then
                        invoke alloc_shell_broker_chan
                        if r0 ~= 0 then
                            mem64[stack + frame.broker_ch] = r0
                            mem64[stack + frame.broker_slot] = r1
                            a0 = mem64[stack + frame.gcnt]
                            movi @t0, st.HandleGrant.SIZE
                            a0 *= t0
                            addr @t0, grants_buf
                            a0 += t0
                            a1 = mem64[stack + frame.broker_ch]
                            a2 = 9
                            movi @a3, typ.RIGHT_ALL
                            a4 = st.GRANT_MOVE
                            invoke fill_grant
                            t0 = mem64[stack + frame.gcnt]
                            t0 += 1
                            mem64[stack + frame.gcnt] = t0
                        end
                    end
                end

                a0 := jh
                a1 := exec_h
                a2 = mem64[stack + frame.gcnt]
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                app_w = 0
                t0 = 0
                mem64[stack + frame.broker_ch] = t0
                a1 := r0
                a0 := jh
                invoke record_app_job
                a0 := exec_h
                invoke close_if_nonzero
                r0 = 1
                goto .done
            .fail:
                a0 = mem64[stack + frame.broker_ch]
                if a0 ~= 0 then
                    invoke close_if_nonzero
                    t0 = mem64[stack + frame.broker_slot]
                    addr @a1, shell_broker_chans
                    a0 = mem64[a1 + t0 * 8]
                    a2 = 0
                    mem64[a1 + t0 * 8] = a2
                    invoke unbind_and_close
                end
                a0 := app_w
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // sanitize_launch_arg(arg_ptr, arg_len) -> ret0 = 1 valid, 0 malformed
    // Rejects control bytes (< 0x20 or == 0x7F), '\\', and ".." path traversal segments.
    align 4
    sanitize_launch_arg:
        do
            let ptr @ abi.arg0, len @ abi.arg1, idx @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if len == 0 then
                r0 = 1
                ret
            end
            if ptr == 0 then
                r0 = 0
                ret
            end
            if len >u proto.MAX_LAUNCH_ARG then
                r0 = 0
                ret
            end

            idx = 0
            while idx <u len do
                t0 = mem8[ptr + idx]
                if t0 <u 0x20 then
                    r0 = 0
                    ret
                end
                if t0 == 0x7F then
                    r0 = 0
                    ret
                end
                if t0 == '\\' then
                    r0 = 0
                    ret
                end
                if t0 == '.' then
                    t1 := idx
                    t1 += 1
                    if t1 <u len then
                        t0 = mem8[ptr + t1]
                        if t0 == '.' then
                            // Check segment boundary before (idx == 0 or prev == '/')
                            t0 = 0
                            if idx == 0 then
                                t0 = 1
                            else
                                t1 := idx
                                t1 -= 1
                                t1 = mem8[ptr + t1]
                                if t1 == '/' then
                                    t0 = 1
                                end
                            end
                            if t0 ~= 0 then
                                // Check segment boundary after (idx + 2 == len or next == '/')
                                t1 := idx
                                t1 += 2
                                if t1 == len then
                                    r0 = 0
                                    ret
                                end
                                t1 = mem8[ptr + t1]
                                if t1 == '/' then
                                    r0 = 0
                                    ret
                                end
                            end
                        end
                    end
                end
                idx += 1
            end
            r0 = 1
            ret
        end

    // launch_app_bundle(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    align 4
    launch_app_bundle:
        do
            let a2 @ abi.arg2, a3 @ abi.arg3
            a2 = 0
            a3 = 0
            tail_invoke launch_app_bundle_with_arg
        end

    // launch_app_bundle_with_arg(path_ptr, path_len, arg_ptr, arg_len) -> ret0 = 1 ok, 0 fail
    // Loads .app bundle (GeodeFS /Applications/<Name>.app directory bundle, legacy GRD1 file, or initrd fallback),
    // parses app.toml via std/toml.asm, spawns either main.exe (runtime="exe") OR a fresh independent Proc+Job
    // from shared RO milotic.exe (runtime="kahlua"), granting ONLY Slots 3..6 + explicit app.toml Slots 7..9
    // + optional immutable RO "LARG" VmObj at Slot 10 (proto.HANDLE_LAUNCH_ARGS) when arg_len > 0!
    align 4
    launch_app_bundle_with_arg:
        do
            let bundle_vmo @ abi.s0, bundle_va @ abi.s1, bundle_mlen @ abi.s2, exec_h @ abi.s3, jh @ abi.s4, app_w @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rel_len: u64, base_len: u64, b_total: u64, own_exec: u64, gcnt: u64, opt_ch: u64, opt_slot: u64, broker_ch: u64, broker_slot: u64, storage_ch: u64, vol_ch: u64, bundle_ch: u64, bundle_dir_id: u64, bundle_dir_flags: u64, tmp_vmo: u64, arg_ptr: u64, arg_len: u64, launch_arg_vmo: u64, net_ch: u64, audio_ch: u64, binfo: u8[sproto.ObjectInfo.SIZE]), align 16
                bundle_vmo = 0
                bundle_va = 0
                bundle_mlen = 0
                exec_h = 0
                jh = 0
                app_w = 0
                mem64[stack + frame.arg_ptr] = a2
                mem64[stack + frame.arg_len] = a3
                t0 = 0
                mem64[stack + frame.own_exec] = t0
                mem64[stack + frame.opt_ch] = t0
                mem64[stack + frame.broker_ch] = t0
                mem64[stack + frame.broker_slot] = t0
                mem64[stack + frame.storage_ch] = t0
                mem64[stack + frame.vol_ch] = t0
                mem64[stack + frame.bundle_ch] = t0
                mem64[stack + frame.bundle_dir_id] = t0
                mem64[stack + frame.bundle_dir_flags] = t0
                mem64[stack + frame.tmp_vmo] = t0
                mem64[stack + frame.launch_arg_vmo] = t0
                mem64[stack + frame.net_ch] = t0
                mem64[stack + frame.audio_ch] = t0

                // 1. Validate & normalize path -> rel_path_buf ("Applications/Showcase.app") + base_name_buf ("Showcase.app")
                addr @a2, rel_path_buf
                a3 = 128
                addr @a4, base_name_buf
                a5 = 128
                invoke core.normalize_app_path
                if r0 == 0 then
                    goto .fail
                end
                t0 := r0
                movi @t1, 0xFFFFFFFF
                t0 &= t1
                mem64[stack + frame.rel_len] = t0
                t1 := r0
                t1 >>= 32
                mem64[stack + frame.base_len] = t1

                addr @a0, str_launch_pfx
                invoke log_cstr
                addr @a0, rel_path_buf
                a1 = mem64[stack + frame.rel_len]
                invoke log_bytes
                addr @a0, str_nl
                invoke log_cstr

                // 2. Open normalized path on GFS first (supports both macOS-style .app/ directories and legacy GRD1 files)
                addr @t0, sst
                t0:32 = mem32[t0 + SessionState.has_gfs]
                if t0:32 ~= 0 then
                    movi @a0, HANDLE_GFS_ROOT
                    addr @a1, sst
                    a1 += SessionState.fs_port_h
                    a2 = 0
                    addr @a3, rel_path_buf
                    a4 = mem64[stack + frame.rel_len]
                    addr_stack @a5, frame.binfo
                    invoke storage.open_path
                    if r0 == err.OK then
                        addr_stack @t0, frame.binfo
                        t1 = mem16[t0 + sproto.ObjectInfo.kind]
                        if t1 == sproto.OBJECT_KIND_DIRECTORY then
                            a0 = mem64[t0 + sproto.ObjectInfo.object_id]
                            mem64[stack + frame.bundle_dir_id] = a0
                            a1 = mem16[t0 + sproto.ObjectInfo.flags]
                            mem64[stack + frame.bundle_dir_flags] = a1
                            goto .launch_dir_bundle
                        elseif t1 == sproto.OBJECT_KIND_FILE then
                            t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                            if t1 ~= 0 then
                                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                                t1 = 0
                                mem64[stack + frame.tmp_vmo] = t1
                                movi @a0, HANDLE_GFS_ROOT
                                addr @a1, sst
                                a1 += SessionState.fs_port_h
                                addr_stack @a3, frame.tmp_vmo
                                invoke storage.map_file_as_memory
                                if r0 == err.OK then
                                    bundle_vmo = mem64[stack + frame.tmp_vmo]
                                    if bundle_vmo ~= 0 then
                                        goto .launch_grd_bundle
                                    end
                                end
                            end
                        end
                    end
                end

                // Fallback: load legacy GRD1 .app bundle from initrd by basename
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, base_name_buf
                a3 = 0                  // data VMO, not exec!
                invoke load_vmo_from_grd
                if r0 == 0 then
                    goto .fail
                end
                bundle_vmo := r0

            .launch_grd_bundle:
                // Case 2: Legacy GRD1 .app file bundle (map RO, find app.toml, extract entry, pass RO VMO at Slot 6)
                a0 := bundle_vmo
                movi @a1, rt.MAGIC_GRD1
                a2 = st.Grd1Header.SIZE
                a3 = 0
                invoke rt.map_ro_asset_vmo
                if r0 == 0 then
                    goto .fail
                end
                bundle_va := r0
                mem64[stack + frame.b_total] = r1
                bundle_mlen := r1
                bundle_mlen += 4095
                movi @t0, typ.PAGE_MASK
                bundle_mlen &= t0

                a0 := bundle_va
                a1 = mem64[stack + frame.b_total]
                addr @a2, str_app_toml
                a3 = 8
                addr @a4, grd_out_ptr
                addr @a5, grd_out_len
                invoke grd1.find
                if r0 == 0 then
                    goto .fail
                end

                addr @t0, grd_out_ptr
                a0 = mem64[t0]
                addr @t0, grd_out_len
                a1 = mem64[t0]
                addr @a2, manifest_buf
                invoke core.parse_app_manifest
                if r0 == 0 then
                    goto .fail
                end

                addr @t0, manifest_buf
                a0:32 = mem32[t0 + core.AppManifest.runtime]
                if a0:32 == core.RUNTIME_KAHLUA then
                    // Check O(1) for live-updated /System/Services/milotic.exe before spawning Kahlua .app
                    invoke reload_milotic_vmo
                    // Reuse SHARED sealed RO milotic.exe code VmObj — ZERO shared memory/failure domain!
                    addr @t1, sst
                    exec_h = mem64[t1 + SessionState.milotic_vmo]
                    if exec_h == 0 then
                        goto .fail
                    end
                    t1 = 0
                    mem64[stack + frame.own_exec] = t1
                elseif a0:32 == core.RUNTIME_EXE then
                    // Carve & seal native entry (e.g. main.exe) from the .app bundle
                    a0 := bundle_va
                    a1 = mem64[stack + frame.b_total]
                    addr @a2, manifest_buf
                    a2 += core.AppManifest.entry
                    a3 = 1
                    invoke load_vmo_from_grd
                    if r0 == 0 then
                        goto .fail
                    end
                    exec_h := r0
                    t1 = 1
                    mem64[stack + frame.own_exec] = t1
                else
                    goto .fail
                end

                // Unmap bundle from emerald's VmSpace before transferring bundle_vmo to child!
                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 := bundle_va
                a3 := bundle_mlen
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                bundle_va = 0
                bundle_mlen = 0
                goto .spawn_setup

            .launch_dir_bundle:
                // Case 1: Native macOS-style .app/ directory bundle on GFS
                // 3a. Open & parse app.toml inside bundle_dir_id
                a0 = mem64[stack + frame.bundle_dir_id]
                invoke load_manifest_from_dir
                if r0 == 0 then
                    goto .fail
                end

                // 3b. Select executable image VmObj
                addr @t0, manifest_buf
                a0:32 = mem32[t0 + core.AppManifest.runtime]
                if a0:32 == core.RUNTIME_KAHLUA then
                    // Check O(1) for live-updated /System/Services/milotic.exe before spawning Kahlua .app
                    invoke reload_milotic_vmo
                    // Reuse SHARED sealed RO milotic.exe code VmObj — ZERO shared memory/failure domain!
                    addr @t1, sst
                    exec_h = mem64[t1 + SessionState.milotic_vmo]
                    if exec_h == 0 then
                        goto .fail
                    end
                    t1 = 0
                    mem64[stack + frame.own_exec] = t1
                elseif a0:32 == core.RUNTIME_EXE then
                    // Open manifest.entry (e.g. "main.exe") inside bundle_dir_id, copy into fresh W^X sealed VmObj
                    a0 = mem64[stack + frame.bundle_dir_id]
                    addr @t0, manifest_buf
                    a1 := t0
                    a1 += core.AppManifest.entry
                    a2:32 = mem32[t0 + core.AppManifest.entry_len]
                    invoke load_gfs_child_vmo
                    if r0 == 0 then
                        goto .fail
                    end
                    bundle_vmo := r0
                    mem64[stack + frame.b_total] = r1
                    bundle_mlen := r1
                    bundle_mlen += 4095
                    movi @t0, typ.PAGE_MASK
                    bundle_mlen &= t0

                    movi @a0, HANDLE_SELF_SPACE
                    a1 = 0
                    a2 := bundle_vmo
                    a3 = 0
                    a4 := bundle_mlen
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .fail
                    end
                    bundle_va := r0

                    a0 := bundle_va
                    a1 = mem64[stack + frame.b_total]
                    a2 = 1                  // W^X seal as VMO_F_SEALED_EXEC
                    invoke create_vmo_from_bytes
                    exec_h := r0

                    // Unmap & close source file VMO immediately
                    a0 := bundle_vmo
                    a1 := bundle_va
                    a2 := bundle_mlen
                    invoke rt.free_vmo
                    bundle_vmo = 0
                    bundle_va = 0
                    bundle_mlen = 0

                    if exec_h == 0 then
                        goto .fail
                    end
                    t1 = 1
                    mem64[stack + frame.own_exec] = t1
                else
                    goto .fail
                end

                // 3c. Derive scoped Storage Protocol ChannelEnd anchored at bundle_dir_id for Slot 6 (HANDLE_BUNDLE)
                // Immutable system bundles receive READ | ENUMERATE | INSPECT; writable user bundles also get WRITE | FLUSH.
                movi @a3, typ.RIGHT_READ | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                t0 = mem64[stack + frame.bundle_dir_flags]
                t0 &= sproto.OBJECT_INFO_FLAG_READ_ONLY
                if t0 == 0 then
                    movi @t1, typ.RIGHT_WRITE | typ.RIGHT_FLUSH
                    a3 |= t1
                end
                movi @a0, HANDLE_GFS_ROOT
                addr @a1, sst
                a1 += SessionState.fs_port_h
                a2 = mem64[stack + frame.bundle_dir_id]
                invoke storage.derive_root
                if r1 ~= err.OK then
                    goto .fail
                end
                if r0 == 0 then
                    goto .fail
                end
                mem64[stack + frame.bundle_ch] = r0

            .spawn_setup:
                // 6. Create fresh isolated child Job (64..192 MiB quota for multi-window headroom, 128 max handles)
                movi @a0, 67108864
                a1 = 3
                movi @a2, 201326592
                invoke scale_quota
                a0 := r0
                a1 = 128
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                // 7. Create window ChannelEnd pair & register Porygon's end via SHELL_ADD_CLIENT
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                app_w = mem64[t0 + 8]
                a1 = 0
                invoke register_porygon_client
                if r0 ~= err.OK then
                    addr @t0, chan_ends
                    a0 = mem64[t0 + 0]
                    invoke close_if_nonzero
                    goto .fail
                end

                // 8. Build strict least-privilege HandleGrant table (Slots 3..6 + approved Slot 7 & Slot 8 ONLY!)
                //    Slot 3 = HANDLE_WINDOW (GRANT_MOVE)
                //    Slot 4 = HANDLE_FONTS  (GRANT_DUP RO)
                //    Slot 5 = HANDLE_ICONS  (GRANT_DUP RO)
                //    Slot 6 = HANDLE_BUNDLE (GRANT_MOVE: derived Storage ChannelEnd for .app/ dir OR RO VmObj for legacy GRD1)
                addr @a0, grants_buf
                a1 := app_w
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = 1
                mem64[stack + frame.gcnt] = t0

                addr @t0, sst
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 4
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.icons_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 5
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                a0 = mem64[stack + frame.gcnt]
                movi @t0, st.HandleGrant.SIZE
                a0 *= t0
                addr @t0, grants_buf
                a0 += t0
                a1 = mem64[stack + frame.bundle_ch]
                if a1 ~= 0 then
                    a2 = 6
                    movi @a3, typ.RIGHT_ALL
                    a4 = st.GRANT_MOVE
                    invoke fill_grant
                else
                    a1 := bundle_vmo
                    a2 = 6
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = st.GRANT_MOVE
                    invoke fill_grant
                end
                t0 = mem64[stack + frame.gcnt]
                t0 += 1
                mem64[stack + frame.gcnt] = t0

                // Approved optional Slot 7 capability from app.toml permissions
                addr @t0, manifest_buf
                a5:32 = mem32[t0 + core.AppManifest.permissions]

                t1 := a5
                t1 &= core.PERM_CONSOLE_STREAM
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_shell_io]
                    if t0:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_SHELL_IO
                        a2 = 7
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_overseer_ctl]
                    if t0:32 ~= 0 then
                        invoke alloc_shell_broker_chan
                        if r0 ~= 0 then
                            mem64[stack + frame.broker_ch] = r0
                            mem64[stack + frame.broker_slot] = r1
                            a0 = mem64[stack + frame.gcnt]
                            movi @t0, st.HandleGrant.SIZE
                            a0 *= t0
                            addr @t0, grants_buf
                            a0 += t0
                            a1 = mem64[stack + frame.broker_ch]
                            a2 = 9
                            movi @a3, typ.RIGHT_ALL
                            a4 = st.GRANT_MOVE
                            invoke fill_grant
                            t0 = mem64[stack + frame.gcnt]
                            t0 += 1
                            mem64[stack + frame.gcnt] = t0
                        end
                    end
                    goto .check_storage
                end

                t1 := a5
                movi @t0, core.PERM_SYSTEM_SETTINGS | core.PERM_SHELL_CONTROL
                t1 &= t0
                if t1 ~= 0 then
                    invoke alloc_settings_chan
                    if r0 ~= 0 then
                        mem64[stack + frame.opt_ch] = r0
                        mem64[stack + frame.opt_slot] = r1
                        addr @t0, manifest_buf
                        a0:32 = mem32[t0 + core.AppManifest.permissions]
                        addr @t1, settings_perms
                        mem32[t1 + r1 * 4] = a0:32

                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        a1 = mem64[stack + frame.opt_ch]
                        a2 = 7
                        movi @a3, typ.RIGHT_ALL
                        a4 = st.GRANT_MOVE
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0

                        // Push live prefs & display info when PERM_SYSTEM_SETTINGS is granted
                        addr @t0, manifest_buf
                        t1:32 = mem32[t0 + core.AppManifest.permissions]
                        t1 &= core.PERM_SYSTEM_SETTINGS
                        if t1 ~= 0 then
                            // Immediately push current desktop_cfg as SHELL_SET_PREFS so newly spawned
                            // Settings.app / Onboarding.app starts with authoritative live prefs.
                            addr @a0, desktop_cfg
                            addr @a1, tx_msg_buf
                            invoke core.fill_prefs_req
                            t0 = mem64[stack + frame.opt_slot]
                            addr @t1, settings_chans
                            a0 = mem64[t1 + t0 * 8]
                            addr @a1, tx_msg_buf
                            a2 = proto.PrefsRequest.SIZE
                            a3 = 0
                            invoke window.send_raw

                            // Push live keymap_id so newly spawned Settings.app shows the active layout immediately
                            t0 = mem64[stack + frame.opt_slot]
                            addr @t1, settings_chans
                            a0 = mem64[t1 + t0 * 8]
                            a1 = proto.SHELL_SET_KEYMAP
                            a2 = 0
                            addr @t0, desktop_cfg
                            a3:32 = mem32[t0 + core.DesktopConfig.keymap_id]
                            invoke window.send_header

                            // Push cached SHELL_AUDIO_STATE so newly spawned Settings.app gets live audio state
                            addr @t0, sst
                            a3:32 = mem32[t0 + SessionState.audio_present]
                            a3 <<= 16
                            t1:32 = mem32[t0 + SessionState.audio_muted]
                            t1 <<= 8
                            a3 |= t1
                            t1:32 = mem32[t0 + SessionState.audio_vol]
                            a3 |= t1
                            t0 = mem64[stack + frame.opt_slot]
                            addr @t1, settings_chans
                            a0 = mem64[t1 + t0 * 8]
                            a1 = proto.SHELL_AUDIO_STATE
                            a2 = 0
                            invoke window.send_header

                            // Also push cached SHELL_DISPLAY_INFO so Settings.app gets live monitor specs immediately
                            addr @t0, sst
                            t1:32 = mem32[t0 + SessionState.has_display_info]
                            if t1:32 ~= 0 then
                                t0 = mem64[stack + frame.opt_slot]
                                addr @t1, settings_chans
                                a0 = mem64[t1 + t0 * 8]
                                addr @a1, sst
                                a1 += SessionState.display_info
                                a2 = proto.DisplayInfoMsg.SIZE
                                a3 = 0
                                invoke window.send_raw
                            end
                        end
                    end
                end

            .check_storage:
                // Approved canonical Slot 8 (HANDLE_STORAGE): fresh derived ChannelEnd per app (GRANT_MOVE)
                addr @t0, manifest_buf
                t1:32 = mem32[t0 + core.AppManifest.permissions]
                t1 &= core.PERM_STORAGE_FOLDER
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_gfs]
                    if t0:32 ~= 0 then
                        // Only ruby.files (Files.app) gets /Applications [RW]; all other storage_folder apps get /Applications [RO]!
                        r0 = 0
                        addr @t0, manifest_buf
                        t1:32 = mem32[t0 + core.AppManifest.id_len]
                        if t1:32 == 10 then
                            a0 := t0
                            a0 += core.AppManifest.identifier
                            addr @a1, str_app_id_files
                            a2 = 10
                            invoke mem.eq
                        end
                        a0 := r0
                        invoke derive_app_storage_root
                        if r1 == err.OK then
                            if r0 ~= 0 then
                                mem64[stack + frame.storage_ch] = r0
                                a0 = mem64[stack + frame.gcnt]
                                movi @t0, st.HandleGrant.SIZE
                                a0 *= t0
                                addr @t0, grants_buf
                                a0 += t0
                                a1 = mem64[stack + frame.storage_ch]
                                a2 = 8
                                movi @a3, typ.RIGHT_ALL
                                a4 = st.GRANT_MOVE
                                invoke fill_grant
                                t0 = mem64[stack + frame.gcnt]
                                t0 += 1
                                mem64[stack + frame.gcnt] = t0
                            end
                        end
                    end

                    // Optional Slot 11 (HANDLE_VOLUMES): fresh derived /Volumes ChannelEnd (RIGHT_EXEC stripped, GRANT_MOVE)
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_volumes_ctl]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_VOLUMES_CTL
                        addr @a1, sst
                        a1 += SessionState.vol_port_h
                        a2 = 0
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
                        invoke storage.derive_root
                        if r1 == err.OK then
                            if r0 ~= 0 then
                                mem64[stack + frame.vol_ch] = r0
                                a0 = mem64[stack + frame.gcnt]
                                movi @t0, st.HandleGrant.SIZE
                                a0 *= t0
                                addr @t0, grants_buf
                                a0 += t0
                                a1 = mem64[stack + frame.vol_ch]
                                a2 = 11
                                movi @a3, typ.RIGHT_ALL
                                a4 = st.GRANT_MOVE
                                invoke fill_grant
                                t0 = mem64[stack + frame.gcnt]
                                t0 += 1
                                mem64[stack + frame.gcnt] = t0
                            end
                        end
                    end
                end

            .grants_ready:
                // Approved canonical Slot 9 (HANDLE_TELEMETRY): read-only RIGHT_INSPECT ONLY dup!
                addr @t0, manifest_buf
                t1:32 = mem32[t0 + core.AppManifest.permissions]
                t1 &= core.PERM_SYSTEM_TELEMETRY
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_telemetry]
                    if t0:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_TELEMETRY
                        a2 = 9
                        movi @a3, typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                end

                // Optional Slot 10 (proto.HANDLE_LAUNCH_ARGS): immutable RO+NX "LARG" VmObj when arg_len > 0
                a0 = mem64[stack + frame.arg_len]
                a1 = mem64[stack + frame.arg_ptr]
                if a0 ~= 0 then
                    if a1 ~= 0 then
                        if a0 >u proto.MAX_LAUNCH_ARG then
                            a0 = proto.MAX_LAUNCH_ARG
                            mem64[stack + frame.arg_len] = a0
                        end
                        movi @a0, typ.PAGE_SIZE
                        invoke rt.alloc_rw_vmo
                        if r0 == 0 then
                            goto .fail
                        end
                        mem64[stack + frame.launch_arg_vmo] = r1
                        // Write LaunchArgsHeader ("LARG", version=1, flags=0, arg_len)
                        movi @t1, proto.LAUNCH_ARGS_MAGIC
                        mem32[r0 + proto.LaunchArgsHeader.magic] = t1:32
                        t1 = 1
                        mem32[r0 + proto.LaunchArgsHeader.version] = t1:32
                        t1 = 0
                        mem32[r0 + proto.LaunchArgsHeader.flags] = t1:32
                        t1 = mem64[stack + frame.arg_len]
                        mem32[r0 + proto.LaunchArgsHeader.arg_len] = t1:32
                        // Copy arg bytes + trailing NUL
                        mem64[stack + frame.tmp_vmo] = r0     // temporarily hold mapped VA across mem.copy
                        a0 := r0
                        a0 += proto.LaunchArgsHeader.SIZE
                        a1 = mem64[stack + frame.arg_ptr]
                        a2 = mem64[stack + frame.arg_len]
                        invoke mem.copy
                        t0 = mem64[stack + frame.tmp_vmo]
                        t0 += proto.LaunchArgsHeader.SIZE
                        a2 = mem64[stack + frame.arg_len]
                        t1 = 0
                        mem8[t0 + a2] = t1

                        // Unmap from Emerald
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, HANDLE_SELF_SPACE
                        a2 = mem64[stack + frame.tmp_vmo]
                        movi @a3, typ.PAGE_SIZE
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        t0 = 0
                        mem64[stack + frame.tmp_vmo] = t0

                        // Seal permanently RO+NX
                        a0 = sc.SYS_VMOBJ_SEAL_EXEC
                        a1 = mem64[stack + frame.launch_arg_vmo]
                        a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .fail
                        end

                        // Grant to child at Slot 10 (HANDLE_LAUNCH_ARGS) with READ|MAP|INSPECT + GRANT_MOVE
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        a1 = mem64[stack + frame.launch_arg_vmo]
                        a2 = 10
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                        a4 = st.GRANT_MOVE
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                end

                // Optional Slot 12 (HANDLE_NETWORK): attenuated per-app http.exe ChannelEnd (GRANT_MOVE)
                addr @t0, manifest_buf
                a5:32 = mem32[t0 + core.AppManifest.permissions]
                t1 := a5
                movi @t0, core.PERM_NETWORK_CLIENT | core.PERM_NETWORK_LAN
                t1 &= t0
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_http_ctl]
                    if t0:32 ~= 0 then
                        a0 = phttp.CLIENT_FLAG_PUBLIC_ONLY
                        t1 := a5
                        t1 &= core.PERM_NETWORK_LAN
                        if t1 ~= 0 then
                            a0 = phttp.CLIENT_FLAG_ALLOW_LAN
                        end
                        invoke mint_http_client
                        if r0 ~= 0 then
                            mem64[stack + frame.net_ch] = r0
                            a0 = mem64[stack + frame.gcnt]
                            movi @t0, st.HandleGrant.SIZE
                            a0 *= t0
                            addr @t0, grants_buf
                            a0 += t0
                            a1 = mem64[stack + frame.net_ch]
                            a2 = 12
                            movi @a3, typ.RIGHT_ALL
                            a4 = st.GRANT_MOVE
                            invoke fill_grant
                            t0 = mem64[stack + frame.gcnt]
                            t0 += 1
                            mem64[stack + frame.gcnt] = t0
                        end
                    end
                end

                // Optional Slot 13 (HANDLE_AUDIO): attenuated per-app audio.exe ChannelEnd (GRANT_MOVE)
                addr @t0, manifest_buf
                t1:32 = mem32[t0 + core.AppManifest.permissions]
                t1 &= core.PERM_AUDIO_STREAM
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_audio_ctl]
                    if t0:32 ~= 0 then
                        a0 = paud.CLIENT_FLAG_STREAM
                        invoke mint_audio_client
                        if r0 ~= 0 then
                            mem64[stack + frame.audio_ch] = r0
                            a0 = mem64[stack + frame.gcnt]
                            movi @t0, st.HandleGrant.SIZE
                            a0 *= t0
                            addr @t0, grants_buf
                            a0 += t0
                            a1 = mem64[stack + frame.audio_ch]
                            a2 = 13
                            movi @a3, typ.RIGHT_ALL
                            a4 = st.GRANT_MOVE
                            invoke fill_grant
                            t0 = mem64[stack + frame.gcnt]
                            t0 += 1
                            mem64[stack + frame.gcnt] = t0
                        end
                    end
                end

                // Pass diagnostic bundle name into ProcObj.name for Monitor telemetry
                addr @t0, manifest_buf
                t1:32 = mem32[t0 + core.AppManifest.name_len]
                if t1:32 ~= 0 then
                    a0 := t0
                    a0 += core.AppManifest.name
                    addr @a1, spawn_name_ptr
                    mem64[a1] = a0
                    addr @a1, spawn_name_len
                    mem64[a1] = t1
                end

                // 9. Spawn fresh isolated Proc inside its own Job!
                a0 := jh
                a1 := exec_h
                a2 = mem64[stack + frame.gcnt]
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                // Moved handles are now owned by the child!
                app_w = 0
                bundle_vmo = 0
                t0 = 0
                mem64[stack + frame.bundle_ch] = t0
                mem64[stack + frame.opt_ch] = t0
                mem64[stack + frame.broker_ch] = t0
                mem64[stack + frame.storage_ch] = t0
                mem64[stack + frame.vol_ch] = t0
                mem64[stack + frame.launch_arg_vmo] = t0
                mem64[stack + frame.net_ch] = t0
                mem64[stack + frame.audio_ch] = t0

                a1 := r0
                a0 := jh
                invoke record_app_job

                t0 = mem64[stack + frame.own_exec]
                if t0 ~= 0 then
                    a0 := exec_h
                    invoke close_if_nonzero
                end
                r0 = 1
                goto .done

            .fail:
                addr @a0, str_launch_fail
                invoke log_cstr
                a0 = mem64[stack + frame.audio_ch]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.net_ch]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.launch_arg_vmo]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.bundle_ch]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.storage_ch]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.vol_ch]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.opt_ch]
                if a0 ~= 0 then
                    invoke close_if_nonzero
                    t0 = mem64[stack + frame.opt_slot]
                    addr @t1, settings_perms
                    a1 = 0
                    mem32[t1 + t0 * 4] = a1:32
                    addr @t1, settings_chans
                    a0 = mem64[t1 + t0 * 8]
                    mem64[t1 + t0 * 8] = a1
                    invoke unbind_and_close
                end
                a0 = mem64[stack + frame.broker_ch]
                if a0 ~= 0 then
                    invoke close_if_nonzero
                    t0 = mem64[stack + frame.broker_slot]
                    addr @t1, shell_broker_chans
                    a1 = 0
                    a0 = mem64[t1 + t0 * 8]
                    mem64[t1 + t0 * 8] = a1
                    invoke unbind_and_close
                end
                a0 := app_w
                invoke close_if_nonzero
                a0 := bundle_vmo
                a1 := bundle_va
                a2 := bundle_mlen
                invoke rt.free_vmo
                t0 = mem64[stack + frame.own_exec]
                if t0 ~= 0 then
                    a0 := exec_h
                    invoke close_if_nonzero
                end
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // overseer_ctl_rpc(tx_ptr, tx_len, rx_ptr, rx_cap, timeout_ms) -> ret0 = bytes received (0 on timeout/error)
    align 4
    overseer_ctl_rpc:
        do
            let rxp @ abi.s0, rxc @ abi.s1, tmo @ abi.s2, pt @ abi.s3, txp @ abi.s4, txl @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: u8[ipc.PortEvent.SIZE], rxh: u64, deadline: u64), align 16
                txp := a0
                txl := a1
                rxp := a2
                rxc := a3
                tmo := a4
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_overseer_ctl]
                if t1:32 == 0 then
                    r0 = 0
                    goto .done
                end
                pt = mem64[t0 + SessionState.ctl_port_h]
                if pt == 0 then
                    r0 = 0
                    goto .done
                end

                // Non-blockingly drain any stale leftover replies before sending a new synchronous request
                movi @a0, HANDLE_OVERSEER_CTL
                invoke drain_stale_channel

                // Send request on HANDLE_OVERSEER_CTL
                movi @a0, HANDLE_OVERSEER_CTL
                a1 := txp
                a2 := txl
                a3 = 0
                invoke window.send_raw
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // Compute absolute monotonic deadline = now + timeout_ms * 1_000_000
                invoke usys.u_clock_monotonic
                a4 := tmo
                movi @t1, 1000000
                a4 *= t1
                a4 += r0
                mem64[stack + frame.deadline] = a4

            .wait_loop:
                // Wait for SIG_READABLE on ctl_port_h up to deadline
                a0 = sc.SYS_PORT_WAIT
                a1 := pt
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = mem64[stack + frame.deadline]
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

                // Receive reply bytes (loop on ERR_AGAIN if a stale SIG_READABLE PortEvent fired)
                t0 = 0
                mem64[stack + frame.rxh] = t0
                movi @a0, HANDLE_OVERSEER_CTL
                a1 := rxp
                a2 := rxc
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .wait_loop
                end
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    r0 = 0
                    goto .done
                end
                t0 = mem64[stack + frame.rxh]
                if t0 ~= 0 then
                    tmo := r0
                    a0 := t0
                    invoke close_if_nonzero
                    r0 := tmo
                end
            .done:
            end
            ret
        end

    // mint_http_client(flags) -> ret0 = attenuated per-app ChannelEnd handle (0 on timeout/error)
    // Sends synchronous HTTP_OP_OPEN_CLIENT RPC over HANDLE_HTTP_CTL (Slot 11) with a 2000 ms timeout.
    align 4
    mint_http_client:
        do
            let flg @ abi.s0, pt @ abi.s1, seq @ abi.s2, ddl @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(req: u8[phttp.HttpReqHdr.SIZE], resp: u8[phttp.HttpRespHdr.SIZE], ev: u8[ipc.PortEvent.SIZE], rxh: u64), align 16
                flg := a0
                t0 = 0
                mem64[stack + frame.rxh] = t0

                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_http_ctl]
                if t1:32 == 0 then
                    r0 = 0
                    goto .done
                end
                pt = mem64[t0 + SessionState.http_port_h]
                if pt == 0 then
                    r0 = 0
                    goto .done
                end

                // Drain any stale leftover replies (closing any moved handles!) before sending new request
                movi @a0, HANDLE_HTTP_CTL
                invoke drain_stale_channel

                // Monotonic req_id
                addr @t0, sst
                seq:32 = mem32[t0 + SessionState.http_req_seq]
                seq += 1
                mem32[t0 + SessionState.http_req_seq] = seq:32

                // Build HttpReqHdr(HTTP_OP_OPEN_CLIENT)
                addr_stack @t0, frame.req
                movi @t1, phttp.HTTP_MSG_MAGIC
                mem32[t0 + phttp.HttpReqHdr.magic] = t1:32
                t1 = phttp.HTTP_PROTO_VERSION
                mem16[t0 + phttp.HttpReqHdr.version] = t1
                t1 = phttp.HTTP_OP_OPEN_CLIENT
                mem16[t0 + phttp.HttpReqHdr.op] = t1
                mem32[t0 + phttp.HttpReqHdr.req_id] = seq:32
                mem32[t0 + phttp.HttpReqHdr.flags] = flg:32
                t1 = 0
                mem32[t0 + phttp.HttpReqHdr.timeout_ms] = t1:32
                mem16[t0 + phttp.HttpReqHdr.url_len] = t1
                mem16[t0 + phttp.HttpReqHdr.headers_len] = t1
                mem32[t0 + phttp.HttpReqHdr.body_len] = t1:32
                mem32[t0 + phttp.HttpReqHdr.max_body_bytes] = t1:32

                movi @a0, HANDLE_HTTP_CTL
                addr_stack @a1, frame.req
                a2 = phttp.HttpReqHdr.SIZE
                a3 = 0
                invoke window.send_raw
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // Bounded 2000 ms timeout on http_port_h
                invoke usys.u_clock_monotonic
                movi @ddl, 2000000000
                ddl += r0

            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt
                addr_stack @a2, frame.ev
                a3 = 1
                a4 := ddl
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

            .recv_loop:
                t0 = 0
                mem64[stack + frame.rxh] = t0
                movi @a0, HANDLE_HTTP_CTL
                addr_stack @a1, frame.resp
                a2 = phttp.HttpRespHdr.SIZE
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .wait_loop
                end
                if r1 ~= err.OK then
                    goto .fail_close
                end
                if r0 <u phttp.HttpRespHdr.SIZE then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end

                addr_stack @t0, frame.resp
                t1:32 = mem32[t0 + phttp.HttpRespHdr.magic]
                movi @a0, phttp.HTTP_MSG_MAGIC
                if t1:32 ~= a0:32 then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1:32 = mem32[t0 + phttp.HttpRespHdr.req_id]
                if t1:32 ~= seq:32 then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1:32 = mem32[t0 + phttp.HttpRespHdr.err_code]
                if t1:32 ~= 0 then
                    goto .fail_close
                end
                r0 = mem64[stack + frame.rxh]
                goto .done

            .fail_close:
                a0 = mem64[stack + frame.rxh]
                invoke close_if_nonzero
                r0 = 0
            .done:
            end
            ret
        end

    // mint_audio_client(flags) -> ret0 = attenuated per-app ChannelEnd handle (0 on timeout/error)
    // Sends synchronous AUD_OP_OPEN_CLIENT RPC over HANDLE_AUDIO_CTL (Slot 12) with a 2000 ms timeout.
    align 4
    mint_audio_client:
        do
            let flg @ abi.s0, pt @ abi.s1, seq @ abi.s2, ddl @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(req: u8[paud.AudReq.SIZE], resp: u8[paud.AudResp.SIZE], ev: u8[ipc.PortEvent.SIZE], rxh: u64), align 16
                flg := a0
                t0 = 0
                mem64[stack + frame.rxh] = t0

                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_audio_ctl]
                if t1:32 == 0 then
                    r0 = 0
                    goto .done
                end
                pt = mem64[t0 + SessionState.audio_port_h]
                if pt == 0 then
                    r0 = 0
                    goto .done
                end

                // Drain any stale leftover replies (closing any moved handles!) before sending new request
                movi @a0, HANDLE_AUDIO_CTL
                invoke drain_stale_channel

                // Monotonic 64-bit seq
                addr @t0, sst
                seq = mem64[t0 + SessionState.audio_req_seq]
                seq += 1
                mem64[t0 + SessionState.audio_req_seq] = seq

                // Build AudReq(AUD_OP_OPEN_CLIENT)
                addr_stack @t0, frame.req
                movi @t1, paud.AUD_MAGIC
                mem32[t0 + paud.AudReq.magic] = t1:32
                t1 = paud.AUD_PROTO_VERSION
                mem16[t0 + paud.AudReq.version] = t1
                t1 = paud.AUD_OP_OPEN_CLIENT
                mem16[t0 + paud.AudReq.op] = t1
                mem64[t0 + paud.AudReq.seq] = seq
                mem32[t0 + paud.AudReq.arg0] = flg:32
                t1 = 0
                mem32[t0 + paud.AudReq.arg1] = t1:32
                mem32[t0 + paud.AudReq.arg2] = t1:32
                mem32[t0 + paud.AudReq.arg3] = t1:32

                movi @a0, HANDLE_AUDIO_CTL
                addr_stack @a1, frame.req
                a2 = paud.AudReq.SIZE
                a3 = 0
                invoke window.send_raw
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // Bounded 2000 ms timeout on audio_port_h
                invoke usys.u_clock_monotonic
                movi @ddl, 2000000000
                ddl += r0

            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt
                addr_stack @a2, frame.ev
                a3 = 1
                a4 := ddl
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

            .recv_loop:
                t0 = 0
                mem64[stack + frame.rxh] = t0
                movi @a0, HANDLE_AUDIO_CTL
                addr_stack @a1, frame.resp
                a2 = paud.AudResp.SIZE
                addr_stack @a3, frame.rxh
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .wait_loop
                end
                if r1 ~= err.OK then
                    goto .fail_close
                end
                if r0 <u paud.AudResp.SIZE then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end

                addr_stack @t0, frame.resp
                t1:32 = mem32[t0 + paud.AudResp.magic]
                movi @a0, paud.AUD_MAGIC
                if t1:32 ~= a0:32 then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1 = mem64[t0 + paud.AudResp.seq]
                if t1 ~= seq then
                    a0 = mem64[stack + frame.rxh]
                    invoke close_if_nonzero
                    goto .recv_loop
                end
                t1 = smem32[t0 + paud.AudResp.status]
                if t1 ~= err.OK then
                    goto .fail_close
                end
                r0 = mem64[stack + frame.rxh]
                if r0 == 0 then
                    goto .fail_close
                end
                goto .done

            .fail_close:
                a0 = mem64[stack + frame.rxh]
                invoke close_if_nonzero
                r0 = 0
            .done:
            end
            ret
        end

    // query_overseer_user_info() — initializes default user metadata, then queries "user_info" from overseer.exe.
    // Reply format: "user <name>|<display_name>|<role>|<has_pw>|<auto_login>"
    align 4
    query_overseer_user_info:
        do
            let n @ abi.s0, i @ abi.s1, field @ abi.s2, fstart @ abi.s3, flen @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rep: u8[160]), align 16
                // Safe defaults (fresh disk / no overseer reply)
                addr @t0, sst
                t1 = 1
                mem32[t0 + SessionState.user_role] = t1:32
                mem32[t0 + SessionState.user_auto_login] = t1:32
                t1 = 0
                mem32[t0 + SessionState.user_has_pw] = t1:32
                mem32[t0 + SessionState.session_locked] = t1:32
                t1 = 7
                mem32[t0 + SessionState.user_name_len] = t1:32
                t1 = 9
                mem32[t0 + SessionState.user_display_len] = t1:32
                a0 := t0
                a0 += SessionState.user_name
                addr @a1, str_default_user
                a2 = 7
                invoke mem.copy
                addr @a0, sst
                a0 += SessionState.user_display
                addr @a1, str_default_disp
                a2 = 9
                invoke mem.copy

                addr @a0, str_verb_user_info
                a1 = 9
                addr_stack @a2, frame.rep
                a3 = 159
                movi @a4, 250
                invoke overseer_ctl_rpc
                n := r0
                if n <u 6 then
                    goto .done
                end
                // Verify "user " prefix
                addr_stack @t0, frame.rep
                a0 = mem8[t0 + 0]
                if a0 ~= 'u' then
                    goto .done
                end
                a0 = mem8[t0 + 1]
                if a0 ~= 's' then
                    goto .done
                end
                a0 = mem8[t0 + 2]
                if a0 ~= 'e' then
                    goto .done
                end
                a0 = mem8[t0 + 3]
                if a0 ~= 'r' then
                    goto .done
                end
                a0 = mem8[t0 + 4]
                if a0 ~= ' ' then
                    goto .done
                end

                // Parse 5 pipe-delimited fields: 0=name, 1=display_name, 2=role, 3=has_pw, 4=auto_login
                i = 5
                field = 0
                fstart = 5
                while i <=u n do
                    t1 = 0
                    if i == n then
                        t1 = 1
                    else
                        addr_stack @t0, frame.rep
                        a0 = mem8[t0 + i]
                        if a0 == '|' then
                            t1 = 1
                        elseif a0 == 10 then
                            t1 = 1
                        elseif a0 == 13 then
                            t1 = 1
                        end
                    end
                    if t1 ~= 0 then
                        flen := i
                        flen -= fstart
                        if field == 0 then
                            if flen >u 31 then
                                flen = 31
                            end
                            if flen >u 0 then
                                addr @t0, sst
                                mem32[t0 + SessionState.user_name_len] = flen:32
                                a0 := t0
                                a0 += SessionState.user_name
                                addr_stack @a1, frame.rep
                                a1 += fstart
                                a2 := flen
                                invoke mem.copy
                            end
                        elseif field == 1 then
                            if flen >u 63 then
                                flen = 63
                            end
                            if flen >u 0 then
                                addr @t0, sst
                                mem32[t0 + SessionState.user_display_len] = flen:32
                                a0 := t0
                                a0 += SessionState.user_display
                                addr_stack @a1, frame.rep
                                a1 += fstart
                                a2 := flen
                                invoke mem.copy
                            end
                        elseif field == 2 then
                            t1 = 0
                            if flen == 5 then
                                addr_stack @t0, frame.rep
                                a0 = mem8[t0 + fstart]
                                if a0 == 'a' then
                                    t1 = 1
                                end
                            end
                            addr @t0, sst
                            mem32[t0 + SessionState.user_role] = t1:32
                        elseif field == 3 then
                            t1 = 0
                            if flen >=u 1 then
                                addr_stack @t0, frame.rep
                                a0 = mem8[t0 + fstart]
                                if a0 == '1' then
                                    t1 = 1
                                end
                            end
                            addr @t0, sst
                            mem32[t0 + SessionState.user_has_pw] = t1:32
                        elseif field == 4 then
                            t1 = 0
                            if flen >=u 1 then
                                addr_stack @t0, frame.rep
                                a0 = mem8[t0 + fstart]
                                if a0 == '1' then
                                    t1 = 1
                                end
                            end
                            addr @t0, sst
                            mem32[t0 + SessionState.user_auto_login] = t1:32
                        end
                        field += 1
                        fstart := i
                        fstart += 1
                        if field >=u 5 then
                            break
                        end
                    end
                    i += 1
                end
            .done:
            end
            ret
        end

    // send_lock_session_to_porygon(mode) — sends SHELL_LOCK_SESSION (LockSessionRequest) to Porygon.
    // mode: 0 = lock screen, 1 = greeter lock, 2 = configure user/idle metadata without locking.
    align 4
    send_lock_session_to_porygon:
        do
            let mode @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, locals(req: u8[proto.LockSessionRequest.SIZE]), align 16
                mode := a0
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 == 0 then
                    goto .done
                end

                addr_stack @a0, frame.req
                a1 = proto.LockSessionRequest.SIZE
                invoke mem.zero

                addr_stack @t0, frame.req
                t1 = proto.SHELL_LOCK_SESSION
                mem16[t0 + proto.Header.kind] = t1
                t1 = proto.LockSessionRequest.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.aux] = mode:32

                // flags bit0 = passwordless_ok (when user_has_pw == 0)
                addr @a1, sst
                t1:32 = mem32[a1 + SessionState.user_has_pw]
                if t1:32 == 0 then
                    t1 = 1
                else
                    t1 = 0
                end
                mem32[t0 + proto.LockSessionRequest.flags] = t1:32

                // Copy username
                a2:32 = mem32[a1 + SessionState.user_name_len]
                if a2:32 >u 31 then
                    a2 = 31
                end
                mem16[t0 + proto.LockSessionRequest.user_len] = a2
                if a2:32 >u 0 then
                    a0 := t0
                    a0 += proto.LockSessionRequest.username
                    a1 += SessionState.user_name
                    invoke mem.copy
                end

                // Copy display_name
                addr_stack @t0, frame.req
                addr @a1, sst
                a2:32 = mem32[a1 + SessionState.user_display_len]
                if a2:32 >u 63 then
                    a2 = 63
                end
                mem16[t0 + proto.LockSessionRequest.display_len] = a2
                if a2:32 >u 0 then
                    a0 := t0
                    a0 += proto.LockSessionRequest.display_name
                    a1 += SessionState.user_display
                    invoke mem.copy
                end

                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                addr_stack @a1, frame.req
                a2 = proto.LockSessionRequest.SIZE
                a3 = 0
                invoke window.send_raw
            .done:
            end
            ret
        end

    // handle_unlock_attempt() — relays Porygon's UnlockAttemptMsg in rx_msg_buf to overseer "auth <user> <pass>",
    // scrubs all password buffers via mem.secure_zero, and sends SHELL_UNLOCK_RESULT back to Porygon.
    align 4
    handle_unlock_attempt:
        do
            let ulen @ abi.s0, plen @ abi.s1, txlen @ abi.s2, rlen @ abi.s3, ms @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(tx: u8[128], rep: u8[128]), align 16
                addr_stack @a0, frame.tx
                a1 = 128
                invoke mem.zero

                // Prefix "auth "
                addr_stack @a0, frame.tx
                addr @a1, str_verb_auth_pfx
                a2 = 5
                invoke mem.copy
                txlen = 5

                // Username from UnlockAttemptMsg (fallback to sst.user_name if empty)
                addr @t0, rx_msg_buf
                ulen = mem16[t0 + proto.UnlockAttemptMsg.user_len]
                if ulen >u 31 then
                    ulen = 31
                end
                if ulen >u 0 then
                    addr_stack @a0, frame.tx
                    a0 += txlen
                    a1 := t0
                    a1 += proto.UnlockAttemptMsg.username
                    a2 := ulen
                    invoke mem.copy
                    txlen += ulen
                else
                    addr @t1, sst
                    ulen:32 = mem32[t1 + SessionState.user_name_len]
                    if ulen >u 31 then
                        ulen = 31
                    end
                    if ulen >u 0 then
                        addr_stack @a0, frame.tx
                        a0 += txlen
                        a1 := t1
                        a1 += SessionState.user_name
                        a2 := ulen
                        invoke mem.copy
                        txlen += ulen
                    end
                end

                // Space separator
                addr_stack @t0, frame.tx
                t1 = ' '
                mem8[t0 + txlen] = t1
                txlen += 1

                // Password bytes (0..71)
                addr @t0, rx_msg_buf
                plen = mem16[t0 + proto.UnlockAttemptMsg.pass_len]
                if plen >u 71 then
                    plen = 71
                end
                if plen >u 0 then
                    addr_stack @a0, frame.tx
                    a0 += txlen
                    a1 := t0
                    a1 += proto.UnlockAttemptMsg.password
                    a2 := plen
                    invoke mem.copy
                    txlen += plen
                end

                // IMMEDIATELY scrub rx_msg_buf password bytes via mem.secure_zero!
                addr @a0, rx_msg_buf
                a1 = proto.UnlockAttemptMsg.SIZE
                invoke mem.secure_zero

                // Relay to overseer (up to 5000 ms for Argon2id on TCG)
                addr_stack @a0, frame.tx
                a1 := txlen
                addr_stack @a2, frame.rep
                a3 = 127
                movi @a4, 5000
                invoke overseer_ctl_rpc
                rlen := r0

                // IMMEDIATELY scrub stack tx password buffer via mem.secure_zero!
                addr_stack @a0, frame.tx
                a1 = 128
                invoke mem.secure_zero

                // Parse overseer reply: "ok..." -> aux=0, "wait <ms>" -> aux=2 serial=ms, else aux=1
                a2 = 1                  // default: error
                ms = 0
                if rlen >=u 2 then
                    addr_stack @t0, frame.rep
                    a0 = mem8[t0 + 0]
                    a1 = mem8[t0 + 1]
                    if a0 == 'o' then
                        if a1 == 'k' then
                            a2 = 0
                            addr @t1, sst
                            t0 = 0
                            mem32[t1 + SessionState.session_locked] = t0:32
                        end
                    end
                end
                if a2 ~= 0 then
                    if rlen >=u 5 then
                        addr_stack @t0, frame.rep
                        a0 = mem8[t0 + 0]
                        if a0 == 'w' then
                            a0 = mem8[t0 + 1]
                            if a0 == 'a' then
                                a0 = mem8[t0 + 2]
                                if a0 == 'i' then
                                    a0 = mem8[t0 + 3]
                                    if a0 == 't' then
                                        a0 = mem8[t0 + 4]
                                        if a0 == ' ' then
                                            a2 = 2
                                            a3 = 5
                                            while a3 <u rlen do
                                                a0 = mem8[t0 + a3]
                                                if a0 <u '0' then
                                                    break
                                                end
                                                if a0 >u '9' then
                                                    break
                                                end
                                                a0 -= '0'
                                                t1 = 10
                                                ms *= t1
                                                ms += a0
                                                a3 += 1
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

                // Send SHELL_UNLOCK_RESULT(aux=a2, serial=ms) to Porygon
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 ~= 0 then
                    a1 = proto.SHELL_UNLOCK_RESULT
                    // window.send_header(chan_h, kind, serial, aux)
                    a3 := a2
                    a2 := ms
                    invoke window.send_header
                end
            end
            ret
        end

    // handle_user_op(chan_h) — relays SHELL_USER_OP (subop 0..3) from Settings.app to overseer,
    // scrubs all secret buffers immediately, replies with UserOpMsg, and refreshes Porygon lock policy on set_password.
    align 4
    handle_user_op:
        do
            let chan @ abi.s0, subop @ abi.s1, arglen @ abi.s2, txlen @ abi.s3, rlen @ abi.s4, tms @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tx: u8[264], rep: u8[256], msg: u8[proto.UserOpMsg.SIZE]), align 16
                chan := a0

                addr @t0, rx_msg_buf
                subop:32 = mem32[t0 + proto.UserOpMsg.header + proto.Header.aux]
                arglen:32 = mem32[t0 + proto.UserOpMsg.arg_len]

                // Zero reply UserOpMsg upfront
                addr_stack @a0, frame.msg
                movi @a1, proto.UserOpMsg.SIZE
                invoke mem.zero

                addr_stack @t0, frame.msg
                t1 = proto.SHELL_USER_OP
                mem16[t0 + proto.UserOpMsg.header + proto.Header.kind] = t1
                mem32[t0 + proto.UserOpMsg.header + proto.Header.aux] = subop:32

                // Build overseer CTL verb into frame.tx
                txlen = 0
                movi @tms, 1000
                if subop:32 == 0 then
                    addr_stack @a0, frame.tx
                    addr @a1, str_verb_user_info
                    a2 = 9
                    invoke mem.copy
                    txlen = 9
                elseif subop:32 == 1 then
                    if arglen >u 243 then
                        goto .invalid_req
                    end
                    addr_stack @a0, frame.tx
                    addr @a1, str_verb_user_passwd
                    a2 = 12
                    invoke mem.copy
                    if arglen >u 0 then
                        addr_stack @a0, frame.tx
                        a0 += 12
                        addr @a1, rx_msg_buf
                        a1 += proto.UserOpMsg.payload
                        a2 := arglen
                        invoke mem.copy
                    end
                    txlen := arglen
                    txlen += 12
                    movi @tms, 8000
                elseif subop:32 == 2 then
                    if arglen >u 243 then
                        goto .invalid_req
                    end
                    addr_stack @a0, frame.tx
                    addr @a1, str_verb_user_create
                    a2 = 12
                    invoke mem.copy
                    if arglen >u 0 then
                        addr_stack @a0, frame.tx
                        a0 += 12
                        addr @a1, rx_msg_buf
                        a1 += proto.UserOpMsg.payload
                        a2 := arglen
                        invoke mem.copy
                    end
                    txlen := arglen
                    txlen += 12
                    movi @tms, 8000
                elseif subop:32 == 3 then
                    addr_stack @a0, frame.tx
                    addr @a1, str_verb_user_list
                    a2 = 9
                    invoke mem.copy
                    txlen = 9
                else
                    goto .invalid_req
                end

                // Scrub rx_msg_buf immediately before RPC!
                addr @a0, rx_msg_buf
                movi @a1, proto.UserOpMsg.SIZE
                invoke mem.secure_zero

                // Relay to overseer
                addr_stack @a0, frame.tx
                a1 := txlen
                addr_stack @a2, frame.rep
                a3 = 251
                a4 := tms
                invoke overseer_ctl_rpc
                rlen := r0

                // Scrub stack tx buffer immediately after RPC!
                addr_stack @a0, frame.tx
                a1 = 264
                invoke mem.secure_zero

                if rlen >u 251 then
                    rlen = 251
                end

                if subop:32 == 0 then
                    // Expect "user <name>|<display>|<role>|<has_pw>|<auto_login>"
                    a0 = 0
                    if rlen >=u 5 then
                        addr_stack @t0, frame.rep
                        t1 = mem8[t0 + 0]
                        if t1 == 'u' then
                            t1 = mem8[t0 + 4]
                            if t1 == ' ' then
                                a0 = 1
                            end
                        end
                    end
                    if a0 ~= 0 then
                        a2 := rlen
                        a2 -= 5
                        addr_stack @t0, frame.msg
                        t1 = 0
                        mem32[t0 + proto.UserOpMsg.status] = t1:32
                        mem32[t0 + proto.UserOpMsg.arg_len] = a2:32
                        if a2 >u 0 then
                            addr_stack @a0, frame.msg
                            a0 += proto.UserOpMsg.payload
                            addr_stack @a1, frame.rep
                            a1 += 5
                            invoke mem.copy
                        end
                    else
                        addr_stack @t0, frame.msg
                        t1 = 1
                        mem32[t0 + proto.UserOpMsg.status] = t1:32
                    end
                elseif subop:32 == 3 then
                    addr_stack @t0, frame.msg
                    t1 = 0
                    mem32[t0 + proto.UserOpMsg.status] = t1:32
                    mem32[t0 + proto.UserOpMsg.arg_len] = rlen:32
                    if rlen >u 0 then
                        addr_stack @a0, frame.msg
                        a0 += proto.UserOpMsg.payload
                        addr_stack @a1, frame.rep
                        a2 := rlen
                        invoke mem.copy
                    end
                else
                    // subop 1 (set_password) or subop 2 (create_user)
                    a0 = 0
                    if rlen >=u 2 then
                        addr_stack @t0, frame.rep
                        t1 = mem8[t0 + 0]
                        if t1 == 'o' then
                            t1 = mem8[t0 + 1]
                            if t1 == 'k' then
                                a0 = 1
                            end
                        end
                    end
                    if a0 ~= 0 then
                        addr_stack @t0, frame.msg
                        t1 = 0
                        mem32[t0 + proto.UserOpMsg.status] = t1:32
                        t1 = 2
                        mem32[t0 + proto.UserOpMsg.arg_len] = t1:32
                        addr_stack @a0, frame.msg
                        a0 += proto.UserOpMsg.payload
                        addr @a1, str_user_ok
                        a2 = 2
                        invoke mem.copy

                        // On set_password success, refresh SessionState & Porygon lock policy immediately!
                        if subop:32 == 1 then
                            invoke query_overseer_user_info
                            a0 = 2
                            invoke send_lock_session_to_porygon
                        end
                    else
                        // Determine status: 2 if "exists" or "invalid", else 1 ("denied")
                        a1 = 1
                        if rlen >=u 6 then
                            addr_stack @t0, frame.rep
                            t1 = mem8[t0 + 0]
                            if t1 == 'e' then
                                t1 = mem8[t0 + 1]
                                if t1 == 'x' then
                                    a1 = 2
                                end
                            elseif t1 == 'i' then
                                t1 = mem8[t0 + 1]
                                if t1 == 'n' then
                                    a1 = 2
                                end
                            end
                        end
                        addr_stack @t0, frame.msg
                        mem32[t0 + proto.UserOpMsg.status] = a1:32
                        if rlen >u 0 then
                            mem32[t0 + proto.UserOpMsg.arg_len] = rlen:32
                            addr_stack @a0, frame.msg
                            a0 += proto.UserOpMsg.payload
                            addr_stack @a1, frame.rep
                            a2 := rlen
                            invoke mem.copy
                        else
                            t1 = 6
                            mem32[t0 + proto.UserOpMsg.arg_len] = t1:32
                            addr_stack @a0, frame.msg
                            a0 += proto.UserOpMsg.payload
                            addr @a1, str_user_denied
                            a2 = 6
                            invoke mem.copy
                        end
                    end
                end
                goto .send_reply

            .invalid_req:
                addr @a0, rx_msg_buf
                movi @a1, proto.UserOpMsg.SIZE
                invoke mem.secure_zero
                addr_stack @t0, frame.msg
                t1 = 2
                mem32[t0 + proto.UserOpMsg.status] = t1:32
                t1 = 7
                mem32[t0 + proto.UserOpMsg.arg_len] = t1:32
                addr_stack @a0, frame.msg
                a0 += proto.UserOpMsg.payload
                addr @a1, str_user_invalid
                a2 = 7
                invoke mem.copy

            .send_reply:
                a0 := chan
                addr_stack @a1, frame.msg
                movi @a2, proto.UserOpMsg.SIZE
                a3 = 0
                invoke window.send_raw

                addr_stack @a0, frame.rep
                a1 = 256
                invoke mem.secure_zero
                addr_stack @a0, frame.msg
                movi @a1, proto.UserOpMsg.SIZE
                invoke mem.secure_zero
            end
            ret
        end

    // format_screenshot_path(dst_buf: *u8) -> ret0 = path_len
    // Formats "Home/Pictures/Screenshot-YYYYMMDD-HHMMSS.png" via SYS_CLOCK_REALTIME (if RTC >= 2025-01-01 UTC),
    // falling back to monotonic "Home/Pictures/Screenshot-NNN.png".
    align 4
    format_screenshot_path:
        do
            let dst @ abi.s0, yr @ abi.s1, mo @ abi.s2, dy @ abi.s3, hr @ abi.s4, mn @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sec: u64, doe: u64, yoe: u64, era: u64, doy: u64, mp: u64), align 16
                dst := a0
                addr @a1, str_shot_pfx
                a2 = 25
                invoke mem.copy

                invoke usys.u_clock_realtime
                if r1 ~= err.OK then
                    goto .fallback
                end
                a0 := r0
                movi @a1, 1000000000
                invoke math.divide_unsigned_64
                movi @t0, 1735689600                // 2025-01-01 00:00:00 UTC
                if r0 <u t0 then
                    goto .fallback
                end

                // days = unix_sec / 86400; rem = unix_sec - days * 86400
                yr := r0                            // save unix_sec
                a0 := r0
                movi @a1, 86400
                invoke math.divide_unsigned_64
                mo := r0                            // days since 1970-01-01
                t0 := r0
                movi @t1, 86400
                t0 *= t1
                dy := yr
                dy -= t0                            // seconds within day (0..86399)

                // hr = rem / 3600; mn = (rem % 3600) / 60; sec = rem % 60
                a0 := dy
                movi @a1, 3600
                invoke math.divide_unsigned_64
                hr := r0
                t0 := r0
                movi @t1, 3600
                t0 *= t1
                dy -= t0
                a0 := dy
                a1 = 60
                invoke math.divide_unsigned_64
                mn := r0
                t0 := r0
                t1 = 60
                t0 *= t1
                dy -= t0
                mem64[stack + frame.sec] = dy

                // Howard Hinnant civil_from_days(days = mo)
                a0 := mo
                movi @t0, 719468
                a0 += t0                            // z = days + 719468
                dy := a0                            // save z
                movi @a1, 146097
                invoke math.divide_unsigned_64
                mem64[stack + frame.era] = r0
                t0 := r0
                movi @t1, 146097
                t0 *= t1
                a2 := dy
                a2 -= t0                            // doe = z - era * 146097
                mem64[stack + frame.doe] = a2

                // yoe = (doe - doe/1460 + doe/36524 - doe/146096) / 365
                a0 := a2
                movi @a1, 1460
                invoke math.divide_unsigned_64
                yr := r0                            // doe / 1460
                a0 = mem64[stack + frame.doe]
                movi @a1, 36524
                invoke math.divide_unsigned_64
                mo := r0                            // doe / 36524
                a0 = mem64[stack + frame.doe]
                movi @a1, 146096
                invoke math.divide_unsigned_64
                t0 := r0
                a0 = mem64[stack + frame.doe]
                a0 -= yr
                a0 += mo
                a0 -= t0
                movi @a1, 365
                invoke math.divide_unsigned_64
                mem64[stack + frame.yoe] = r0       // yoe

                // y = yoe + era * 400
                t0 = mem64[stack + frame.era]
                movi @t1, 400
                t0 *= t1
                yr := r0
                yr += t0

                // doy = doe - (365 * yoe + (yoe >> 2) - yoe / 100)
                a0 = mem64[stack + frame.yoe]
                a1 = 100
                invoke math.divide_unsigned_64
                t0 = mem64[stack + frame.yoe]
                movi @t1, 365
                t0 *= t1
                t1 = mem64[stack + frame.yoe]
                t1 >>= 2
                t0 += t1
                t0 -= r0
                a0 = mem64[stack + frame.doe]
                a0 -= t0
                mem64[stack + frame.doy] = a0

                // mp = (5 * doy + 2) / 153
                t0 := a0
                t0 <<= 2
                t0 += a0
                t0 += 2
                a0 := t0
                a1 = 153
                invoke math.divide_unsigned_64
                mem64[stack + frame.mp] = r0

                // d = doy - (153 * mp + 2) / 5 + 1
                a0 := r0
                a1 = 153
                a0 *= a1
                a0 += 2
                a1 = 5
                invoke math.divide_unsigned_64
                dy = mem64[stack + frame.doy]
                dy -= r0
                dy += 1

                // m = mp < 10 ? mp + 3 : mp - 9; if m <= 2 then y += 1
                mo = mem64[stack + frame.mp]
                if mo <u 10 then
                    mo += 3
                else
                    mo -= 9
                end
                if mo <=u 2 then
                    yr += 1
                end

                // Write YYYY at dst + 25..28
                a0 := yr
                movi @a1, 1000
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                movi @a2, 1000
                t1 *= a2
                yr -= t1
                t0 += 48
                mem8[dst + 25] = t0

                a0 := yr
                a1 = 100
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 100
                t1 *= a2
                yr -= t1
                t0 += 48
                mem8[dst + 26] = t0

                a0 := yr
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                yr -= t1
                t0 += 48
                mem8[dst + 27] = t0
                yr += 48
                mem8[dst + 28] = yr

                // Write MM at dst + 29..30
                a0 := mo
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                mo -= t1
                t0 += 48
                mem8[dst + 29] = t0
                mo += 48
                mem8[dst + 30] = mo

                // Write DD at dst + 31..32, '-' at +33
                a0 := dy
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                dy -= t1
                t0 += 48
                mem8[dst + 31] = t0
                dy += 48
                mem8[dst + 32] = dy
                t0 = 45                             // '-'
                mem8[dst + 33] = t0

                // Write HH at dst + 34..35
                a0 := hr
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                hr -= t1
                t0 += 48
                mem8[dst + 34] = t0
                hr += 48
                mem8[dst + 35] = hr

                // Write MM at dst + 36..37
                a0 := mn
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                mn -= t1
                t0 += 48
                mem8[dst + 36] = t0
                mn += 48
                mem8[dst + 37] = mn

                // Write SS at dst + 38..39
                dy = mem64[stack + frame.sec]
                a0 := dy
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                dy -= t1
                t0 += 48
                mem8[dst + 38] = t0
                dy += 48
                mem8[dst + 39] = dy

                // Append ".png\0" at dst + 40..44
                a0 := dst
                a0 += 40
                addr @a1, str_shot_ext
                a2 = 5
                invoke mem.copy
                r0 = 44
                goto .done

            .fallback:
                addr @t0, screenshot_seq
                yr = mem64[t0]
                yr += 1
                if yr >u 999 then
                    yr = 1
                end
                mem64[t0] = yr

                a0 := yr
                a1 = 100
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 100
                t1 *= a2
                yr -= t1
                t0 += 48
                mem8[dst + 25] = t0

                a0 := yr
                a1 = 10
                invoke math.divide_unsigned_64
                t0 := r0
                t1 := r0
                a2 = 10
                t1 *= a2
                yr -= t1
                t0 += 48
                mem8[dst + 26] = t0
                yr += 48
                mem8[dst + 27] = yr

                a0 := dst
                a0 += 28
                addr @a1, str_shot_ext
                a2 = 5
                invoke mem.copy
                r0 = 32

            .done:
            end
            ret
        end

    // handle_screenshot_ready(msg_ptr: *const ScreenshotReadyMsg, cap_vmo: u64)
    // Validates capture VmObj, swizzles XRGB8888 -> RGBA8, encodes PNG via std/gfx/png.asm,
    // writes atomically to /Home/Pictures/Screenshot-*.png, sends SHELL_SCREENSHOT_CLIP back to Porygon,
    // and broadcasts SHELL_NOTIFY to Wingull. Always owns & closes cap_vmo and all transient VMOs!
    align 4
    handle_screenshot_ready:
        do
            let w @ abi.s0, h @ abi.s1, stride @ abi.s2, cap_va @ abi.s3, rgba_va @ abi.s4, png_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(cap_vmo: u64, cap_bytes: u64, rgba_vmo: u64, rgba_bytes: u64, scr_vmo: u64, scr_va: u64, scr_bytes: u64, png_vmo: u64, png_cap: u64, png_len: u64, home_oid: u64, fname_len: u64, pscr: u8[png.PngScratch.SIZE], dir_info: u8[sproto.ObjectInfo.SIZE], fname: u8[64], hdr: u8[proto.Header.SIZE], nmsg: u8[proto.NotifyMessage.SIZE]), align 16
                mem64[stack + frame.cap_vmo] = a1
                cap_va = 0
                rgba_va = 0
                png_va = 0
                t0 = 0
                mem64[stack + frame.cap_bytes] = t0
                mem64[stack + frame.rgba_vmo] = t0
                mem64[stack + frame.rgba_bytes] = t0
                mem64[stack + frame.scr_vmo] = t0
                mem64[stack + frame.scr_va] = t0
                mem64[stack + frame.scr_bytes] = t0
                mem64[stack + frame.png_vmo] = t0
                mem64[stack + frame.png_cap] = t0
                mem64[stack + frame.png_len] = t0

                // 1. Validate dimensions & stride
                w:32 = mem32[a0 + proto.ScreenshotReadyMsg.width_px]
                h:32 = mem32[a0 + proto.ScreenshotReadyMsg.height_px]
                stride:32 = mem32[a0 + proto.ScreenshotReadyMsg.stride_bytes]
                if w == 0 then
                    goto .cleanup
                end
                if h == 0 then
                    goto .cleanup
                end
                movi @t0, 7680
                if w >u t0 then
                    goto .cleanup
                end
                movi @t0, 4320
                if h >u t0 then
                    goto .cleanup
                end
                t0 := w
                t0 <<= 2
                if stride <u t0 then
                    goto .cleanup
                end
                movi @t1, 7680 * 4
                if stride >u t1 then
                    goto .cleanup
                end

                // Inspect moved RO capture VmObj (OBJ_VMOBJ + READ | MAP)
                a0 = sc.SYS_HANDLE_INSPECT
                a1 = mem64[stack + frame.cap_vmo]
                if a1 == 0 then
                    goto .cleanup
                end
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                t0 := r0
                t0 &= 0xFFFF
                if t0 ~= typ.OBJ_VMOBJ then
                    goto .cleanup
                end
                r0 >>= 16
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                r0 &= t1
                if r0 ~= t1 then
                    goto .cleanup
                end

                // 2. Map RO capture VmObj (kernel verifies vmo_size >= cap_bytes >= h * stride)
                a4 := h
                a4 *= stride
                a4 += 4095
                movi @t0, typ.PAGE_MASK
                a4 &= t0
                mem64[stack + frame.cap_bytes] = a4

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 = mem64[stack + frame.cap_vmo]
                a3 = 0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                cap_va := r0

                // Allocate & map transient rgba_buf VmObj (W * H * 4, page-aligned)
                a0 := w
                a0 *= h
                a0 <<= 2
                a0 += 4095
                movi @t0, typ.PAGE_MASK
                a0 &= t0
                mem64[stack + frame.rgba_bytes] = a0
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                rgba_va := r0
                mem64[stack + frame.rgba_vmo] = r1

                // Allocate & map transient png_scratch VmObj (8192 + H * (1 + W * 4), page-aligned)
                a0 := w
                a0 <<= 2
                a0 += 1
                a0 *= h
                movi @t0, 8192
                a0 += t0
                a0 += 4095
                movi @t0, typ.PAGE_MASK
                a0 &= t0
                mem64[stack + frame.scr_bytes] = a0
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                mem64[stack + frame.scr_va] = r0
                mem64[stack + frame.scr_vmo] = r1

                // Allocate & map png_out VmObj (max(65536, W*H*4 + W*H/2 + 4096), page-aligned)
                a0 := w
                a0 *= h
                t0 := a0
                t0 >>= 1
                a0 <<= 2
                a0 += t0
                movi @t0, 4096
                a0 += t0
                movi @t0, 65536
                if a0 <u t0 then
                    a0 := t0
                end
                a0 += 4095
                movi @t0, typ.PAGE_MASK
                a0 &= t0
                mem64[stack + frame.png_cap] = a0
                invoke rt.alloc_rw_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                png_va := r0
                mem64[stack + frame.png_vmo] = r1

                // 3. Swizzle XRGB8888 ([B, G, R, X]) -> RGBA8 ([R, G, B, 0xFF]) row-by-row using stride
                a0 = 0                              // y = 0..h-1
                while a0 <u h do
                    a1 := a0
                    a1 *= stride
                    a1 += cap_va                    // src_row

                    a2 := a0
                    a2 *= w
                    a2 <<= 2
                    a2 += rgba_va                   // dst_row

                    a3 = 0                          // x = 0..w-1
                    while a3 <u w do
                        a4:32 = mem32[a1 + a3 * 4]  // 0xXXRRGGBB
                        t0 := a4
                        t0 &= 0xFF
                        t0 <<= 16                   // B << 16
                        t1 := a4
                        movi @a5, 0x0000FF00
                        t1 &= a5                    // G << 8
                        t0 |= t1
                        a4 >>= 16
                        a4 &= 0xFF                  // R
                        t0 |= a4
                        movi @a5, 0xFF000000
                        t0 |= a5                    // 0xFFBBGGRR -> LE bytes [R, G, B, 0xFF]
                        mem32[a2 + a3 * 4] = t0:32
                        a3 += 1
                    end
                    a0 += 1
                end

                // 4. Encode PNG via std/gfx/png.asm
                addr_stack @a5, frame.pscr
                t0 = mem64[stack + frame.scr_va]
                mem64[a5 + png.PngScratch.buf] = t0
                t0 = mem64[stack + frame.scr_bytes]
                mem64[a5 + png.PngScratch.cap] = t0

                a0 := rgba_va
                a1 := w
                a2 := h
                a3 := png_va
                a4 = mem64[stack + frame.png_cap]
                invoke png.encode
                if r1 == 0 then
                    goto .cleanup
                end
                if r0 == 0 then
                    goto .cleanup
                end
                mem64[stack + frame.png_len] = r0

                // 5. Immediately unmap & close raw capture VMO, rgba_buf, and png_scratch
                a0 = mem64[stack + frame.cap_vmo]
                a1 := cap_va
                a2 = mem64[stack + frame.cap_bytes]
                invoke rt.free_vmo
                cap_va = 0
                t0 = 0
                mem64[stack + frame.cap_vmo] = t0

                a0 = mem64[stack + frame.rgba_vmo]
                a1 := rgba_va
                a2 = mem64[stack + frame.rgba_bytes]
                invoke rt.free_vmo
                rgba_va = 0
                t0 = 0
                mem64[stack + frame.rgba_vmo] = t0

                a0 = mem64[stack + frame.scr_vmo]
                a1 = mem64[stack + frame.scr_va]
                a2 = mem64[stack + frame.scr_bytes]
                invoke rt.free_vmo
                t0 = 0
                mem64[stack + frame.scr_va] = t0
                mem64[stack + frame.scr_vmo] = t0

                // 6. Compute wall-clock filename & write atomically to GFS (/Home/Pictures/Screenshot-*.png)
                addr_stack @a0, frame.fname
                invoke format_screenshot_path
                mem64[stack + frame.fname_len] = r0

                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_gfs]
                if t1:32 ~= 0 then
                    // Ensure "Home" exists
                    movi @a0, HANDLE_GFS_ROOT
                    addr @a1, sst
                    a1 += SessionState.fs_port_h
                    a2 = 0
                    addr @a3, str_home_dir
                    a4 = 4
                    addr_stack @a5, frame.dir_info
                    invoke storage.open_path
                    if r0 == err.OK then
                        addr_stack @t0, frame.dir_info
                        t1 = mem64[t0 + sproto.ObjectInfo.object_id]
                        mem64[stack + frame.home_oid] = t1
                    else
                        movi @a0, HANDLE_GFS_ROOT
                        addr @a1, sst
                        a1 += SessionState.fs_port_h
                        a2 = 0
                        a3 = sproto.OBJECT_KIND_DIRECTORY
                        addr @a4, str_home_dir
                        a5 = 4
                        invoke storage.create_object
                        if r1 ~= err.OK then
                            goto .after_save
                        end
                        mem64[stack + frame.home_oid] = r0
                    end

                    // Ensure "Home/Pictures" exists
                    movi @a0, HANDLE_GFS_ROOT
                    addr @a1, sst
                    a1 += SessionState.fs_port_h
                    a2 = 0
                    addr @a3, str_home_pictures
                    a4 = 13
                    addr_stack @a5, frame.dir_info
                    invoke storage.open_path
                    if r0 ~= err.OK then
                        movi @a0, HANDLE_GFS_ROOT
                        addr @a1, sst
                        a1 += SessionState.fs_port_h
                        a2 = mem64[stack + frame.home_oid]
                        a3 = sproto.OBJECT_KIND_DIRECTORY
                        addr @a4, str_pictures_dir
                        a5 = 8
                        invoke storage.create_object
                        if r1 ~= err.OK then
                            movi @t0, err.ERR_EXISTS
                            if r1 ~= t0 then
                                goto .after_save
                            end
                        end
                    end

                    // Atomic MVCC write of encoded PNG to Home/Pictures/Screenshot-*.png
                    movi @a0, HANDLE_GFS_ROOT
                    addr @a1, sst
                    a1 += SessionState.fs_port_h
                    addr_stack @a2, frame.fname
                    a3 = mem64[stack + frame.fname_len]
                    a4 := png_va
                    a5 = mem64[stack + frame.png_len]
                    invoke storage.write_path_atomic
                end

            .after_save:
                // 7. Unmap png_va, seal png_vmo RO, and send SHELL_SCREENSHOT_CLIP + moved RO png_vmo to Porygon
                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 := png_va
                a3 = mem64[stack + frame.png_cap]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                png_va = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 = mem64[stack + frame.png_vmo]
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end

                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 ~= 0 then
                    addr_stack @t0, frame.hdr
                    t1 = proto.SHELL_SCREENSHOT_CLIP
                    mem16[t0 + proto.Header.kind] = t1
                    t1 = 0
                    mem16[t0 + proto.Header.flags] = t1
                    t1 = proto.Header.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    t1 = 0
                    mem32[t0 + proto.Header.serial] = t1:32
                    t1 = mem64[stack + frame.png_len]
                    mem32[t0 + proto.Header.aux] = t1:32

                    addr_stack @a1, frame.hdr
                    a2 = proto.Header.SIZE
                    a3 = mem64[stack + frame.png_vmo]
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                    invoke send_chan_move
                    if r0 == err.OK then
                        t0 = 0
                        mem64[stack + frame.png_vmo] = t0   // moved to Porygon!
                    end
                end

                // 8. Broadcast SHELL_NOTIFY ("Screenshot Saved") to Wingull
                addr @t0, sst
                a0 = mem64[t0 + SessionState.wingull_ctl]
                if a0 ~= 0 then
                    addr_stack @a0, frame.nmsg
                    a1 = proto.NotifyMessage.SIZE
                    invoke mem.zero

                    addr_stack @t0, frame.nmsg
                    t1 = proto.SHELL_NOTIFY
                    mem16[t0 + proto.Header.kind] = t1
                    t1 = proto.NotifyMessage.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    t1 = 1
                    mem32[t0 + proto.NotifyMessage.urgency] = t1:32
                    t1 = 16
                    mem16[t0 + proto.NotifyMessage.title_len] = t1
                    t1 = 35
                    mem16[t0 + proto.NotifyMessage.body_len] = t1
                    t1 = 21
                    mem16[t0 + proto.NotifyMessage.icon_len] = t1

                    a0 := t0
                    a0 += proto.NotifyMessage.title
                    addr @a1, str_shot_title
                    a2 = 16
                    invoke mem.copy

                    addr_stack @a0, frame.nmsg
                    a0 += proto.NotifyMessage.body
                    addr @a1, str_shot_body
                    a2 = 35
                    invoke mem.copy

                    addr_stack @a0, frame.nmsg
                    a0 += proto.NotifyMessage.icon
                    addr @a1, str_shot_icon
                    a2 = 21
                    invoke mem.copy

                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.wingull_ctl]
                    addr_stack @a1, frame.nmsg
                    a2 = proto.NotifyMessage.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

            .cleanup:
                a0 = mem64[stack + frame.cap_vmo]
                a1 := cap_va
                a2 = mem64[stack + frame.cap_bytes]
                invoke rt.free_vmo

                a0 = mem64[stack + frame.rgba_vmo]
                a1 := rgba_va
                a2 = mem64[stack + frame.rgba_bytes]
                invoke rt.free_vmo

                a0 = mem64[stack + frame.scr_vmo]
                a1 = mem64[stack + frame.scr_va]
                a2 = mem64[stack + frame.scr_bytes]
                invoke rt.free_vmo

                a0 = mem64[stack + frame.png_vmo]
                a1 := png_va
                a2 = mem64[stack + frame.png_cap]
                invoke rt.free_vmo
            end
            ret
        end

    // handle_porygon_messages() — forwards SHELL_WINDOW_LIST to Wingull, Pelipper & Settings apps
    align 4
    handle_porygon_messages:
        do
            let blen @ abi.s0, i @ abi.s1, rxh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            .loop:
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 == 0 then
                    goto .done
                end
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
                    a0 := rxh
                    invoke close_if_nonzero
                    goto .loop
                end
                addr @t0, rx_msg_buf
                a0 = mem16[t0 + proto.Header.kind]
                match a0
                when proto.SHELL_WINDOW_LIST then
                    // Cache latest SHELL_WINDOW_LIST for immediate replay on panel crash-recovery respawn
                    movi @t0, ipc.CHAN_MAX_MSG_BYTES
                    if blen <=u t0 then
                        addr @a0, last_window_list_buf
                        addr @a1, rx_msg_buf
                        a2 := blen
                        invoke mem.copy
                        addr @t0, last_window_list_len
                        mem64[t0] = blen
                    end
                    // Keep non-overridden desktop_cfg.scale_q16 synced with Porygon's EDID auto-Retina scale
                    if blen >=u proto.WindowListHeader.SIZE then
                        addr @a1, desktop_cfg
                        a2:32 = mem32[a1 + core.DesktopConfig.scale_explicit]
                        if a2:32 == 0 then
                            addr @t0, rx_msg_buf
                            a2:32 = mem32[t0 + proto.WindowListHeader.scale_q16]
                            movi @a3, 32768
                            if a2:32 >=u a3:32 then
                                movi @a3, 262144
                                if a2:32 <=u a3:32 then
                                    mem32[a1 + core.DesktopConfig.scale_q16] = a2:32
                                end
                            end
                        end
                    end
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.wingull_ctl]
                    if a0 ~= 0 then
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke window.send_raw
                    end
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.pelipper_ctl]
                    if a0 ~= 0 then
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke window.send_raw
                    end
                    i = 0
                    while i <u MAX_SETTINGS_CHANS do
                        addr @t0, settings_chans
                        a0 = mem64[t0 + i * 8]
                        if a0 ~= 0 then
                            addr @a1, rx_msg_buf
                            a2 := blen
                            a3 = 0
                            invoke window.send_raw
                        end
                        i += 1
                    end
                    // Zero-polling O(1) /Applications/ version check on window list/focus transitions
                    a0 = 0
                    invoke maybe_refresh_app_catalog
                when proto.SHELL_ACTIVE_MENU then
                    if blen >=u proto.ActiveMenuHeader.SIZE then
                        movi @t0, ipc.CHAN_MAX_MSG_BYTES
                        if blen <=u t0 then
                            // Cache active menu header/inline bytes & optional RO VmObj for Wingull crash-respawn
                            addr @a0, last_active_menu_buf
                            addr @a1, rx_msg_buf
                            a2 := blen
                            invoke mem.copy
                            addr @t0, sst
                            a0 = mem64[t0 + SessionState.last_menu_vmo]
                            mem64[t0 + SessionState.last_menu_vmo] = rxh
                            mem32[t0 + SessionState.last_menu_hdr_len] = blen:32
                            rxh = 0
                            invoke close_if_nonzero
                            // Forward to Wingull (window.send_raw dups attenuated RO handle if last_menu_vmo != 0)
                            addr @t0, sst
                            a0 = mem64[t0 + SessionState.wingull_ctl]
                            if a0 ~= 0 then
                                addr @a1, last_active_menu_buf
                                a2 := blen
                                a3 = mem64[t0 + SessionState.last_menu_vmo]
                                invoke window.send_raw
                            end
                        end
                    end
                when proto.SHELL_DISPLAY_INFO then
                    if blen >=u proto.DisplayInfoMsg.SIZE then
                        addr @a0, sst
                        a0 += SessionState.display_info
                        addr @a1, rx_msg_buf
                        a2 = proto.DisplayInfoMsg.SIZE
                        invoke mem.copy
                        addr @t0, sst
                        a0 = 1
                        mem32[t0 + SessionState.has_display_info] = a0:32
                        i = 0
                        while i <u MAX_SETTINGS_CHANS do
                            addr @t0, settings_chans
                            a0 = mem64[t0 + i * 8]
                            if a0 ~= 0 then
                                addr @a1, rx_msg_buf
                                a2 = proto.DisplayInfoMsg.SIZE
                                a3 = 0
                                invoke window.send_raw
                            end
                            i += 1
                        end
                    end
                when proto.SHELL_DESKTOP_MENU, proto.SHELL_NOTIFY, proto.SHELL_TOGGLE_LAUNCHER then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.wingull_ctl]
                    if a0 ~= 0 then
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke window.send_raw
                    end
                when proto.SHELL_DOCK_SHORTCUT then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.pelipper_ctl]
                    if a0 ~= 0 then
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke window.send_raw
                    end
                when proto.SHELL_LOCK_SESSION then
                    addr @t0, sst
                    a0 = 1
                    mem32[t0 + SessionState.session_locked] = a0:32
                    a0 = 0
                    invoke send_lock_session_to_porygon
                when proto.SHELL_SET_KEYMAP then
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke handle_set_keymap
                when proto.SHELL_UNLOCK_ATTEMPT then
                    if blen >=u proto.UnlockAttemptMsg.SIZE then
                        invoke handle_unlock_attempt
                    end
                when proto.SHELL_SCREENSHOT_READY then
                    if blen >=u proto.ScreenshotReadyMsg.SIZE then
                        if rxh ~= 0 then
                            addr @a0, rx_msg_buf
                            a1 := rxh
                            rxh = 0                 // ownership transferred to handle_screenshot_ready!
                            invoke handle_screenshot_ready
                        end
                    end
                when proto.SHELL_LOG_OUT then
                    a0 := rxh
                    invoke close_if_nonzero
                    a0 = 2
                    invoke shutdown_session
                    goto .done
                when proto.SHELL_POWER_OFF then
                    a0 := rxh
                    invoke close_if_nonzero
                    a0 = 0
                    invoke shutdown_session
                    goto .done
                end
                a0 := rxh
                invoke close_if_nonzero
                goto .loop
            .done:
            end
            ret
        end

    // shutdown_session(is_reboot) — kills all session child Jobs cleanly & sends "power off" or "reboot" to overseer.exe!
    align 4
    shutdown_session:
        do
            let i @ abi.s0, is_reb @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                is_reb := a0
                addr @a0, str_poweroff
                invoke log_cstr

                // Kill all launched app Jobs
                i = 0
                while i <u MAX_APP_JOBS do
                    addr @t0, app_jobs
                    a1 = mem64[t0 + i * 8]
                    if a1 ~= 0 then
                        a0 = sc.SYS_JOB_KILL
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        addr @t0, app_jobs
                        a0 = mem64[t0 + i * 8]
                        t1 = 0
                        mem64[t0 + i * 8] = t1
                        invoke close_if_nonzero
                    end
                    addr @t0, app_procs
                    a0 = mem64[t0 + i * 8]
                    t1 = 0
                    mem64[t0 + i * 8] = t1
                    invoke close_if_nonzero
                    i += 1
                end

                // Close all active shell broker channels
                i = 0
                while i <u MAX_SHELL_BROKERS do
                    addr @t0, shell_broker_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 ~= 0 then
                        t1 = 0
                        mem64[t0 + i * 8] = t1
                        invoke unbind_and_close
                    end
                    i += 1
                end

                // Tear down remote.exe, Wingull, Pelipper, and Porygon Jobs/Procs/Ctls cleanly
                invoke teardown_remote_service

                addr @a0, sst
                a0 += SessionState.wingull_job
                addr @a1, sst
                a1 += SessionState.wingull_ctl
                addr @a2, sst
                a2 += SessionState.wingull_proc_h
                invoke teardown_service

                addr @a0, sst
                a0 += SessionState.pelipper_job
                addr @a1, sst
                a1 += SessionState.pelipper_ctl
                addr @a2, sst
                a2 += SessionState.pelipper_proc_h
                invoke teardown_service

                addr @a0, sst
                a0 += SessionState.porygon_job
                addr @a1, sst
                a1 += SessionState.porygon_ctl
                addr @a2, sst
                a2 += SessionState.porygon_proc_h
                invoke teardown_service

                // Notify PID 1 overseer.exe with "power off" (0), "reboot" (1), or "logout" (2) over HANDLE_OVERSEER_CTL
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_overseer_ctl]
                if t1:32 ~= 0 then
                    movi @a0, HANDLE_OVERSEER_CTL
                    if is_reb == 2 then
                        addr @a1, str_verb_logout
                        a2 = 6
                    elseif is_reb ~= 0 then
                        addr @a1, str_verb_reboot
                        a2 = 6
                    else
                        addr @a1, str_verb_poff
                        a2 = 9
                    end
                    a3 = 0
                    invoke window.send_raw
                end

                addr @t0, sst
                t1 = 1
                mem32[t0 + SessionState.should_exit] = t1:32
            end
            ret
        end

    // handle_shell_client_channel(chan_h, settings_idx_or_neg1)
    // Drains shell commands from Wingull, Pelipper, or a system_settings app (Klink).
    align 4
    handle_shell_client_channel:
        do
            let chan @ abi.s0, sidx @ abi.s1, blen @ abi.s2, kind @ abi.s3, rxh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fp_len: u64, f_role: u64, new_fvmo: u64), align 16
                chan := a0
                sidx := a1
            .loop:
                a0 := chan
                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    // Peer closed: reclaim dynamic settings channel slot if applicable
                    if sidx >=s 0 then
                        if sidx <u MAX_SETTINGS_CHANS then
                            addr @t0, settings_chans
                            a0 = 0
                            mem64[t0 + sidx * 8] = a0
                            addr @t0, settings_perms
                            mem32[t0 + sidx * 4] = a0:32
                            a0 := chan
                            invoke unbind_and_close
                        end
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

                // Resolve caller capability mask: sidx < 0 => trusted shell (Wingull/Pelipper),
                // sidx >= 0 => app client with settings_perms[sidx].
                a4 = 0
                if sidx >=s 0 then
                    if sidx <u MAX_SETTINGS_CHANS then
                        addr @a3, settings_perms
                        a4:32 = mem32[a3 + sidx * 4]
                    end
                end

                match kind
                when proto.SHELL_LAUNCH_APP then
                    if sidx >=s 0 then
                        a3 := a4
                        movi @a2, core.PERM_SHELL_CONTROL | core.PERM_SYSTEM_SETTINGS
                        a3 &= a2
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.LaunchRequest.SIZE then
                        a0 := t0
                        a0 += proto.LaunchRequest.path
                        a1:32 = mem32[t0 + proto.LaunchRequest.path_len]
                        invoke launch_app_bundle
                        if r0 == 0 then
                            a0 = 1
                            invoke maybe_refresh_app_catalog
                        end
                    end

                when proto.SHELL_LAUNCH_APP_ARGS then
                    if sidx >=s 0 then
                        a3 := a4
                        movi @a2, core.PERM_SHELL_CONTROL | core.PERM_SYSTEM_SETTINGS
                        a3 &= a2
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.LaunchArgsRequest.SIZE then
                        a1 = mem16[t0 + proto.LaunchArgsRequest.path_len]
                        a3 = mem16[t0 + proto.LaunchArgsRequest.arg_len]
                        if a1 >=u 1 then
                            if a1 <=u 63 then
                                if a3 <=u proto.MAX_LAUNCH_ARG then
                                    mem64[stack + frame.fp_len] = a1
                                    mem64[stack + frame.f_role] = a3
                                    a0 := t0
                                    a0 += proto.LaunchArgsRequest.arg
                                    a1 := a3
                                    invoke sanitize_launch_arg
                                    if r0 ~= 0 then
                                        addr @t0, rx_msg_buf
                                        a0 := t0
                                        a0 += proto.LaunchArgsRequest.path
                                        a1 = mem64[stack + frame.fp_len]
                                        a2 := t0
                                        a2 += proto.LaunchArgsRequest.arg
                                        a3 = mem64[stack + frame.f_role]
                                        invoke launch_app_bundle_with_arg
                                    end
                                end
                            end
                        end
                    end

                when proto.SHELL_POWER_OFF then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    a0 := rxh
                    invoke close_if_nonzero
                    a0 = 0
                    invoke shutdown_session
                    goto .done

                when proto.SHELL_REBOOT then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    a0 := rxh
                    invoke close_if_nonzero
                    a0 = 1
                    invoke shutdown_session
                    goto .done

                when proto.SHELL_LOCK_SESSION then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    addr @t0, sst
                    a0 = 1
                    mem32[t0 + SessionState.session_locked] = a0:32
                    a0 = 0
                    invoke send_lock_session_to_porygon

                when proto.SHELL_USER_OP then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            addr @a0, rx_msg_buf
                            movi @a1, proto.UserOpMsg.SIZE
                            invoke mem.secure_zero
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.UserOpMsg.SIZE then
                        a0 := chan
                        invoke handle_user_op
                    else
                        addr @a0, rx_msg_buf
                        movi @a1, proto.UserOpMsg.SIZE
                        invoke mem.secure_zero
                    end

                when proto.SHELL_LOG_OUT then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    a0 := rxh
                    invoke close_if_nonzero
                    a0 = 2
                    invoke shutdown_session
                    goto .done

                when proto.SHELL_PIN_APP then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    if blen >=u proto.LaunchRequest.SIZE then
                        addr @t0, sst
                        a0 = mem64[t0 + SessionState.pelipper_ctl]
                        if a0 ~= 0 then
                            addr @a1, rx_msg_buf
                            a2 := blen
                            a3 = 0
                            invoke window.send_raw
                        end
                    end

                when proto.SHELL_MENU_ACTION then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    if blen >=u proto.Header.SIZE then
                        addr @t0, sst
                        a0 = mem64[t0 + SessionState.porygon_ctl]
                        if a0 ~= 0 then
                            addr @a1, rx_msg_buf
                            a2 := blen
                            a3 = 0
                            invoke window.send_raw
                        end
                    end

                when proto.SHELL_REFRESH_CATALOG then
                    // Trusted shell (Wingull/Pelipper) may pass aux=0|1; apps require STORAGE_FOLDER|SYSTEM_SETTINGS
                    // and are restricted to O(1) change-check (aux=0) so no app can force repeated full rescans.
                    if blen >=u proto.Header.SIZE then
                        if sidx >=s 0 then
                            t0 := a4
                            movi @a1, core.PERM_STORAGE_FOLDER | core.PERM_SYSTEM_SETTINGS
                            t0 &= a1
                            if t0 == 0 then
                                goto .drop_h
                            end
                            a0 = 0
                        else
                            addr @t0, rx_msg_buf
                            a0:32 = mem32[t0 + proto.Header.aux]
                        end
                        invoke maybe_refresh_app_catalog
                    end

                when proto.SHELL_SET_DOCK_PINS then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    if blen >=u proto.DockPinsHeader.SIZE then
                        addr @t0, rx_msg_buf
                        a1:32 = mem32[t0 + proto.Header.aux]
                        a2 := a1
                        a2 += proto.DockPinsHeader.SIZE
                        if a2 <=u blen then
                            a3:32 = mem32[t0 + proto.DockPinsHeader.flags]
                            mem64[stack + frame.fp_len] = a3
                            addr @a0, desktop_cfg
                            a1 := t0
                            a1 += proto.DockPinsHeader.SIZE
                            a2:32 = mem32[t0 + proto.Header.aux]
                            invoke core.set_dock_pins_from_wire
                            a3 = mem64[stack + frame.fp_len]
                            a3 &= proto.DOCK_PINS_FLAG_PERSIST
                            if a3 ~= 0 then
                                invoke persist_desktop_toml
                            end
                        end
                    end

                when proto.SHELL_SET_APPEARANCE then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.AppearanceRequest.SIZE then
                        addr @a0, desktop_cfg
                        addr @a1, rx_msg_buf
                        invoke core.apply_appearance_req
                        // Always forward to Porygon & persist desktop.toml on GFS
                        addr @t0, sst
                        a0 = mem64[t0 + SessionState.porygon_ctl]
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke window.send_raw
                        invoke persist_desktop_toml
                    end

                when proto.SHELL_SET_PREFS then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.PrefsRequest.SIZE then
                        addr @a0, desktop_cfg
                        addr @a1, rx_msg_buf
                        invoke core.apply_prefs_req
                        // Broadcast authoritative desktop_cfg to Porygon, Wingull, Pelipper & open settings apps, then persist
                        invoke send_prefs_to_all
                        invoke persist_desktop_toml
                    end

                when proto.SHELL_SET_KEYMAP then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke handle_set_keymap

                when proto.SHELL_AUDIO_SET then
                    if sidx >=s 0 then
                        a3 := a4
                        movi @a2, core.PERM_SYSTEM_SETTINGS | core.PERM_SHELL_CONTROL
                        a3 &= a2
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke handle_audio_set

                when proto.SHELL_NOTIFY then
                    if sidx >=s 0 then
                        a3 := a4
                        movi @a2, core.PERM_SHELL_CONTROL | core.PERM_SYSTEM_SETTINGS
                        a3 &= a2
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.NotifyMessage.SIZE then
                        addr @t0, sst
                        a0 = mem64[t0 + SessionState.wingull_ctl]
                        if a0 ~= 0 then
                            addr @a1, rx_msg_buf
                            a2 := blen
                            a3 = 0
                            invoke window.send_raw
                        end
                    end

                when proto.SHELL_SET_WALLPAPER then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen <u proto.Header.SIZE then
                        goto .drop_h
                    end
                    addr @t0, rx_msg_buf
                    a3 = mem16[t0 + proto.Header.flags]
                    a3 &= 3
                    if a3 >u 2 then
                        a3 = 0
                    end
                    if blen >u proto.Header.SIZE then
                        addr @a0, desktop_cfg
                        addr @a1, rx_msg_buf
                        a1 += proto.Header.SIZE
                        a2 := blen
                        a2 -= proto.Header.SIZE
                        if a2 >u 128 then
                            a2 = 128
                        end
                        invoke core.set_wallpaper_spec
                        invoke persist_desktop_toml
                    elseif rxh == 0 then
                        addr @a0, desktop_cfg
                        addr @t0, rx_msg_buf
                        a1:32 = mem32[t0 + proto.Header.aux]
                        a2 := a3
                        invoke core.set_wallpaper_spec_from_aux
                        invoke persist_desktop_toml
                    end
                    // Forward clean 16-byte header (preserving flags & aux) + optional RO VmObj handle to Porygon
                    addr @t0, rx_msg_buf
                    a2 = proto.Header.SIZE
                    mem32[t0 + proto.Header.size] = a2:32
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.porygon_ctl]
                    addr @a1, rx_msg_buf
                    a3 := rxh
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    invoke send_chan_move
                    if r0 == err.OK then
                        rxh = 0             // handle moved to Porygon!
                    end

                when proto.SHELL_SET_FONT then
                    if sidx >=s 0 then
                        a3 := a4
                        a3 &= core.PERM_SYSTEM_SETTINGS
                        if a3 == 0 then
                            goto .drop_h
                        end
                    end
                    if blen >=u proto.FontRequest.SIZE then
                        addr @t0, rx_msg_buf
                        a2:32 = mem32[t0 + proto.FontRequest.path_len]
                        if a2:32 <=u 127 then
                            mem64[stack + frame.fp_len] = a2
                            a1:32 = mem32[t0 + proto.FontRequest.role_hint]
                            mem64[stack + frame.f_role] = a1
                            if a2 ~= 0 then
                                addr @a0, font_req_path
                                a1 := t0
                                a1 += proto.FontRequest.path
                                invoke mem.copy
                            end
                            addr @t0, font_req_path
                            a1 = mem64[stack + frame.fp_len]
                            a0 = 0
                            mem8[t0 + a1] = a0

                            addr @a0, font_req_path
                            a1 = mem64[stack + frame.fp_len]
                            a2 = mem64[stack + frame.f_role]
                            invoke load_system_font_from_gfs
                            if r1 ~= 0 then
                                if r0 ~= 0 then
                                    mem64[stack + frame.new_fvmo] = r0
                                    addr @t0, sst
                                    a0 = mem64[t0 + SessionState.fonts_vmo]
                                    a1 = mem64[t0 + SessionState.default_fonts_vmo]
                                    if a0 ~= 0 then
                                        if a0 ~= a1 then
                                            invoke close_if_nonzero
                                        end
                                    end
                                    addr @t0, sst
                                    a0 = mem64[stack + frame.new_fvmo]
                                    mem64[t0 + SessionState.fonts_vmo] = a0

                                    addr @a0, desktop_cfg
                                    addr @a1, font_req_path
                                    a2 = mem64[stack + frame.fp_len]
                                    a3 = mem64[stack + frame.f_role]
                                    invoke core.set_desktop_system_font
                                    invoke persist_desktop_toml
                                    invoke send_font_to_porygon

                                    addr @a0, str_font_ok
                                    invoke log_cstr
                                end
                            else
                                addr @a0, str_font_fail
                                invoke log_cstr
                            end
                        end
                    end

                when proto.SHELL_ACTIVATE_WINDOW, proto.SHELL_MINIMIZE_WINDOW, proto.SHELL_CLOSE_WINDOW, proto.SHELL_SWITCH_WORKSPACE, proto.SHELL_TOGGLE_OVERVIEW then
                    if sidx >=s 0 then
                        goto .drop_h
                    end
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.porygon_ctl]
                    addr @a1, rx_msg_buf
                    a2 := blen
                    a3 = 0
                    invoke window.send_raw
                end

            .drop_h:
                a0 := rxh
                invoke close_if_nonzero
                goto .loop
            .done:
            end
            ret
        end

    // probe_optional_handles()
    align 4
    probe_optional_handles:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, locals(vol_info: u8[sproto.VolumeInfo.SIZE]), align 16
                // Slot 4: HANDLE_INPUT (OBJ_DEVICE)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_INPUT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_DEVICE then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_input] = t1:32
                    end
                end

                // Slot 6: HANDLE_GFS_ROOT (OBJ_CHANNEL_END to storage.exe; verify via get_volume_info)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_GFS_ROOT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_CHANNEL_END then
                        movi @a0, HANDLE_GFS_ROOT
                        addr @a1, sst
                        a1 += SessionState.fs_port_h
                        addr_stack @a2, frame.vol_info
                        invoke storage.get_volume_info
                        if r0 == err.OK then
                            addr @t0, sst
                            t1 = 1
                            mem32[t0 + SessionState.has_gfs] = t1:32
                        end
                    end
                end

                // Slot 15: optional HANDLE_GFS_APP_RO (pre-attenuated /Applications [RO] namespace for general apps)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_GFS_APP_RO
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_CHANNEL_END then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_gfs_app_ro] = t1:32
                    end
                end

                // Slot 7: HANDLE_SHELL_IO (OBJ_BYTE_STREAM)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_SHELL_IO
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_shell_io] = t1:32
                    end
                end

                // Slot 8: HANDLE_OVERSEER_CTL (OBJ_CHANNEL_END)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_OVERSEER_CTL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_CHANNEL_END then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_overseer_ctl] = t1:32
                    end
                end

                // Slot 9: HANDLE_SERIAL (OBJ_BYTE_STREAM)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_SERIAL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_serial] = t1:32
                        r0 >>= 16
                        movi @t1, typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                        r0 &= t1
                        if r0 == t1 then
                            t1 = 1
                            mem32[t0 + SessionState.serial_can_dup] = t1:32
                        end
                    end
                end

                // Slot 10: HANDLE_TELEMETRY (optional read-only DEV_KIND_TELEMETRY)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_TELEMETRY
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_DEVICE then
                        r0 >>= 16
                        movi @t1, typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                        r0 &= t1
                        if r0 == t1 then
                            addr @t0, sst
                            t1 = 1
                            mem32[t0 + SessionState.has_telemetry] = t1:32
                        end
                    end
                end

                // Probe optional Slot 11 (HANDLE_HTTP_CTL — broker ChannelEnd to http.exe)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_HTTP_CTL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_CHANNEL_END then
                        r0 >>= 16
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT
                        r0 &= t1
                        if r0 == t1 then
                            addr @t0, sst
                            t1 = 1
                            mem32[t0 + SessionState.has_http_ctl] = t1:32
                        end
                    end
                end

                // Probe optional Slot 12 (HANDLE_AUDIO_CTL — broker ChannelEnd to audio.exe)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_AUDIO_CTL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_CHANNEL_END then
                        r0 >>= 16
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT
                        r0 &= t1
                        if r0 == t1 then
                            addr @t0, sst
                            t1 = 1
                            mem32[t0 + SessionState.has_audio_ctl] = t1:32
                        end
                    end
                end

                // Probe optional Slot 13 (HANDLE_VOLUMES_CTL — Storage Protocol ChannelEnd to volumes.exe)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_VOLUMES_CTL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_CHANNEL_END then
                        r0 >>= 16
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT
                        r0 &= t1
                        if r0 == t1 then
                            addr @t0, sst
                            t1 = 1
                            mem32[t0 + SessionState.has_volumes_ctl] = t1:32
                        end
                    end
                end

                // Probe optional Slot 14 (HANDLE_NET_LISTEN — listen-capable netd ChannelEnd for remote.exe)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_NET_LISTEN
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_CHANNEL_END then
                        r0 >>= 16
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                        r0 &= t1
                        if r0 == t1 then
                            addr @t0, sst
                            t1 = 1
                            mem32[t0 + SessionState.has_net_listen] = t1:32
                        end
                    end
                end
            end
            ret
        end

    // teardown_remote_service() — revokes HANDLE_REMOTE in Porygon & kills isolated remote.exe Job cleanly
    align 4
    teardown_remote_service:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, locals(hdr: u8[proto.Header.SIZE]), align 16
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                if a0 ~= 0 then
                    addr_stack @t1, frame.hdr
                    a1 = proto.SHELL_SET_REMOTE
                    mem16[t1 + proto.Header.kind] = a1
                    a1 = 0
                    mem16[t1 + proto.Header.flags] = a1
                    a1 = proto.Header.SIZE
                    mem32[t1 + proto.Header.size] = a1:32
                    a1 = 0
                    mem32[t1 + proto.Header.serial] = a1:32
                    mem32[t1 + proto.Header.aux] = a1:32
                    addr_stack @a1, frame.hdr
                    a2 = proto.Header.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                addr @t0, sst
                a0 = mem64[t0 + SessionState.remote_proc_h]
                if a0 ~= 0 then
                    t1 = 0
                    mem64[t0 + SessionState.remote_proc_h] = t1
                    invoke unbind_and_close
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.remote_job]
                if a1 ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.remote_job]
                    t1 = 0
                    mem64[t0 + SessionState.remote_job] = t1
                    invoke close_if_nonzero
                end
            end
            ret
        end

    // spawn_remote_service() -> ret0 = 1 if spawned, 0 if disabled/unavailable/failed
    // Spawns remote.exe in an isolated 32 MiB child Job holding ONLY:
    //   Slot 3 = HANDLE_REMOTE (ChannelEnd to Porygon, registered via SHELL_SET_REMOTE)
    //   Slot 4 = HANDLE_NET    (duplicated from Slot 14 HANDLE_NET_LISTEN)
    //   Slot 5 = HANDLE_REMOTE_CFG (sealed RO RemoteConfigVmo)
    align 4
    spawn_remote_service:
        do
            let exec_h @ abi.s0, jh @ abi.s1, pory_end @ abi.s2, rem_end @ abi.s3, cfg_vmo @ abi.s4, cap_m @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(hdr: u8[proto.Header.SIZE], cfg_va: u64, ph: u64), align 16
                exec_h = 0
                jh = 0
                pory_end = 0
                rem_end = 0
                cfg_vmo = 0
                t0 = 0
                mem64[stack + frame.cfg_va] = t0
                mem64[stack + frame.ph] = t0

                // 1. Fail-closed gate: require Slot 14 HANDLE_NET_LISTEN, live Porygon, and (remote_enabled || remote_dev_mode)
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_net_listen]
                if t1:32 == 0 then
                    goto .fail
                end
                t1 = mem64[t0 + SessionState.porygon_ctl]
                if t1 == 0 then
                    goto .fail
                end
                addr @t0, desktop_cfg
                a0:32 = mem32[t0 + core.DesktopConfig.remote_enabled]
                a1:32 = mem32[t0 + core.DesktopConfig.remote_dev_mode]
                if a0:32 == 0 then
                    if a1:32 == 0 then
                        goto .fail
                    end
                end

                // 2. Load remote.exe from GFS /System/Services/remote.exe or initrd
                addr @a0, str_remote_exe
                a1 = 10
                invoke load_service_vmo_gfs_or_initrd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                // 3. Create isolated 32 MiB child Job (64 handles max)
                movi @a0, 33554432
                a1 = 64
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                // 4. Create HANDLE_REMOTE ChannelEnd pair
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 16
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                pory_end = mem64[t0 + 0]
                rem_end = mem64[t0 + 8]

                // 5. Compute capability mask & send pory_end to Porygon via SHELL_SET_REMOTE
                cap_m = proto.REMOTE_CAP_VIEW | proto.REMOTE_CAP_INPUT | proto.REMOTE_CAP_INSPECT | proto.REMOTE_CAP_CLIPBOARD
                addr @t0, desktop_cfg
                t1:32 = mem32[t0 + core.DesktopConfig.remote_dev_mode]
                if t1:32 ~= 0 then
                    cap_m |= proto.REMOTE_CAP_UNLOCK
                end

                addr_stack @t0, frame.hdr
                t1 = proto.SHELL_SET_REMOTE
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = cap_m:32

                addr @t1, sst
                a0 = mem64[t1 + SessionState.porygon_ctl]
                addr_stack @a1, frame.hdr
                a2 = proto.Header.SIZE
                a3 := pory_end
                movi @a4, typ.RIGHT_ALL
                invoke send_chan_move
                if r0 ~= err.OK then
                    goto .fail
                end
                pory_end = 0                            // moved to Porygon!

                // 6. Create & seal RO RemoteConfigVmo for Slot 5 (HANDLE_REMOTE_CFG)
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, HANDLE_SELF_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                cfg_vmo := r0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := cfg_vmo
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.cfg_va] = r0

                a0 := r0
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                a0 = mem64[stack + frame.cfg_va]
                movi @t1, proto.REMOTE_CFG_MAGIC
                mem32[a0 + proto.RemoteConfigVmo.magic] = t1:32
                t1 = proto.REMOTE_CFG_VERSION
                mem32[a0 + proto.RemoteConfigVmo.version] = t1:32

                addr @t0, desktop_cfg
                a1 = 0
                t1:32 = mem32[t0 + core.DesktopConfig.remote_enabled]
                if t1:32 ~= 0 then
                    a1 |= proto.REMOTE_CFG_ENABLED
                end
                t1:32 = mem32[t0 + core.DesktopConfig.remote_dev_mode]
                if t1:32 ~= 0 then
                    a1 |= proto.REMOTE_CFG_DEV_MODE
                end
                mem32[a0 + proto.RemoteConfigVmo.flags] = a1:32
                t1:32 = mem32[t0 + core.DesktopConfig.remote_port]
                if t1:32 == 0 then
                    movi @t1, 7070
                end
                mem16[a0 + proto.RemoteConfigVmo.port] = t1
                t1 = 0
                mem16[a0 + proto.RemoteConfigVmo.pad] = t1
                mem32[a0 + proto.RemoteConfigVmo.cap_mask] = cap_m:32

                // Unmap from Emerald & seal permanently RO+NX
                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 = mem64[stack + frame.cfg_va]
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.cfg_va] = t0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := cfg_vmo
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 7. Build STRICT least-privilege grants for remote.exe (ONLY Slots 3, 4, 5 — zero GFS/Shell/HW!)
                addr @t0, grants_buf
                // Slot 3: HANDLE_REMOTE (GRANT_MOVE rem_end)
                mem64[t0 + st.HandleGrant.src_handle] = rem_end
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                // Slot 4: HANDLE_NET (GRANT_DUP from Slot 14 HANDLE_NET_LISTEN)
                t0 += st.HandleGrant.SIZE
                movi @t1, HANDLE_NET_LISTEN
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // GRANT_DUP so respawns preserve HANDLE_NET_LISTEN
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                // Slot 5: HANDLE_REMOTE_CFG (GRANT_MOVE sealed RO RemoteConfigVmo)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = cfg_vmo
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, spawn_name_ptr
                addr @t1, str_remote_exe
                mem64[t0] = t1
                addr @t0, spawn_name_len
                t1 = 10
                mem64[t0] = t1

                a0 := jh
                a1 := exec_h
                a2 = 3
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                mem64[stack + frame.ph] = r0
                rem_end = 0                             // moved into remote.exe Slot 3
                cfg_vmo = 0                             // moved into remote.exe Slot 5

                a0 := exec_h
                invoke close_if_nonzero
                exec_h = 0

                // Bind remote_proc_h to master session Port for SIG_PROC_TERMINATED supervision
                a0 = sc.SYS_PORT_BIND
                addr @t0, sst
                a1 = mem64[t0 + SessionState.port_h]
                a2 = mem64[stack + frame.ph]
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = KEY_PROC_REMOTE
                a5 = 0
                invoke usys.u_syscall5

                addr @t0, sst
                mem64[t0 + SessionState.remote_job] = jh
                t1 = mem64[stack + frame.ph]
                mem64[t0 + SessionState.remote_proc_h] = t1
                addr @a0, str_remote_ok
                invoke log_cstr
                r0 = 1
                goto .done

            .fail:
                a0 = mem64[stack + frame.cfg_va]
                if a0 ~= 0 then
                    a2 := a0
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, HANDLE_SELF_SPACE
                    movi @a3, typ.PAGE_SIZE
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                a0 := cfg_vmo
                invoke close_if_nonzero
                a0 := pory_end
                invoke close_if_nonzero
                a0 := rem_end
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // handle_remote_exit() — bounded restart supervisor for isolated remote.exe
    align 4
    handle_remote_exit:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke teardown_remote_service
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.remote_restarts]
                if t1:32 <u MAX_SERVICE_RESTARTS then
                    t1:32 += 1
                    mem32[t0 + SessionState.remote_restarts] = t1:32
                    addr @a0, str_remote_respawn
                    invoke log_cstr
                    invoke spawn_remote_service
                end
            end
            ret
        end

    // spawn_porygon() -> ret0 = 1 ok, 0 fail
    // Loads porygon.exe from /System/Services/porygon.exe (with initrd fallback), spawns in isolated Job,
    // retains porygon_proc_h, and binds both KEY_PORYGON_CTL and KEY_PROC_PORYGON (SIG_PROC_TERMINATED).
    align 4
    spawn_porygon:
        do
            let exec_h @ abi.s0, jh @ abi.s1, ray_ctl @ abi.s2, pory_ctl @ abi.s3, gcnt @ abi.s4, ph @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                exec_h = 0
                jh = 0
                ray_ctl = 0
                pory_ctl = 0
                ph = 0

                addr @a0, str_porygon_exe
                a1 = 11
                invoke load_service_vmo_gfs_or_initrd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                movi @t0, typ.SYSPAGE_VA
                a1 = mem64[t0 + spg.RubySysPage.mem_total_bytes]
                movi @t0, 268435456             // 256 MiB threshold
                if a1 >=u t0 then
                    movi @a0, 100663296         // 96..256 MiB bounded Job for Porygon (>=256 MiB RAM; large PNG decode safe)
                    a1 = 1
                    movi @a2, 268435456
                else
                    movi @a0, 67108864          // 64..256 MiB bounded Job for Porygon on smaller RAM
                    a1 = 1
                    movi @a2, 268435456
                end
                invoke scale_quota
                a0 := r0
                a1 = 128
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 64
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                ray_ctl = mem64[t0 + 0]
                pory_ctl = mem64[t0 + 8]

                // Grants for Porygon:
                //   Slot 3 = HANDLE_DISPLAY (DUP)
                //   Slot 4 = HANDLE_INPUT   (DUP, optional)
                //   Slot 5 = pory_ctl       (MOVE)
                //   Slot 6 = assets_vmo     (DUP RO)
                //   Slot 7 = HANDLE_SERIAL  (DUP WRITE|INSPECT, optional)
                addr @a0, grants_buf
                movi @a1, HANDLE_DISPLAY
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = 0
                invoke fill_grant
                gcnt = 1

                addr @t0, sst
                t0:32 = mem32[t0 + SessionState.has_input]
                if t0:32 ~= 0 then
                    a0 := gcnt
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    movi @a1, HANDLE_INPUT
                    a2 = 4
                    movi @a3, typ.RIGHT_ALL
                    a4 = 0
                    invoke fill_grant
                    gcnt += 1
                end

                a0 := gcnt
                movi @t0, st.HandleGrant.SIZE
                a0 *= t0
                addr @t0, grants_buf
                a0 += t0
                a1 := pory_ctl
                a2 = 5
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                gcnt += 1

                addr @t0, sst
                a1 = mem64[t0 + SessionState.assets_vmo]
                if a1 ~= 0 then
                    a0 := gcnt
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 6
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    gcnt += 1
                end

                addr @t0, sst
                t0:32 = mem32[t0 + SessionState.serial_can_dup]
                if t0:32 ~= 0 then
                    a0 := gcnt
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    movi @a1, HANDLE_SERIAL
                    a2 = 7
                    movi @a3, typ.RIGHT_WRITE | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    gcnt += 1
                end

                addr @t0, spawn_name_ptr
                addr @a0, str_porygon_exe
                mem64[t0] = a0
                addr @t0, spawn_name_len
                a0 = 11
                mem64[t0] = a0
                a0 := jh
                a1 := exec_h
                a2 := gcnt
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                pory_ctl = 0                    // moved into Porygon!
                ph := r0
                a0 := exec_h
                exec_h = 0
                invoke close_if_nonzero

                // Bind Porygon's ShellControl channel to master Port
                addr @t0, sst
                a0 = sc.SYS_PORT_BIND
                a1 = mem64[t0 + SessionState.port_h]
                a2 := ray_ctl
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_PORYGON_CTL
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // Bind Porygon's Proc handle to master Port for SIG_PROC_TERMINATED supervision
                addr @t0, sst
                a0 = sc.SYS_PORT_BIND
                a1 = mem64[t0 + SessionState.port_h]
                a2 := ph
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = KEY_PROC_PORYGON
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                addr @t0, sst
                mem64[t0 + SessionState.porygon_job] = jh
                mem64[t0 + SessionState.porygon_ctl] = ray_ctl
                mem64[t0 + SessionState.porygon_proc_h] = ph
                r0 = 1
                goto .done

            .fail:
                a0 := ph
                invoke unbind_and_close
                a0 := pory_ctl
                invoke close_if_nonzero
                a0 := ray_ctl
                invoke unbind_and_close
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // handle_panel_exit(is_pelipper) — supervises wingull.exe (0) or pelipper.exe (1) exit/crash with bounded retry cap
    align 4
    handle_panel_exit:
        do
            let is_pel @ abi.s0, job_off @ abi.s1, ctl_off @ abi.s2, proc_off @ abi.s3, rst_off @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                is_pel := a0
                if is_pel == 0 then
                    job_off = SessionState.wingull_job
                    ctl_off = SessionState.wingull_ctl
                    proc_off = SessionState.wingull_proc_h
                    rst_off = SessionState.wingull_restarts
                else
                    job_off = SessionState.pelipper_job
                    ctl_off = SessionState.pelipper_ctl
                    proc_off = SessionState.pelipper_proc_h
                    rst_off = SessionState.pelipper_restarts
                end

                // Verify the currently tracked Proc actually exited (ignores stale queued PortEvents)
                addr @t0, sst
                a0 = mem64[t0 + proc_off]
                invoke is_proc_terminated
                if r0 == 0 then
                    goto .done
                end

                // Tear down old Job/Ctl/Proc cleanly (unbinds PortBindRecs & refunds CQ credits)
                addr @t0, sst
                a0 := t0
                a0 += job_off
                a1 := t0
                a1 += ctl_off
                a2 := t0
                a2 += proc_off
                invoke teardown_service

                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.should_exit]
                if t1:32 ~= 0 then
                    goto .done
                end
                t1 = mem64[t0 + SessionState.porygon_ctl]
                if t1 == 0 then
                    goto .done
                end

                // Enforce bounded restart cap so a broken binary never tight-loops CPU
                t1:32 = mem32[t0 + rst_off]
                if t1:32 >=u MAX_SERVICE_RESTARTS then
                    addr @a0, str_panel_cap
                    invoke log_cstr
                    goto .done
                end
                t1:32 += 1
                mem32[t0 + rst_off] = t1:32

                addr @a0, str_panel_respawn
                invoke log_cstr

                if is_pel == 0 then
                    addr @a0, str_wingull_exe
                    a1 = 11
                    a2 = KEY_WINGULL_CTL
                    a3 = KEY_PROC_WINGULL
                else
                    addr @a0, str_pelipper_exe
                    a1 = 12
                    a2 = KEY_PELIPPER_CTL
                    a3 = KEY_PROC_PELIPPER
                end
                addr @t0, sst
                a4 := t0
                a4 += job_off
                a5 := t0
                a5 += ctl_off
                invoke spawn_panel_service
                if r0 ~= 0 then
                    addr @t0, sst
                    mem64[t0 + proc_off] = r0
                    invoke discover_and_push_app_catalog
                    invoke send_prefs_to_all
                    invoke send_keymap_to_all
                    invoke send_audio_state_to_all
                    // Replay cached SHELL_WINDOW_LIST so respawned panel restores dots, workspaces & transparency immediately
                    addr @t0, last_window_list_len
                    a2 = mem64[t0]
                    if a2 >=u proto.Header.SIZE then
                        addr @t0, sst
                        a0 = mem64[t0 + ctl_off]
                        if a0 ~= 0 then
                            addr @a1, last_window_list_buf
                            a3 = 0
                            invoke window.send_raw
                        end
                    end
                    // Replay cached SHELL_ACTIVE_MENU when Wingull respawns
                    if is_pel == 0 then
                        addr @t0, sst
                        a2:32 = mem32[t0 + SessionState.last_menu_hdr_len]
                        if a2 >=u proto.ActiveMenuHeader.SIZE then
                            a0 = mem64[t0 + SessionState.wingull_ctl]
                            if a0 ~= 0 then
                                addr @a1, last_active_menu_buf
                                a3 = mem64[t0 + SessionState.last_menu_vmo]
                                invoke window.send_raw
                            end
                        end
                    end
                end
            .done:
            end
            ret
        end

    // handle_porygon_exit() -> ret0 = 1 if Porygon exited and was handled, 0 if stale event
    // Tears down Porygon + panels cleanly, enforces bounded retry cap, reloads latest binaries from
    // /System/Services/ (with initrd fallback), re-establishes porygon_ctl, and respawns Wingull & Pelipper.
    align 4
    handle_porygon_exit:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_proc_h]
                invoke is_proc_terminated
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

                // Clean up panels first (their old HANDLE_WINDOW channels belonged to the dead compositor), then Porygon
                addr @a0, sst
                a0 += SessionState.wingull_job
                addr @a1, sst
                a1 += SessionState.wingull_ctl
                addr @a2, sst
                a2 += SessionState.wingull_proc_h
                invoke teardown_service

                addr @a0, sst
                a0 += SessionState.pelipper_job
                addr @a1, sst
                a1 += SessionState.pelipper_ctl
                addr @a2, sst
                a2 += SessionState.pelipper_proc_h
                invoke teardown_service

                addr @a0, sst
                a0 += SessionState.porygon_job
                addr @a1, sst
                a1 += SessionState.porygon_ctl
                addr @a2, sst
                a2 += SessionState.porygon_proc_h
                invoke teardown_service

                addr @t0, sst
                t1 = 0
                mem32[t0 + SessionState.has_display_info] = t1:32
                addr @t0, last_window_list_len
                mem64[t0] = t1
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.should_exit]
                if t1:32 ~= 0 then
                    r0 = 1
                    goto .done
                end

                t1:32 = mem32[t0 + SessionState.porygon_restarts]
                if t1:32 >=u MAX_SERVICE_RESTARTS then
                    addr @a0, str_porygon_cap
                    invoke log_cstr
                    addr @t0, sst
                    t1:32 = mem32[t0 + SessionState.session_locked]
                    if t1:32 ~= 0 then
                        addr @a0, str_lock_fail_logout
                        invoke log_cstr
                        a0 = 2
                        invoke shutdown_session
                    end
                    r0 = 1
                    goto .done
                end
                t1:32 += 1
                mem32[t0 + SessionState.porygon_restarts] = t1:32

                addr @a0, str_porygon_respawn
                invoke log_cstr

                invoke spawn_porygon
                if r0 == 0 then
                    addr @a0, str_err_porygon
                    invoke log_cstr
                    addr @t0, sst
                    t1:32 = mem32[t0 + SessionState.session_locked]
                    if t1:32 ~= 0 then
                        a0 = 2
                        invoke shutdown_session
                    end
                    r0 = 1
                    goto .done
                end

                // Fail-closed lock restoration: immediately re-lock respawned Porygon BEFORE spawning panels!
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.session_locked]
                if t1:32 ~= 0 then
                    a0 = 0
                    invoke send_lock_session_to_porygon
                end

                // Respawn Wingull & Pelipper with fresh HANDLE_WINDOW channels registered on the new Porygon
                addr @a0, str_wingull_exe
                a1 = 11
                a2 = KEY_WINGULL_CTL
                a3 = KEY_PROC_WINGULL
                addr @a4, sst
                a4 += SessionState.wingull_job
                addr @a5, sst
                a5 += SessionState.wingull_ctl
                invoke spawn_panel_service
                if r0 ~= 0 then
                    addr @t0, sst
                    mem64[t0 + SessionState.wingull_proc_h] = r0
                end

                addr @a0, str_pelipper_exe
                a1 = 12
                a2 = KEY_PELIPPER_CTL
                a3 = KEY_PROC_PELIPPER
                addr @a4, sst
                a4 += SessionState.pelipper_job
                addr @a5, sst
                a5 += SessionState.pelipper_ctl
                invoke spawn_panel_service
                if r0 ~= 0 then
                    addr @t0, sst
                    mem64[t0 + SessionState.pelipper_proc_h] = r0
                end

                // Respawn remote.exe cleanly if enabled so HANDLE_REMOTE attaches to the new Porygon
                invoke teardown_remote_service
                invoke spawn_remote_service

                // Restore live system font, appearance, app catalog, and preferences onto the fresh compositor + panels
                addr @t0, sst
                a0 = mem64[t0 + SessionState.fonts_vmo]
                a1 = mem64[t0 + SessionState.default_fonts_vmo]
                if a0 ~= 0 then
                    if a0 ~= a1 then
                        invoke send_font_to_porygon
                    end
                end
                invoke send_appearance_to_porygon
                invoke discover_and_push_app_catalog
                invoke send_prefs_to_all
                invoke send_wallpaper_to_porygon
                invoke send_keymap_to_all
                invoke send_audio_state_to_all
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.session_locked]
                if t1:32 == 0 then
                    a0 = 2
                    invoke send_lock_session_to_porygon
                end
                r0 = 1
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
            let ev_cnt @ abi.s0, ev_i @ abi.s1, ev_p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Capture boot entry_arg (bit 0 = --remote-dev), initialize default appearance config, auto-detect Retina & probe handles
            t1 := a0
            t1 &= 1
            addr @t0, sst
            mem32[t0 + SessionState.remote_dev_boot] = t1:32
            addr @a0, desktop_cfg
            invoke core.init_desktop_config
            a0 = sc.SYS_DEV_QUERY
            movi @a1, HANDLE_DISPLAY
            addr @a2, disp_info_buf
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                addr @t0, disp_info_buf
                t1:32 = mem32[t0 + devt.DevInfo.block_bytes]
                movi @a0, 2400
                if t1:32 >=u a0:32 then
                    addr @t0, desktop_cfg
                    movi @t1, 2 * math.SCALE_ONE
                    mem32[t0 + core.DesktopConfig.scale_q16] = t1:32
                end
            end
            invoke probe_optional_handles
            addr @a0, str_boot
            invoke log_cstr

            // 2. Create master session Port + private GFS transaction Port
            a0 = sc.SYS_PORT_CREATE
            movi @a1, HANDLE_SELF_JOB
            a2 = 64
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
            addr @t0, sst
            mem64[t0 + SessionState.port_h] = r0

            a0 = sc.SYS_PORT_CREATE
            movi @a1, HANDLE_SELF_JOB
            a2 = 8
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                addr @t0, sst
                mem64[t0 + SessionState.fs_port_h] = r0
            end

            // Private 1-slot Port bound to HANDLE_OVERSEER_CTL for synchronous user_info / auth RPCs
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.has_overseer_ctl]
            if t1:32 ~= 0 then
                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, sst
                    mem64[t0 + SessionState.ctl_port_h] = r0
                    a1 := r0
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_OVERSEER_CTL
                    a3 = ipc.SIG_READABLE
                    a4 = 1
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.has_http_ctl]
            if t1:32 ~= 0 then
                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, sst
                    mem64[t0 + SessionState.http_port_h] = r0
                    a1 := r0
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_HTTP_CTL
                    a3 = ipc.SIG_READABLE
                    a4 = 1
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.has_audio_ctl]
            if t1:32 ~= 0 then
                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, sst
                    mem64[t0 + SessionState.audio_port_h] = r0
                    a1 := r0
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_AUDIO_CTL
                    a3 = ipc.SIG_READABLE
                    a4 = 1
                    a5 = 0
                    invoke usys.u_syscall5
                    invoke query_audio_state
                end
            end
            invoke query_overseer_user_info

            // 3. Map RO initrd GRD1 (Slot 5)
            movi @a0, HANDLE_INITRD
            movi @a1, rt.MAGIC_GRD1
            a2 = st.Grd1Header.SIZE
            a3 = 0
            invoke rt.map_ro_asset_vmo
            if r0 == 0 then
                addr @a0, str_err_initrd
                invoke log_cstr
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end
            addr @t0, sst
            mem64[t0 + SessionState.initrd_va] = r0
            mem64[t0 + SessionState.initrd_bytes] = r1

            // 4. Carve emerald.grd (or fall back to HANDLE_INITRD for Porygon's HANDLE_ASSETS)
            a0 := r0
            a1 := r1
            addr @a2, str_emerald_grd
            a3 = 0
            invoke load_vmo_from_grd
            if r0 ~= 0 then
                addr @t0, sst
                mem64[t0 + SessionState.assets_vmo] = r0
                t1 = 1
                mem32[t0 + SessionState.assets_owned] = t1:32
                a0 := r0
                movi @a1, rt.MAGIC_GRD1
                a2 = st.Grd1Header.SIZE
                a3 = 0
                invoke rt.map_ro_asset_vmo
                addr @t0, sst
                mem64[t0 + SessionState.assets_va] = r0
                mem64[t0 + SessionState.assets_bytes] = r1
            else
                addr @t0, sst
                movi @t1, HANDLE_INITRD
                mem64[t0 + SessionState.assets_vmo] = t1
            end

            // 5. Prepare shared immutable RO VmObj for fonts.glyf (emerald.grd -> initrd -> GeodeFS)
            ev_cnt = 0                  // temporarily tracks exact default_fonts_len
            addr @t0, sst
            a0 = mem64[t0 + SessionState.assets_va]
            a1 = mem64[t0 + SessionState.assets_bytes]
            addr @a2, str_fonts_glyf
            a3 = 0
            invoke load_vmo_from_grd
            if r0 ~= 0 then
                addr @t0, grd_out_len
                ev_cnt = mem64[t0]
            else
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, str_fonts_glyf
                a3 = 0
                invoke load_vmo_from_grd
                if r0 ~= 0 then
                    addr @t0, grd_out_len
                    ev_cnt = mem64[t0]
                end
            end
            if r0 ~= 0 then
                // Seal carved bundled default_fonts_vmo permanently RO NX (keeps READ|MAP|INSPECT|DUP|TRANSFER)
                ev_i := r0
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := ev_i
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := ev_i
            else
                addr @a0, str_fonts_glyf
                a1 = 10
                invoke load_gfs_file_vmo
                if r0 ~= 0 then
                    ev_cnt := r1
                end
            end
            addr @t0, sst
            mem64[t0 + SessionState.fonts_vmo] = r0
            mem64[t0 + SessionState.default_fonts_vmo] = r0
            mem64[t0 + SessionState.default_fonts_len] = ev_cnt

            // 6. Prepare shared immutable RO VmObj for icons.vpk:
            //    GeodeFS /icons.vpk -> emerald.grd icons.vpk -> emerald.grd core_icons.vpk -> initrd icons.vpk -> initrd core_icons.vpk
            addr @a0, str_icons_vpk
            a1 = 9
            invoke load_gfs_file_vmo
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.assets_va]
                a1 = mem64[t0 + SessionState.assets_bytes]
                addr @a2, str_icons_vpk
                a3 = 0
                invoke load_vmo_from_grd
            end
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.assets_va]
                a1 = mem64[t0 + SessionState.assets_bytes]
                addr @a2, str_core_icons
                a3 = 0
                invoke load_vmo_from_grd
            end
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, str_icons_vpk
                a3 = 0
                invoke load_vmo_from_grd
            end
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, str_core_icons
                a3 = 0
                invoke load_vmo_from_grd
            end
            addr @t0, sst
            mem64[t0 + SessionState.icons_vmo] = r0

            // 7. Prepare shared SEALED executable VmObj for milotic.exe (GeodeFS /System/Services/milotic.exe or initrd fallback)
            invoke reload_milotic_vmo
            addr @t0, sst
            a0 = mem64[t0 + SessionState.milotic_vmo]
            if a0 == 0 then
                addr @a0, str_milotic_exe
                a1 = 11
                invoke load_service_vmo_gfs_or_initrd
                addr @t0, sst
                mem64[t0 + SessionState.milotic_vmo] = r0
            end

            // 8. Spawn Porygon compositor in its own isolated Job
            invoke spawn_porygon
            if r0 == 0 then
                addr @a0, str_err_porygon
                invoke log_cstr
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end

            // Immediately push user metadata (or enter greeter-lock if auto_login == 0 && has_password != 0)
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.user_auto_login]
            a0 = 2
            if t1:32 == 0 then
                t1:32 = mem32[t0 + SessionState.user_has_pw]
                if t1:32 ~= 0 then
                    t1 = 1
                    mem32[t0 + SessionState.session_locked] = t1:32
                    a0 = 1
                end
            end
            invoke send_lock_session_to_porygon

            // 9. Spawn standalone Pantheon shell services (Wingull Top Bar + Pelipper Floating Dock)
            addr @a0, str_wingull_exe
            a1 = 11
            a2 = KEY_WINGULL_CTL
            a3 = KEY_PROC_WINGULL
            addr @a4, sst
            a4 += SessionState.wingull_job
            addr @a5, sst
            a5 += SessionState.wingull_ctl
            invoke spawn_panel_service
            addr @t0, sst
            mem64[t0 + SessionState.wingull_proc_h] = r0

            addr @a0, str_pelipper_exe
            a1 = 12
            a2 = KEY_PELIPPER_CTL
            a3 = KEY_PROC_PELIPPER
            addr @a4, sst
            a4 += SessionState.pelipper_job
            addr @a5, sst
            a5 += SessionState.pelipper_ctl
            invoke spawn_panel_service
            addr @t0, sst
            mem64[t0 + SessionState.pelipper_proc_h] = r0

            // 10. Load /Settings/desktop.toml (if GeodeFS mounted), restore persisted system_font,
            //     push appearance/prefs & discover /Applications/*.app catalog
            invoke load_desktop_toml
            addr @t0, desktop_cfg
            a1:32 = mem32[t0 + core.DesktopConfig.system_font_len]
            if a1:32 ~= 0 then
                a2:32 = mem32[t0 + core.DesktopConfig.system_font_role]
                a0 := t0
                a0 += core.DesktopConfig.system_font
                invoke load_system_font_from_gfs
                if r1 ~= 0 then
                    if r0 ~= 0 then
                        ev_i := r0
                        addr @t0, sst
                        a0 = mem64[t0 + SessionState.fonts_vmo]
                        a1 = mem64[t0 + SessionState.default_fonts_vmo]
                        if a0 ~= 0 then
                            if a0 ~= a1 then
                                invoke close_if_nonzero
                            end
                        end
                        addr @t0, sst
                        mem64[t0 + SessionState.fonts_vmo] = ev_i
                        invoke send_font_to_porygon
                    end
                end
            end
            invoke send_appearance_to_porygon
            invoke discover_and_push_app_catalog
            ev_cnt := r0                    // save has_onboarding_app in ev_cnt temporarily
            if ev_cnt == 0 then
                // Keep default onboarding_complete = 1 when Onboarding.app is not on disk
                addr @t0, desktop_cfg
                t1 = 1
                mem32[t0 + core.DesktopConfig.onboarding_complete] = t1:32
            end
            invoke send_prefs_to_all
            invoke send_wallpaper_to_porygon
            invoke send_keymap_to_all
            invoke send_audio_state_to_all

            // 10b. Apply --remote-dev boot flag & spawn isolated remote.exe if enabled
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.remote_dev_boot]
            if t1:32 ~= 0 then
                addr @t0, desktop_cfg
                mem32[t0 + core.DesktopConfig.remote_dev_mode] = t1:32
            end
            invoke spawn_remote_service

            // 11. Launch Terminal.app (from /Applications/Terminal.app bundle or initrd terminal.exe fallback)
            addr @a0, str_terminal_app
            a1 = 26
            invoke launch_app_bundle
            if r0 == 0 then
                addr @a0, str_terminal_exe
                a1 = 1
                invoke launch_bare_exe_from_initrd
            end

            // Auto-launch Onboarding.app ONLY when /Applications/Onboarding.app exists on GFS AND onboarding_complete == 0
            if ev_cnt ~= 0 then
                addr @t0, desktop_cfg
                t1:32 = mem32[t0 + core.DesktopConfig.onboarding_complete]
                if t1:32 == 0 then
                    addr @a0, str_onboarding_app
                    a1 = 28
                    invoke launch_app_bundle
                end
            end

            addr @a0, str_ready
            invoke log_cstr

            // 12. 0%-Idle-CPU Single-Port Session Event Loop
        .event_loop:
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_clean
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + SessionState.port_h]
            addr @a2, port_evs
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
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.should_exit]
                if t1:32 ~= 0 then
                    break
                end

                ev_p := ev_i
                ev_p <<= 6              // PortEvent.SIZE == 64
                addr @t0, port_evs
                ev_p += t0
                a0 = mem64[ev_p + ipc.PortEvent.user_key]

                if a0 == KEY_PORYGON_CTL then
                    invoke handle_porygon_messages
                elseif a0 == KEY_WINGULL_CTL then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.wingull_ctl]
                    a1 = -1
                    invoke handle_shell_client_channel
                elseif a0 == KEY_PELIPPER_CTL then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.pelipper_ctl]
                    a1 = -1
                    invoke handle_shell_client_channel
                elseif a0 == KEY_PROC_PORYGON then
                    invoke handle_porygon_exit
                    if r0 ~= 0 then
                        // Discard stale events from the dead compositor/panels in this batch
                        break
                    end
                elseif a0 == KEY_PROC_WINGULL then
                    a0 = 0
                    invoke handle_panel_exit
                elseif a0 == KEY_PROC_PELIPPER then
                    a0 = 1
                    invoke handle_panel_exit
                elseif a0 == KEY_PROC_REMOTE then
                    invoke handle_remote_exit
                elseif a0 >=u KEY_SHELL_BROKER_BASE then
                    a0 -= KEY_SHELL_BROKER_BASE
                    if a0 <u MAX_SHELL_BROKERS then
                        invoke handle_shell_broker_channel
                    end
                elseif a0 >=u KEY_SETTINGS_BASE then
                    a1 := a0
                    a1 -= KEY_SETTINGS_BASE
                    if a1 <u MAX_SETTINGS_CHANS then
                        addr @t0, settings_chans
                        a0 = mem64[t0 + a1 * 8]
                        invoke handle_shell_client_channel
                    end
                end
                ev_i += 1
            end
            goto .event_loop

        .exit_clean:
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

    emit mem.text
    emit str.text
    emit usys.text
    emit deflate.text
    emit png.text
    emit toml.text
    emit grd1.text
    emit storage.text
    emit math.text
    emit color.text
    emit window.text
    emit rt.text
    emit core.text
end
