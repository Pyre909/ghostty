//! Command launches sub-processes. This is an alternate implementation to the
//! Zig std.process.Child since at the time of authoring this, std.process.Child
//! didn't support the options necessary to spawn a shell attached to a pty.
//!
//! Consequently, I didn't implement a lot of features that std.process.Child
//! supports because we didn't need them. Cross-platform subprocessing is not
//! a trivial thing to implement (I've done it in three separate languages now)
//! so if we want to replatform onto std.process.Child I'd love to do that.
//! This was just the fastest way to get something built.
//!
//! Issues with std.process.Child:
//!
//!   * No pre_exec callback for logic after fork but before exec.
//!   * posix_spawn is used for Mac, but doesn't support the necessary
//!     features for tty setup.
//!
//!
//! TODO: This may have changed a lot now with the new I/O implementations in
//! >= 0.16.0, so this might warrant a recheck.
const Command = @This();

const std = @import("std");
const builtin = @import("builtin");
const configpkg = @import("config.zig");
const global = @import("global.zig");
const internal_os = @import("os/main.zig");
const windows = internal_os.windows;
const TempDir = internal_os.TempDir;
const mem = std.mem;
const linux = std.os.linux;
const posix = std.posix;
const debug = std.debug;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const File = std.Io.File;
const EnvMap = std.process.Environ.Map;
const apprt = @import("apprt.zig");

/// Function prototype for a function executed /in the child process/ after the
/// fork, but before exec'ing the command. If the function returns a u8, the
/// child process will be exited with that error code.
const PreExecFn = fn (*Command) ?u8;

/// Allowable set of errors that can be returned by a post fork function. Any
/// errors will result in the failure to create the surface.
pub const PostForkError = error{PostForkError};

/// Function prototype for a function executed /in the parent process/
/// after the fork.
const PostForkFn = fn (*Command) PostForkError!void;

/// Path to the command to run. This doesn't have to be an absolute path,
/// because use exec functions that search the PATH, if necessary.
///
/// This field is null-terminated to avoid a copy for the sake of
/// adding a null terminator since POSIX systems are so common.
path: [:0]const u8,

/// Command-line arguments. It is the responsibility of the caller to set
/// args[0] to the command. If args is empty then args[0] will automatically
/// be set to equal path.
args: []const [:0]const u8,

/// Environment variables for the child process. If this is null, inherits
/// the environment variables from this process. These are the exact
/// environment variables to set; these are /not/ merged.
env: ?*const EnvMap = null,

/// Working directory to change to in the child process. If not set, the
/// working directory of the calling process is preserved.
cwd: ?[:0]const u8 = null,

/// The file handle to set for stdin/out/err. If this isn't set, we do
/// nothing explicitly so it is up to the behavior of the operating system.
stdin: ?File = null,
stdout: ?File = null,
stderr: ?File = null,

/// If set, this will be executed /in the child process/ after fork but
/// before exec. This is useful to setup some state in the child before the
/// exec process takes over, such as signal handlers, setsid, setuid, etc.
os_pre_exec: ?*const PreExecFn,

/// If set, this will be executed /in the child process/ after fork but
/// before exec. This is useful to setup some state in the child before the
/// exec process takes over, such as signal handlers, setsid, setuid, etc.
rt_pre_exec: ?*const PreExecFn,

/// Configuration information needed by the apprt pre exec function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
rt_pre_exec_info: RtPreExecInfo,

/// If set, this will be executed in the /in the parent process/ after the fork.
rt_post_fork: ?*const PostForkFn,

/// Configuration information needed by the apprt post fork function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
rt_post_fork_info: RtPostForkInfo,

/// If set, then the process will be created attached to this pseudo console.
/// `stdin`, `stdout`, and `stderr` will be ignored if set.
pseudo_console: if (builtin.target.os.tag == .windows) ?windows.HPCON else void =
    if (builtin.target.os.tag == .windows) null else {},

/// User data that is sent to the callback. Set with setData and getData
/// for a more user-friendly API.
data: ?*anyopaque = null,

/// Process ID is set after start is called.
pid: ?posix.system.pid_t = null,

/// The various methods a process may exit.
pub const Exit = if (builtin.target.os.tag == .windows) union(enum) {
    Exited: u32,
} else union(enum) {
    /// Exited by normal exit call, value is exit status
    Exited: u8,

    /// Exited by a signal, value is the signal
    Signal: u32,

    /// Exited by a stop signal, value is signal
    Stopped: u32,

    /// Unknown exit reason, value is the status from waitpid
    Unknown: u32,

    pub fn init(status: u32) Exit {
        return if (posix.W.IFEXITED(status))
            Exit{ .Exited = posix.W.EXITSTATUS(status) }
        else if (posix.W.IFSIGNALED(status))
            Exit{ .Signal = @backingInt(posix.W.TERMSIG(status)) }
        else if (posix.W.IFSTOPPED(status))
            Exit{ .Stopped = @backingInt(posix.W.STOPSIG(status)) }
        else
            Exit{ .Unknown = status };
    }
};

/// Configuration information needed by the apprt pre exec function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
pub const RtPreExecInfo = if (@hasDecl(apprt.runtime, "pre_exec")) apprt.runtime.pre_exec.PreExecInfo else struct {
    pub inline fn init(_: *const configpkg.Config) @This() {
        return .{};
    }
};

/// Configuration information needed by the apprt post fork function. Note
/// that this should be a trivially copyable struct and not require any
/// allocation/deallocation.
pub const RtPostForkInfo = if (@hasDecl(apprt.runtime, "post_fork")) apprt.runtime.post_fork.PostForkInfo else struct {
    pub inline fn init(_: *const configpkg.Config) @This() {
        return .{};
    }
};

/// Start the subprocess. This returns immediately once the child is started.
///
/// After this is successful, self.pid is available.
pub fn start(self: *Command, alloc: Allocator) !void {
    // Use an arena allocator for the temporary allocations we need in this func.
    // IMPORTANT: do all allocation prior to the fork(). I believe it is undefined
    // behavior if you malloc between fork and exec. The source of the Zig
    // stdlib seems to verify this as well as Go.
    var arena_allocator = std.heap.ArenaAllocator.init(alloc);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    switch (builtin.target.os.tag) {
        .windows => try self.startWindows(arena),
        else => try self.startPosix(arena),
    }
}

