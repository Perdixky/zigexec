//! Configure endpoint, transport and framing once, then build lazy network senders.
const setup = @import("preconnection.zig");
const endpoint = @import("endpoint.zig");
const message = @import("message.zig");
const candidates = @import("candidates.zig");
const tls = @import("tls.zig");

pub const Address = endpoint.Address;
pub const Endpoint = endpoint.Endpoint;
pub const framing = @import("framing.zig");
pub const preconnection = setup.preconnection;
pub const Preconnection = setup.Preconnection;
pub const PreconnectionOptions = setup.Options;
pub const InitiateOptions = setup.InitiateOptions;
pub const ListenOptions = setup.ListenOptions;
pub const Preference = setup.Preference;
pub const ResolveOptions = candidates.Options;
pub const AddressList = candidates.List;
pub const Addresses = candidates.Addresses;
pub const Message = message.Message;
pub const OwnedMessage = message.OwnedMessage;
pub const Received = message.Received;
pub const MessageContext = message.Context;
pub const ReceiveOptions = message.ReceiveOptions;
pub const TlsClient = tls.Client;
pub const TlsServer = tls.Server;
pub const Security = tls.Security;
pub const tls_available = tls.available();
