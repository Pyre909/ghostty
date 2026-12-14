const std = @import("std");

const input = @import("../../input.zig");

const win32 = @import("win32.zig");

/// The modifier state for the key message being handled.
///
/// GetKeyState, not GetAsyncKeyState: it reports the state as of the message
/// being processed, which is what a queued keystroke must be judged by. The
/// high bit is "down", the low bit is the toggle state for the lock keys.
pub fn currentMods() input.Mods {
    const down = struct {
        fn f(vk: c_int) bool {
            return win32.GetKeyState(vk) < 0;
        }
    }.f;
    const toggled = struct {
        fn f(vk: c_int) bool {
            return win32.GetKeyState(vk) & 1 != 0;
        }
    }.f;

    const lshift = down(win32.VK_LSHIFT);
    const rshift = down(win32.VK_RSHIFT);
    const lctrl = down(win32.VK_LCONTROL);
    const rctrl = down(win32.VK_RCONTROL);
    const lalt = down(win32.VK_LMENU);
    const ralt = down(win32.VK_RMENU);
    const lwin = down(win32.VK_LWIN);
    const rwin = down(win32.VK_RWIN);

    // `sides` only means something for a modifier that is down
    // (`input.Mods.sides`). With both keys of a pair down, left is
    // reported.
    return .{
        .shift = lshift or rshift,
        .ctrl = lctrl or rctrl,
        .alt = lalt or ralt,
        .super = lwin or rwin,
        .caps_lock = toggled(win32.VK_CAPITAL),
        .num_lock = toggled(win32.VK_NUMLOCK),
        .sides = .{
            .shift = if (rshift and !lshift) .right else .left,
            .ctrl = if (rctrl and !lctrl) .right else .left,
            .alt = if (ralt and !lalt) .right else .left,
            .super = if (rwin and !lwin) .right else .left,
        },
    };
}

/// True for the Left Ctrl message Windows synthesizes in front of AltGr.
///
/// On layouts with AltGr, pressing (or releasing) it sends a Left Ctrl
/// down (up) immediately followed by the Right Alt down (up), both stamped
/// with the same message time. Reported as-is, the core would see a real
/// Left Ctrl press and release, which the kitty keyboard protocol's
/// report-all-keys mode forwards to the application. The test is GLFW's
/// (win32_window.c, WM_KEYDOWN handling): a non-extended VK_CONTROL whose
/// next key message is an extended VK_MENU with the same time. Only a peek,
/// so the Right Alt is still delivered normally.
///
/// Two details matter, both measured on Windows 11 with SendInput pairs
/// carrying explicit timestamps:
///
///   * The time is read before peeking. A PM_NOREMOVE peek sets
///     GetMessageTime to the peeked message's time, so reading it afterwards
///     compares that time with itself, and a real Left Ctrl release with a
///     Right Alt queued behind it was taken for AltGr in every trial.
///   * The peek is limited to the key messages. An unfiltered peek returns
///     posted messages before input, so a message posted in the meantime
///     (here, a WM_GHOSTTY_WAKEUP from the render or IO thread) hid the
///     Right Alt in every trial. PM_QS_INPUT is no substitute: it found no
///     input in half of the handler calls although the Right Alt was still
///     queued. Posted character messages are inside the range, but none can
///     be pending here: posted messages are retrieved before input, and
///     TranslateMessage posts nothing for Ctrl.
///
/// A PM_NOREMOVE peek leaves GetKeyState unchanged, so the currentMods call
/// that follows still sees the state as of this message.
pub fn isAltGrFakeCtrl(wparam: win32.WPARAM, lparam: win32.LPARAM) bool {
    if (wparam != win32.VK_CONTROL) return false;
    const l: usize = @bitCast(lparam);
    // lParam bit 24: extended key, i.e. Right Ctrl, which is always real.
    if ((l >> 24) & 1 != 0) return false;

    // GetMessageTime is the time of the message being handled; MSG.time is
    // the same clock (a DWORD of the LONG value).
    const time: win32.DWORD = @bitCast(win32.GetMessageTime());

    var next: win32.MSG = undefined;
    if (!win32.PeekMessageW(
        &next,
        null,
        win32.WM_KEYFIRST,
        win32.WM_KEYLAST,
        win32.PM_NOREMOVE,
    ).toBool()) return false;
    return isAltGrRightAlt(&next, time);
}

/// Whether `next`, the key message queued behind a Left Ctrl message read
/// at `time`, is the Right Alt half of an AltGr press or release.
fn isAltGrRightAlt(next: *const win32.MSG, time: win32.DWORD) bool {
    switch (next.message) {
        win32.WM_KEYDOWN,
        win32.WM_SYSKEYDOWN,
        win32.WM_KEYUP,
        win32.WM_SYSKEYUP,
        => {},
        else => return false,
    }
    const nl: usize = @bitCast(next.lParam);
    return next.wParam == win32.VK_MENU and
        (nl >> 24) & 1 != 0 and
        next.time == time;
}

/// The core's action for a WM_(SYS)KEYDOWN or WM_(SYS)KEYUP.
pub fn keyAction(msg: win32.UINT, lparam: win32.LPARAM) input.Action {
    if (msg == win32.WM_KEYUP or msg == win32.WM_SYSKEYUP) return .release;

    // lParam bit 30: the key was already down, i.e. autorepeat.
    const l: usize = @bitCast(lparam);
    return if ((l >> 30) & 1 != 0) .repeat else .press;
}

