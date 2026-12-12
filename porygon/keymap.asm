// user/emerald/porygon/keymap.asm — Pure 0-Syscall Data-Driven Keymaps & Dead-Key Compose FSM
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.
//
// Supports 7 layouts (US, UK, DE, FR, ES, Dvorak, Colemak), 4 layers (norm, shift, altgr, shift_altgr),
// HID Usage Page 0x07 codes 0x04..0x38 + 0x64 (ISO Non-US), CapsLock alpha-aware toggling,
// and Dead-Key Compose FSM (grave, acute, circumflex, diaeresis, tilde).

import "l0/dev_types.asm" as devt
import "user/lib/emerald/protocol.asm" as proto

// ============================================================================
// Constants
// ============================================================================

KEYMAP_SLOTS    = 54                // 0x04..0x38 (53 slots) + 0x64 (slot 53)
KEYMAP_LAYERS   = 4                 // 0=norm, 1=shift, 2=altgr, 3=shift_altgr
LAYER_BYTES     = 216               // 54 * 4
LAYOUT_BYTES    = 864               // 4 * 216

DEAD_BIT        = 0x80000000
DEAD_CIRCUMFLEX = 0x8000005E        // ^
DEAD_GRAVE      = 0x80000060        // `
DEAD_TILDE      = 0x8000007E        // ~
DEAD_DIAERESIS  = 0x800000A8        // ¨
DEAD_ACUTE      = 0x800000B4        // ´

COMPOSE_COUNT   = 51

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract keymap_badge
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract keymap_translate
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

// ============================================================================
// Executable Implementation
// ============================================================================

