const windows = @import("std").os.windows;

/// Query the kernel handle independently of the socket's Winsock context.
const GetHandleInformationFn = *const fn (
    handle: windows.HANDLE,
    flags: *u32,
) callconv(.winapi) windows.BOOL;
const get_handle_information = @extern(GetHandleInformationFn, .{
    .name = "GetHandleInformation",
    .library_name = "kernel32",
});

/// A failed AcceptEx leaves the internal socket unbound. Only INVALID_HANDLE
/// proves that libxev's CloseHandle retired the original handle.
pub fn accept_socket_open(internal: ?windows.HANDLE) !bool {
    const handle = internal orelse return error.MissingAcceptSocket;
    var flags: u32 = undefined;
    if (get_handle_information(handle, &flags) != .FALSE) return true;
    if (windows.GetLastError() == .INVALID_HANDLE) return false;
    return error.HandleProbeFailed;
}