/// lParam bit 25 of a key message or a character message.
///
/// Microsoft's pages for these messages list bits 25 to 28 as reserved.
/// The console host reads this one all the same, and its key records
/// are what the ones made here are measured against: a character
/// message with the bit is a "fake character", whose record it gives
/// no scan code, and a key message with it is AltGr's, which it gives
/// no record.
/// Ref: https://github.com/microsoft/terminal/blob/main/src/interactivity/win32/windowio.cpp
/// (HandleKeyEvent)
///
/// Which character messages have it is not said there. Measured on
/// Windows 11 with a German, an Arabic and an ADLaM layout: of the
/// character messages one key message brings, each but the last has
/// it, and a dead character has not.
pub const fake_message: usize = 0x02000000;

/// Whether the key message or character message `lparam` is of has
/// `fake_message`.
pub fn isFakeMessage(lparam: win32.LPARAM) bool {
    return @as(usize, @bitCast(lparam)) & fake_message != 0;
}

/// ENHANCED_KEY in a key record's dwControlKeyState (wincon.h): the key
/// is an extended one.
pub const enhanced_key: u16 = 0x0100;

/// The dwControlKeyState of the key record (KEY_EVENT_RECORD) for the key
/// message `lparam` is of: the modifier and lock keys in `state`
/// (GetKeyboardState, which is as of the message), and whether the key is
/// an extended one. The bits are the console API's (wincon.h).
pub fn controlKeyState(lparam: win32.LPARAM, state: *const [256]win32.BYTE) u16 {
    const s = struct {
        fn down(keys: *const [256]win32.BYTE, vk: c_int) bool {
            return keys[@intCast(vk)] & 0x80 != 0;
        }
        fn toggled(keys: *const [256]win32.BYTE, vk: c_int) bool {
            return keys[@intCast(vk)] & 0x01 != 0;
        }
    };
    const bits = [_]struct { u16, bool }{
        .{ 0x0001, s.down(state, win32.VK_RMENU) }, // RIGHT_ALT_PRESSED
        .{ 0x0002, s.down(state, win32.VK_LMENU) }, // LEFT_ALT_PRESSED
        .{ 0x0004, s.down(state, win32.VK_RCONTROL) }, // RIGHT_CTRL_PRESSED
        .{ 0x0008, s.down(state, win32.VK_LCONTROL) }, // LEFT_CTRL_PRESSED
        .{ 0x0010, s.down(state, win32.VK_SHIFT) }, // SHIFT_PRESSED
        .{ 0x0020, s.toggled(state, win32.VK_NUMLOCK) }, // NUMLOCK_ON
        .{ 0x0040, s.toggled(state, win32.VK_SCROLL) }, // SCROLLLOCK_ON
        .{ 0x0080, s.toggled(state, win32.VK_CAPITAL) }, // CAPSLOCK_ON
        .{ enhanced_key, (@as(usize, @bitCast(lparam)) >> 24) & 1 != 0 },
    };
    var result: u16 = 0;
    for (bits) |bit| {
        if (bit[1]) result |= bit[0];
    }
    return result;
}

/// The key record (KEY_EVENT_RECORD) of the key message `vk` and `lparam`
/// are of, without its character. The scan code is the byte the message
/// carried, not `scanCode`'s repaired one. `Surface.KeyRecords.forMessage`
/// completes the record.
pub fn keyRecord(
    vk: win32.UINT,
    lparam: win32.LPARAM,
    state: *const [256]win32.BYTE,
) input.KeyEvent.Win32Record {
    const l: usize = @bitCast(lparam);
    return .{
        .virtual_key = @truncate(vk),
        .scan_code = @truncate((l >> 16) & 0xFF),
        .control_key_state = controlKeyState(lparam, state),
        .repeat_count = @truncate(l),
    };
}

/// A key's slot in a table of 512 by scan code, from `scanCode`'s value:
/// the 8-bit code, and one more bit for an extended key (prefix 0xE0, or
/// the 0xE1 the layout gives Pause). Unlike the raw bits of lParam, keys
/// injected without a scan code do not all share slot 0.
pub fn scanCodeSlot(scan: u32) usize {
    return (scan & 0xFF) | (if (scan & 0xFF00 != 0) @as(usize, 0x100) else 0);
}

/// The key's scan code in the form of the Windows column of
/// src/input/keycodes.zig: the 8-bit code from lParam bits 16-23, with 0xE0
/// in the high byte when lParam bit 24 (extended key) is set. Keys injected
/// without a scan code (lParam 0, e.g. some SendInput callers) fall back to
/// the layout's mapping of the virtual key.
pub fn scanCode(vk: win32.UINT, lparam: win32.LPARAM) u32 {
    const sc = lparamScanCode(lparam) orelse
        win32.MapVirtualKeyW(vk, win32.MAPVK_VK_TO_VSC_EX);

    // Three keys arrive with a scan code that is not their own, and that
    // keycodes.zig does not list. The corrections are GLFW's
    // (win32_window.c, WM_KEYDOWN handling).
    return switch (sc) {
        // Alt+PrintScreen reports SysRq.
        0x0054 => 0xE037,
        // Ctrl+Pause reports Break.
        0xE046 => 0x0045,
        // CJK IMEs set the extended bit on Right Shift.
        0xE036 => 0x0036,
        else => sc,
    };
}