fn startPosix(self: *Command, arena: Allocator) !void {
    // Null-terminate all our arguments
    const argsZ = try arena.allocSentinel(?[*:0]const u8, self.args.len, null);
    for (self.args, 0..) |arg, i| argsZ[i] = arg.ptr;

    // Determine our env vars
    const envp = if (self.env) |env_map|
        (try createNullDelimitedEnvMap(arena, env_map)).ptr
    else if (builtin.link_libc)
        std.c.environ
    else
        @compileError("missing env vars");

    // Fork.
    const pid = try fork();

    if (pid != 0) {
        // Parent, return immediately.
        self.pid = @intCast(pid);
        if (self.rt_post_fork) |f| try f(self);
        return;
    }

    // We are the child.

    // Setup our file descriptors for std streams.
    if (self.stdin) |f| setupFd(f.handle, posix.STDIN_FILENO) catch
        return error.ExecFailedInChild;
    if (self.stdout) |f| setupFd(f.handle, posix.STDOUT_FILENO) catch
        return error.ExecFailedInChild;
    if (self.stderr) |f| setupFd(f.handle, posix.STDERR_FILENO) catch
        return error.ExecFailedInChild;

    // Setup our working directory.
    //
    // NOTE: this can fail if we don't have permission to go to this directory
    // or if due to race conditions it doesn't exist or any various other
    // reasons. We don't want to crash the entire process if this fails so we
    // ignore it. We don't log because that'll show up in the output.
    if (self.cwd) |cwd| _ = posix.system.chdir(cwd);

    // Restore any rlimits that were set by Ghostty. This might fail but
    // any failures are ignored (its best effort).
    global.rlimits().restore();

    // If there are pre exec callbacks, call them now.
    if (self.os_pre_exec) |f| if (f(self)) |exitcode| posix.system.exit(exitcode);
    if (self.rt_pre_exec) |f| if (f(self)) |exitcode| posix.system.exit(exitcode);

    // The child should get only the std streams set up above. Libraries in
    // our process (GTK, the GPU driver, ...) may hold fds without CLOEXEC,
    // and a child that inherits them keeps their resources alive for as long
    // as it runs. Mark every fd above stderr close-on-exec rather than
    // closing it, so that exec drops them but they are still there if exec
    // fails. Best effort.
    switch (builtin.target.os.tag) {
        .linux => _ = linux.close_range(
            posix.STDERR_FILENO + 1,
            -1,
            .{ .UNSHARE = false, .CLOEXEC = true },
        ),
        else => {},
    }

    const err: posix.E = execve: {
        // This functionality has been taken from Zig stdlib, a simplified
        // version of the exec bits with PATH search so that we can just
        // offload to execve below.
        const file_slice = std.mem.sliceTo(self.path, 0);
        if (std.mem.findScalar(u8, file_slice, '/') != null) {
            break :execve posix.errno(posix.system.execve(self.path, argsZ, envp));
        }

        var path_expanded_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const PATH = global.environ().getPosix("PATH") orelse "/usr/local/bin:/bin/:/usr/bin";
        var it = std.mem.tokenizeScalar(u8, PATH, ':');
        var err: posix.system.E = .NOENT;
        var seen_eacces = false;

        while (it.next()) |search_path| {
            const path_len = search_path.len + file_slice.len + 1;
            if (path_expanded_buf.len < path_len + 1) break :execve .NAMETOOLONG;
            @memcpy(path_expanded_buf[0..search_path.len], search_path);
            path_expanded_buf[search_path.len] = '/';
            @memcpy(path_expanded_buf[search_path.len + 1 ..][0..file_slice.len], file_slice);
            path_expanded_buf[path_len] = 0;
            const full_path = path_expanded_buf[0..path_len :0].ptr;
            // Replace here, switch on error (any error means that replace
            // failed, but we might need to retry).
            err = posix.errno(posix.system.execve(full_path, argsZ, envp));
            switch (err) {
                .ACCES => seen_eacces = true,
                .NOENT, .NOTDIR => {},
                else => break :execve err,
            }
        }

        if (seen_eacces) break :execve .ACCES;
        break :execve err;
    };

    // If we are executing this code, the exec failed. We're in the
    // child process so there isn't much we can do. We try to output
    // something reasonable. Its important to note we MUST NOT return
    // any other error condition from here on out.
    var stderr_buf: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(global.io(), &stderr_buf);
    const stderr = &stderr_writer.interface;
    switch (err) {
        posix.system.E.NOENT => stderr.print(
            \\Requested executable not found. Please verify the command is on
            \\the PATH and try again.
            \\
        ,
            .{},
        ) catch {},

        else => |e| stderr.print(
            \\exec syscall failed with unexpected error: E{s}
            \\
        ,
            .{@tagName(e)},
        ) catch {},
    }
    stderr.flush() catch {};

    // We return a very specific error that can be detected to determine
    // we're in the child.
    return error.ExecFailedInChild;
}

