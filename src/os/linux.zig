//! Low-level Linux syscall errno mapping and close helper.
const linux = @import("std").os.linux;

pub fn checked(result: usize) !usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        else => |err| failure(err),
    };
}

pub fn failure(err: linux.E) anyerror {
    return switch (err) {
        .BADF => error.BadFileDescriptor,
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .INVAL => error.InvalidArgument,
        .NOMEM, .NOBUFS => error.SystemResources,
        .AGAIN => error.WouldBlock,
        .PIPE => error.BrokenPipe,
        .CONNRESET => error.ConnectionReset,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNABORTED => error.ConnectionAborted,
        .TIMEDOUT => error.TimedOut,
        .NOTSOCK => error.NotSocket,
        .ISDIR => error.IsDirectory,
        .NOTDIR => error.NotDirectory,
        .BUSY => error.ResourceBusy,
        .EXIST => error.PathAlreadyExists,
        .NOSPC => error.NoSpaceLeft,
        .FBIG => error.FileTooBig,
        .ROFS => error.ReadOnlyFileSystem,
        .MFILE, .NFILE => error.FileDescriptorQuotaExceeded,
        .OPNOTSUPP, .NOSYS => error.OperationNotSupported,
        .INTR => error.Interrupted,
        .IO => error.InputOutput,
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressNotAvailable,
        .AFNOSUPPORT => error.AddressFamilyNotSupported,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .NETDOWN => error.NetworkDown,
        .NETRESET => error.NetworkReset,
        .HOSTDOWN => error.HostDown,
        .NONET => error.NoNetwork,
        .PROTO => error.ProtocolError,
        .NOPROTOOPT => error.ProtocolUnavailable,
        .NOTCONN => error.NotConnected,
        .MSGSIZE => error.MessageTooBig,
        .XDEV => error.CrossDeviceLink,
        .NOTEMPTY => error.DirectoryNotEmpty,
        .NAMETOOLONG => error.NameTooLong,
        else => error.UnexpectedIoError,
    };
}

pub fn close(fd: i32) !void {
    _ = try checked(linux.close(fd));
}
