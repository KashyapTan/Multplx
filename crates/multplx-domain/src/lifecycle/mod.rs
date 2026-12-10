//! Task and daemon lifecycle state, transactions, and filesystem helpers.

pub mod answer_delivery;
pub mod brief;
pub mod delivery_evidence;
pub mod domain;
pub mod ensure_agents;
pub mod fast_forward;
pub mod home_seed;
pub mod migration;
pub mod parent_channel;
pub mod pending_reply;
pub mod spawn;
pub mod subagent_model;
pub mod system_sync;
pub mod teardown;
pub mod upstream_diff;
pub mod worktree;

pub mod task_outcome;

pub mod upgrade_cleanup;