/// Wrapper for the raw fork syscall. This preserves the error handling from
/// the std.posix wrapper that was removed in Zig 0.16.
fn fork() !posix.pid_t {
    const rc = posix.system.fork();
    switch (posix.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .AGAIN, .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn startWindows(self: *Command, arena: Allocator) !void {
    // The directory, the command line and the environment are WTF-8, not
    // UTF-8: a Windows name or value can hold an unpaired surrogate, and
    // the environment we inherit comes to us that way.
    const cwd_w = if (self.cwd) |cwd| try std.unicode.wtf8ToWtf16LeAllocZ(arena, cwd) else null;

    // Pass null for lpApplicationName and put the program as the first
    // token of lpCommandLine, so that CreateProcessW starts it as it
    // starts any command line (a .bat or .cmd through cmd.exe included).
    // A bare name, as in `wsl ~` or `pwsh.exe`, is first replaced by
    // the path windowsFindProgram finds for it: CreateProcessW's own
    // search would look in the current directory, which Ghostty
    // inherits from whatever started it (Explorer gives the folder the
    // user right-clicked), so a program planted there would run in the
    // shell's place. The child then sees that path as its argv[0].
    const argv: []const []const u8 = if (self.args.len > 0) self.args else &.{self.path};
    const command_line = if (try windowsFindProgram(
        arena,
        argv[0],
        try windowsProgramDirs(arena),
        &windowsIsFile,
    )) |found| found: {
        const resolved = try arena.dupe([]const u8, argv);
        resolved[0] = found;
        break :found try windowsCreateCommandLine(arena, resolved);
    } else try windowsCreateCommandLine(arena, argv);
    const command_line_w = try std.unicode.wtf8ToWtf16LeAllocZ(arena, command_line);
    const env_w = if (self.env) |env_map|
        (try env_map.createWindowsBlock(arena, .{})).slice
    else
        null;

    const any_null_fd = self.stdin == null or self.stdout == null or self.stderr == null;
    const null_fd = if (any_null_fd) null_fd: {
        // path = "\Device\Null"
        const path = [_]u16{ '\\', 'D', 'e', 'v', 'i', 'c', 'e', '\\', 'N', 'u', 'l', 'l' };
        var path_unicode_string: windows.UNICODE_STRING = .init(&path);
        // Inheritable, or the command could not be given it: it is the
        // only handle here that the caller did not make so. It is closed
        // once the command started.
        var attrs: windows.OBJECT_ATTRIBUTES = .{
            .ObjectName = &path_unicode_string,
            .Attributes = .{ .INHERIT = true },
        };

        var fd: windows.HANDLE = undefined;
        var io_status: windows.IO_STATUS_BLOCK = undefined; // unused
        const result = windows.exp.ntdll.NtCreateFile(
            &fd,
            // Written to as well: it stands in for standard output and
            // error too.
            .{ .GENERIC = .{ .READ = true, .WRITE = true }, .STANDARD = .{ .SYNCHRONIZE = true } },
            &attrs,
            &io_status,
            null,
            windows.FILE_ATTRIBUTE_NORMAL,
            windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE,
            windows.OPEN_EXISTING,
            // Synchronous, as a program expects of a standard handle: a
            // plain WriteFile to an asynchronous one fails (cmd.exe exits
            // at its first echo; measured).
            windows.FILE_NON_DIRECTORY_FILE | windows.FILE_SYNCHRONOUS_IO_NONALERT,
            null,
            0,
        );

        if (result != .SUCCESS) {
            return windows.unexpectedStatus(result);
        }

        break :null_fd fd;
    } else null;
    defer {
        if (null_fd) |fd| _ = windows.exp.kernel32.CloseHandle(fd);
    }

    // The command inherits only what it needs, whatever else this
    // process holds that is inheritable (the handles of a program that
    // captures our output, say, which a shell would keep open long after
    // we closed ours). With a pseudoconsole that is nothing: the console
    // is passed as an attribute. Without one it is the standard handles,
    // named in a handle list, which limits what bInheritHandles passes
    // on. The caller must have made its handles inheritable.
    //
    // Ref: https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-updateprocthreadattribute
    const attribute_list_buf = attribute_list: {
        var size: usize = undefined;
        _ = windows.exp.kernel32.InitializeProcThreadAttributeList(
            null,
            1,
            0,
            &size,
        );

        const buf = try arena.alloc(u8, size);
        if (windows.exp.kernel32.InitializeProcThreadAttributeList(
            buf.ptr,
            1,
            0,
            &size,
        ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());
        break :attribute_list buf;
    };
    defer windows.exp.kernel32.DeleteProcThreadAttributeList(attribute_list_buf.ptr);

    const stdin, const stdout, const stderr = if (self.pseudo_console) |pseudo_console| b: {
        if (windows.exp.kernel32.UpdateProcThreadAttribute(
            attribute_list_buf.ptr,
            0,
            windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            pseudo_console,
            @sizeOf(windows.HPCON),
            null,
            null,
        ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());

        break :b .{ null, null, null };
    } else b: {
        const stdin = if (self.stdin) |f| f.handle else null_fd.?;
        const stdout = if (self.stdout) |f| f.handle else null_fd.?;
        const stderr = if (self.stderr) |f| f.handle else null_fd.?;

        // Each handle once: the null device can stand in for several,
        // and CreateProcessW refuses a list with a repeat (measured). The
        // list must live as long as the attribute list does.
        const handles = try arena.alloc(windows.HANDLE, 3);
        var n: usize = 0;
        for ([_]windows.HANDLE{ stdin, stdout, stderr }) |h| {
            if (std.mem.findScalar(windows.HANDLE, handles[0..n], h) != null) continue;
            handles[n] = h;
            n += 1;
        }
        if (windows.exp.kernel32.UpdateProcThreadAttribute(
            attribute_list_buf.ptr,
            0,
            windows.PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            @ptrCast(handles.ptr),
            n * @sizeOf(windows.HANDLE),
            null,
            null,
        ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());

        break :b .{ stdin, stdout, stderr };
    };

    var startup_info_ex = windows.STARTUPINFOEX{
        .StartupInfo = .{
            .cb = @sizeOf(windows.STARTUPINFOEX),
            .hStdError = stderr,
            .hStdOutput = stdout,
            .hStdInput = stdin,
            .dwFlags = windows.STARTF_USESTDHANDLES,
            .lpReserved = null,
            .lpDesktop = null,
            .lpTitle = null,
            .dwX = 0,
            .dwY = 0,
            .dwXSize = 0,
            .dwYSize = 0,
            .dwXCountChars = 0,
            .dwYCountChars = 0,
            .dwFillAttribute = 0,
            .wShowWindow = 0,
            .cbReserved2 = 0,
            .lpReserved2 = null,
        },
        .lpAttributeList = attribute_list_buf.ptr,
    };

    const flags: windows.DWORD = windows.CREATE_UNICODE_ENVIRONMENT |
        windows.EXTENDED_STARTUPINFO_PRESENT;

    var process_information: windows.PROCESS_INFORMATION = undefined;
    if (windows.exp.kernel32.CreateProcessW(
        null,
        command_line_w.ptr,
        null,
        null,
        if (self.pseudo_console == null) windows.TRUE else windows.FALSE,
        flags,
        // The block is read, not written: the parameter is a void
        // pointer that also takes an ANSI block.
        if (env_w) |w| @constCast(w.ptr) else null,
        if (cwd_w) |w| w.ptr else null,
        @ptrCast(&startup_info_ex.StartupInfo),
        &process_information,
    ) == windows.FALSE) return windows.unexpectedError(windows.GetLastError());

    // Nothing uses the primary thread's handle; the process handle is
    // kept as `pid` until deinit.
    _ = windows.exp.kernel32.CloseHandle(process_information.hThread);
    self.pid = process_information.hProcess;
}

/// Release what a started command holds. On Windows `pid` is a process
/// handle, which keeps the exited process object alive until it is
/// closed; posix has nothing to release (waitpid reaps the child). Call
/// it once the command is no longer waited on.
pub fn deinit(self: *Command) void {
    if (comptime builtin.target.os.tag == .windows) {
        if (self.pid) |pid| _ = windows.exp.kernel32.CloseHandle(pid);
    }
    self.pid = null;
}

fn setupFd(src: File.Handle, target: i32) !void {
    const PosixCall = struct {
        fn f(func: anytype, args: anytype) !usize {
            while (true) {
                const rc = @call(.auto, func, args);
                switch (posix.errno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .INTR => continue,
                    .AGAIN, .ACCES => return error.Locked,
                    .BADF => unreachable,
                    .BUSY => return error.FileBusy,
                    .INVAL => unreachable, // invalid parameters
                    .PERM => return error.PermissionDenied,
                    .MFILE => return error.ProcessFdQuotaExceeded,
                    .NOTDIR => unreachable, // invalid parameter
                    .DEADLK => return error.DeadLock,
                    .NOLCK => return error.LockedRegionLimitExceeded,
                    else => |err| return posix.unexpectedErrno(err),
                }
            }
        }
    };

    switch (builtin.target.os.tag) {
        .linux => {
            // We use dup3 so that we can clear CLO_ON_EXEC. We do NOT want this
            // file descriptor to be closed on exec since we're exactly exec-ing after
            // this.
            _ = try PosixCall.f(linux.dup3, .{ src, target, 0 });
        },
        .freebsd, .ios, .macos => {
            // Mac doesn't support dup3 so we use dup2. We purposely clear
            // CLO_ON_EXEC for this fd.
            const flags = try PosixCall.f(posix.system.fcntl, .{ src, posix.F.GETFD });
            if (flags & posix.FD_CLOEXEC != 0) {
                _ = try PosixCall.f(
                    posix.system.fcntl,
                    .{ src, posix.F.SETFD, flags & ~@as(u32, posix.FD_CLOEXEC) },
                );
            }

            _ = try PosixCall.f(posix.system.dup2, .{ src, target });
        },
        else => @compileError("unsupported platform"),
    }
}

/// Wait for the command to exit and return information about how it exited.
pub fn wait(self: Command, block: bool) !Exit {
    if (comptime builtin.target.os.tag == .windows) {
        // Block until the process exits. This returns immediately if the
        // process already exited.
        //
        // NOTE: We can use the pid directly as posix.system.pid_t is still an
        // alias for a handle under Windows. We might want to keep an eye on if
        // this changes, though.
        const result = windows.exp.kernel32.WaitForSingleObject(self.pid.?, windows.INFINITE);
        if (result == windows.WAIT_FAILED) {
            return windows.unexpectedError(windows.GetLastError());
        }

        var exit_code: windows.DWORD = undefined;
        const has_code = windows.exp.kernel32.GetExitCodeProcess(self.pid.?, &exit_code) != windows.FALSE;
        if (!has_code) {
            return windows.unexpectedError(windows.GetLastError());
        }

        return .{ .Exited = exit_code };
    }

    const status: u32 = if (block) wait_block: {
        var status: if (builtin.link_libc) c_int else u32 = undefined;
        _ = try waitPid(self.pid.?, &status, 0);
        break :wait_block @bitCast(status);
    } else wait_nohang: {
        // We specify NOHANG because its not our fault if the process we launch
        // for the tty doesn't properly waitpid its children. We don't want
        // to hang the terminal over it.
        // When NOHANG is specified, waitpid will return a pid of 0 if the process
        // doesn't have a status to report. When that happens, it is as though the
        // wait call has not been performed, so we need to keep trying until we get
        // a non-zero pid back, otherwise we end up with zombie processes.
        while (true) {
            var status: if (builtin.link_libc) c_int else u32 = undefined;
            const pid = try waitPid(self.pid.?, &status, posix.system.W.NOHANG);
            if (pid != 0) break :wait_nohang @bitCast(status);
        }
    };

    return .init(status);
}

/// Wrapper for the raw waitpid syscall. Status is only initialized on success;
/// interrupted waits are retried and all other errors are propagated.
fn waitPid(
    pid: posix.pid_t,
    status: *if (builtin.link_libc) c_int else u32,
    flags: u32,
) !posix.pid_t {
    while (true) {
        const rc = posix.system.waitpid(pid, status, @intCast(flags));
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .CHILD => return error.NoChildProcess,
            .INVAL => return error.InvalidWaitOptions,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// Sets command->data to data.
pub fn setData(self: *Command, pointer: ?*anyopaque) void {
    self.data = pointer;
}

/// Returns command->data.
pub fn getData(self: Command, comptime DT: type) ?*DT {
    return if (self.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
}

// Copied from Zig. This is a publicly exported function but there is no
// way to get it from the std package.
fn createNullDelimitedEnvMap(arena: mem.Allocator, env_map: *const EnvMap) ![:null]?[*:0]u8 {
    const envp_count = env_map.count();
    const envp_buf = try arena.allocSentinel(?[*:0]u8, envp_count, null);

    var it = env_map.iterator();
    var i: usize = 0;
    while (it.next()) |pair| : (i += 1) {
        const env_buf = try arena.allocSentinel(u8, pair.key_ptr.len + pair.value_ptr.len + 1, 0);
        @memcpy(env_buf[0..pair.key_ptr.len], pair.key_ptr.*);
        env_buf[pair.key_ptr.len] = '=';
        @memcpy(env_buf[pair.key_ptr.len + 1 ..], pair.value_ptr.*);
        envp_buf[i] = env_buf.ptr;
    }
    std.debug.assert(i == envp_count);

    return envp_buf;
}

/// Copied from Zig. This function could be made public in child_process.zig instead.
fn windowsCreateCommandLine(allocator: mem.Allocator, argv: []const []const u8) ![:0]u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    const writer = &buf.writer;

    for (argv, 0..) |arg, arg_i| {
        if (arg_i != 0) try writer.writeByte(' ');
        // An empty argument is written as `""`: written as nothing it
        // would not be an argument at all, and every argument after it
        // would be read one place early.
        if (arg.len != 0 and mem.indexOfAny(u8, arg, " \t\n\"") == null) {
            try writer.writeAll(arg);
            continue;
        }
        try writer.writeByte('"');
        var backslash_count: usize = 0;
        for (arg) |byte| {
            switch (byte) {
                '\\' => backslash_count += 1,
                '"' => {
                    try writer.splatByteAll('\\', backslash_count * 2 + 1);
                    try writer.writeByte('"');
                    backslash_count = 0;
                },
                else => {
                    try writer.splatByteAll('\\', backslash_count);
                    try writer.writeByte(byte);
                    backslash_count = 0;
                },
            }
        }
        try writer.splatByteAll('\\', backslash_count * 2);
        try writer.writeByte('"');
    }

    return buf.toOwnedSliceSentinel(0);
}

/// The path of the program that a bare `name` (one with no `\`, `/` or
/// `:`) names, searched as CreateProcessW searches for it but never in
/// the current directory: each of `dirs` in order, skipping any that is
/// not a full path (`.`, `bin`, `C:bin`, `\bin`), with ".exe" appended
/// when the name has no extension
/// (https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-createprocessw,
/// lpCommandLine). Null for a name that is already a path, which is
/// started as written. An empty name is no program and is not found:
/// it is not left to CreateProcessW's own search, which is the one
/// that looks in the current directory. `exists` tells whether a file,
/// not a directory, is there. The POSIX start likewise searches only
/// PATH.
fn windowsFindProgram(
    arena: Allocator,
    name: []const u8,
    dirs: []const []const u8,
    exists: *const fn ([]const u8) bool,
) error{ OutOfMemory, FileNotFound }!?[]const u8 {
    if (name.len == 0) return error.FileNotFound;
    if (mem.indexOfAny(u8, name, "\\/:") != null) return null;
    const ext: []const u8 = if (std.fs.path.extension(name).len == 0) ".exe" else "";
    for (dirs) |dir| {
        if (!windowsFullDir(dir)) continue;
        const path = try std.fmt.allocPrint(
            arena,
            "{s}\\{s}{s}",
            .{ mem.trimEnd(u8, dir, "\\/"), name, ext },
        );
        if (exists(path)) return path;
    }
    return error.FileNotFound;
}

/// Whether `dir` is a full path: `X:\...` or `\\server\share...`, not
/// one that depends on the current directory or drive.
fn windowsFullDir(dir: []const u8) bool {
    const sep = struct {
        fn f(c: u8) bool {
            return c == '\\' or c == '/';
        }
    }.f;
    if (dir.len >= 3 and std.ascii.isAlphabetic(dir[0]) and dir[1] == ':' and sep(dir[2])) return true;
    return dir.len >= 3 and sep(dir[0]) and sep(dir[1]) and !sep(dir[2]);
}

/// Where CreateProcessW looks for a bare program name, less the current
/// directory: the directory of this process's image, the system
/// directory, the Windows directory (the system directory's parent),
/// then each entry of this process's PATH, quotes around one removed.
/// The 16-bit system directory that CreateProcessW also searches is
/// left out: it holds no program for a 64-bit Windows to start.
fn windowsProgramDirs(arena: Allocator) Allocator.Error![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    const image = std.os.windows.peb().ProcessParameters.ImagePathName;
    if (image.Buffer) |buf| {
        const path = try std.unicode.wtf16LeToWtf8Alloc(arena, buf[0 .. image.Length / 2]);
        if (std.fs.path.dirnameWindows(path)) |dir| try dirs.append(arena, dir);
    }
    const system = try std.unicode.wtf16LeToWtf8Alloc(arena, std.os.windows.getSystemDirectoryWtf16Le());
    try dirs.append(arena, system);
    if (std.fs.path.dirnameWindows(system)) |dir| try dirs.append(arena, dir);

    const name = std.unicode.utf8ToUtf16LeStringLiteral("PATH");
    const size = windows.exp.kernel32.GetEnvironmentVariableW(name, null, 0);
    if (size > 0) {
        const buf = try arena.alloc(u16, size);
        const len = windows.exp.kernel32.GetEnvironmentVariableW(name, buf.ptr, size);
        if (len > 0 and len < size) {
            const path = try std.unicode.wtf16LeToWtf8Alloc(arena, buf[0..len]);
            var it = mem.tokenizeScalar(u8, path, ';');
            while (it.next()) |entry| {
                const dir = mem.trim(u8, entry, "\"");
                if (dir.len > 0) try dirs.append(arena, dir);
            }
        }
    }
    return dirs.items;
}

/// Whether something other than a directory is at `path`. This asks
/// for the attributes, which does not open the file: an app execution
/// alias (the zero-length reparse points in
/// %LOCALAPPDATA%\Microsoft\WindowsApps, such as the pwsh.exe a Store
/// install of PowerShell puts on PATH) cannot be opened as a file, so a
/// stat of it fails, yet CreateProcessW starts it.
fn windowsIsFile(path: []const u8) bool {
    var buf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
    const wide = windowsWidePath(&buf, path) orelse return false;
    const attrs = windows.exp.kernel32.GetFileAttributesW(wide);
    if (attrs == windows.INVALID_FILE_ATTRIBUTES) return false;
    return attrs & windows.FILE_ATTRIBUTE_DIRECTORY == 0;
}

/// `path` in UTF-16 in `buf`, or null for one that is not WTF-8 or is
/// longer than a Windows path: neither names a file. WTF-8 and not
/// UTF-8, since a directory of the search can hold an unpaired
/// surrogate in its name.
fn windowsWidePath(
    buf: *[std.os.windows.PATH_MAX_WIDE + 1]u16,
    path: []const u8,
) ?[:0]const u16 {
    // Validated first: calcWtf16LeLen slices the sequence a lead byte
    // announces without checking that the input holds it, so a path that
    // ends partway through a character would be read past its end. And
    // the length before the conversion, which assumes its output fits.
    if (!std.unicode.wtf8ValidateSlice(path)) return null;
    const units = std.unicode.calcWtf16LeLen(path) catch return null;
    if (units > buf.len - 1) return null;
    const len = std.unicode.wtf8ToWtf16Le(buf[0 .. buf.len - 1], path) catch return null;
    buf[len] = 0;
    return buf[0..len :0];
}

test windowsCreateCommandLine {
    const alloc = testing.allocator;
    const cases = [_]struct { argv: []const []const u8, line: []const u8 }{
        .{ .argv = &.{ "x.exe", "a", "b" }, .line = "x.exe a b" },
        .{ .argv = &.{ "x.exe", "a", "", "b" }, .line = "x.exe a \"\" b" },
        .{ .argv = &.{ "x.exe", "" }, .line = "x.exe \"\"" },
        .{ .argv = &.{ "C:\\a b\\x.exe", "c d" }, .line = "\"C:\\a b\\x.exe\" \"c d\"" },
        .{ .argv = &.{ "x.exe", "say \"hi\"", "C:\\dir\\" }, .line = "x.exe \"say \\\"hi\\\"\" C:\\dir\\" },
        .{ .argv = &.{ "x.exe", "a b\\" }, .line = "x.exe \"a b\\\\\"" },
    };
    for (cases) |case| {
        const line = try windowsCreateCommandLine(alloc, case.argv);
        defer alloc.free(line);
        try testing.expectEqualStrings(case.line, line);

        // The line reads back, by the rules a Windows program splits
        // its command line by, as the arguments it was made from.
        const line_w = try std.unicode.wtf8ToWtf16LeAlloc(alloc, line);
        defer alloc.free(line_w);
        var it: std.process.Args.Iterator.Windows = try .init(alloc, line_w);
        defer it.deinit();
        for (case.argv) |arg| try testing.expectEqualStrings(arg, it.next().?);
        try testing.expectEqual(null, it.next());
    }
}

test windowsFindProgram {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Fake = struct {
        fn any(_: []const u8) bool {
            return true;
        }
        fn second(path: []const u8) bool {
            return mem.startsWith(u8, path, "D:\\b\\");
        }
        fn none(_: []const u8) bool {
            return false;
        }
    };

    // A bare name: ".exe" appended unless it has an extension, the first
    // directory that has it.
    try testing.expectEqualStrings("C:\\a\\wsl.exe", (try windowsFindProgram(alloc, "wsl", &.{ "C:\\a", "D:\\b" }, &Fake.any)).?);
    try testing.expectEqualStrings("D:\\b\\wsl.exe", (try windowsFindProgram(alloc, "wsl", &.{ "C:\\a", "D:\\b\\" }, &Fake.second)).?);
    try testing.expectEqualStrings("C:\\a\\pwsh.exe", (try windowsFindProgram(alloc, "pwsh.exe", &.{"C:\\a"}, &Fake.any)).?);
    try testing.expectEqualStrings("C:\\a\\run.bat", (try windowsFindProgram(alloc, "run.bat", &.{"C:\\a"}, &Fake.any)).?);
    try testing.expectEqualStrings("\\\\srv\\s\\wsl.exe", (try windowsFindProgram(alloc, "wsl", &.{"\\\\srv\\s"}, &Fake.any)).?);

    // Never the current directory, nor a directory found from it or
    // from the current drive.
    try testing.expectEqualStrings("E:\\ok\\wsl.exe", (try windowsFindProgram(
        alloc,
        "wsl",
        &.{ ".", "", "bin", ".\\bin", "C:bin", "\\bin", "/bin", "E:\\ok" },
        &Fake.any,
    )).?);
    try testing.expectError(error.FileNotFound, windowsFindProgram(alloc, "wsl", &.{ ".", "bin" }, &Fake.any));
    try testing.expectError(error.FileNotFound, windowsFindProgram(alloc, "wsl", &.{"C:\\a"}, &Fake.none));

    // No name is no program, whatever is in the directories.
    try testing.expectError(error.FileNotFound, windowsFindProgram(alloc, "", &.{"C:\\a"}, &Fake.any));

    // A path is started as written.
    try testing.expect(try windowsFindProgram(alloc, "C:\\x\\y.exe", &.{"C:\\a"}, &Fake.any) == null);
    try testing.expect(try windowsFindProgram(alloc, ".\\y.exe", &.{"C:\\a"}, &Fake.any) == null);
    try testing.expect(try windowsFindProgram(alloc, "x/y", &.{"C:\\a"}, &Fake.any) == null);
    try testing.expect(try windowsFindProgram(alloc, "C:y", &.{"C:\\a"}, &Fake.any) == null);
}

test "Command: windows never starts a bare program from the current directory" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var td = try TempDir.init();
    defer td.deinit();

    // A whoami.exe in the current directory that is another program:
    // hostname prints the computer's name, whoami DOMAIN\user.
    var system_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const system = system_buf[0..std.unicode.wtf16LeToWtf8(
        &system_buf,
        std.os.windows.getSystemDirectoryWtf16Le(),
    )];
    var hostname_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const hostname = try std.fmt.bufPrint(&hostname_buf, "{s}\\hostname.exe", .{system});
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), hostname, td.dir, "whoami.exe", io, .{});
    var saved = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer saved.close(io);
    try std.process.setCurrentDir(io, td.dir);
    defer std.process.setCurrentDir(io, saved) catch {};

    var stdout = try createTestStdout(io, td.dir);
    defer stdout.close(io);
    var cmd: Command = .{
        .path = "whoami",
        .args = &.{"whoami"},
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };
    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expectEqual(@as(u32, 0), exit.Exited);

    var out: [512]u8 = undefined;
    const n = try stdout.readPositionalAll(io, &out, 0);
    try testing.expect(mem.indexOfScalar(u8, out[0..n], '\\') != null);
}

test "Command: windows finds an app execution alias" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Any .exe in WindowsApps is such an alias; skip on a system that
    // has none.
    const local = global.environ().getAlloc(alloc, "LOCALAPPDATA") catch return error.SkipZigTest;
    const apps = try std.fmt.allocPrint(alloc, "{s}\\Microsoft\\WindowsApps", .{local});
    var dir = std.Io.Dir.cwd().openDir(io, apps, .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(io);
    const name = name: {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory and std.ascii.endsWithIgnoreCase(entry.name, ".exe"))
                break :name try alloc.dupe(u8, entry.name[0 .. entry.name.len - 4]);
        }
        return error.SkipZigTest;
    };

    const found = (try windowsFindProgram(alloc, name, &.{apps}, &windowsIsFile)).?;
    try testing.expect(std.ascii.endsWithIgnoreCase(found, ".exe"));
    try testing.expect(!windowsIsFile(apps));
    try testing.expect(!windowsIsFile(try std.fmt.allocPrint(alloc, "{s}\\no-such-program.exe", .{apps})));
}

test "Command: windows takes no path longer than a Windows path for a file" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alloc = testing.allocator;

    // One unit more than the conversion's buffer holds: no file, and
    // nothing written past the buffer.
    const long = try alloc.alloc(u8, std.os.windows.PATH_MAX_WIDE + 1);
    defer alloc.free(long);
    @memset(long, 'a');
    try testing.expect(!windowsIsFile(long));
    var buf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
    try testing.expect(windowsWidePath(&buf, long) == null);

    // The longest that fits is converted whole.
    const fits = windowsWidePath(&buf, long[0 .. long.len - 1]).?;
    try testing.expectEqual(std.os.windows.PATH_MAX_WIDE, fits.len);
    try testing.expectEqual('a', fits[fits.len - 1]);

    // A path that ends partway through a character is not WTF-8: no
    // file, and nothing read past its end.
    try testing.expect(!windowsIsFile("C:\\a\xc3"));
    try testing.expect(windowsWidePath(&buf, "C:\\a\xc3") == null);
    try testing.expect(windowsWidePath(&buf, "\xf0\x9f") == null);

    // An unpaired surrogate, which a Windows name can hold, is kept.
    const lone = windowsWidePath(&buf, "C:\\d\xED\xA0\x80").?;
    try testing.expectEqualSlices(u16, &.{ 'C', ':', '\\', 'd', 0xD800 }, lone);
}

test "Command: windows releases the process and thread handles" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const S = struct {
        fn handles() !windows.DWORD {
            var n: windows.DWORD = 0;
            if (windows.exp.kernel32.GetProcessHandleCount(std.os.windows.GetCurrentProcess(), &n) == windows.FALSE)
                return windows.unexpectedError(windows.GetLastError());
            return n;
        }

        fn run() !void {
            var cmd: Command = .{
                .path = "C:\\Windows\\System32\\whoami.exe",
                .args = &.{"C:\\Windows\\System32\\whoami.exe"},
                .os_pre_exec = null,
                .rt_pre_exec = null,
                .rt_post_fork = null,
                .rt_pre_exec_info = undefined,
                .rt_post_fork_info = undefined,
            };
            try cmd.testingStart();
            defer cmd.deinit();
            _ = try cmd.wait(true);
        }
    };

    // The first start loads what process creation needs and keeps it.
    try S.run();
    const before = try S.handles();
    for (0..8) |_| try S.run();
    const after = try S.handles();

    // A leak keeps two per command (process and thread), 16 here; a
    // little slack for handles the process opens on its own.
    try testing.expect(after <= before + 2);
}

