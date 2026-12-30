//! One private registry per host home. The host owns native render leases.
//! Agent tool handlers can edit code but cannot issue leases or exercise grants.

pub(crate) mod author;
pub(crate) mod broker;
pub(crate) mod private_feed;
pub(crate) mod store;
