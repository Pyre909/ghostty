const std = @import("std");
const builtin = @import("builtin");
const windows = @import("os/main.zig").windows;
const global = @import("global.zig");
const posix = std.posix;
const assert = @import("quirks.zig").inlineAssert;

const log = std.log.scoped(.pty);

/// Redeclare this winsize struct so we can just use a Zig struct. This
/// layout should be correct on all tested platforms. The defaults on this
/// are some reasonable screen size but you should probably not use them.
pub const winsize = extern struct {
    ws_row: u16 = 100,
    ws_col: u16 = 80,
    ws_xpixel: u16 = 800,
    ws_ypixel: u16 = 600,
};

/// How a pty is opened, beyond its size.
pub const OpenOptions = struct {
    /// Whether the terminal measures a grapheme cluster as one character
    /// (grapheme-width-method = unicode) rather than each codepoint on its
    /// own (legacy). Only Windows uses it: there a console host keeps its
    /// own screen buffer and cursor, so it must measure text as we do.
    grapheme_cluster: bool = true,

    /// See `Owner`.
    owner: ?Owner = null,
};

/// The top-level window a terminal is in, for the console host on Windows:
/// the owner of the hidden window the host makes for GetConsoleWindow.
/// Nothing elsewhere.
pub const Owner = if (builtin.target.os.tag == .windows) windows.HWND else void;

/// The processes a terminal's output waits for on Windows, which has them
/// both between a program and us: the program started in the console, and
/// the console's host. Each is a handle of the holder's own, or null where
/// there is none to be had. The apprt gives them its window's priority.
/// Nothing elsewhere: a pty is in the kernel.
pub const Processes = if (builtin.target.os.tag == .windows) struct {
    program: ?windows.HANDLE,
    host: ?windows.HANDLE,

    /// The access the handles have: what
    /// SetAdditionalForegroundBoostProcesses needs, and to ask which
    /// process one is.
    const access = windows.PROCESS_SET_INFORMATION |
        windows.PROCESS_QUERY_LIMITED_INFORMATION;

    /// A handle to `process`, the console's `what`.
    fn duplicate(process: windows.HANDLE, comptime what: []const u8) ?windows.HANDLE {
        return windows.duplicateHandleFor(process, access) catch |err| {
            log.warn("conpty: the console's " ++ what ++ " gets no foreground boost err={}", .{err});
            return null;
        };
    }

    pub fn deinit(self: Processes) void {
        if (self.program) |h| _ = windows.exp.kernel32.CloseHandle(h);
        if (self.host) |h| _ = windows.exp.kernel32.CloseHandle(h);
    }
} else void;

pub const Pty = switch (builtin.target.os.tag) {
    .windows => WindowsPty,
    .ios => NullPty,
    else => PosixPty,
};

/// The modes of a pty. Not all of these modes are supported on
/// all platforms but all platforms share the same mode struct.
///
/// The default values of fields in this struct are set to the
/// most typical values for a pty. This makes it easier for cross-platform
/// code which doesn't support all of the modes to work correctly.
pub const Mode = packed struct {
    /// ICANON on POSIX
    canonical: bool = true,

    /// ECHO on POSIX
    echo: bool = true,
};

pub const ProcessInfo = enum {
    /// The PID of the process that controls the PTY.
    foreground_pid,
    /// Gets the name of the slave PTY. Returned name points to an internal buffer
    /// so it should not be modified or freed.
    tty_name,

    pub fn Type(comptime info: ProcessInfo) type {
        return switch (info) {
            .foreground_pid => u64,
            .tty_name => [:0]const u8,
        };
    }
};

// A pty implementation that does nothing.
//
// TODO: This should be removed. This is only temporary until we have
// a termio that doesn't use a pty. This isn't used in any user-facing
// artifacts, this is just a stopgap to get compilation to work on iOS.
const NullPty = struct {
    pub const Error = OpenError || GetModeError || SetSizeError || ChildPreExecError;

    pub const Fd = posix.fd_t;

    master: Fd,
    slave: Fd,

    pub const OpenError = error{};

    pub fn open(size: winsize, opts: OpenOptions) OpenError!Pty {
        _ = size;
        _ = opts;
        return .{ .master = 0, .slave = 0 };
    }

    pub fn deinit(self: *Pty) void {
        _ = self;
    }

    pub const GetModeError = error{GetModeFailed};

    pub fn getMode(self: Pty) GetModeError!Mode {
        _ = self;
        return .{};
    }

    pub const SetSizeError = error{};

    pub fn setSize(self: *Pty, size: winsize) SetSizeError!void {
        _ = self;
        _ = size;
    }

    pub const ChildPreExecError = error{};

    pub fn childPreExec(self: Pty) ChildPreExecError!void {
        _ = self;
    }

    /// Get information about the process(es) attached to the PTY. Returns
    /// `null` if there was an error getting the information or the information
    /// is not available on a particular platform.
    pub fn getProcessInfo(_: *Pty, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        return null;
    }
};