/// A pipe both of whose handles a child would inherit, as a program that
/// captures our output hands us.
fn createTestInheritablePipe() ![2]windows.HANDLE {
    var sa: windows.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = windows.TRUE,
    };
    var read: windows.HANDLE = undefined;
    var write: windows.HANDLE = undefined;
    if (windows.exp.kernel32.CreatePipe(&read, &write, &sa, 0) == windows.FALSE)
        return windows.unexpectedError(windows.GetLastError());
    return .{ read, write };
}

test "Command: windows gives a command only its standard handles" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const k32 = windows.exp.kernel32;

    const pipe = try createTestInheritablePipe();
    defer _ = k32.CloseHandle(pipe[0]);
    var write_open = true;
    defer if (write_open) {
        _ = k32.CloseHandle(pipe[1]);
    };

    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    // Long enough to outlive the check below; ended by hand.
    var cmd: Command = .{
        .path = "C:\\Windows\\System32\\ping.exe",
        .args = &.{ "C:\\Windows\\System32\\ping.exe", "-n", "60", "127.0.0.1" },
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };
    try cmd.testingStart();
    defer cmd.deinit();
    defer _ = k32.TerminateProcess(cmd.pid.?, 0);

    // With our end closed the pipe has a writer only if the command got
    // a copy of it.
    _ = k32.CloseHandle(pipe[1]);
    write_open = false;
    try testing.expectEqual(@as(windows.DWORD, windows.WAIT_TIMEOUT), k32.WaitForSingleObject(cmd.pid.?, 0));
    var avail: windows.DWORD = 0;
    try testing.expect(k32.PeekNamedPipe(pipe[0], null, 0, null, &avail, null) == windows.FALSE);
    try testing.expectEqual(std.os.windows.Win32Error.BROKEN_PIPE, windows.GetLastError());
}