/// The scan code `lparam` carries, as `scanCode` describes, or null if it
/// carries none.
fn lparamScanCode(lparam: win32.LPARAM) ?u32 {
    const l: usize = @bitCast(lparam);
    var sc: u32 = @intCast((l >> 16) & 0xFF);
    if (sc == 0) return null;
    if ((l >> 24) & 1 != 0) sc |= 0xE000;
    return sc;
}

/// The physical key for a `scanCode` result.
pub fn keyFromScan(scan: u32) input.Key {
    for (input.keycodes.entries) |entry| {
        if (entry.native == scan) return entry.key;
    }
    return .unidentified;
}

/// The keypad key for `key`, the `keyFromScan` result of a message for
/// virtual key `vk`.
///
/// The keypad's digit and decimal keys keep their scan codes whatever the
/// NumLock state, so `keyFromScan` reports them as digits. With NumLock
/// off, or with Shift held while it is on, Windows sends the navigation
/// virtual key (VK_END, VK_UP, VK_CLEAR and so on) in place of VK_NUMPAD0
/// to VK_NUMPAD9 or VK_DECIMAL. The core then expects the navigation key,
/// which the encoder sends as a cursor or editing key (`pcStyleFunctionKey`
/// in input/key_encode.zig), as GTK reports it from KP_End and the other
/// keypad keysyms.
pub fn numpadKey(key: input.Key, vk: win32.UINT) input.Key {
    if (vk >= win32.VK_NUMPAD0 and vk <= win32.VK_NUMPAD9) return key;
    if (vk == win32.VK_DECIMAL) return key;
    return switch (key) {
        .numpad_0 => .numpad_insert,
        .numpad_1 => .numpad_end,
        .numpad_2 => .numpad_down,
        .numpad_3 => .numpad_page_down,
        .numpad_4 => .numpad_left,
        .numpad_5 => .numpad_begin,
        .numpad_6 => .numpad_right,
        .numpad_7 => .numpad_home,
        .numpad_8 => .numpad_up,
        .numpad_9 => .numpad_page_up,
        .numpad_decimal => .numpad_delete,
        else => key,
    };
}

/// Whether a key message of virtual key `vk` is Alt+Space, which opens the
/// window menu if no binding claims it. Presses and repeats only: a release
/// follows what happened to its press, through `swallow_up`, so that the
/// core never sees a release without the press or a press without the
/// release.
pub fn isWindowMenuKey(action: input.Action, vk: win32.UINT, mods: input.Mods) bool {
    if (vk != win32.VK_SPACE) return false;
    return switch (action) {
        .press, .repeat => mods.binding().equal(.{ .alt = true }),
        .release => false,
    };
}

/// Whether a key-down of virtual key `vk` is a digit of Alt+numpad entry:
/// with Alt held alone, the keypad's digit keys type a decimal character
/// code, and TranslateMessage posts the character as WM_CHAR when Alt is
/// released. The digits produce no character of their own.
///
/// A repeat follows its press rather than the modifiers, so that the core
/// sees every key it is told about from press to release: it is a digit of
/// the entry when the press was withheld (`withheld`, from `swallow_up`),
/// even if Alt has since been released, and it is not when the press
/// reached the core before Alt went down.
///
/// Only VK_NUMPAD0 to VK_NUMPAD9 match, so NumLock must be on. With NumLock
/// off the same keys arrive as VK_INSERT, VK_END and the other navigation
/// keys (`numpadKey`), which stay Alt-modified navigation keys for the core.
/// AltGr is Ctrl+Alt and does not start an entry.
pub fn isAltNumpad(
    action: input.Action,
    vk: win32.UINT,
    mods: input.Mods,
    withheld: bool,
) bool {
    if (vk < win32.VK_NUMPAD0 or vk > win32.VK_NUMPAD9) return false;
    return switch (action) {
        .press => mods.binding().equal(.{ .alt = true }),
        .repeat => withheld,
        .release => false,
    };
}

/// The character the key produces with no modifiers in the current layout,
/// or 0. Used by the encoder for Ctrl/Alt sequences and by bindings.
pub fn unshiftedCodepoint(vk: win32.UINT, scan: u32) u21 {
    return layoutCodepoint(vk, scan, &std.mem.zeroes([256]win32.BYTE));
}

/// The character the key produces in the current layout with `state`
/// (GetKeyboardState) but Shift released, or 0. Unlike unshiftedCodepoint,
/// Caps Lock and AltGr stay applied, so keyMods can tell what Shift itself
/// changed.
pub fn shiftlessCodepoint(vk: win32.UINT, scan: u32, state: *const [256]win32.BYTE) u21 {
    var shiftless = state.*;
    for ([_]c_int{ win32.VK_SHIFT, win32.VK_LSHIFT, win32.VK_RSHIFT }) |shift| {
        shiftless[@intCast(shift)] = 0;
    }
    return layoutCodepoint(vk, scan, &shiftless);
}