/// Posix PTY creation and management. This is just a thin layer on top
/// of Posix syscalls. The caller is responsible for detail-oriented handling
/// of the returned file handles.
const PosixPty = struct {
    pub const Error = OpenError || GetModeError || GetSizeError || SetSizeError || ChildPreExecError;

    pub const Fd = posix.fd_t;

    const c = @import("pty-c");

    /// The file descriptors for the master and slave side of the pty.
    /// The slave side is never closed automatically by this struct
    /// so the caller is responsible for closing it if things
    /// go wrong.
    master: Fd,
    slave: Fd,

    /// Buffer for storage of slave tty name so that we don't have to recompute
    /// it every time we need it.
    tty_name_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined,
    /// The name of slave tty. If `null` it has not yet been computed or
    /// may not be available. Should not be accessed directly, but through
    /// `self.getProcessInfo(.tty_name)`
    tty_name: ?[:0]const u8 = null,

    pub const OpenError = error{OpenptyFailed};

    /// Open a new PTY with the given initial size.
    pub fn open(size: winsize, opts: OpenOptions) OpenError!Pty {
        _ = opts;

        // Need to copy so that it becomes non-const.
        var sizeCopy = size;

        var master_fd: Fd = undefined;
        var slave_fd: Fd = undefined;
        if (c.openpty(
            &master_fd,
            &slave_fd,
            null,
            null,
            @ptrCast(&sizeCopy),
        ) < 0)
            return error.OpenptyFailed;
        errdefer {
            _ = posix.system.close(master_fd);
            _ = posix.system.close(slave_fd);
        }

        // Set CLOEXEC on the master fd, only the slave fd should be inherited
        // by the child process (shell/command).
        cloexec: {
            const flags = posix.system.fcntl(master_fd, posix.F.GETFD);
            if (flags == -1) {
                log.warn("error getting flags for master fd err=E{s}", .{@tagName(posix.errno(-1))});
                break :cloexec;
            }

            switch (posix.errno(posix.system.fcntl(
                master_fd,
                posix.F.SETFD,
                flags | posix.FD_CLOEXEC,
            ))) {
                .SUCCESS => {},
                else => |e| log.warn("error setting CLOEXEC on master fd err=E{}", .{e}),
            }
        }

        // Enable UTF-8 mode. I think this is on by default on Linux but it
        // is NOT on by default on macOS so we ensure that it is always set.
        var attrs: c.termios = undefined;
        if (c.tcgetattr(master_fd, &attrs) != 0)
            return error.OpenptyFailed;
        attrs.c_iflag |= c.IUTF8;
        if (c.tcsetattr(master_fd, c.TCSANOW, &attrs) != 0)
            return error.OpenptyFailed;

        return .{
            .master = master_fd,
            .slave = slave_fd,
            .tty_name_buf = undefined,
            .tty_name = null,
        };
    }

    pub fn deinit(self: *Pty) void {
        _ = posix.system.close(self.master);
        self.* = undefined;
    }

    pub const GetModeError = error{GetModeFailed};

    pub fn getMode(self: Pty) GetModeError!Mode {
        var attrs: c.termios = undefined;
        if (c.tcgetattr(self.master, &attrs) != 0)
            return error.GetModeFailed;

        return .{
            .canonical = (attrs.c_lflag & c.ICANON) != 0,
            .echo = (attrs.c_lflag & c.ECHO) != 0,
        };
    }

    pub const GetSizeError = error{IoctlFailed};

    /// Return the size of the pty.
    pub fn getSize(self: Pty) GetSizeError!winsize {
        var ws: winsize = undefined;
        if (c.ioctl(self.master, c.TIOCGWINSZ, @intFromPtr(&ws)) < 0)
            return error.IoctlFailed;

        return ws;
    }

    pub const SetSizeError = error{IoctlFailed};

    /// Set the size of the pty.
    pub fn setSize(self: *Pty, size: winsize) SetSizeError!void {
        if (c.ioctl(self.master, c.TIOCSWINSZ, @intFromPtr(&size)) < 0)
            return error.IoctlFailed;
    }

    pub const ChildPreExecError = error{ OperationNotSupported, ProcessGroupFailed, SetControllingTerminalFailed };

    /// This should be called prior to exec in the forked child process
    /// in order to setup the tty properly.
    pub fn childPreExec(self: Pty) ChildPreExecError!void {
        // Reset our signals
        var sa: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.ABRT, &sa, null);
        posix.sigaction(posix.SIG.ALRM, &sa, null);
        posix.sigaction(posix.SIG.BUS, &sa, null);
        posix.sigaction(posix.SIG.CHLD, &sa, null);
        posix.sigaction(posix.SIG.FPE, &sa, null);
        posix.sigaction(posix.SIG.HUP, &sa, null);
        posix.sigaction(posix.SIG.ILL, &sa, null);
        posix.sigaction(posix.SIG.INT, &sa, null);
        posix.sigaction(posix.SIG.PIPE, &sa, null);
        posix.sigaction(posix.SIG.SEGV, &sa, null);
        posix.sigaction(posix.SIG.TRAP, &sa, null);
        posix.sigaction(posix.SIG.TERM, &sa, null);
        posix.sigaction(posix.SIG.QUIT, &sa, null);

        // Create a new process group
        if (c.setsid() < 0) return error.ProcessGroupFailed;

        // Set controlling terminal
        switch (posix.errno(c.ioctl(self.slave, c.TIOCSCTTY, @as(c_ulong, 0)))) {
            .SUCCESS => {},
            else => |err| {
                log.err("error setting controlling terminal errno={}", .{err});
                return error.SetControllingTerminalFailed;
            },
        }

        // Can close master/slave pair now
        _ = posix.system.close(self.slave);
        _ = posix.system.close(self.master);
    }

    /// Get information about the process(es) attached to the PTY. Returns
    /// `null` if there was an error getting the information or the information
    /// is not available on a particular platform.
    pub fn getProcessInfo(self: *PosixPty, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        return switch (info) {
            .foreground_pid => {
                switch (builtin.target.os.tag) {
                    .linux => {
                        const linux = std.os.linux;
                        var pgrp: i32 = undefined;
                        const rc = linux.tcgetpgrp(self.master, &pgrp);
                        switch (rc) {
                            0 => return @intCast(pgrp), // SUCCESS
                            else => return null, // Anything else
                        }
                    },
                    else => {
                        const rc = c.tcgetpgrp(self.master);
                        if (rc < 0) return null;
                        return @intCast(rc);
                    },
                }
            },
            .tty_name => {
                if (self.tty_name) |tty_name| return tty_name;

                switch (builtin.target.os.tag) {
                    .macos => {
                        // The macOS TIOCPTYGNAME ioctl does not allow us to
                        // specify the length of the buffer passed to it, but
                        // expects it to be at least 128 bytes long.
                        assert(self.tty_name_buf.len >= 128);
                        switch (posix.errno(c.ioctl(self.master, c.TIOCPTYGNAME, @intFromPtr(&self.tty_name_buf)))) {
                            .SUCCESS => {
                                const tty_name: [:0]const u8 = std.mem.sliceTo(&self.tty_name_buf, 0);
                                self.tty_name = tty_name;
                                return tty_name;
                            },
                            else => |err| {
                                log.err("error getting name of slave PTY errno={t}", .{err});
                                return null;
                            },
                        }
                    },
                    .linux => {
                        if (c.ptsname_r(self.master, &self.tty_name_buf, self.tty_name_buf.len) != 0) return null;
                        const tty_name: [:0]const u8 = std.mem.sliceTo(&self.tty_name_buf, 0);
                        self.tty_name = tty_name;
                        return tty_name;
                    },
                    else => return null,
                }
            },
        };
    }
};

