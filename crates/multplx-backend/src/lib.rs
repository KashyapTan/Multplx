//! Typed runtime backend facade, supported transports, and dispatch helpers.

pub mod actor_state;
pub mod cmux;
pub mod codex_managed;
pub mod command;
pub mod facade;
pub mod harness;
pub mod harness_launch;
pub mod headroom;
pub mod tmux;

/// Identifies the current implementation boundary in diagnostics and tests.
pub const SHADOW_BOUNDARY: &str = "backend-dispatch-rust";

/// Verified, non-retiring endpoint stops for runtime replacement.
pub mod upgrade_stop;