/// `state` (GetKeyboardState) with Ctrl released. Shift and Caps Lock
/// stay applied. The character a key produces in this state is the text
/// of a Ctrl chord: Windows posts a control character or nothing for one,
/// while the encoder wants the character the chord is made of
/// (Ctrl+Shift+2 on a US layout is Ctrl+'@'). Alt stays as it is: without
/// Ctrl it is not AltGr.
pub fn chordState(state: *const [256]win32.BYTE) [256]win32.BYTE {
    var chordless = state.*;
    for ([_]c_int{ @intCast(win32.VK_CONTROL), win32.VK_LCONTROL, win32.VK_RCONTROL }) |ctrl| {
        chordless[@intCast(ctrl)] = 0;
    }
    return chordless;
}

/// The character the key produces with `state` in the current layout, or 0.
///
/// TOUNICODE_NO_STATE_CHANGE keeps this query from consuming a pending dead
/// key; on Windows before 10 1607, which ignores the flag, a dead key
/// followed by another key can lose its accent.
pub fn layoutCodepoint(vk: win32.UINT, scan: u32, state: *const [256]win32.BYTE) u21 {
    var buf: [4]win32.WCHAR = undefined;
    const n = win32.ToUnicodeEx(
        vk,
        // Only the low byte. ToUnicodeEx reads bit 15 of the scan code as
        // "key is up", and the 0xE0 extended prefix sets exactly that bit.
        scan & 0xFF,
        state,
        &buf,
        buf.len,
        win32.TOUNICODE_NO_STATE_CHANGE,
        win32.GetKeyboardLayout(0),
    );
    // Negative: a dead key, whose spacing form is in buf[0]. Zero: nothing.
    if (n == 0) return 0;
    const unit = buf[0];
    if (std.unicode.utf16IsHighSurrogate(unit) or std.unicode.utf16IsLowSurrogate(unit)) {
        return 0;
    }
    return unit;
}

/// What a key types, as UTF-16 units (`typedUnits`).
pub const TypedUnits = struct {
    units: [8]u16 = undefined,
    len: usize = 0,

    /// The key is a dead key with nothing waiting: it types nothing
    /// yet, and the one unit is its accent by itself.
    dead: bool = false,

    pub fn slice(self: *const TypedUnits) []const u16 {
        return self.units[0..self.len];
    }
};

/// What the key types on `layout` with `state`, the key state, without
/// changing what the layout holds: asking does not use a waiting dead
/// key up. A key message's layout is its thread's (GetKeyboardLayout).
///
/// It is what a key's release has in its key records. Windows sends a
/// console window of its own the release as character messages too,
/// translated then, and those are the records' characters: not the
/// press's. Measured there on a US and a German layout: Shift+A let go
/// after Shift is 'a', I let go with Ctrl pressed meanwhile is 0x09, and
/// the key that followed a dead key is the plain one ('e' after 'ê').
///
/// With a dead key waiting it is what the two make: the one character
/// ('â' for A), or the accent and then the key's own when they do not
/// combine, which for the dead key itself is its accent twice. A key
/// that types two letters, or one outside the Basic Multilingual Plane,
/// has two units.
pub fn typedUnits(
    vk: win32.UINT,
    scan: u32,
    state: *const [256]win32.BYTE,
    layout: ?win32.HKL,
) TypedUnits {
    var result: TypedUnits = .{};
    const n = win32.ToUnicodeEx(
        vk,
        // Only the low byte, as in `layoutCodepoint`.
        scan & 0xFF,
        state,
        &result.units,
        result.units.len,
        win32.TOUNICODE_NO_STATE_CHANGE,
        layout,
    );
    if (n < 0) {
        // A dead key, whose spacing form is the first unit.
        result.dead = true;
        result.len = 1;
    } else {
        result.len = @min(@as(usize, @intCast(n)), result.units.len);
    }
    return result;
}

/// The LANGID of this thread's input language, or 0.
pub fn inputLanguage() u16 {
    const hkl = win32.GetKeyboardLayout(0) orelse return 0;
    return @truncate(@intFromPtr(hkl));
}