/// Windows PTY creation and management.
const WindowsPty = struct {
    pub const Error = OpenError || GetSizeError || SetSizeError;

    pub const Fd = windows.HANDLE;

    /// The pseudoconsole functions a pty is made with, which also resize
    /// and close it: those of Microsoft's ConPTY package
    /// (Microsoft.Windows.Console.ConPTY) when its conpty.dll and
    /// OpenConsole.exe are beside the executable, else kernel32's.
    /// kernel32's resize did resize a pseudoconsole the package made, and
    /// its close did not fail on one, on the Windows 11 tried, but neither
    /// is documented, so a pty keeps the functions that made it.
    ///
    /// kernel32's start the system's conhost.exe, which drops the Kitty
    /// graphics protocol and the replies to OSC 10, 52 and 5522, and
    /// measures some clusters (emoji with skin tone modifiers, ZWJ
    /// sequences, decomposed accents) wider than we do, so a program's
    /// cursor drifts from ours after them. The package's OpenConsole.exe
    /// passes those sequences on, and open tells it to measure as we do.
    const ConPty = struct {
        create: *const @TypeOf(windows.exp.kernel32.CreatePseudoConsole) = &windows.exp.kernel32.CreatePseudoConsole,
        resize: *const @TypeOf(windows.exp.kernel32.ResizePseudoConsole) = &windows.exp.kernel32.ResizePseudoConsole,
        close: *const @TypeOf(windows.exp.kernel32.ClosePseudoConsole) = &windows.exp.kernel32.ClosePseudoConsole,
        /// What the package does beyond kernel32: null with kernel32's
        /// functions, and with a conpty.dll that lacks it.
        clear: ?*const Clear = null,
        reparent: ?*const Reparent = null,
        release: ?*const Release = null,
        host: ?*const Host = null,
        source: Source,

        /// ConptyClearPseudoConsole: clear the host's screen, but for the
        /// cursor's row, which goes to the top, if the second is TRUE.
        const Clear = fn (windows.HPCON, windows.BOOL) callconv(.winapi) windows.HRESULT;
        /// ConptyReparentPseudoConsole: the owner of the console's window.
        const Reparent = fn (windows.HPCON, windows.HWND) callconv(.winapi) windows.HRESULT;
        /// ConptyReleasePseudoConsole: the console ends with its last program.
        const Release = fn (windows.HPCON) callconv(.winapi) windows.HRESULT;
        /// ConptyDuplicateHostProcessHandle: a handle to the host, with
        /// the access given.
        const Host = fn (windows.HPCON, windows.DWORD, *windows.HANDLE) callconv(.winapi) windows.HRESULT;

        /// Where the functions came from: the package, or kernel32 and
        /// why.
        const Source = enum {
            /// The package's conpty.dll.
            package,
            /// No conpty.dll beside the executable, or the folder or a
            /// path in it could not be had.
            no_dll,
            /// conpty.dll without OpenConsole.exe beside it. The DLL would
            /// then start one from a folder named for the machine's
            /// architecture, a layout we do not install and so refuse, or
            /// else the system's conhost.exe, and succeed either way, so
            /// this is the only place the gap can be seen.
            no_open_console,
            /// conpty.dll did not load.
            load_failed,
            /// conpty.dll lacks one of the three functions kernel32 has.
            no_export,
            /// The package's create failed, so kernel32's made the
            /// pseudoconsole: its DLL starts OpenConsole.exe itself, which
            /// a copy of it that is not a program, or a policy that allows
            /// only ghostty.exe, stops.
            create_failed,
        };

        /// The source whose host an open last logged above debug, as its
        /// tag, or none yet: every terminal opens a pty, and each would
        /// otherwise log the same host again.
        var logged = std.atomic.Value(u8).init(std.math.maxInt(u8));

        /// Whether to log the host of an open with `source` at debug
        /// rather than its own level: after the first, while the source
        /// stays the same.
        fn quiet(source: Source) bool {
            return logged.swap(@backingInt(source), .monotonic) == @backingInt(source);
        }

        /// Log the host an open uses, as `quiet` says.
        fn note(
            source: Source,
            comptime level: std.log.Level,
            comptime format: []const u8,
            args: anytype,
        ) void {
            if (quiet(source)) return log.debug(format, args);
            switch (level) {
                .info => log.info(format, args),
                .warn => log.warn(format, args),
                else => comptime unreachable,
            }
        }

        /// What `init` gives in a test that sets it: the package's files
        /// are not beside the test program.
        var test_init: if (builtin.is_test) ?*const fn () ConPty else void =
            if (builtin.is_test) null else {};

        /// The functions for a pty opened now, from the executable's
        /// folder, not this module's: a program that embeds libghostty
        /// gets the package only with both files beside its own
        /// executable. Each open looks again: after the first,
        /// LoadLibraryExW finds conpty.dll loaded and raises its reference
        /// count, which nothing lowers, so the pseudoconsoles made with it
        /// can always be closed through it.
        fn init() ConPty {
            if (builtin.is_test) if (test_init) |f| return f();
            const alloc = global.alloc();
            const dir = std.process.executableDirPathAlloc(global.io(), alloc) catch |err| {
                note(.no_dll, .warn, "conpty: using the system's, the executable's folder is unknown err={}", .{err});
                return .{ .source = .no_dll };
            };
            defer alloc.free(dir);
            return load(alloc, dir);
        }

        /// The package's functions if `dir`, an absolute path, holds
        /// conpty.dll and OpenConsole.exe, else kernel32's. A conpty.dll
        /// that loads but lacks a function is freed at once.
        fn load(alloc: std.mem.Allocator, dir: []const u8) ConPty {
            return loadPaths(alloc, dir) catch |err| {
                note(.no_dll, .warn, "conpty: using the system's, a path in {s} could not be made err={}", .{ dir, err });
                return .{ .source = .no_dll };
            };
        }

        fn loadPaths(alloc: std.mem.Allocator, dir: []const u8) !ConPty {
            const io = global.io();
            const dll = try std.fs.path.join(alloc, &.{ dir, "conpty.dll" });
            defer alloc.free(dll);
            std.Io.Dir.accessAbsolute(io, dll, .{}) catch |err| {
                note(.no_dll, .info, "conpty: using the system's, no {s} err={}", .{ dll, err });
                return .{ .source = .no_dll };
            };

            const open_console = try std.fs.path.join(alloc, &.{ dir, "OpenConsole.exe" });
            defer alloc.free(open_console);
            std.Io.Dir.accessAbsolute(io, open_console, .{}) catch |err| {
                note(.no_open_console, .warn, "conpty: using the system's, {s} without {s} err={}", .{ dll, open_console, err });
                return .{ .source = .no_open_console };
            };

            const dll_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, dll);
            defer alloc.free(dll_w);
            // With no critical-error box for this load: for a conpty.dll
            // that is no image, such as one cut short, the loader would
            // otherwise show "Bad Image" and wait for it to be answered,
            // holding the terminal that is opening. Such a DLL is reported
            // below and the system's ConPTY used. This thread's mode only,
            // and back as it was after: the process's mode is the
            // program's, which may embed libghostty. Microsoft's
            // SetThreadErrorMode page explains this mode as preventing
            // "error mode dialogs from hanging the application".
            var mode: windows.DWORD = undefined;
            const no_box = windows.exp.kernel32.SetThreadErrorMode(
                windows.exp.kernel32.GetThreadErrorMode() | windows.SEM_FAILCRITICALERRORS,
                &mode,
            ) != windows.FALSE;
            defer if (no_box) {
                _ = windows.exp.kernel32.SetThreadErrorMode(mode, null);
            };
            const module = windows.exp.kernel32.LoadLibraryExW(
                dll_w,
                null,
                windows.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | windows.LOAD_LIBRARY_SEARCH_SYSTEM32,
            ) orelse {
                note(.load_failed, .warn, "conpty: using the system's, {s} did not load err={}", .{ dll, windows.GetLastError() });
                return .{ .source = .load_failed };
            };

            var conpty: ConPty = .{ .source = .package };
            inline for (.{
                .{ "create", "ConptyCreatePseudoConsole" },
                .{ "resize", "ConptyResizePseudoConsole" },
                .{ "close", "ConptyClosePseudoConsole" },
            }) |f| {
                const proc = windows.exp.kernel32.GetProcAddress(module, f[1]) orelse {
                    note(.no_export, .warn, "conpty: using the system's, {s} has no {s} err={}", .{ dll, f[1], windows.GetLastError() });
                    _ = windows.exp.kernel32.FreeLibrary(module);
                    return .{ .source = .no_export };
                };
                @field(conpty, f[0]) = @ptrCast(@alignCast(proc));
            }
            conpty.clear = @ptrCast(@alignCast(windows.exp.kernel32.GetProcAddress(module, "ConptyClearPseudoConsole")));
            conpty.reparent = @ptrCast(@alignCast(windows.exp.kernel32.GetProcAddress(module, "ConptyReparentPseudoConsole")));
            conpty.release = @ptrCast(@alignCast(windows.exp.kernel32.GetProcAddress(module, "ConptyReleasePseudoConsole")));
            conpty.host = @ptrCast(@alignCast(windows.exp.kernel32.GetProcAddress(module, "ConptyDuplicateHostProcessHandle")));
            note(.package, .info, "conpty: using {s}", .{dll});
            return conpty;
        }
    };

    /// Ours: what the console's program writes, read here.
    out_pipe: windows.HANDLE,
    /// Ours: what is written here, the console's program reads.
    in_pipe: windows.HANDLE,
    console: Console,
    size: winsize,

    /// The console host on the other side of the pipes.
    pub const Console = union(enum) {
        /// A pseudoconsole we made, which keeps the host's ends of the
        /// pipes until it is closed.
        conpty: struct {
            pseudo_console: windows.HPCON,
            functions: ConPty,
            out_pipe_pty: windows.HANDLE,
            in_pipe_pty: windows.HANDLE,
        },
        /// A console Windows handed to us (`openHandoff`).
        handoff: Handoff,
        /// A console that `endConsole` closed: only our ends of the
        /// pipes are left.
        ended,
    };

    /// The handles of a console that Windows handed to the default
    /// terminal through ITerminalHandoff3::EstablishPtyHandoff, all owned
    /// by the pty once `openHandoff` succeeds. The host is the console
    /// server, an OpenConsole.exe. While `reference` is open the host
    /// outlives every program of the console; once it is released (the
    /// first `setSize` does, as Windows Terminal releases it after its
    /// first resize) the host ends with the console's last program, as a
    /// console window does. Closing `signal` ends the host at once, and
    /// with it every program of the console: the only way to end them,
    /// as the handle to the program that comes with a handoff has no
    /// PROCESS_TERMINATE access.
    pub const Handoff = struct {
        /// The write end of the host's signal pipe: resize and the like,
        /// as ConptyResizePseudoConsole sends them.
        signal: windows.HANDLE,
        /// A handle to the console's reference object; null once released.
        reference: ?windows.HANDLE,
        /// The console server process, which ends with the console.
        server: windows.HANDLE,

        /// Send the host `message`. It reads its signal pipe on a thread
        /// of its own, so a message this small never waits. The result is
        /// what the ConPTY functions, which write to the same pipe of a
        /// pseudoconsole, return.
        fn send(self: *const Handoff, message: []const u16) windows.HRESULT {
            const bytes = std.mem.sliceAsBytes(message);
            var put: windows.DWORD = 0;
            if (windows.exp.kernel32.WriteFile(self.signal, bytes.ptr, @intCast(bytes.len), &put, null) == windows.FALSE)
                return hresult(windows.GetLastError());
            return if (put == bytes.len) windows.S_OK else hresult(.WRITE_FAULT);
        }
    };

    /// HRESULT_FROM_WIN32, for an error.
    fn hresult(err: std.os.windows.Win32Error) windows.HRESULT {
        return @bitCast(@as(u32, 0x80070000) | @backingInt(err));
    }

    /// Whether a console host needs nothing more said after a message to
    /// it gave `result`: it took the message, or it has ended, which
    /// closes the read end of its signal pipe.
    fn told(result: windows.HRESULT) bool {
        return result == windows.S_OK or
            result == hresult(.NO_DATA) or
            result == hresult(.BROKEN_PIPE);
    }

    /// The signal pipe's messages, a private protocol between ConPTY and
    /// its console host: a u16 code, then the message's own data.
    /// Ref: https://github.com/microsoft/terminal/blob/d61c5f920adbc27ae2ee41bd02dd4d5f846818ed/src/host/PtySignalInputThread.hpp#L39-L51
    ///
    /// Show the console's window or hide it (PtySignal::ShowHideWindow): a
    /// u16, not 0 to show it (ShowHideData).
    const signal_show: u16 = 1;
    /// Clear the screen (PtySignal::ClearBuffer): a u16, not 0 to keep
    /// the cursor's row (ClearBufferData). The hosts of Windows Terminal
    /// 1.22 before 1.22.12111 and 1.23 before 1.23.12102 read no data
    /// after the code. A word a host does not know as a code ends the
    /// console, with all that runs in it.
    /// Ref: https://github.com/microsoft/terminal/commit/fc0a06c3b6cae2ede1326eef202a800244365ebd
    const signal_clear: u16 = 2;
    /// Give the console's window an owner (PtySignal::SetParent): the
    /// owner's handle as a u64 (SetParentData).
    const signal_owner: u16 = 3;
    /// Resize (PtySignal::ResizeWindow): the width and height in
    /// characters (ResizeWindowData).
    const signal_resize: u16 = 8;

    pub const OpenError = error{Unexpected};

    /// The two pipes of a pty, both ends.
    const Pipes = struct {
        out_pipe: windows.HANDLE,
        in_pipe: windows.HANDLE,
        out_pipe_pty: windows.HANDLE,
        in_pipe_pty: windows.HANDLE,

        fn close(self: Pipes) void {
            _ = windows.exp.kernel32.CloseHandle(self.in_pipe_pty);
            _ = windows.exp.kernel32.CloseHandle(self.in_pipe);
            _ = windows.exp.kernel32.CloseHandle(self.out_pipe_pty);
            _ = windows.exp.kernel32.CloseHandle(self.out_pipe);
        }
    };

    /// The most columns or rows a console can have: it measures in
    /// SHORTs, half the range of a winsize's fields.
    const max_console = std.math.maxInt(@FieldType(windows.COORD, "X"));

    /// The console's size for `size`: a size past a console's range is
    /// clamped to the largest it can have rather than cast (which is
    /// illegal behavior from 32768 up).
    fn consoleSize(size: winsize) windows.COORD {
        return .{
            .X = @min(size.ws_col, max_console),
            .Y = @min(size.ws_row, max_console),
        };
    }

    /// Open a new PTY with the given initial size.
    pub fn open(size: winsize, opts: OpenOptions) OpenError!Pty {
        const pipes = try openPipes();
        errdefer pipes.close();

        var conpty: ConPty = .init();
        var pseudo_console: windows.HPCON = undefined;
        const coord = consoleSize(size);
        // The package's host is told how the terminal measures text, so
        // that its cursor stays with ours: as graphemes under
        // grapheme-width-method = unicode, by each codepoint's wcwidth
        // under legacy. Each agreed with us on every cluster tried, where
        // the package's other settings did not. A program that switches
        // mode 2027 changes our measurement but not the host's, which is
        // fixed here. kernel32's get none: conhost.exe measured the same
        // with and without the graphemes flag, and the others are not
        // measured there.
        const flags: windows.DWORD = if (conpty.source != .package) 0 else if (opts.grapheme_cluster)
            windows.PSEUDOCONSOLE_GLYPH_WIDTH_GRAPHEMES
        else
            windows.PSEUDOCONSOLE_GLYPH_WIDTH_WCSWIDTH;
        var result = conpty.create(coord, pipes.in_pipe_pty, pipes.out_pipe_pty, flags, &pseudo_console);
        // Where the package's create fails, kernel32's may still work: the
        // files were there, but its OpenConsole.exe may not start.
        if (result != windows.S_OK and conpty.source == .package) {
            ConPty.note(.create_failed, .warn, "conpty: using the system's, the package's pseudoconsole failed err=0x{x}", .{@as(u32, @bitCast(result))});
            conpty = .{ .source = .create_failed };
            result = conpty.create(coord, pipes.in_pipe_pty, pipes.out_pipe_pty, 0, &pseudo_console);
        }
        if (result != windows.S_OK) {
            log.err("conpty: no pseudoconsole err=0x{x}", .{@as(u32, @bitCast(result))});
            return error.Unexpected;
        }

        var pty: Pty = .{
            .out_pipe = pipes.out_pipe,
            .in_pipe = pipes.in_pipe,
            .console = .{ .conpty = .{
                .pseudo_console = pseudo_console,
                .functions = conpty,
                .out_pipe_pty = pipes.out_pipe_pty,
                .in_pipe_pty = pipes.in_pipe_pty,
            } },
            .size = size,
        };
        // Before a program is in the console, so that none finds its
        // window without one.
        if (opts.owner) |owner| pty.setOwner(owner);
        return pty;
    }

    /// A pty for a console handed to us, and the host's ends of its pipes
    /// to return from EstablishPtyHandoff: the caller owns those two (COM
    /// closes them once it has copied them to the host). The pty owns
    /// `handoff` once this succeeds; on a failure it is the caller's
    /// still. The host learns the size from the first `setSize`.
    pub fn openHandoff(handoff: Handoff) OpenError!struct {
        pty: Pty,
        /// The host reads its program's input from it.
        host_in: windows.HANDLE,
        /// The host writes its program's output to it.
        host_out: windows.HANDLE,
    } {
        const pipes = try openPipes();
        return .{
            .pty = .{
                .out_pipe = pipes.out_pipe,
                .in_pipe = pipes.in_pipe,
                .console = .{ .handoff = handoff },
                .size = .{ .ws_row = 0, .ws_col = 0, .ws_xpixel = 0, .ws_ypixel = 0 },
            },
            .host_in = pipes.in_pipe_pty,
            .host_out = pipes.out_pipe_pty,
        };
    }

    /// End the console now, as closing a console window does: its
    /// programs get CTRL_CLOSE_EVENT and end after their handlers (a
    /// handed-off console's end at once). Our ends of the pipes stay
    /// until `deinit`, so a reader still drains what the host writes on
    /// its way out, and ClosePseudoConsole cannot block on a full pipe.
    pub fn endConsole(self: *Pty) void {
        switch (self.console) {
            .conpty => |c| {
                _ = windows.exp.kernel32.CloseHandle(c.in_pipe_pty);
                _ = windows.exp.kernel32.CloseHandle(c.out_pipe_pty);
                c.functions.close(c.pseudo_console);
            },
            .handoff => |h| closeHandoff(h),
            .ended => return,
        }
        self.console = .ended;
    }

    /// The console server of a handed-off console, which ends with the
    /// console; null for any other pty, or once `endConsole` closed it.
    pub fn handoffServer(self: *const Pty) ?windows.HANDLE {
        return switch (self.console) {
            .handoff => |h| h.server,
            .conpty, .ended => null,
        };
    }

    /// `program`, which was started in this console, and the console's
    /// host. A pseudoconsole's host is had only through the package.
    pub fn processes(self: *const Pty, program: windows.HANDLE) Processes {
        return .{
            .program = Processes.duplicate(program, "program"),
            .host = switch (self.console) {
                .conpty => |c| host: {
                    const host = c.functions.host orelse break :host null;
                    var h: windows.HANDLE = undefined;
                    const result = host(c.pseudo_console, Processes.access, &h);
                    if (result != windows.S_OK) {
                        log.warn("conpty: the console's host gets no foreground boost err=0x{x}", .{@as(u32, @bitCast(result))});
                        break :host null;
                    }
                    break :host h;
                },
                .handoff => |h| Processes.duplicate(h.server, "host"),
                .ended => null,
            },
        };
    }

    /// Close a handed-off console: the signal pipe and the reference
    /// first, which ends the console and its programs.
    fn closeHandoff(handoff: Handoff) void {
        _ = windows.exp.kernel32.CloseHandle(handoff.signal);
        if (handoff.reference) |r| _ = windows.exp.kernel32.CloseHandle(r);
        _ = windows.exp.kernel32.CloseHandle(handoff.server);
    }

    /// The pipe the console reads its input from: our end, which does
    /// overlapped I/O, and the console's, which does not.
    ///
    /// Our end is written to through libxev, whose IOCP backend only does
    /// overlapped I/O. The ends of a CreatePipe pipe cannot, and one made
    /// with CreateNamedPipeW has a name every other program can see and,
    /// by taking it first, keep this terminal from opening. So the pipe is
    /// made below both, as Zig makes its own (`windowsCreatePipe` in
    /// std.Io.Threaded): created under the pipe device with no name, and
    /// its other end opened through the first.
    fn openInPipe() OpenError![2]windows.HANDLE {
        const ntdll = windows.exp.ntdll;
        var io_status: windows.IO_STATUS_BLOCK = undefined;

        var device_name: windows.UNICODE_STRING = .init(
            std.unicode.utf8ToUtf16LeStringLiteral("\\Device\\NamedPipe\\"),
        );
        var device_attrs: windows.OBJECT_ATTRIBUTES = .{ .ObjectName = &device_name };
        var device: windows.HANDLE = undefined;
        switch (ntdll.NtOpenFile(
            &device,
            .{ .STANDARD = .{ .SYNCHRONIZE = true } },
            &device_attrs,
            &io_status,
            windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE,
            windows.FILE_SYNCHRONOUS_IO_NONALERT,
        )) {
            .SUCCESS => {},
            else => |status| return windows.unexpectedStatus(status),
        }
        defer _ = windows.exp.kernel32.CloseHandle(device);

        // How long WaitNamedPipe waits, which takes a name; the call wants
        // one all the same. In 100 ns, negative for a duration.
        const timeout: windows.LARGE_INTEGER = -120 * std.time.ns_per_s / 100;

        // The default attributes have an empty name.
        var ours_attrs: windows.OBJECT_ATTRIBUTES = .{ .RootDirectory = device };
        var ours: windows.HANDLE = undefined;
        switch (ntdll.NtCreateNamedPipeFile(
            &ours,
            .{ .GENERIC = .{ .WRITE = true }, .STANDARD = .{ .SYNCHRONIZE = true } },
            &ours_attrs,
            &io_status,
            // The other end may only read.
            windows.FILE_SHARE_READ,
            windows.FILE_CREATE,
            // Not synchronous: overlapped.
            0,
            windows.FILE_PIPE_BYTE_STREAM_TYPE,
            windows.FILE_PIPE_BYTE_STREAM_MODE,
            windows.FILE_PIPE_QUEUE_OPERATION,
            1,
            0,
            4096,
            &timeout,
        )) {
            .SUCCESS => {},
            else => |status| return windows.unexpectedStatus(status),
        }
        errdefer _ = windows.exp.kernel32.CloseHandle(ours);

        var theirs_attrs: windows.OBJECT_ATTRIBUTES = .{ .RootDirectory = ours };
        var theirs: windows.HANDLE = undefined;
        switch (ntdll.NtOpenFile(
            &theirs,
            .{ .GENERIC = .{ .READ = true }, .STANDARD = .{ .SYNCHRONIZE = true } },
            &theirs_attrs,
            &io_status,
            0,
            windows.FILE_SYNCHRONOUS_IO_NONALERT | windows.FILE_NON_DIRECTORY_FILE,
        )) {
            .SUCCESS => {},
            else => |status| return windows.unexpectedStatus(status),
        }

        return .{ ours, theirs };
    }

    fn openPipes() OpenError!Pipes {
        var pty: Pipes = undefined;

        pty.in_pipe, pty.in_pipe_pty = try openInPipe();
        errdefer {
            _ = windows.exp.kernel32.CloseHandle(pty.in_pipe);
            _ = windows.exp.kernel32.CloseHandle(pty.in_pipe_pty);
        }

        if (windows.exp.kernel32.CreatePipe(&pty.out_pipe, &pty.out_pipe_pty, null, 0) == windows.FALSE) {
            return windows.unexpectedError(windows.GetLastError());
        }
        errdefer {
            _ = windows.exp.kernel32.CloseHandle(pty.out_pipe);
            _ = windows.exp.kernel32.CloseHandle(pty.out_pipe_pty);
        }

        const SetHandleInformation = struct {
            fn f(hObject: windows.HANDLE) !void {
                if (windows.exp.kernel32.SetHandleInformation(
                    hObject,
                    windows.HANDLE_FLAG_INHERIT,
                    0,
                ) == windows.FALSE) {
                    return windows.unexpectedError(windows.GetLastError());
                }
            }
        };

        try SetHandleInformation.f(pty.in_pipe);
        try SetHandleInformation.f(pty.in_pipe_pty);
        try SetHandleInformation.f(pty.out_pipe);
        try SetHandleInformation.f(pty.out_pipe_pty);
        return pty;
    }

    pub fn deinit(self: *Pty) void {
        switch (self.console) {
            .conpty => |c| {
                (Pipes{
                    .out_pipe = self.out_pipe,
                    .in_pipe = self.in_pipe,
                    .out_pipe_pty = c.out_pipe_pty,
                    .in_pipe_pty = c.in_pipe_pty,
                }).close();
                c.functions.close(c.pseudo_console);
            },
            .handoff, .ended => {
                self.endConsole();
                _ = windows.exp.kernel32.CloseHandle(self.in_pipe);
                _ = windows.exp.kernel32.CloseHandle(self.out_pipe);
            },
        }
        self.* = undefined;
    }

    pub const GetSizeError = error{};

    /// Return the size of the pty.
    pub fn getSize(self: Pty) GetSizeError!winsize {
        return self.size;
    }

    pub const SetSizeError = error{ResizeFailed};

    /// Set the size of the pty. A console whose host has ended takes it
    /// too, as a posix pty does once its programs have ended: the
    /// terminal still shows what they wrote, at its own size.
    pub fn setSize(self: *Pty, size: winsize) SetSizeError!void {
        switch (self.console) {
            .conpty => |c| {
                const result = c.functions.resize(
                    c.pseudo_console,
                    consoleSize(size),
                );
                if (!told(result)) return error.ResizeFailed;
            },
            .handoff => |*h| {
                const result = h.send(&.{
                    signal_resize,
                    @min(size.ws_col, max_console),
                    @min(size.ws_row, max_console),
                });
                if (!told(result)) {
                    log.warn("handoff: resize not sent err=0x{x}", .{@as(u32, @bitCast(result))});
                    return error.ResizeFailed;
                }
                // The host has our size: the console may now end with
                // its last program, as Windows Terminal lets it
                // (ConptyConnection::Start releases it after its first
                // resize).
                if (h.reference) |r| {
                    _ = windows.exp.kernel32.CloseHandle(r);
                    h.reference = null;
                }
            },
            // No console left to tell.
            .ended => {},
        }
        self.size = size;
    }

    /// Clear the console host's screen but for the cursor's row, which
    /// goes to the top, for `Termio.clearScreen`. The host keeps a screen
    /// of its own and places what its programs write by it: left as it
    /// was, the next line would land at the cursor's old row. kernel32
    /// has no function for this, so with its host that is what happens.
    ///
    /// The host clears around its own cursor when its signal thread reads
    /// the message, and does not answer. Output on its way meanwhile, in
    /// either direction of the clear, leaves the two screens apart by its
    /// rows until the host next draws all of its screen.
    /// Ref: https://github.com/microsoft/terminal/blob/d61c5f920adbc27ae2ee41bd02dd4d5f846818ed/src/host/PtySignalInputThread.cpp
    pub fn clearConsole(self: *Pty) void {
        const result = switch (self.console) {
            .conpty => |c| (c.functions.clear orelse return)(c.pseudo_console, windows.TRUE),
            // A handed-off console's host is of the version Windows
            // Terminal has, which says nothing of it here. So the data is
            // the code again: "keep the row" to a host that reads it, and
            // one that does not clears twice.
            .handoff => |h| h.send(&.{ signal_clear, signal_clear }),
            .ended => return,
        };
        if (!told(result)) log.warn("conpty: the host's screen not cleared err=0x{x}", .{@as(u32, @bitCast(result))});
    }

    /// Make `owner` the owner of the console's window, the hidden one
    /// GetConsoleWindow gives a program. A program shows a message box, a
    /// file dialog or a sign-in window over it, and with it over ours; and
    /// when that closes, Windows activates the console's window, whose
    /// host gives the focus to its owner. With no owner the focus is lost
    /// and typing goes nowhere until our window is clicked, as with
    /// kernel32's host, which has no function for this.
    ///
    /// Windows takes the owner away when that window is destroyed, so a
    /// terminal that moves to another says so again.
    pub fn setOwner(self: *Pty, owner: Owner) void {
        const result = switch (self.console) {
            .conpty => |c| (c.functions.reparent orelse return)(c.pseudo_console, owner),
            .handoff => |h| h.send(&([1]u16{signal_owner} ++ @as([4]u16, @bitCast(@as(u64, @intFromPtr(owner)))))),
            .ended => return,
        };
        if (!told(result)) log.warn("conpty: the console's window has no owner err=0x{x}", .{@as(u32, @bitCast(result))});
    }

    /// Tell the host of a handed-off console that the console shows, once
    /// it is opened. The host makes the console's window (`setOwner`)
    /// hidden, and shows it only when told: until then a program that
    /// hides it changes nothing, and nobody could tell that it wants to
    /// run unseen. The host keeps this until the program is connected, so
    /// it may come before.
    /// Ref: https://github.com/microsoft/terminal/blob/v1.25.3551.0/src/host/PtySignalInputThread.cpp
    pub fn showConsole(self: *Pty) void {
        const result = switch (self.console) {
            .handoff => |h| h.send(&.{ signal_show, 1 }),
            .conpty, .ended => return,
        };
        if (!told(result)) log.warn("conpty: the console's window stays hidden err=0x{x}", .{@as(u32, @bitCast(result))});
    }

    /// Let the console's host end with the last program in it, called once
    /// the first one is. The host otherwise waits for others as long as
    /// the console is open, and so for as long as a terminal is kept after
    /// its program ended. A handed-off console is released with its first
    /// size (`setSize`); kernel32's host has no function for this.
    pub fn releaseConsole(self: *Pty) void {
        const c = switch (self.console) {
            .conpty => |c| c,
            .handoff, .ended => return,
        };
        const result = (c.functions.release orelse return)(c.pseudo_console);
        if (result != windows.S_OK) log.warn("conpty: the console's host stays until the terminal closes err=0x{x}", .{@as(u32, @bitCast(result))});
    }

    /// Get information about the process(es) attached to the PTY. Returns
    /// `null` if there was an error getting the information or the information
    /// is not available on a particular platform.
    pub fn getProcessInfo(_: *WindowsPty, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        return null;
    }
};

