//! Opt-in native Wasm host. Desktop uses the Wasmtime C API. Mobile uses bundled Wasm with wasm3.
//! One serialized UI-thread owner per session. The application approves all
//! modules locally, including their termination and resource bounds. Offers
//! carry only IDs. Modules must be import-free and save must be observational.
//! With Wasmtime, the owner may call Session.beginPreparation(), dispatch
//! Preparation.run on a worker, then acceptPrepared and activate at a frame
//! boundary. Join or otherwise synchronize before reading or destroying a job.
//! Keep its engine alive and stationary until all jobs have been destroyed.
//! Interpreter hosts use the synchronous Session.prepare path.
const builtin = @import("builtin");
const mobile = builtin.os.tag == .ios or builtin.abi == .android;
const backend = if (mobile) @import("replacement_mobile_engine.zig") else @import("replacement_native_engine.zig");
const Default = @import("replacement_session.zig").Host(backend);

/// Explicit interpreter selection for desktop parity tests or a static host.
pub fn interpreted() type {
    return @import("replacement_session.zig").Host(@import("replacement_mobile_engine.zig"));
}

pub const Engine = Default.Engine;
pub const Version = Default.Version;
pub const Offer = Default.Offer;
pub const Ack = Default.Ack;
pub const Plan = Default.Plan;
pub const Options = Default.Options;
pub const Module = Default.Module;
pub const Set = Default.Set;
pub const Session = Default.Session;