test "Command: windows gives a command the null device for a missing handle" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    // The echo fails, and the exit is skipped, if standard output is not
    // a handle the command can write to.
    var cmd: Command = .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/d", "/c", "echo b3 && exit 7" },
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };
    try cmd.testingStart();
    defer cmd.deinit();
    const exit = try cmd.wait(true);
    try testing.expectEqual(@as(u32, 7), exit.Exited);
}

test "createNullDelimitedEnvMap" {
    const allocator = testing.allocator;
    var envmap = EnvMap.init(allocator);
    defer envmap.deinit();

    try envmap.put("HOME", "/home/ifreund");
    try envmap.put("WAYLAND_DISPLAY", "wayland-1");
    try envmap.put("DISPLAY", ":1");
    try envmap.put("DEBUGINFOD_URLS", " ");
    try envmap.put("XCURSOR_SIZE", "24");

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const environ = try createNullDelimitedEnvMap(arena.allocator(), &envmap);

    try testing.expectEqual(@as(usize, 5), environ.len);

    inline for (.{
        "HOME=/home/ifreund",
        "WAYLAND_DISPLAY=wayland-1",
        "DISPLAY=:1",
        "DEBUGINFOD_URLS= ",
        "XCURSOR_SIZE=24",
    }) |target| {
        for (environ) |variable| {
            if (mem.eql(u8, mem.span(variable orelse continue), target)) break;
        } else {
            try testing.expect(false); // Environment variable not found
        }
    }
}