test {
    const testing = std.testing;
    var ws: winsize = .{
        .ws_row = 50,
        .ws_col = 80,
        .ws_xpixel = 1,
        .ws_ypixel = 1,
    };

    var pty = try Pty.open(ws, .{});
    defer pty.deinit();

    // Initialize size should match what we gave it
    try testing.expectEqual(ws, try pty.getSize());

    // Can set and read new sizes
    ws.ws_row *= 2;
    try pty.setSize(ws);
    try testing.expectEqual(ws, try pty.getSize());

    switch (builtin.target.os.tag) {
        .freebsd => try testing.expect(std.mem.startsWith(u8, pty.getProcessInfo(.tty_name).?, "/dev/")),
        .linux => try testing.expect(std.mem.startsWith(u8, pty.getProcessInfo(.tty_name).?, "/dev/pts/")),
        .macos => try testing.expect(std.mem.startsWith(u8, pty.getProcessInfo(.tty_name).?, "/dev/")),
        else => try testing.expect(pty.getProcessInfo(.tty_name) == null),
    }
}

test "WindowsPty: ConPTY package only with conpty.dll and OpenConsole.exe" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const ConPty = WindowsPty.ConPty;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(dir);

    const expectSystem = struct {
        fn f(conpty: ConPty, source: ConPty.Source) !void {
            try testing.expectEqual(source, conpty.source);
            try testing.expect(conpty.create == &windows.exp.kernel32.CreatePseudoConsole);
            try testing.expect(conpty.resize == &windows.exp.kernel32.ResizePseudoConsole);
            try testing.expect(conpty.close == &windows.exp.kernel32.ClosePseudoConsole);
            try testing.expect(conpty.clear == null and conpty.reparent == null and conpty.release == null);
        }
    }.f;

    // Neither file.
    try expectSystem(ConPty.load(alloc, dir), .no_dll);

    // OpenConsole.exe alone.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "OpenConsole.exe", .data = "" });
    try expectSystem(ConPty.load(alloc, dir), .no_dll);

    // A conpty.dll that is no DLL, alone: refused before it is loaded,
    // because the package's DLL without OpenConsole.exe would start the
    // system's conhost.exe and report success.
    try tmp.dir.deleteFile(testing.io, "OpenConsole.exe");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "conpty.dll", .data = "not a DLL" });
    try expectSystem(ConPty.load(alloc, dir), .no_open_console);

    // With OpenConsole.exe beside it, it is loaded, which fails, with no
    // error box. On Windows 11 the loader's box showed only when both the
    // process's and the thread's error modes allowed it, so both are set to
    // the system's default, 0, first, which a program can inherit from
    // what started it: a runner started with SEM_FAILCRITICALERRORS would
    // hide the box. Without the load's own mode the box waits for an
    // answer and the test never ends. The load leaves the thread's mode as
    // it found it. The process's mode is put back at once: every thread
    // has it.
    var mode: windows.DWORD = undefined;
    try testing.expect(windows.exp.kernel32.SetThreadErrorMode(0, &mode) != windows.FALSE);
    defer _ = windows.exp.kernel32.SetThreadErrorMode(mode, null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "OpenConsole.exe", .data = "" });
    const process_mode = windows.exp.kernel32.SetErrorMode(0);
    const loaded = ConPty.load(alloc, dir);
    _ = windows.exp.kernel32.SetErrorMode(process_mode);
    try expectSystem(loaded, .load_failed);
    try testing.expectEqual(@as(windows.DWORD, 0), windows.exp.kernel32.GetThreadErrorMode());

    // A DLL without the ConPTY functions, which is freed: the loader no
    // longer has it, and its file can be deleted.
    var system_w: [windows.MAX_PATH]u16 = undefined;
    const system_len = windows.exp.kernel32.GetSystemDirectoryW(&system_w, system_w.len);
    try testing.expect(system_len > 0 and system_len < system_w.len);
    const system = try std.unicode.wtf16LeToWtf8Alloc(alloc, system_w[0..system_len]);
    defer alloc.free(system);
    const version = try std.fs.path.join(alloc, &.{ system, "version.dll" });
    defer alloc.free(version);
    try std.Io.Dir.cwd().copyFile(version, tmp.dir, "conpty.dll", testing.io, .{});
    const dll = try std.fs.path.join(alloc, &.{ dir, "conpty.dll" });
    defer alloc.free(dll);
    const dll_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, dll);
    defer alloc.free(dll_w);
    try expectSystem(ConPty.load(alloc, dir), .no_export);
    try testing.expect(windows.exp.kernel32.GetModuleHandleW(dll_w) == null);

    // Failing to allocate a path also falls back to kernel32's, and frees
    // the paths allocated before it.
    try testing.checkAllAllocationFailures(alloc, struct {
        fn f(a: std.mem.Allocator, d: []const u8) !void {
            try testing.expectEqual(ConPty.Source.no_export, (try ConPty.loadPaths(a, d)).source);
        }
    }.f, .{dir});
    var failing: testing.FailingAllocator = .init(alloc, .{ .fail_index = 0 });
    try expectSystem(ConPty.load(failing.allocator(), dir), .no_dll);
    try testing.expect(windows.exp.kernel32.GetModuleHandleW(dll_w) == null);
    try tmp.dir.deleteFile(testing.io, "conpty.dll");
}

