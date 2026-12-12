/// Unwrap the fluent `Sender(Impl)` facade to its concrete implementation type.
pub fn unwrap(comptime S: type) type {
    if (@typeInfo(S) == .@"struct" and @hasDecl(S, "__zigexec_facade")) return S.Implementation;
    return S;
}

/// Unknown custom senders conservatively may report errors. A custom sender may
/// declare can_error = false as a protocol contract, checked at the spawn boundary.
pub fn canError(comptime S: type) bool {
    return comptime if (@hasDecl(S, "can_error")) S.can_error else true;
}

pub fn anyCanError(comptime Senders: type) bool {
    for (@typeInfo(Senders).@"struct".field_types) |S| {
        if (canError(S)) return true;
    }
    return false;
}

pub fn fallible(comptime T: type) bool {
    if (@typeInfo(T) != .error_union) return false;
    const errors = @typeInfo(@typeInfo(T).error_union.error_set).error_set.error_names;
    return if (errors) |set| set.len != 0 else true;
}

/// Value-owning senders (such as associate, spawnFuture, Permit.hold, Pending.open)
/// declare `pub const one_shot = true` so repeating combinators reject re-connecting them.
pub fn isOneShot(comptime S: type) bool {
    return comptime if (@hasDecl(S, "one_shot")) S.one_shot else false;
}

pub fn anyOneShot(comptime Senders: type) bool {
    for (@typeInfo(Senders).@"struct".field_types) |S| {
        if (isOneShot(S)) return true;
    }
    return false;
}

/// True when `S` genuinely supports `.clone()` (checking the underlying
/// implementation rather than the fluent facade's forwarding method).
pub fn isCloneable(comptime S: type) bool {
    const Impl = unwrap(S);
    if (@typeInfo(Impl) != .@"struct") return false;
    if (@hasDecl(Impl, "can_clone")) return Impl.can_clone;
    return @hasDecl(Impl, "clone");
}
