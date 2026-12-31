//! Checks the Windows app's hand-written COM and Win32 declarations against
//! the Windows SDK headers; `src/os/com_abi.zig` says how. The renderer's and
//! the font backend's are checked by their own api.zig.
//!
//! Every public interface and extern struct of the files below is checked,
//! and every public function, function pointer type, whole-number constant
//! and enum of win32.zig, os/windows.zig, d2d1.zig and About.zig, so one
//! added later is too. The
//! lists are of lines the check prints: each is a difference that is meant.
//! What is left out, and why:
//!
//!   - The Windows Runtime interfaces (toast.zig, input_pane.zig's
//!     IInputPane2 and SystemColors.zig's IUISettings3): their headers are
//!     not among those Zig ships.
//!   - handoff.zig's ITerminalHandoff3 and TERMINAL_STARTUP_INFO, from
//!     Windows Terminal's IDL, which no header Zig ships declares: only
//!     its class factory is checked.
const builtin = @import("builtin");

const com_abi = @import("../../os/com_abi.zig");

test "win32: COM declarations match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    const media = @import("media.zig");
    com_abi.expectMatch(com_abi.entriesOf(media, &.{"Notify"}) ++
        com_abi.entriesOf(@import("SaveDialog.zig"), &.{}) ++
        com_abi.entriesOf(@import("taskbar.zig"), &.{}) ++
        com_abi.entriesOf(@import("input_pane.zig"), &.{}) ++
        com_abi.entriesOf(@import("jumplist.zig"), &.{}) ++
        com_abi.entriesOf(@import("About.zig"), &.{}) ++
        com_abi.entriesOf(@import("DropTarget.zig"), &.{"Target"}) ++
        com_abi.entriesOf(@import("d2d1.zig"), &.{}) ++
        &[_]com_abi.Entry{
            // The bell's own implementation of the engine's callback.
            .{ .zig = media.Notify, .c = "IMFMediaEngineNotify" },
            // A terminal's own implementation of the drop target.
            .{ .zig = @import("DropTarget.zig").Target, .c = "IDropTarget" },
            // The console handoff class's factory.
            .{ .zig = @import("handoff.zig").Factory, .c = "IClassFactory" },
        });
}

test "win32: plain declarations match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    com_abi.expectDecls(@import("win32.zig"), &.{
        // shlwapi.h and shlobj.h, which are not valid C.
        "AssocQueryStringW: the headers have none",
        "ASSOCF_INIT_IGNOREUNKNOWN: the headers have none",
        "ASSOCF_NOTRUNCATE: the headers have none",
        "ASSOCSTR_COMMAND: the headers have none",
        "ASSOCSTR_PROGID: the headers have none",
        "PathFindExtensionW: the headers have none",
        "SHGetKnownFolderPath: the headers have none",
        // Newer than the headers Zig ships.
        "IsWindowArrangedFn: the headers have none",
        "SetAdditionalForegroundBoostProcessesFn: the headers have none",
        // Names of ours: Windows documents these values without one.
        "SC_MASK: the headers have none",
        "TOUNICODE_NO_STATE_CHANGE: the headers have none",
        "GCS_ALL: the headers have none",
        // Windows only reads these: its own headers mark them `_In_`.
        "UpdateLayeredWindow: parameter 2 is *const POINT, the header's is *POINT",
        "UpdateLayeredWindow: parameter 3 is *const SIZE, the header's is *SIZE",
        "UpdateLayeredWindow: parameter 5 is *const POINT, the header's is *POINT",
        "UpdateLayeredWindow: parameter 7 is *const BLENDFUNCTION, the header's is *BLENDFUNCTION",
        "RegCreateKeyExW: parameter 3 is *const u16, the header's is *u16",
        "SetKeyboardState: parameter 0 is *const u8, the header's is *u8",
        "FlashWindowEx: parameter 0 is *const FLASHWINFO, the header's is *FLASHWINFO",
        "EnumFontFamiliesExW: parameter 1 is *const LOGFONTW, the header's is *LOGFONTW",
        "CreateIconIndirect: parameter 0 is *const ICONINFO, the header's is *ICONINFO",
        "CreateNamedPipeW: parameter 7 is *const SECURITY_ATTRIBUTES, the header's is *SECURITY_ATTRIBUTES",
        "WinHttpOpenRequest: parameter 5 is *const *const u16, the header's is **const u16",
        // The same, and only ever null here.
        "CreateDesktopW: parameter 2 is *const void, the header's is *devicemodeW",
        "CreateDesktopW: parameter 5 is *const void, the header's is *SECURITY_ATTRIBUTES",
        "BeginBufferedPaint: parameter 3 is *const void, the header's is *BP_PAINTPARAMS",
        // Promises less than Windows does, which is safe.
        "CreateProcessW: parameter 0 is *u16, the header's is *const u16",
        "CreateProcessW: parameter 7 is *u16, the header's is *const u16",
        // C enums, of which translate-c keeps only an unsigned number.
        "WTSQuerySessionInformationW: parameter 2 is i32, the header's is u32",
        "BeginBufferedPaint: parameter 2 is i32, the header's is u32",
        "CreateWellKnownSid: parameter 0 is i32, the header's is u32",
        "GetSecurityInfo: parameter 1 is i32, the header's is u32",
        "SetSecurityInfo: parameter 1 is i32, the header's is u32",
        "GetAclInformation: parameter 3 is i32, the header's is u32",
        // A 32-bit picture has no colour table, so its BITMAPINFO is only the
        // header, and its pixels are whole numbers.
        "CreateDIBSection: parameter 1 is *const BITMAPINFOHEADER, the header's is *const BITMAPINFO",
        "GetBufferedPaintBits: parameter 1 is **u32, the header's is **RGBQUAD",
    });
}