region text, align=16

    // keymap_badge(keymap_id: u32) -> (ret0 = ptr, ret1 = len)
    align 4
    keymap_badge:
        do
            let id @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if id >=u proto.KEYMAP_COUNT then
                id = 0
            end
            t1 := id
            t1 <<= 1
            addr @t0, keymap_badges
            r0 := t0
            r0 += t1
            r1 = 2
            ret
        end

    // keymap_translate(keymap_id: u32, hid_code: u32, mods: u32, dead_state_ptr: u64) -> (ret0 = utf32, ret1 = consumed_dead)
    align 4
    keymap_translate:
        do
            let km @ abi.s0, hid @ abi.s1, mods @ abi.s2, dead_ptr @ abi.s3, base_off @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                km := a0
                hid := a1
                mods := a2
                dead_ptr := a3

                hid &= 0xFFFF
                if km >=u proto.KEYMAP_COUNT then
                    km = 0
                end

                // Esc (0x29) or Backspace (0x2A) clears any pending dead key
                if hid == 0x29 then
                    if dead_ptr ~= 0 then
                        t0 = 0
                        mem32[dead_ptr] = t0:32
                    end
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                if hid == 0x2A then
                    if dead_ptr ~= 0 then
                        t0 = 0
                        mem32[dead_ptr] = t0:32
                    end
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // Map HID usage 0x04..0x38 -> slot 0..52, 0x64 -> slot 53
                if hid >=u 0x04 then
                    if hid <=u 0x38 then
                        a4 := hid
                        a4 -= 0x04
                        goto .have_slot
                    end
                end
                if hid == 0x64 then
                    a4 = 53
                    goto .have_slot
                end
                r0 = 0
                r1 = 0
                goto .done

            .have_slot:
                // base_off = &keymap_tables + km * LAYOUT_BYTES + slot * 4
                t0 := km
                t1 = LAYOUT_BYTES
                t0 *= t1
                a4 <<= 2
                t0 += a4
                addr @t1, keymap_tables
                base_off := t1
                base_off += t0

                // Check AltGr (layers 2 / 3) first
                a5 = 0
                t0 := mods
                t0 &= devt.MOD_ALTGR
                if t0 ~= 0 then
                    t1 := mods
                    t1 &= devt.MOD_SHIFT
                    if t1 ~= 0 then
                        a5:32 = mem32[base_off + 648]   // layer 3: shift_altgr (3 * 216)
                    else
                        a5:32 = mem32[base_off + 432]   // layer 2: altgr (2 * 216)
                    end
                    if a5 ~= 0 then
                        goto .have_char
                    end
                    // On US ANSI layout (km == 0), AltGr does not suppress normal output
                    if km ~= 0 then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                end

                // Base layers (0 = norm, 1 = shift) with alpha-aware CapsLock
                a0:32 = mem32[base_off]                 // norm_ch
                a1:32 = mem32[base_off + 216]           // shift_ch

                // Determine if norm_ch is an alpha letter (a..z, ä, ö, ü, ñ)
                a2 = 0
                if a0 >=u 'a' then
                    if a0 <=u 'z' then
                        a2 = 1
                    end
                end
                if a0 == 0xE4 then
                    a2 = 1
                elseif a0 == 0xF6 then
                    a2 = 1
                elseif a0 == 0xFC then
                    a2 = 1
                elseif a0 == 0xF1 then
                    a2 = 1
                end

                t0 := mods
                t0 &= devt.MOD_SHIFT
                if t0 ~= 0 then
                    t0 = 1
                end
                if a2 ~= 0 then
                    t1 := mods
                    t1 &= devt.MOD_CAPS
                    if t1 ~= 0 then
                        t1 = 1
                    end
                    t0 ^= t1
                end

                if t0 ~= 0 then
                    a5 := a1
                else
                    a5 := a0
                end

            .have_char:
                if a5 == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // If Ctrl / Alt / Super is held, or dead_ptr == 0, bypass dead-key FSM
                t0 := mods
                movi @t1, devt.MOD_CTRL | devt.MOD_ALT | devt.MOD_SUPER
                t0 &= t1
                if t0 ~= 0 then
                    movi @t1, DEAD_BIT
                    t0 := a5
                    t0 &= t1
                    if t0 ~= 0 then
                        r0 = 0
                    else
                        r0 := a5
                    end
                    r1 = 0
                    goto .done
                end
                if dead_ptr == 0 then
                    movi @t1, DEAD_BIT
                    t0 := a5
                    t0 &= t1
                    if t0 ~= 0 then
                        r0 = 0
                    else
                        r0 := a5
                    end
                    r1 = 0
                    goto .done
                end

                // Dead-key compose FSM
                a0:32 = mem32[dead_ptr]                 // pending dead key
                movi @t1, DEAD_BIT
                if a0 == 0 then
                    t0 := a5
                    t0 &= t1
                    if t0 ~= 0 then
                        // Latch dead key
                        mem32[dead_ptr] = a5:32
                        r0 = 0
                        r1 = 1
                        goto .done
                    end
                    r0 := a5
                    r1 = 0
                    goto .done
                end

                // Pending dead key exists -> clear it first
                t0 = 0
                mem32[dead_ptr] = t0:32

                // dead + space OR dead + same dead -> standalone accent
                if a5 == 0x20 then
                    movi @t0, 0x7FFFFFFF
                    r0 := a0
                    r0 &= t0
                    r1 = 1
                    goto .done
                end
                if a5 == a0 then
                    movi @t0, 0x7FFFFFFF
                    r0 := a0
                    r0 &= t0
                    r1 = 1
                    goto .done
                end

                // dead + different dead -> latch new dead key
                t0 := a5
                t0 &= t1
                if t0 ~= 0 then
                    mem32[dead_ptr] = a5:32
                    r0 = 0
                    r1 = 1
                    goto .done
                end

                // Binary search compose_table for key = (pending << 32) | ch
                a1 := a0
                a1 <<= 32
                a1 |= a5                                // target_key in a1
                a2 = 0                                  // lo
                a3 = COMPOSE_COUNT                      // hi
                addr @a4, compose_table
                while a2 <u a3 do
                    t0 := a2
                    t0 += a3
                    t0 >>= 1                            // mid
                    t1 := t0
                    t1 <<= 4                            // mid * 16
                    t1 += a4
                    r0 = mem64[t1]                      // entry.key
                    if r0 == a1 then
                        r0:32 = mem32[t1 + 8]           // entry.composed
                        r1 = 1
                        goto .done
                    elseif r0 <u a1 then
                        a2 := t0
                        a2 += 1
                    else
                        a3 := t0
                    end
                end

                // No compose pair matched -> emit base char, dead consumed
                r0 := a5
                r1 = 1
            .done:
            end
            ret
        end

end

// ============================================================================
// Read-Only Data: Badges, Compose Table & 7x4x54 Keymap Tables
// ============================================================================

