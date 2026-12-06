//! What is dragged onto a terminal from another program: files, whose
//! paths are pasted, quoted for the terminal's shell (drop.zig), and text,
//! which is pasted as it is, both through the paste protection, as macOS
//! pastes a drop (`performDragOperation` in
//! macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift) and GTK
//! does (`dtDrop` in src/apprt/gtk/class/surface.zig). A drag that carries
//! both pastes the files, as macOS reads the file of a pasteboard item
//! first (`getOpinionatedStringContents`).
//!
//! Each terminal's window has an OLE drop target (`Target`), registered
//! with RegisterDragDrop. WM_DROPFILES, which the window also accepts
//! (WS_EX_ACCEPTFILES), carries files only, and Windows sends it only to
//! a window with no drop target: it stays as what a terminal falls back
//! to when its target cannot be registered (`register`).
//! https://learn.microsoft.com/en-us/windows/win32/api/oleidl/nn-oleidl-idroptarget
//!
//! The program the drag comes from waits in DoDragDrop until `Drop`
//! returns, so `Drop` only reads what was dropped and leaves the paste,
//! which may ask first in a dialog, to a message the terminal posts to
//! itself (`Surface.queueDrop`), as macOS pastes from the next turn of its
//! main queue.
//!
//! The effect is always a copy, or a link where the source offers no
//! copy: never a move, after which the source would delete what it gave.

const std = @import("std");
const windows = std.os.windows;
const Allocator = std.mem.Allocator;

const win32 = @import("win32.zig");
const clipboard = @import("clipboard.zig");
const drop = @import("drop.zig");
const Shell = @import("../../termio/shell_integration.zig").Shell;
const Surface = @import("Surface.zig").Surface;

const log = std.log.scoped(.win32);

const HRESULT = win32.HRESULT;
const GUID = windows.GUID;
const DWORD = win32.DWORD;
const LONG = win32.LONG;
const ULONG = windows.ULONG;

const IID_IDropTarget: GUID = GUID.parse("{00000122-0000-0000-c000-000000000046}");

/// DROPEFFECT_* (oleidl.h): what a drop does to its source's data.
pub const effect_none: DWORD = 0;
pub const effect_copy: DWORD = 1;
pub const effect_move: DWORD = 2;
pub const effect_link: DWORD = 4;

/// DVASPECT_CONTENT and TYMED_HGLOBAL (objidl.h): the data itself, in a
/// global memory block.
const aspect_content: DWORD = 1;
pub const tymed_hglobal: DWORD = 1;

/// A point in screen coordinates, passed by value (windef.h).
pub const POINTL = extern struct { x: LONG, y: LONG };

/// A format a data object is asked for (objidl.h).
pub const FORMATETC = extern struct {
    cfFormat: u16,
    ptd: ?*anyopaque,
    dwAspect: DWORD,
    lindex: LONG,
    tymed: DWORD,

    fn global(format: win32.UINT) FORMATETC {
        return .{
            .cfFormat = @intCast(format),
            .ptd = null,
            .dwAspect = aspect_content,
            .lindex = -1,
            .tymed = tymed_hglobal,
        };
    }
};

/// What a data object hands over (objidl.h). Of the header's union only
/// the global block is declared: no other medium is asked for.
pub const STGMEDIUM = extern struct {
    tymed: DWORD,
    hGlobal: ?win32.HGLOBAL,
    pUnkForRelease: ?*anyopaque,
};

const Slot = *const anyopaque;

/// What a drag carries (objidl.h).
pub const IDataObject = extern struct {
    vtable: *const VTable,

    /// IUnknown and IDataObject, flattened.
    pub const VTable = extern struct {
        QueryInterface: Slot,
        AddRef: Slot,
        Release: Slot,
        /// The data in a medium of the caller's to free (ReleaseStgMedium).
        GetData: *const fn (*IDataObject, *FORMATETC, *STGMEDIUM) callconv(.winapi) HRESULT,
        GetDataHere: Slot,
        /// S_OK when GetData would give the format.
        QueryGetData: *const fn (*IDataObject, *FORMATETC) callconv(.winapi) HRESULT,
        GetCanonicalFormatEtc: Slot,
        SetData: Slot,
        EnumFormatEtc: Slot,
        DAdvise: Slot,
        DUnadvise: Slot,
        EnumDAdvise: Slot,
    };

    fn has(self: *IDataObject, format: win32.UINT) bool {
        // Not const in the headers; a data object only reads it.
        var asked: FORMATETC = .global(format);
        return self.vtable.QueryGetData(self, &asked) == win32.S_OK;
    }

    /// The global block of `format`, the caller's to release, or null.
    fn get(self: *IDataObject, format: win32.UINT) ?STGMEDIUM {
        var medium: STGMEDIUM = .{ .tymed = 0, .hGlobal = null, .pUnkForRelease = null };
        var asked: FORMATETC = .global(format);
        if (self.vtable.GetData(self, &asked, &medium) < 0) return null;
        if (medium.tymed != tymed_hglobal or medium.hGlobal == null) {
            win32.ReleaseStgMedium(&medium);
            return null;
        }
        return medium;
    }
};