test "win32: key messages decode lParam" {
    const testing = std.testing;
    const lp = struct {
        fn of(v: usize) win32.LPARAM {
            return @bitCast(v);
        }
    }.of;

    // Right Arrow is scan 0x4D with the extended bit (24); Numpad 6 is the
    // same scan without it.
    try testing.expectEqual(0xE04D, lparamScanCode(lp(0x014D_0001)).?);
    try testing.expectEqual(.arrow_right, keyFromScan(0xE04D));
    try testing.expectEqual(0x004D, lparamScanCode(lp(0x004D_0001)).?);
    try testing.expectEqual(.numpad_6, keyFromScan(0x004D));
    try testing.expectEqual(.control_right, keyFromScan(lparamScanCode(lp(0x011D_0001)).?));
    try testing.expectEqual(.control_left, keyFromScan(lparamScanCode(lp(0x001D_0001)).?));

    // No scan field, extended or not: the caller asks the layout instead.
    try testing.expectEqual(null, lparamScanCode(lp(0x0000_0001)));
    try testing.expectEqual(null, lparamScanCode(lp(0x0100_0001)));
    try testing.expectEqual(.unidentified, keyFromScan(0));

    // Scan codes that are not the key's own: Alt+PrintScreen (VK_SNAPSHOT)
    // reports SysRq 0x54, Ctrl+Pause (VK_CANCEL) an extended 0x46, and Right
    // Shift (VK_SHIFT) under a CJK IME an extended 0x36. Scroll Lock (0x46)
    // and Right Shift without the extended bit are unchanged.
    try testing.expectEqual(.print_screen, keyFromScan(scanCode(0x2C, lp(0x2054_0001))));
    try testing.expectEqual(.pause, keyFromScan(scanCode(0x03, lp(0x0146_0001))));
    try testing.expectEqual(.shift_right, keyFromScan(scanCode(0x10, lp(0x0136_0001))));
    try testing.expectEqual(.scroll_lock, keyFromScan(scanCode(0x91, lp(0x0046_0001))));
    try testing.expectEqual(.shift_right, keyFromScan(scanCode(0x10, lp(0x0036_0001))));

    // Bit 30 is the previous key state, bit 31 the transition state, which
    // the message already says. Bit 29 is the Alt context of WM_SYS*.
    try testing.expectEqual(.press, keyAction(win32.WM_KEYDOWN, lp(0x001E_0001)));
    try testing.expectEqual(.repeat, keyAction(win32.WM_KEYDOWN, lp(0x401E_0001)));
    try testing.expectEqual(.press, keyAction(win32.WM_SYSKEYDOWN, lp(0x201E_0001)));
    try testing.expectEqual(.repeat, keyAction(win32.WM_SYSKEYDOWN, lp(0x601E_0001)));
    try testing.expectEqual(.release, keyAction(win32.WM_KEYUP, lp(0xC01E_0001)));
    try testing.expectEqual(.release, keyAction(win32.WM_SYSKEYUP, lp(0xE01E_0001)));
}

test "win32: keypad keys follow NumLock" {
    const testing = std.testing;
    const Case = struct { scan: u32, vk: win32.UINT, want: input.Key };
    const cases = [_]Case{
        // NumLock on: the digit's VK.
        .{ .scan = 0x0048, .vk = 0x68, .want = .numpad_8 }, // VK_NUMPAD8
        .{ .scan = 0x0052, .vk = 0x60, .want = .numpad_0 }, // VK_NUMPAD0
        .{ .scan = 0x0053, .vk = 0x6E, .want = .numpad_decimal }, // VK_DECIMAL

        // NumLock off, or Shift with it on: the navigation VK, same scan.
        .{ .scan = 0x0048, .vk = 0x26, .want = .numpad_up }, // VK_UP
        .{ .scan = 0x004F, .vk = 0x23, .want = .numpad_end }, // VK_END
        .{ .scan = 0x004C, .vk = 0x0C, .want = .numpad_begin }, // VK_CLEAR
        .{ .scan = 0x0052, .vk = 0x2D, .want = .numpad_insert }, // VK_INSERT
        .{ .scan = 0x0053, .vk = 0x2E, .want = .numpad_delete }, // VK_DELETE

        // The dedicated arrow and the keypad's other keys stay as they are.
        .{ .scan = 0xE048, .vk = 0x26, .want = .arrow_up }, // VK_UP
        .{ .scan = 0x004E, .vk = 0x6B, .want = .numpad_add }, // VK_ADD
    };
    for (cases) |c| {
        try testing.expectEqual(c.want, numpadKey(keyFromScan(c.scan), c.vk));
    }
}

test "win32: Alt+Space is the window menu on press and repeat" {
    const testing = std.testing;
    const alt: input.Mods = .{ .alt = true };
    const space: win32.UINT = 0x20; // VK_SPACE

    // Either Alt, alone, presses or repeats.
    try testing.expect(isWindowMenuKey(.press, space, alt));
    try testing.expect(isWindowMenuKey(.repeat, space, alt));
    try testing.expect(isWindowMenuKey(.press, space, .{ .alt = true, .sides = .{ .alt = .right } }));
    try testing.expect(isWindowMenuKey(.press, space, .{ .alt = true, .caps_lock = true }));

    // The release follows its press through `swallow_up` instead, so a
    // bound press's release reaches the core.
    try testing.expect(!isWindowMenuKey(.release, space, alt));

    // Not Alt alone (AltGr's Ctrl+Alt among them), or not Space.
    try testing.expect(!isWindowMenuKey(.press, space, .{}));
    try testing.expect(!isWindowMenuKey(.press, space, .{ .alt = true, .ctrl = true }));
    try testing.expect(!isWindowMenuKey(.press, space, .{ .alt = true, .shift = true }));
    try testing.expect(!isWindowMenuKey(.press, 0x0D, alt)); // VK_RETURN
}