region rodata, align=8

    keymap_badges:
        byte "USUKDEFRESDVCM"

    // Sorted ascending by key = (dead << 32) | base. Each entry is 16 bytes: qword key, dword composed, dword 0.
    align 8
    compose_table:
        // DEAD_CIRCUMFLEX (0x8000005E)
        qword (DEAD_CIRCUMFLEX << 32) | 'A'
        dword 0x00C2, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'E'
        dword 0x00CA, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'I'
        dword 0x00CE, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'O'
        dword 0x00D4, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'U'
        dword 0x00DB, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'a'
        dword 0x00E2, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'e'
        dword 0x00EA, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'i'
        dword 0x00EE, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'o'
        dword 0x00F4, 0
        qword (DEAD_CIRCUMFLEX << 32) | 'u'
        dword 0x00FB, 0

        // DEAD_GRAVE (0x80000060)
        qword (DEAD_GRAVE << 32) | 'A'
        dword 0x00C0, 0
        qword (DEAD_GRAVE << 32) | 'E'
        dword 0x00C8, 0
        qword (DEAD_GRAVE << 32) | 'I'
        dword 0x00CC, 0
        qword (DEAD_GRAVE << 32) | 'O'
        dword 0x00D2, 0
        qword (DEAD_GRAVE << 32) | 'U'
        dword 0x00D9, 0
        qword (DEAD_GRAVE << 32) | 'a'
        dword 0x00E0, 0
        qword (DEAD_GRAVE << 32) | 'e'
        dword 0x00E8, 0
        qword (DEAD_GRAVE << 32) | 'i'
        dword 0x00EC, 0
        qword (DEAD_GRAVE << 32) | 'o'
        dword 0x00F2, 0
        qword (DEAD_GRAVE << 32) | 'u'
        dword 0x00F9, 0

        // DEAD_TILDE (0x8000007E)
        qword (DEAD_TILDE << 32) | 'A'
        dword 0x00C3, 0
        qword (DEAD_TILDE << 32) | 'N'
        dword 0x00D1, 0
        qword (DEAD_TILDE << 32) | 'O'
        dword 0x00D5, 0
        qword (DEAD_TILDE << 32) | 'a'
        dword 0x00E3, 0
        qword (DEAD_TILDE << 32) | 'n'
        dword 0x00F1, 0
        qword (DEAD_TILDE << 32) | 'o'
        dword 0x00F5, 0

        // DEAD_DIAERESIS (0x800000A8)
        qword (DEAD_DIAERESIS << 32) | 'A'
        dword 0x00C4, 0
        qword (DEAD_DIAERESIS << 32) | 'E'
        dword 0x00CB, 0
        qword (DEAD_DIAERESIS << 32) | 'I'
        dword 0x00CF, 0
        qword (DEAD_DIAERESIS << 32) | 'O'
        dword 0x00D6, 0
        qword (DEAD_DIAERESIS << 32) | 'U'
        dword 0x00DC, 0
        qword (DEAD_DIAERESIS << 32) | 'a'
        dword 0x00E4, 0
        qword (DEAD_DIAERESIS << 32) | 'e'
        dword 0x00EB, 0
        qword (DEAD_DIAERESIS << 32) | 'i'
        dword 0x00EF, 0
        qword (DEAD_DIAERESIS << 32) | 'o'
        dword 0x00F6, 0
        qword (DEAD_DIAERESIS << 32) | 'u'
        dword 0x00FC, 0
        qword (DEAD_DIAERESIS << 32) | 'y'
        dword 0x00FF, 0

        // DEAD_ACUTE (0x800000B4)
        qword (DEAD_ACUTE << 32) | 'A'
        dword 0x00C1, 0
        qword (DEAD_ACUTE << 32) | 'C'
        dword 0x00C7, 0
        qword (DEAD_ACUTE << 32) | 'E'
        dword 0x00C9, 0
        qword (DEAD_ACUTE << 32) | 'I'
        dword 0x00CD, 0
        qword (DEAD_ACUTE << 32) | 'O'
        dword 0x00D3, 0
        qword (DEAD_ACUTE << 32) | 'U'
        dword 0x00DA, 0
        qword (DEAD_ACUTE << 32) | 'Y'
        dword 0x00DD, 0
        qword (DEAD_ACUTE << 32) | 'a'
        dword 0x00E1, 0
        qword (DEAD_ACUTE << 32) | 'c'
        dword 0x00E7, 0
        qword (DEAD_ACUTE << 32) | 'e'
        dword 0x00E9, 0
        qword (DEAD_ACUTE << 32) | 'i'
        dword 0x00ED, 0
        qword (DEAD_ACUTE << 32) | 'o'
        dword 0x00F3, 0
        qword (DEAD_ACUTE << 32) | 'u'
        dword 0x00FA, 0
        qword (DEAD_ACUTE << 32) | 'y'
        dword 0x00FD, 0

    // 7 layouts x 4 layers (norm, shift, altgr, shift_altgr) x 54 slots (HID 0x04..0x38, 0x64)
    // Slot indices:
    //   00..12: 0x04..0x10 (A..M)
    //   13..25: 0x11..0x1D (N..Z)
    //   26..35: 0x1E..0x27 (1..0)
    //   36..40: 0x28..0x2C (Enter, Esc, Bksp, Tab, Space)
    //   41..52: 0x2D..0x38 (-, =, [, ], \, NonUS#, ;, ', `, ,, ., /)
    //   53:     0x64       (ISO Non-US \ / |)
    align 4
    keymap_tables:

        // ====================================================================
        // Layout 0: US (QWERTY ANSI)
        // ====================================================================
        // norm
        dword 'a','b','c','d','e','f','g','h','i','j','k','l','m'
        dword 'n','o','p','q','r','s','t','u','v','w','x','y','z'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword '-','=','[',']',0x5C,0x5C,';',0x27,'`',',','.','/'
        dword 0x5C
        // shift
        dword 'A','B','C','D','E','F','G','H','I','J','K','L','M'
        dword 'N','O','P','Q','R','S','T','U','V','W','X','Y','Z'
        dword '!','@','#','$','%','^','&','*','(',')'
        dword 0, 0, 0, 0, ' '
        dword '_','+','{','}','|','|',':','"','~','<','>','?'
        dword '|'
        // altgr (0 -> falls back to norm on US)
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

        // ====================================================================
        // Layout 1: UK (QWERTY ISO)
        // ====================================================================
        // norm
        dword 'a','b','c','d','e','f','g','h','i','j','k','l','m'
        dword 'n','o','p','q','r','s','t','u','v','w','x','y','z'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword '-','=','[',']','#','#',';',0x27,'`',',','.','/'
        dword 0x5C
        // shift
        dword 'A','B','C','D','E','F','G','H','I','J','K','L','M'
        dword 'N','O','P','Q','R','S','T','U','V','W','X','Y','Z'
        dword '!','"',0x00A3,'$','%','^','&','*','(',')'
        dword 0, 0, 0, 0, ' '
        dword '_','+','{','}','~','~',':','@',0x00AC,'<','>','?'
        dword '|'
        // altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0x20AC,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0x00A6,0,0,0
        dword 0
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

        // ====================================================================
        // Layout 2: DE (German QWERTZ)
        // ====================================================================
        // norm
        dword 'a','b','c','d','e','f','g','h','i','j','k','l','m'
        dword 'n','o','p','q','r','s','t','u','v','w','x','z','y'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword 0x00DF,DEAD_ACUTE,0x00FC,'+','#','#',0x00F6,0x00E4,DEAD_CIRCUMFLEX,',','.','-'
        dword '<'
        // shift
        dword 'A','B','C','D','E','F','G','H','I','J','K','L','M'
        dword 'N','O','P','Q','R','S','T','U','V','W','X','Z','Y'
        dword '!','"',0x00A7,'$','%','&','/','(',')','='
        dword 0, 0, 0, 0, ' '
        dword '?',DEAD_GRAVE,0x00DC,'*',0x27,0x27,0x00D6,0x00C4,0x00B0,';',':','_'
        dword '>'
        // altgr
        dword 0,0,0,0,0x20AC,0,0,0,0,0,0,0,0x00B5
        dword 0,0,0,'@',0,0,0,0,0,0,0,0,0
        dword 0,0x00B2,0x00B3,0,0,0,'{','[',']','}'
        dword 0,0,0,0,0
        dword 0x5C,0,0,'~',0,0,0,0,0,0,0,0
        dword '|'
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

        // ====================================================================
        // Layout 3: FR (French AZERTY)
        // ====================================================================
        // norm
        dword 'q','b','c','d','e','f','g','h','i','j','k','l',','
        dword 'n','o','p','a','r','s','t','u','v','z','x','y','w'
        dword '&',0x00E9,'"',0x27,'(','-',0x00E8,'_',0x00E7,0x00E0
        dword 0, 0, 0, 0, ' '
        dword ')','=',DEAD_CIRCUMFLEX,'$','*','*','m',0x00F9,0x00B2,';',':','!'
        dword '<'
        // shift
        dword 'Q','B','C','D','E','F','G','H','I','J','K','L','?'
        dword 'N','O','P','A','R','S','T','U','V','Z','X','Y','W'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword 0x00B0,'+',DEAD_DIAERESIS,0x00A3,0x00B5,0x00B5,'M','%',0,'.','/',0x00A7
        dword '>'
        // altgr
        dword 0,0,0,0,0x20AC,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,DEAD_TILDE,'#','{','[','|',DEAD_GRAVE,0x5C,'^','@'
        dword 0,0,0,0,0
        dword ']','}',0,0x00A4,0,0,0,0,0,0,0,0
        dword 0
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

        // ====================================================================
        // Layout 4: ES (Spanish QWERTY-ES)
        // ====================================================================
        // norm
        dword 'a','b','c','d','e','f','g','h','i','j','k','l','m'
        dword 'n','o','p','q','r','s','t','u','v','w','x','y','z'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword 0x27,0x00A1,DEAD_GRAVE,'+',0x00E7,0x00E7,0x00F1,DEAD_ACUTE,0x00BA,',','.','-'
        dword '<'
        // shift
        dword 'A','B','C','D','E','F','G','H','I','J','K','L','M'
        dword 'N','O','P','Q','R','S','T','U','V','W','X','Y','Z'
        dword '!','"',0x00B7,'$','%','&','/','(',')','='
        dword 0, 0, 0, 0, ' '
        dword '?',0x00BF,DEAD_CIRCUMFLEX,'*',0x00C7,0x00C7,0x00D1,DEAD_DIAERESIS,0x00AA,';',':','_'
        dword '>'
        // altgr
        dword 0,0,0,0,0x20AC,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword '|','@','#','~',0,0x00AC,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,'[',']','}','}',0,'{',0x5C,0,0,0
        dword 0
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

        // ====================================================================
        // Layout 5: Dvorak (US Dvorak)
        // ====================================================================
        // norm
        dword 'a','x','j','e','.','u','i','d','c','h','t','n','m'
        dword 'b','r','l',0x27,'p','o','y','g','k',',','q','f',';'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword '[',']','/','=',0x5C,0x5C,'s','-','`','w','v','z'
        dword 0x5C
        // shift
        dword 'A','X','J','E','>','U','I','D','C','H','T','N','M'
        dword 'B','R','L','"','P','O','Y','G','K','<','Q','F',':'
        dword '!','@','#','$','%','^','&','*','(',')'
        dword 0, 0, 0, 0, ' '
        dword '{','}','?','+','|','|','S','_','~','W','V','Z'
        dword '|'
        // altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

        // ====================================================================
        // Layout 6: Colemak
        // ====================================================================
        // norm
        dword 'a','b','c','s','f','t','d','h','u','n','e','i','m'
        dword 'k','y',';','q','p','r','g','l','v','w','x','j','z'
        dword '1','2','3','4','5','6','7','8','9','0'
        dword 0, 0, 0, 0, ' '
        dword '-','=','[',']',0x5C,0x5C,'o',0x27,'`',',','.','/'
        dword 0x5C
        // shift
        dword 'A','B','C','S','F','T','D','H','U','N','E','I','M'
        dword 'K','Y',':','Q','P','R','G','L','V','W','X','J','Z'
        dword '!','@','#','$','%','^','&','*','(',')'
        dword 0, 0, 0, 0, ' '
        dword '_','+','{','}','|','|','O','"','~','<','>','?'
        dword '|'
        // altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0
        // shift_altgr
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0
        dword 0,0,0,0,0
        dword 0,0,0,0,0,0,0,0,0,0,0,0
        dword 0

end