test "WindowsPty: a size past a console's range is clamped" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    const fits: winsize = .{ .ws_row = 24, .ws_col = 80, .ws_xpixel = 0, .ws_ypixel = 0 };
    const wide: winsize = .{ .ws_row = 24, .ws_col = 40000, .ws_xpixel = 0, .ws_ypixel = 0 };
    const tall: winsize = .{ .ws_row = 40000, .ws_col = 80, .ws_xpixel = 0, .ws_ypixel = 0 };
    try testing.expectEqual(windows.COORD{ .X = 80, .Y = 24 }, WindowsPty.consoleSize(fits));
    try testing.expectEqual(windows.COORD{ .X = 32767, .Y = 24 }, WindowsPty.consoleSize(wide));
    try testing.expectEqual(windows.COORD{ .X = 80, .Y = 32767 }, WindowsPty.consoleSize(tall));

    // A console takes the clamped size, when it is made and when it is
    // resized (measured: 32767 columns, without error). Unclamped, the
    // cast of 40000 columns to a SHORT is checked illegal behavior.
    var pty = try Pty.open(wide, .{});
    defer pty.deinit();
    try pty.setSize(fits);
    try pty.setSize(wide);
    // The pty reports the size it was given, not the console's.
    try testing.expectEqual(wide, try pty.getSize());
}