test "win32: Alt+numpad digits are text entry" {
    const testing = std.testing;
    const alt: input.Mods = .{ .alt = true };
    const Case = struct {
        action: input.Action = .press,
        vk: win32.UINT,
        mods: input.Mods = alt,
        withheld: bool = false,
        want: bool,
    };
    const cases = [_]Case{
        // The digits with NumLock on, from either Alt.
        .{ .vk = 0x60, .want = true }, // VK_NUMPAD0
        .{ .vk = 0x69, .want = true }, // VK_NUMPAD9
        .{ .vk = 0x60, .mods = .{ .alt = true, .num_lock = true }, .want = true },
        .{ .vk = 0x60, .mods = .{ .alt = true, .sides = .{ .alt = .right } }, .want = true },

        // A repeat follows its press: withheld while the press was, even
        // after Alt is released, and passed on when the press reached the
        // core before Alt went down.
        .{ .vk = 0x61, .action = .repeat, .withheld = true, .want = true },
        .{ .vk = 0x61, .action = .repeat, .mods = .{}, .withheld = true, .want = true },
        .{ .vk = 0x61, .action = .repeat, .want = false },

        // Not an entry: the release, no Alt, AltGr, Alt with another
        // modifier, the keypad with NumLock off, the keypad's other keys,
        // and the main keyboard's digits.
        .{ .vk = 0x60, .action = .release, .withheld = true, .want = false },
        .{ .vk = 0x60, .mods = .{}, .want = false },
        .{ .vk = 0x60, .mods = .{ .alt = true, .ctrl = true }, .want = false },
        .{ .vk = 0x60, .mods = .{ .alt = true, .super = true }, .want = false },
        .{ .vk = 0x2D, .want = false }, // VK_INSERT
        .{ .vk = 0x23, .want = false }, // VK_END
        .{ .vk = 0x6E, .want = false }, // VK_DECIMAL
        .{ .vk = 0x6B, .want = false }, // VK_ADD
        .{ .vk = 0x30, .want = false }, // 0 on the main keyboard
    };
    for (cases) |c| {
        try testing.expectEqual(c.want, isAltNumpad(c.action, c.vk, c.mods, c.withheld));
    }
}

test "win32: Shift is judged with Caps Lock still applied" {
    // The expected characters are the US layout's.
    if (inputLanguage() != 0x0409) return error.SkipZigTest;

    const vk_a = 'A';
    const scan_a = 0x1E;
    var state = std.mem.zeroes([256]win32.BYTE);
    state[@intCast(win32.VK_CAPITAL)] = 0x01;
    state[@intCast(win32.VK_SHIFT)] = 0x80;
    state[@intCast(win32.VK_LSHIFT)] = 0x80;

    // Caps Lock+Shift+A types "a", the same as A with no modifiers, so only
    // the state without Shift shows that Shift changed it.
    try std.testing.expectEqual('a', layoutCodepoint(vk_a, scan_a, &state));
    try std.testing.expectEqual('a', unshiftedCodepoint(vk_a, scan_a));
    try std.testing.expectEqual('A', shiftlessCodepoint(vk_a, scan_a, &state));

    // Without Caps Lock, Shift is all that changed it.
    state[@intCast(win32.VK_CAPITAL)] = 0;
    try std.testing.expectEqual('A', layoutCodepoint(vk_a, scan_a, &state));
    try std.testing.expectEqual('a', shiftlessCodepoint(vk_a, scan_a, &state));
}

test "win32: a key record's control key state" {
    const Keys = struct {
        fn state(down: []const c_int, toggled: []const c_int) [256]win32.BYTE {
            var keys = std.mem.zeroes([256]win32.BYTE);
            for (down) |vk| keys[@intCast(vk)] |= 0x80;
            for (toggled) |vk| keys[@intCast(vk)] |= 0x01;
            return keys;
        }
    };
    const plain: win32.LPARAM = 0x001E0001;
    const extended: win32.LPARAM = 0x011D0001;

    try std.testing.expectEqual(0, controlKeyState(plain, &Keys.state(&.{}, &.{})));
    // The values Windows Terminal's records carry for Left Ctrl+Shift.
    try std.testing.expectEqual(0x18, controlKeyState(plain, &Keys.state(&.{ win32.VK_LCONTROL, win32.VK_SHIFT }, &.{})));
    try std.testing.expectEqual(0x05, controlKeyState(plain, &Keys.state(&.{ win32.VK_RMENU, win32.VK_RCONTROL }, &.{})));
    try std.testing.expectEqual(0x02, controlKeyState(plain, &Keys.state(&.{win32.VK_LMENU}, &.{})));
    // A lock key counts when it is on, not while it is held.
    try std.testing.expectEqual(0x20, controlKeyState(plain, &Keys.state(&.{}, &.{win32.VK_NUMLOCK})));
    try std.testing.expectEqual(0xC0, controlKeyState(plain, &Keys.state(&.{}, &.{ win32.VK_CAPITAL, win32.VK_SCROLL })));
    try std.testing.expectEqual(0, controlKeyState(plain, &Keys.state(&.{win32.VK_NUMLOCK}, &.{})));
    try std.testing.expectEqual(0x100, controlKeyState(extended, &Keys.state(&.{}, &.{})));
}