test "win32: plain structs match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    com_abi.expectStructs(@import("win32.zig"), &.{
        // shlobj.h, which is not valid C.
        "DROPFILES (DROPFILES): the header has no DROPFILES",
        // The start of WTSINFOEXW, as far as we read it; win32.zig checks its
        // offsets itself.
        "WTSINFOEXW_HEAD (WTSINFOEXW_HEAD): the header has no WTSINFOEXW_HEAD",
        // Nine numbers in a row, and a union member we name for all of it.
        "BITMAPV5HEADER (BITMAPV5HEADER): field bV5Endpoints is [9]i32, the header's is ICEXYZTRIPLE",
        "SHELLEXECUTEINFOW (SHELLEXECUTEINFOW): field hIconOrMonitor is not a member of the header's anonymous union",
        // Names of ours. The header packs the struct, so its end is not
        // padded; every field stands where the header has it.
        "DWM_BLURBEHIND (DWM_BLURBEHIND): size 24 align 8, the header's size 20 align 1",
        "DWM_BLURBEHIND (DWM_BLURBEHIND): field flags stands where the header has dwFlags",
        "DWM_BLURBEHIND (DWM_BLURBEHIND): field enable stands where the header has fEnable",
        "DWM_BLURBEHIND (DWM_BLURBEHIND): field region stands where the header has hRgnBlur",
        "DWM_BLURBEHIND (DWM_BLURBEHIND): field transition_on_maximized stands where the header has fTransitionOnMaximized",
        // A tooltip's text is only read when the tool is added.
        "TOOLINFOW (TOOLINFOW): field lpszText is *const u16, the header's is *u16",
        // std's, whose names for the unions are the ones of plain C.
        "OVERLAPPED (OVERLAPPED): field DUMMYUNIONNAME.DUMMYSTRUCTNAME is not a member of the header's anonymous union",
    });
}