test "WindowsPty: the console host is logged once while it stays the same" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const ConPty = WindowsPty.ConPty;

    ConPty.logged.store(std.math.maxInt(u8), .monotonic);
    try testing.expect(!ConPty.quiet(.package));
    try testing.expect(ConPty.quiet(.package));
    try testing.expect(ConPty.quiet(.package));

    // A change is logged, and so is the change back.
    try testing.expect(!ConPty.quiet(.no_dll));
    try testing.expect(ConPty.quiet(.no_dll));
    try testing.expect(!ConPty.quiet(.package));
}

/// The message of `len` words waiting on a handoff's signal pipe. Peeks
/// before it reads, so that a message that was not sent fails the test
/// rather than hanging it.
fn testSignalMessage(comptime len: usize, read: windows.HANDLE) ![len]u16 {
    const k32 = windows.exp.kernel32;
    var message: [len]u16 = undefined;
    var avail: windows.DWORD = 0;
    try std.testing.expect(k32.PeekNamedPipe(read, null, 0, null, &avail, null) != windows.FALSE);
    try std.testing.expect(avail >= @sizeOf(@TypeOf(message)));
    var got: windows.DWORD = 0;
    try std.testing.expect(k32.ReadFile(read, &message, @sizeOf(@TypeOf(message)), &got, null) != windows.FALSE);
    try std.testing.expectEqual(@sizeOf(@TypeOf(message)), got);
    return message;
}

/// Every write end of the pipe is closed and nothing is left in it. A
/// peek, not a read, so that an open end fails the test rather than
/// hanging it.
fn testPipeClosed(read: windows.HANDLE) !void {
    const k32 = windows.exp.kernel32;
    try std.testing.expect(k32.PeekNamedPipe(read, null, 0, null, null, null) == windows.FALSE);
    try std.testing.expectEqual(std.os.windows.Win32Error.BROKEN_PIPE, windows.GetLastError());
}