test "win32: a key record's fields from its key message" {
    var state = std.mem.zeroes([256]win32.BYTE);
    state[@intCast(win32.VK_SHIFT)] = 0x80;

    // Shift+Enter, the third repeat: Windows Terminal's record for it.
    const enter = keyRecord(0x0D, 0x001C0003, &state);
    try std.testing.expectEqual(0x0D, enter.virtual_key);
    try std.testing.expectEqual(0x1C, enter.scan_code);
    try std.testing.expectEqual(0x10, enter.control_key_state);
    try std.testing.expectEqual(3, enter.repeat_count);
    try std.testing.expectEqual(0, enter.unit);

    // A release (bits 30 and 31) of an extended key: the scan code is
    // the byte alone, and the key is marked extended.
    const right_ctrl = keyRecord(0x11, @bitCast(@as(usize, 0xC11D0001)), &std.mem.zeroes([256]win32.BYTE));
    try std.testing.expectEqual(0x1D, right_ctrl.scan_code);
    try std.testing.expectEqual(0x100, right_ctrl.control_key_state);
    try std.testing.expectEqual(1, right_ctrl.repeat_count);
}

test "win32: scan codes keep their own slot" {
    // A plain key, its extended twin, and Pause's 0xE1 form.
    try std.testing.expectEqual(0x1D, scanCodeSlot(0x001D));
    try std.testing.expectEqual(0x11D, scanCodeSlot(0xE01D));
    try std.testing.expectEqual(0x11D, scanCodeSlot(0xE11D));
    try std.testing.expect(scanCodeSlot(0x001E) != scanCodeSlot(0x002A));

    // Keys injected with no scan code get the layout's (`scanCode`), not
    // one slot for all of them.
    const a = scanCode('A', 0x00000001);
    const shift: u32 = scanCode(@intCast(win32.VK_SHIFT), 0x00000001);
    try std.testing.expect(scanCodeSlot(a) != scanCodeSlot(shift));
    try std.testing.expect(scanCodeSlot(a) != 0);
}

test "win32: a chord's character is the key's without Ctrl" {
    // The expected characters are the US layout's.
    if (inputLanguage() != 0x0409) return error.SkipZigTest;

    const vk_oem_comma = 0xBC;
    var state = std.mem.zeroes([256]win32.BYTE);
    state[@intCast(win32.VK_CONTROL)] = 0x80;
    state[@intCast(win32.VK_LCONTROL)] = 0x80;

    // With Ctrl down the layout gives a control character or nothing;
    // the chord's character is the key's own.
    try std.testing.expectEqual(0x09, layoutCodepoint('I', 0x17, &state));
    try std.testing.expectEqual('i', layoutCodepoint('I', 0x17, &chordState(&state)));
    try std.testing.expectEqual(0, layoutCodepoint(vk_oem_comma, 0x33, &state));
    try std.testing.expectEqual(',', layoutCodepoint(vk_oem_comma, 0x33, &chordState(&state)));

    // Shift stays applied, and is still told apart from the character
    // without it.
    state[@intCast(win32.VK_SHIFT)] = 0x80;
    state[@intCast(win32.VK_LSHIFT)] = 0x80;
    try std.testing.expectEqual('B', layoutCodepoint('B', 0x30, &chordState(&state)));
    try std.testing.expectEqual('@', layoutCodepoint('2', 0x03, &chordState(&state)));
    try std.testing.expectEqual('2', shiftlessCodepoint('2', 0x03, &chordState(&state)));

    // Ctrl+Alt is a chord like any other.
    state[@intCast(win32.VK_MENU)] = 0x80;
    state[@intCast(win32.VK_RMENU)] = 0x80;
    try std.testing.expectEqual('B', layoutCodepoint('B', 0x30, &chordState(&state)));
}

test "win32: a key record's release has the character of the state then" {
    // The expected characters are the US layout's.
    if (inputLanguage() != 0x0409) return error.SkipZigTest;

    const Keys = struct {
        fn state(down: []const c_int, toggled: []const c_int) [256]win32.BYTE {
            var keys = std.mem.zeroes([256]win32.BYTE);
            for (down) |vk| keys[@intCast(vk)] |= 0x80;
            for (toggled) |vk| keys[@intCast(vk)] |= 0x01;
            return keys;
        }
    };
    const shift: c_int = @intCast(win32.VK_SHIFT);
    const ctrl: c_int = @intCast(win32.VK_CONTROL);
    const alt: c_int = @intCast(win32.VK_MENU);
    const caps: c_int = @intCast(win32.VK_CAPITAL);

    const us = win32.GetKeyboardLayout(0);
    try std.testing.expectEqualSlices(u16, &.{'a'}, typedUnits('A', 0x1E, &Keys.state(&.{}, &.{}), us).slice());
    try std.testing.expectEqualSlices(u16, &.{'A'}, typedUnits('A', 0x1E, &Keys.state(&.{ shift, win32.VK_LSHIFT }, &.{}), us).slice());
    try std.testing.expectEqualSlices(u16, &.{'A'}, typedUnits('A', 0x1E, &Keys.state(&.{}, &.{caps}), us).slice());
    try std.testing.expectEqualSlices(u16, &.{0x09}, typedUnits('I', 0x17, &Keys.state(&.{ ctrl, win32.VK_LCONTROL }, &.{}), us).slice());
    try std.testing.expectEqualSlices(u16, &.{'f'}, typedUnits('F', 0x21, &Keys.state(&.{ alt, win32.VK_LMENU }, &.{}), us).slice());
    try std.testing.expectEqualSlices(u16, &.{0x0D}, typedUnits(0x0D, 0x1C, &Keys.state(&.{}, &.{}), us).slice());
    // An extended key's scan code has the up bit ToUnicodeEx reads.
    try std.testing.expectEqualSlices(u16, &.{0x0D}, typedUnits(0x0D, 0xE01C, &Keys.state(&.{}, &.{}), us).slice());
    // F5 and Left type nothing.
    try std.testing.expectEqual(0, typedUnits(0x74, 0x3F, &Keys.state(&.{}, &.{}), us).len);
    try std.testing.expectEqual(0, typedUnits(0x25, 0xE04B, &Keys.state(&.{}, &.{}), us).len);
    // The US layout has no dead key.
    try std.testing.expect(!typedUnits('A', 0x1E, &Keys.state(&.{}, &.{}), us).dead);
}