/// Whether a drag offers something a terminal pastes: files or text.
fn offers(data: ?*IDataObject) bool {
    const d = data orelse return false;
    return d.has(win32.CF_HDROP) or d.has(win32.CF_UNICODETEXT);
}

/// What a drop pastes, in the allocator it was read with, and whether it
/// asks first whatever the core makes of the text (`drop.asks`).
pub const Dropped = struct {
    text: []u8,
    ask: bool,
};

/// A terminal's drop target: IDropTarget (oleidl.h). OLE keeps it from
/// RegisterDragDrop to RevokeDragDrop, and a program dragging over the
/// window reaches it through OLE meanwhile, so it is counted, on its own
/// memory, and outlives its terminal with nothing to act on (`surface`
/// null) should a reference be left after the window is gone.
pub const Target = extern struct {
    vtable: *const VTable,
    refs: std.atomic.Value(u32),
    /// The terminal, until its window is destroyed (`revoke`).
    surface: ?*Surface,
    /// Whether the drag over the window offers something to paste, from
    /// DragEnter to DragLeave or Drop: DragOver is not given the data
    /// again.
    offer: bool,

    pub const VTable = extern struct {
        QueryInterface: *const fn (*Target, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*Target) callconv(.winapi) ULONG,
        Release: *const fn (*Target) callconv(.winapi) ULONG,
        DragEnter: *const fn (*Target, ?*IDataObject, DWORD, POINTL, *DWORD) callconv(.winapi) HRESULT,
        DragOver: *const fn (*Target, DWORD, POINTL, *DWORD) callconv(.winapi) HRESULT,
        DragLeave: *const fn (*Target) callconv(.winapi) HRESULT,
        Drop: *const fn (*Target, ?*IDataObject, DWORD, POINTL, *DWORD) callconv(.winapi) HRESULT,
    };

    /// The process's own, rather than the app's: a reference may be let
    /// go after the app and its allocator are gone.
    const alloc = std.heap.smp_allocator;

    const target_vtable: VTable = .{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = releaseRef,
        .DragEnter = dragEnter,
        .DragOver = dragOver,
        .DragLeave = dragLeave,
        .Drop = dropped,
    };

    /// One reference, the caller's.
    pub fn create(surface: *Surface) Allocator.Error!*Target {
        const self = try alloc.create(Target);
        self.* = .{ .vtable = &target_vtable, .refs = .init(1), .surface = surface, .offer = false };
        return self;
    }

    pub fn release(self: *Target) void {
        _ = releaseRef(self);
    }

    fn queryInterface(self: *Target, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        for ([_]*const GUID{ &IID_IDropTarget, &win32.IID_IUnknown }) |known| {
            if (std.meta.eql(iid.*, known.*)) {
                _ = addRef(self);
                out.* = self;
                return win32.S_OK;
            }
        }
        out.* = null;
        return win32.E_NOINTERFACE;
    }

    fn addRef(self: *Target) callconv(.winapi) ULONG {
        return self.refs.fetchAdd(1, .monotonic) + 1;
    }

    fn releaseRef(self: *Target) callconv(.winapi) ULONG {
        const left = self.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) alloc.destroy(self);
        return left;
    }

    /// The effect a drop would have, of those the source allows: none
    /// where there is nothing to paste (`offer` false) or nothing to paste
    /// it into, and not while a prompt is open, as key and mouse input
    /// are dropped then (`Surface.dropFiles`).
    fn effectOf(self: *const Target, offer: bool, allowed: DWORD) DWORD {
        const surface = self.surface orelse return effect_none;
        if (!offer or !surface.app.canReenterCore()) return effect_none;
        if (allowed & effect_copy != 0) return effect_copy;
        if (allowed & effect_link != 0) return effect_link;
        return effect_none;
    }

    fn dragEnter(self: *Target, data: ?*IDataObject, _: DWORD, _: POINTL, effect: *DWORD) callconv(.winapi) HRESULT {
        self.offer = offers(data);
        effect.* = self.effectOf(self.offer, effect.*);
        return win32.S_OK;
    }

    fn dragOver(self: *Target, _: DWORD, _: POINTL, effect: *DWORD) callconv(.winapi) HRESULT {
        effect.* = self.effectOf(self.offer, effect.*);
        return win32.S_OK;
    }

    fn dragLeave(self: *Target) callconv(.winapi) HRESULT {
        self.offer = false;
        return win32.S_OK;
    }

    fn dropped(self: *Target, data: ?*IDataObject, _: DWORD, _: POINTL, effect: *DWORD) callconv(.winapi) HRESULT {
        self.offer = false;
        const taken = self.effectOf(offers(data), effect.*);
        effect.* = effect_none;
        if (taken == effect_none) return win32.S_OK;
        // Not null, as `effectOf` found. The app's allocator outlives
        // every terminal.
        const app_alloc, const shell = from: {
            const surface = self.surface.?;
            break :from .{ surface.app.core_app.alloc, surface.shell };
        };
        const read = readDrop(app_alloc, shell, data.?) catch |err| {
            log.warn("unable to read a drop err={}", .{err});
            return win32.S_OK;
        } orelse return win32.S_OK;
        // The data comes from another process, and COM handles this
        // thread's calls and sent messages while it waits for it: the
        // terminal is looked up again rather than trusted to be there.
        const surface = self.surface orelse {
            app_alloc.free(read.text);
            return win32.S_OK;
        };
        surface.queueDrop(read) catch |err| {
            app_alloc.free(read.text);
            log.warn("unable to keep a drop err={}", .{err});
            return win32.S_OK;
        };
        effect.* = taken;
        return win32.S_OK;
    }
};