test "Command: os pre exec 1" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                posix.system.exit(42);
            }
        }).do,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: os pre exec 2" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                return 42;
            }
        }).do,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: rt pre exec 1" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = null,
        .rt_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                posix.system.exit(42);
            }
        }).do,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: rt pre exec 2" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-v" },
        .os_pre_exec = null,
        .rt_pre_exec = (struct {
            fn do(_: *Command) ?u8 {
                // This runs in the child, so we can exit and it won't
                // kill the test runner.
                return 42;
            }
        }).do,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 42);
}

test "Command: rt post fork 1" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "sleep 1" },
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = (struct {
            fn do(_: *Command) PostForkError!void {
                return error.PostForkError;
            }
        }).do,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try testing.expectError(error.PostForkError, cmd.testingStart());
}

fn createTestStdout(io: std.Io, dir: std.Io.Dir) !File {
    const file = try dir.createFile(io, "stdout.txt", .{ .read = true });
    if (builtin.target.os.tag == .windows) {
        if (windows.exp.kernel32.SetHandleInformation(
            file.handle,
            windows.HANDLE_FLAG_INHERIT,
            windows.HANDLE_FLAG_INHERIT,
        ) == windows.FALSE) {
            return windows.unexpectedError(windows.GetLastError());
        }
    }

    return file;
}