test "win32: the character messages Windows marks" {
    const testing = std.testing;

    // lParams of character messages as Windows posted them, measured
    // on Windows 11. Enter after a German dead circumflex: the accent,
    // then Enter's own character.
    try testing.expect(isFakeMessage(0x021C0001));
    try testing.expect(!isFakeMessage(0x001C0001));
    // The Arabic key that types lam and alef, and the ADLaM key whose
    // letter is a surrogate pair.
    try testing.expect(isFakeMessage(0x02300001));
    try testing.expect(!isFakeMessage(0x00300001));
    try testing.expect(isFakeMessage(0x02100001));
    try testing.expect(!isFakeMessage(0x00100001));
    // The dead circumflex's own dead character.
    try testing.expect(!isFakeMessage(0x00290001));
}

test "win32: a dead key with nothing waiting types its accent alone" {
    const testing = std.testing;

    // A layout that has a dead key, from those the session has. None
    // is loaded here: a layout a process loads stays in the session
    // when the process is killed, so a run of this test that crashed
    // would leave it there. Measured on Windows 11, as are the keys.
    const Dead = struct { id: u32, vk: win32.UINT, scan: u32, accent: u16 };
    const known = [_]Dead{
        // US-International's apostrophe and German's circumflex.
        .{ .id = 0xF0010409, .vk = 0xDE, .scan = 0x28, .accent = '\'' },
        .{ .id = 0x04070407, .vk = 0xDC, .scan = 0x29, .accent = '^' },
    };
    var list: [64]?win32.HKL = @splat(null);
    const count: usize = @intCast(@max(0, win32.GetKeyboardLayoutList(list.len, &list)));
    var found: ?struct { win32.HKL, Dead } = null;
    for (list[0..@min(count, list.len)]) |entry| {
        const layout = entry orelse continue;
        const id: u32 = @truncate(@intFromPtr(layout));
        for (known) |dead| {
            if (dead.id == id) found = .{ layout, dead };
        }
    }
    const layout, const dead = found orelse return error.SkipZigTest;

    const idle = std.mem.zeroes([256]win32.BYTE);
    const typed = typedUnits(dead.vk, dead.scan, &idle, layout);
    try testing.expect(typed.dead);
    try testing.expectEqualSlices(u16, &.{dead.accent}, typed.slice());
    // Asking left nothing waiting: the answer is the same again, and
    // a letter is the letter, not the two combined.
    try testing.expect(typedUnits(dead.vk, dead.scan, &idle, layout).dead);
    const letter = typedUnits('A', 0x1E, &idle, layout);
    try testing.expect(!letter.dead);
    try testing.expectEqualSlices(u16, &.{'a'}, letter.slice());

    // It is the layout asked that decides: the same key on the US
    // layout types its character.
    const us = win32.GetKeyboardLayout(0) orelse return;
    if (@as(u32, @truncate(@intFromPtr(us))) != 0x04090409) return;
    const plain = typedUnits(dead.vk, dead.scan, &idle, us);
    try testing.expect(!plain.dead);
    try testing.expectEqual(1, plain.len);
}

test "win32: AltGr is a Left Ctrl followed by an extended Right Alt" {
    const time: win32.DWORD = 1000;
    var next: win32.MSG = std.mem.zeroes(win32.MSG);
    next.message = win32.WM_KEYDOWN;
    next.wParam = win32.VK_MENU;
    next.lParam = @bitCast(@as(usize, 0x0138_0001));
    next.time = time;
    try std.testing.expect(isAltGrRightAlt(&next, time));

    // The release half, and the WM_SYS* forms, pair the same way.
    for ([_]win32.UINT{ win32.WM_SYSKEYDOWN, win32.WM_KEYUP, win32.WM_SYSKEYUP }) |m| {
        var n = next;
        n.message = m;
        try std.testing.expect(isAltGrRightAlt(&n, time));
    }

    // A Right Alt pressed later is a separate key: the Ctrl is real.
    var later = next;
    later.time = time + 1;
    try std.testing.expect(!isAltGrRightAlt(&later, time));

    // Left Alt (not extended) and other keys never pair.
    var left_alt = next;
    left_alt.lParam = @bitCast(@as(usize, 0x0038_0001));
    try std.testing.expect(!isAltGrRightAlt(&left_alt, time));
    var other = next;
    other.wParam = 'A';
    try std.testing.expect(!isAltGrRightAlt(&other, time));

    // Character messages share the peeked range but are not key messages.
    var char = next;
    char.message = win32.WM_CHAR;
    try std.testing.expect(!isAltGrRightAlt(&char, time));
}
