//! The system calls bay makes itself, as neither std nor a package of ours has them: one function for
//! each, and nothing else that Zig leaves unchecked.
const builtin = @import("builtin");
const std = @import("std");

const is_windows = builtin.target.os.tag == .windows;

/// The process group bay is in. Not on Windows, whose groups are a console's.
pub fn processGroup() std.posix.pid_t {
    return getpgrp();
}

extern "c" fn getpgrp() std.posix.pid_t;

/// Ends bay with `code`, which on Windows is a whole 32 bits where `std.process.exit` takes eight.
pub fn exit(code: u32) noreturn {
    if (is_windows) std.os.windows.ntdll.RtlExitUserProcess(code);
    std.process.exit(@intCast(code));
}