test "WindowsPty: the input pipe has no name, and only our end is overlapped" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const ntdll = windows.exp.ntdll;

    const pipes = try WindowsPty.openPipes();
    defer pipes.close();

    var io_status: windows.IO_STATUS_BLOCK = undefined;
    for ([_]windows.HANDLE{ pipes.in_pipe, pipes.in_pipe_pty }) |end| {
        // FILE_NAME_INFORMATION: the name's length, then the name.
        var name: [64]windows.ULONG = undefined;
        try testing.expectEqual(.SUCCESS, ntdll.NtQueryInformationFile(end, &io_status, &name, @sizeOf(@TypeOf(name)), .Name));
        try testing.expectEqual(0, name[0]);
    }

    // FILE_MODE_INFORMATION: the options the end was opened with. The
    // console host reads with plain ReadFile calls.
    var mode: windows.ULONG = undefined;
    try testing.expectEqual(.SUCCESS, ntdll.NtQueryInformationFile(pipes.in_pipe, &io_status, &mode, @sizeOf(windows.ULONG), .Mode));
    try testing.expectEqual(0, mode & (windows.FILE_SYNCHRONOUS_IO_ALERT | windows.FILE_SYNCHRONOUS_IO_NONALERT));
    try testing.expectEqual(.SUCCESS, ntdll.NtQueryInformationFile(pipes.in_pipe_pty, &io_status, &mode, @sizeOf(windows.ULONG), .Mode));
    try testing.expectEqual(windows.FILE_SYNCHRONOUS_IO_NONALERT, mode & windows.FILE_SYNCHRONOUS_IO_NONALERT);
}

test "WindowsPty: a console whose host has ended takes a new size" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const k32 = windows.exp.kernel32;
    const size: winsize = .{ .ws_row = 31, .ws_col = 101, .ws_xpixel = 0, .ws_ypixel = 0 };

    // A handed-off console, its host's read end of the signal pipe closed.
    var ends: [3][2]windows.HANDLE = undefined;
    for (&ends) |*e| {
        try testing.expect(k32.CreatePipe(&e[0], &e[1], null, 0) != windows.FALSE);
        _ = k32.CloseHandle(e[0]);
    }
    const opened = try WindowsPty.openHandoff(.{
        .signal = ends[0][1],
        .reference = ends[1][1],
        .server = ends[2][1],
    });
    _ = k32.CloseHandle(opened.host_in);
    _ = k32.CloseHandle(opened.host_out);
    var handed = opened.pty;
    defer handed.deinit();
    try handed.setSize(size);
    try testing.expectEqual(size, try handed.getSize());

    // A pseudoconsole, by what its resize gives then. Any other failure
    // is one, and leaves the size as it was.
    const Resize = struct {
        var result: windows.HRESULT = undefined;
        fn resize(_: windows.HPCON, _: windows.COORD) callconv(.winapi) windows.HRESULT {
            return result;
        }
    };
    var pty = try Pty.open(.{}, .{});
    defer pty.deinit();
    pty.console.conpty.functions.resize = &Resize.resize;
    // HRESULT_FROM_WIN32 of ERROR_NO_DATA and of ERROR_BROKEN_PIPE.
    for ([_]u32{ 0x800700E8, 0x8007006D }) |gone| {
        pty.size = .{};
        Resize.result = @bitCast(gone);
        try pty.setSize(size);
        try testing.expectEqual(size, try pty.getSize());
    }
    pty.size = .{};
    Resize.result = WindowsPty.hresult(.INVALID_PARAMETER);
    try testing.expectError(error.ResizeFailed, pty.setSize(size));
    try testing.expectEqual(winsize{}, try pty.getSize());
}

test "WindowsPty: a handed-off console that a size does not reach keeps its own" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const k32 = windows.exp.kernel32;

    // A pipe's read end as the signal: writing to it is refused.
    var ends: [3][2]windows.HANDLE = undefined;
    for (&ends) |*e| try testing.expect(k32.CreatePipe(&e[0], &e[1], null, 0) != windows.FALSE);
    defer for (ends, 0..) |e, i| {
        _ = k32.CloseHandle(e[if (i == 0) 1 else 0]);
    };
    const opened = try WindowsPty.openHandoff(.{
        .signal = ends[0][0],
        .reference = ends[1][1],
        .server = ends[2][1],
    });
    _ = k32.CloseHandle(opened.host_in);
    _ = k32.CloseHandle(opened.host_out);
    var pty = opened.pty;
    defer pty.deinit();

    const before = try pty.getSize();
    try testing.expectError(error.ResizeFailed, pty.setSize(.{
        .ws_row = 31,
        .ws_col = 101,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    }));
    try testing.expectEqual(before, try pty.getSize());
    // The host was not told our size, so the console must not end yet.
    try testing.expectEqual(ends[1][1], pty.console.handoff.reference.?);
}

/// Stand-ins for the package's functions beyond kernel32's, which record
/// their calls: a test runs without the package.
pub const TestPackage = struct {
    pub var clears: usize = 0;
    pub var owner: ?windows.HWND = null;
    pub var releases: usize = 0;
    /// What stands for the host, or none.
    var host_process: ?windows.HANDLE = null;
    var result: windows.HRESULT = windows.S_OK;

    /// Have every open from here to `stop` find these beside kernel32's
    /// functions, with nothing recorded yet.
    pub fn start() void {
        clears = 0;
        owner = null;
        releases = 0;
        host_process = std.os.windows.GetCurrentProcess();
        result = windows.S_OK;
        WindowsPty.ConPty.test_init = &init;
    }

    pub fn stop() void {
        WindowsPty.ConPty.test_init = null;
    }

    fn init() WindowsPty.ConPty {
        return .{ .source = .no_dll, .clear = &clear, .reparent = &reparent, .release = &release, .host = &host };
    }

    fn clear(_: windows.HPCON, keep: windows.BOOL) callconv(.winapi) windows.HRESULT {
        if (keep != windows.FALSE) clears += 1;
        return result;
    }

    fn release(_: windows.HPCON) callconv(.winapi) windows.HRESULT {
        releases += 1;
        return result;
    }

    /// As the package's: E_INVALIDARG without a host, and nothing given.
    fn host(_: windows.HPCON, access: windows.DWORD, h: *windows.HANDLE) callconv(.winapi) windows.HRESULT {
        const process = host_process orelse return WindowsPty.hresult(.INVALID_PARAMETER);
        h.* = windows.duplicateHandleFor(process, access) catch return WindowsPty.hresult(.ACCESS_DENIED);
        return windows.S_OK;
    }

    fn reparent(_: windows.HPCON, hwnd: windows.HWND) callconv(.winapi) windows.HRESULT {
        owner = hwnd;
        return result;
    }
};

test "WindowsPty: a pseudoconsole's window gets its owner through the package" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const a: windows.HWND = @ptrFromInt(0x10010);
    const b: windows.HWND = @ptrFromInt(0x10020);
    // kernel32 has no such function: opened with an owner all the same.
    var pty = try Pty.open(.{}, .{ .owner = a });
    defer pty.deinit();
    TestPackage.owner = null;
    TestPackage.result = windows.S_OK;

    pty.console.conpty.functions.reparent = &TestPackage.reparent;
    pty.setOwner(b);
    try testing.expectEqual(b, TestPackage.owner);
    // A failure is a warning, and none once the console has ended.
    TestPackage.result = WindowsPty.hresult(.INVALID_PARAMETER);
    pty.setOwner(a);
    try testing.expectEqual(a, TestPackage.owner);
    pty.endConsole();
    pty.setOwner(b);
    try testing.expectEqual(a, TestPackage.owner);

    // With the package a console has its owner once it is open, and none
    // when it is opened without.
    TestPackage.start();
    defer TestPackage.stop();
    var none = try Pty.open(.{}, .{});
    defer none.deinit();
    try testing.expectEqual(null, TestPackage.owner);
    var owned = try Pty.open(.{}, .{ .owner = b });
    defer owned.deinit();
    try testing.expectEqual(b, TestPackage.owner);
}

test "WindowsPty: a pseudoconsole is released through the package" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var pty = try Pty.open(.{}, .{});
    defer pty.deinit();
    TestPackage.releases = 0;
    TestPackage.result = windows.S_OK;

    // kernel32 has no such function.
    pty.releaseConsole();
    pty.console.conpty.functions.release = &TestPackage.release;
    pty.releaseConsole();
    try testing.expectEqual(1, TestPackage.releases);
    // A failure is a warning, and an ended console has nothing to release.
    TestPackage.result = WindowsPty.hresult(.INVALID_PARAMETER);
    pty.releaseConsole();
    try testing.expectEqual(2, TestPackage.releases);
    pty.endConsole();
    pty.releaseConsole();
    try testing.expectEqual(2, TestPackage.releases);
}