/// What a drop of `data` pastes in a terminal that starts `shell`, in
/// `alloc`: the files' paths if it has files that name any, else its text
/// if it has text that is not empty, else null.
fn readDrop(alloc: Allocator, shell: ?Shell, data: *IDataObject) Allocator.Error!?Dropped {
    if (data.get(win32.CF_HDROP)) |got| {
        var medium = got;
        defer win32.ReleaseStgMedium(&medium);
        // An HDROP is its global block, which the medium frees: read with
        // DragQueryFileW, never ended with DragFinish.
        if (try drop.text(alloc, shell, @ptrCast(medium.hGlobal.?))) |text|
            return .{ .text = text, .ask = drop.asks(shell, text) };
    }
    if (data.get(win32.CF_UNICODETEXT)) |got| {
        var medium = got;
        defer win32.ReleaseStgMedium(&medium);
        const text = try clipboard.utf8FromGlobal(alloc, medium.hGlobal.?) orelse return null;
        if (text.len == 0) {
            alloc.free(text);
            return null;
        }
        return .{ .text = text, .ask = false };
    }
    return null;
}

/// Give `surface`'s window a drop target, where the app's thread has OLE
/// (`App.ole_initialized`): null without it, or when the target cannot be
/// made or registered, logged, and files dropped on the window then come
/// as WM_DROPFILES. The reference returned is the terminal's, let go by
/// `revoke`.
pub fn register(surface: *Surface) ?*Target {
    if (!surface.app.ole_initialized) return null;
    const target = Target.create(surface) catch {
        log.warn("no memory for a terminal's drop target", .{});
        return null;
    };
    const hr = win32.RegisterDragDrop(surface.hwnd, target);
    if (hr < 0) {
        log.warn("RegisterDragDrop failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        target.release();
        return null;
    }
    return target;
}

/// Take `surface`'s drop target, if it has one, from its window, which is
/// being destroyed: OLE lets go of it, and whoever still holds it finds
/// no terminal.
pub fn revoke(surface: *Surface) void {
    const target = surface.drop_target orelse return;
    surface.drop_target = null;
    const hr = win32.RevokeDragDrop(surface.hwnd);
    if (hr < 0) log.warn("RevokeDragDrop failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
    target.surface = null;
    target.release();
}