test "win32: the shared plain declarations match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    const windows = @import("../../os/windows.zig");
    com_abi.expectDecls(windows, &.{
        // ntifs.h, a driver header that does not go with windows.h.
        "FILE_PIPE_BYTE_STREAM_MODE: the headers have none",
        "FILE_PIPE_BYTE_STREAM_TYPE: the headers have none",
        "FILE_PIPE_QUEUE_OPERATION: the headers have none",
        // The console package's own conpty.h.
        "PSEUDOCONSOLE_GLYPH_WIDTH_GRAPHEMES: the headers have none",
        "PSEUDOCONSOLE_GLYPH_WIDTH_WCSWIDTH: the headers have none",
        // The headers begin these with ComputerName, without a `_`.
        "COMPUTER_NAME_FORMAT.NetBIOS: the headers have none",
        "COMPUTER_NAME_FORMAT.DnsHostname: the headers have none",
        "COMPUTER_NAME_FORMAT.DnsDomain: the headers have none",
        "COMPUTER_NAME_FORMAT.DnsFullyQualified: the headers have none",
        "COMPUTER_NAME_FORMAT.PhysicalNetBIOS: the headers have none",
        "COMPUTER_NAME_FORMAT.PhysicalDnsHostname: the headers have none",
        "COMPUTER_NAME_FORMAT.PhysicalDnsDomain: the headers have none",
        "COMPUTER_NAME_FORMAT.PhysicalDnsFullyQualified: the headers have none",
    });
    com_abi.expectDecls(windows.exp.kernel32, &.{
        // As in win32.zig.
        "CreatePipe: parameter 2 is *const SECURITY_ATTRIBUTES, the header's is *SECURITY_ATTRIBUTES",
        "CreateNamedPipeW: parameter 7 is *const SECURITY_ATTRIBUTES, the header's is *SECURITY_ATTRIBUTES",
        "CreateProcessW: parameter 0 is *u16, the header's is *const u16",
        "CreateProcessW: parameter 7 is *u16, the header's is *const u16",
    });
    com_abi.expectDecls(windows.exp.user32, &.{});
    com_abi.expectDecls(windows.exp.shell32, &.{
        // shlobj.h, which is not valid C.
        "SHGetKnownFolderPath: the headers have none",
    });
    com_abi.expectDecls(windows.exp.ole32, &.{});
    com_abi.expectDecls(windows.exp.ntdll, &.{
        // Undocumented, or only in the driver headers.
        "NtCreateNamedPipeFile: the headers have none",
        "NtReadFile: the headers have none",
        "RtlGetFullPathName_U: the headers have none",
        "RtlWaitOnAddress: the headers have none",
        "RtlWakeAddressSingle: the headers have none",
        "RtlWakeAddressAll: the headers have none",
        // The input buffer, which is only read.
        "NtDeviceIoControlFile: parameter 6 is *const void, the header's is *void",
    });
}

test "win32: the shared plain structs match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    com_abi.expectStructs(@import("../../os/windows.zig"), &.{
        // std's, whose names for the unions are the ones of plain C.
        "OVERLAPPED (OVERLAPPED): field DUMMYUNIONNAME.DUMMYSTRUCTNAME is not a member of the header's anonymous union",
        // The name without a letter is the ANSI one in the headers.
        "STARTUPINFOEX (STARTUPINFOEX): field StartupInfo is STARTUPINFOW, the header's is STARTUPINFOA",
        // Addresses as numbers, as windows.zig says.
        "MEMORY_BASIC_INFORMATION (MEMORY_BASIC_INFORMATION): field BaseAddress is u64, the header's is *void",
        "MEMORY_BASIC_INFORMATION (MEMORY_BASIC_INFORMATION): field AllocationBase is u64, the header's is *void",
        // std's: mingw renames one field, lacks one struct, and names the
        // padding of another.
        "INFORMATION (FILE_DISPOSITION_INFORMATION): field DeleteFile stands where the header has DoDeleteFile",
        "EX (FILE_DISPOSITION_INFORMATION_EX): the header has no FILE_DISPOSITION_INFORMATION_EX",
        "ATTRIBUTES (OBJECT_ATTRIBUTES): 6 fields, the header has 8",
        "ATTRIBUTES (OBJECT_ATTRIBUTES): field RootDirectory stands where the header has pad1",
        "ATTRIBUTES (OBJECT_ATTRIBUTES): field ObjectName stands where the header has RootDirectory",
        "ATTRIBUTES (OBJECT_ATTRIBUTES): field Attributes stands where the header has ObjectName",
        "ATTRIBUTES (OBJECT_ATTRIBUTES): field SecurityDescriptor stands where the header has Attributes",
        "ATTRIBUTES (OBJECT_ATTRIBUTES): field SecurityQualityOfService stands where the header has pad2",
    });
}

test "win32: the other plain declarations match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    com_abi.expectDecls(@import("d2d1.zig"), &.{});
    com_abi.expectDecls(@import("About.zig"), &.{
        // Menu commands of ours.
        "about_id: the headers have none",
        "help_id: the headers have none",
    });
}