fn createTestStderr(io: std.Io, dir: std.Io.Dir) !File {
    const file = try dir.createFile(io, "stderr.txt", .{ .read = true });
    if (builtin.target.os.tag == .windows) {
        if (windows.exp.kernel32.SetHandleInformation(
            file.handle,
            windows.HANDLE_FLAG_INHERIT,
            windows.HANDLE_FLAG_INHERIT,
        ) == windows.FALSE) {
            return windows.unexpectedError(windows.GetLastError());
        }
    }

    return file;
}

test "Command: redirect stdout to file" {
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var cmd: Command = if (builtin.target.os.tag == .windows) .{
        .path = "C:\\Windows\\System32\\whoami.exe",
        .args = &.{"C:\\Windows\\System32\\whoami.exe"},
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    } else .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "echo hello" },
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expectEqual(@as(u32, 0), @as(u32, exit.Exited));

    // Read our stdout
    const contents = contents: {
        const size = (try stdout.stat(testing.io)).size;
        const data = try testing.allocator.alloc(u8, size);
        errdefer testing.allocator.free(data);
        try testing.expectEqual(size, try stdout.readPositionalAll(testing.io, data, 0));
        break :contents data;
    };
    defer testing.allocator.free(contents);
    try testing.expect(contents.len > 0);
}

