//! The CLI merges user, project, remote and managed policy.
//! Verify only restrictions that the host must enforce before sending a prompt.
use super::*;

pub(in crate::providers::claude) fn effective(
    response: &Value,
    expected: &Value,
    full: bool,
) -> Result<(), Error> {
    let permissions = &response["effective"]["permissions"];
    let managed = response["sources"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|s| s["source"] == "policySettings");
    let mut conflict = Error::Policy;
    for source in managed {
        conflict = Error::OrganizationPolicy;
        if full && source["settings"]["permissions"]["disableBypassPermissionsMode"] == "disable" {
            return Err(conflict);
        }
    }
    let applied = &response["applied"];
    if applied["outsideFileToolReadsBlocked"] != !full
        || applied["outsideFileToolWritesBlocked"] != !full
    {
        return Err(conflict);
    }
    let asks = permissions["ask"].as_array().ok_or(conflict)?;
    for required in expected["permissions"]["ask"]
        .as_array()
        .into_iter()
        .flatten()
    {
        if !asks.contains(required) {
            return Err(conflict);
        }
    }
    Ok(())
}