test "WindowsPty: a console's processes are its program and its host" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const k32 = windows.exp.kernel32;
    const current = std.os.windows.GetCurrentProcess();
    const id = k32.GetProcessId(current);
    const class = k32.GetPriorityClass(current);

    var pty = try Pty.open(.{}, .{});
    defer pty.deinit();
    // kernel32 does not give the host.
    pty.console.conpty.functions.host = null;
    {
        const processes = pty.processes(current);
        defer processes.deinit();
        try testing.expectEqual(id, k32.GetProcessId(processes.program.?));
        // What the boost asks of a handle: to set the process's priority.
        try testing.expect(k32.SetPriorityClass(processes.program.?, class) != windows.FALSE);
        try testing.expectEqual(null, processes.host);
    }
    // The package does, unless it fails.
    pty.console.conpty.functions.host = &TestPackage.host;
    TestPackage.host_process = current;
    {
        const processes = pty.processes(current);
        defer processes.deinit();
        try testing.expectEqual(id, k32.GetProcessId(processes.host.?));
        try testing.expect(k32.SetPriorityClass(processes.host.?, class) != windows.FALSE);
    }
    TestPackage.host_process = null;
    {
        const processes = pty.processes(current);
        defer processes.deinit();
        try testing.expectEqual(null, processes.host);
    }
    // An ended console has none.
    TestPackage.host_process = current;
    pty.endConsole();
    {
        const processes = pty.processes(current);
        defer processes.deinit();
        try testing.expectEqual(null, processes.host);
    }

    // Windows hands a console over with its host.
    var ends: [4][2]windows.HANDLE = undefined;
    for (&ends) |*e| try testing.expect(k32.CreatePipe(&e[0], &e[1], null, 0) != windows.FALSE);
    defer for (ends) |e| {
        _ = k32.CloseHandle(e[0]);
    };
    const opened = try WindowsPty.openHandoff(.{
        .signal = ends[0][1],
        .reference = ends[1][1],
        .server = try windows.duplicateHandle(current),
    });
    _ = k32.CloseHandle(opened.host_in);
    _ = k32.CloseHandle(opened.host_out);
    var handed = opened.pty;
    defer handed.deinit();
    {
        const processes = handed.processes(current);
        defer processes.deinit();
        try testing.expectEqual(id, k32.GetProcessId(processes.host.?));
        try testing.expect(k32.SetPriorityClass(processes.host.?, class) != windows.FALSE);
    }

    // Both are the holder's to close.
    (Processes{ .program = ends[2][1], .host = ends[3][1] }).deinit();
    for (ends[2..]) |e| try testPipeClosed(e[0]);
}

test "WindowsPty: a program that grants no such handle gets no boost" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const k32 = windows.exp.kernel32;

    // Made with an empty access list, which grants nobody anything. The
    // handle from CreateProcess can do all the same; one with less access,
    // as a program may be handed over with, gets no more.
    // https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-acl
    const acl: extern struct {
        AclRevision: u8 = 2, // ACL_REVISION
        Sbz1: u8 = 0,
        AclSize: u16 = 8,
        AceCount: u16 = 0,
        Sbz2: u16 = 0,
    } align(4) = .{}; // read in DWORDs
    // https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-security_descriptor
    var descriptor: extern struct {
        Revision: u8 = 1, // SECURITY_DESCRIPTOR_REVISION
        Sbz1: u8 = 0,
        Control: u16 = 0x0004, // SE_DACL_PRESENT
        Owner: ?*const anyopaque = null,
        Group: ?*const anyopaque = null,
        Sacl: ?*const anyopaque = null,
        Dacl: ?*const anyopaque,
    } = .{ .Dacl = &acl };
    var attributes: windows.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = &descriptor,
        .bInheritHandle = windows.FALSE,
    };
    var startup: windows.STARTUPINFOW = std.mem.zeroes(windows.STARTUPINFOW);
    startup.cb = @sizeOf(windows.STARTUPINFOW);
    var command = std.unicode.utf8ToUtf16LeStringLiteral("cmd.exe").*;
    var pi: windows.PROCESS_INFORMATION = undefined;
    // Never resumed.
    try testing.expect(k32.CreateProcessW(null, &command, &attributes, null, windows.FALSE, windows.CREATE_SUSPENDED, null, null, &startup, &pi) != windows.FALSE);
    defer _ = k32.CloseHandle(pi.hProcess);
    defer _ = k32.TerminateProcess(pi.hProcess, 0);
    _ = k32.CloseHandle(pi.hThread);

    const program = try windows.duplicateHandleFor(pi.hProcess, windows.SYNCHRONIZE);
    defer _ = k32.CloseHandle(program);
    try testing.expectError(error.AccessDenied, windows.duplicateHandleFor(program, Processes.access));

    // Its host has one all the same.
    var pty = try Pty.open(.{}, .{});
    defer pty.deinit();
    pty.console.conpty.functions.host = &TestPackage.host;
    TestPackage.host_process = std.os.windows.GetCurrentProcess();
    const processes = pty.processes(program);
    defer processes.deinit();
    try testing.expectEqual(null, processes.program);
    try testing.expect(processes.host != null);
}

test "WindowsPty: a pseudoconsole is cleared through the package" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var pty = try Pty.open(.{}, .{});
    defer pty.deinit();
    TestPackage.clears = 0;
    TestPackage.result = windows.S_OK;

    // kernel32 has no such function.
    pty.console.conpty.functions.clear = null;
    pty.clearConsole();
    pty.console.conpty.functions.clear = &TestPackage.clear;
    pty.clearConsole();
    try testing.expectEqual(1, TestPackage.clears);
    // A failure is a warning, and none once the console has ended.
    TestPackage.result = WindowsPty.hresult(.INVALID_PARAMETER);
    pty.clearConsole();
    try testing.expectEqual(2, TestPackage.clears);
    pty.endConsole();
    pty.clearConsole();
    try testing.expectEqual(2, TestPackage.clears);
}

test "WindowsPty: a handed-off console resizes and ends through its handles" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const k32 = windows.exp.kernel32;

    // Stand-ins for the host: a pipe each for the signal, the reference
    // and the server, whose read ends show what the pty sent and when it
    // closed its ends.
    var ends: [3][2]windows.HANDLE = undefined;
    for (&ends) |*e| try testing.expect(k32.CreatePipe(&e[0], &e[1], null, 0) != windows.FALSE);
    defer for (ends) |e| {
        _ = k32.CloseHandle(e[0]);
    };

    const opened = try WindowsPty.openHandoff(.{
        .signal = ends[0][1],
        .reference = ends[1][1],
        .server = ends[2][1],
    });
    var pty = opened.pty;
    defer _ = k32.CloseHandle(opened.host_in);

    // The console's window shows: the host's message for it, not 0.
    pty.showConsole();
    try testing.expectEqual([2]u16{ 1, 1 }, try testSignalMessage(2, ends[0][0]));

    // A resize is the host's resize message on the signal pipe.
    const size: winsize = .{ .ws_row = 31, .ws_col = 101, .ws_xpixel = 0, .ws_ypixel = 0 };
    try pty.setSize(size);
    try testing.expectEqual(size, try pty.getSize());
    try testing.expectEqual([3]u16{ 8, 101, 31 }, try testSignalMessage(3, ends[0][0]));
    // A size past a console's range is sent as the largest it has.
    try pty.setSize(.{ .ws_row = 40000, .ws_col = 32768, .ws_xpixel = 0, .ws_ypixel = 0 });
    try testing.expectEqual([3]u16{ 8, 32767, 32767 }, try testSignalMessage(3, ends[0][0]));
    // A clear that keeps the cursor's row is the host's clear message.
    pty.clearConsole();
    // Both words are its code, for the hosts that read no data after it.
    try testing.expectEqual([2]u16{ 2, 2 }, try testSignalMessage(2, ends[0][0]));
    // An owner is the host's message for one, its handle low word first.
    pty.setOwner(@ptrFromInt(0x0003_0002_0001_0008));
    try testing.expectEqual([5]u16{ 3, 8, 1, 2, 3 }, try testSignalMessage(5, ends[0][0]));
    // With our size sent, the reference is released, as Windows
    // Terminal releases it: the console may end with its last program.
    try testPipeClosed(ends[1][0]);
    try testing.expectEqual(ends[2][1], pty.handoffServer().?);
    var buf: [32]u8 = undefined;
    var got: windows.DWORD = 0;

    // What the host writes, the pty reads.
    const text = "handed off";
    try testing.expect(k32.WriteFile(opened.host_out, text, text.len, &got, null) != windows.FALSE);
    _ = k32.CloseHandle(opened.host_out);
    try testing.expect(k32.ReadFile(pty.out_pipe, &buf, buf.len, &got, null) != windows.FALSE);
    try testing.expectEqualStrings(text, buf[0..got]);

    // Closing the pty closes every handle of the console, which is what
    // ends the host and its program.
    pty.deinit();
    for (ends) |e| try testPipeClosed(e[0]);
}