test "Command: custom env vars" {
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var env = EnvMap.init(testing.allocator);
    defer env.deinit();
    try env.put("VALUE", "hello");

    var cmd: Command = if (builtin.target.os.tag == .windows) .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/C", "echo %VALUE%" },
        .stdout = stdout,
        .env = &env,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    } else .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "echo $VALUE" },
        .stdout = stdout,
        .env = &env,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 0);

    // Read our stdout
    const contents = contents: {
        const size = (try stdout.stat(testing.io)).size;
        const data = try testing.allocator.alloc(u8, size);
        errdefer testing.allocator.free(data);
        try testing.expectEqual(size, try stdout.readPositionalAll(testing.io, data, 0));
        break :contents data;
    };
    defer testing.allocator.free(contents);

    if (builtin.target.os.tag == .windows) {
        try testing.expectEqualStrings("hello\r\n", contents);
    } else {
        try testing.expectEqualStrings("hello\n", contents);
    }
}

test "Command: windows starts with a directory, argument and variable that are not UTF-8" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;

    // An unpaired surrogate, as WTF-8. Windows takes it in a file name
    // and in an environment value.
    const lone = "\xED\xA0\x80";

    var td = try TempDir.init();
    defer td.deinit();
    try td.dir.createDir(io, "d" ++ lone, .default_dir);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try td.dir.realPath(io, &buf)];
    const cwd = try std.fs.path.joinZ(alloc, &.{ base, "d" ++ lone });
    defer alloc.free(cwd);

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try env.put("VALUE", "a" ++ lone ++ "b");

    var cmd: Command = .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{
            "C:\\Windows\\System32\\cmd.exe",
            "/C",
            // The child compares the variable with the argument, so
            // both must arrive whole.
            "if %VALUE%==a" ++ lone ++ "b exit 7",
        },
        .cwd = cwd,
        .env = &env,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    const exit = try cmd.wait(true);
    try testing.expectEqual(Exit{ .Exited = 7 }, exit);
}

test "Command: custom working directory" {
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    var cmd: Command = if (builtin.target.os.tag == .windows) .{
        .path = "C:\\Windows\\System32\\cmd.exe",
        .args = &.{ "C:\\Windows\\System32\\cmd.exe", "/C", "cd" },
        .stdout = stdout,
        .cwd = "C:\\Windows\\System32",
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    } else .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", "pwd" },
        .stdout = stdout,
        .cwd = "/tmp",
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 0);

    // Read our stdout
    const contents = contents: {
        const size = (try stdout.stat(testing.io)).size;
        const data = try testing.allocator.alloc(u8, size);
        errdefer testing.allocator.free(data);
        try testing.expectEqual(size, try stdout.readPositionalAll(testing.io, data, 0));
        break :contents data;
    };
    defer testing.allocator.free(contents);

    if (builtin.target.os.tag == .windows) {
        try testing.expectEqualStrings("C:\\Windows\\System32\r\n", contents);
    } else if (builtin.target.os.tag == .macos) {
        try testing.expectEqualStrings("/private/tmp\n", contents);
    } else {
        try testing.expectEqualStrings("/tmp\n", contents);
    }
}

// Test validate an execveZ failure correctly terminates when error.ExecFailedInChild is correctly handled
//
// Incorrectly handling an error.ExecFailedInChild results in a second copy of the test process running.
// Duplicating the test process leads to weird behavior
// zig build test will hang
// test binary created via -Demit-test-exe will run 2 copies of the test suite
test "Command: posix fork handles execveZ failure" {
    if (builtin.target.os.tag == .windows) {
        return error.SkipZigTest;
    }
    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);
    var stderr = try createTestStderr(testing.io, td.dir);
    defer stderr.close(testing.io);

    var cmd: Command = .{
        .path = "/not/a/binary",
        .args = &.{ "/not/a/binary", "" },
        .stdout = stdout,
        .stderr = stderr,
        .cwd = "/bin",
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    defer cmd.deinit();
    try testing.expect(cmd.pid != null);
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 1);
}

// If cmd.start fails with error.ExecFailedInChild it's the _child_ process that is running. If it does not
// terminate in response to that error both the parent and child will continue as if they _are_ the test suite
// process.
fn testingStart(self: *Command) !void {
    self.start(testing.allocator) catch |err| {
        if (err == error.ExecFailedInChild) {
            // I am a child process, I must not get confused and continue running the rest of the test suite.
            posix.system.exit(1);
        }
        return err;
    };
}

test "Command: posix child does not inherit fds without CLOEXEC" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;

    var td = try TempDir.init();
    defer td.deinit();
    var stdout = try createTestStdout(testing.io, td.dir);
    defer stdout.close(testing.io);

    // An fd opened the way a library might open one: without CLOEXEC.
    const rc = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(rc));
    const leaky: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(leaky);

    var script_buf: [128]u8 = undefined;
    const script = try std.fmt.bufPrintSentinel(
        &script_buf,
        "if [ -e /dev/fd/{d} ]; then echo leaked; else echo closed; fi",
        .{leaky},
        0,
    );

    var cmd: Command = .{
        .path = "/bin/sh",
        .args = &.{ "/bin/sh", "-c", script },
        .stdout = stdout,
        .os_pre_exec = null,
        .rt_pre_exec = null,
        .rt_post_fork = null,
        .rt_pre_exec_info = undefined,
        .rt_post_fork_info = undefined,
    };

    try cmd.testingStart();
    const exit = try cmd.wait(true);
    try testing.expect(exit == .Exited);
    try testing.expect(exit.Exited == 0);

    var buf: [64]u8 = undefined;
    const n = try stdout.readPositionalAll(testing.io, &buf, 0);
    try testing.expectEqualStrings("closed\n", buf[0..n]);
}
