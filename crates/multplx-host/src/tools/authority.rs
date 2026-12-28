//! Internal calls have two checks. A provider can release a verified SDK
//! callback to the host. Only the host can authorize the effect, using its
//! current assignment, direct child binding and independent resource owners.
//! These declarations never travel over MCP and cannot be supplied by a tool.
use super::scope::Scope;
use crate::protocol::Agent;
use serde_json::Value;

#[derive(Clone, Copy)]
enum Roles {
    All,
    Delegating,
    Child,
    Researcher,
}

#[derive(Clone, Copy)]
enum Assignment {
    Current,
    ParentRoute,
    DirectChild,
    Descendants,
}

#[derive(Clone, Copy)]
enum Resource {
    Workspace,
    Assignment,
    Evidence,
    Inbox,
    Library,
    Integration,
    Images,
    Application,
}

#[derive(Clone, Copy)]
enum Grant {
    // Coordination has no filesystem or remote authority. All file access
    // levels can coordinate. Provider confirmation limits still apply.
    Coordination,
    AssignedLibrary,
    EffectiveMcp,
    TurnImages,
    ApplicationAccess,
}

#[derive(Clone, Copy)]
enum Effect {
    Read,
    Coordinate,
    Connect,
    Invoke,
    Publish,
    Configure,
}

#[derive(Clone, Copy)]
enum Review {
    None,
    Question,
    Bridge,
    Application,
}

#[derive(Clone, Copy)]
pub(super) struct Capability {
    pub operation: Operation,
    pub name: &'static str,
    roles: Roles,
    assignment: Assignment,
    resource: Resource,
    grant: Grant,
    effect: Effect,
    review: Review,
}

// One declaration for each wire identity. The dispatch match is exhaustive,
// so adding an operation requires both a declaration and an implementation.
macro_rules! register {
    ($($op:ident: $name:literal, $roles:ident, $assignment:ident, $resource:ident,
        $grant:ident, $effect:ident, $review:ident;)+) => {
        #[derive(Clone, Copy, PartialEq, Eq)]
        pub(super) enum Operation { $($op,)+ }

        impl Operation {
            pub(super) fn capability(self) -> Capability {
                match self {
                    $(Self::$op => Capability {
                        operation: self, name: $name, roles: Roles::$roles,
                        assignment: Assignment::$assignment, resource: Resource::$resource,
                        grant: Grant::$grant, effect: Effect::$effect, review: Review::$review,
                    },)+
                }
            }
        }
    }
}

register! {
    Application: "mx_application", All, Current, Application, ApplicationAccess, Configure, Application;
    Inspect: "mx_inspect", All, Descendants, Workspace, Coordination, Read, None;
    Delegate: "mx_delegate", Delegating, Current, Workspace, Coordination, Coordinate, None;
    Send: "mx_send", Delegating, DirectChild, Inbox, Coordination, Coordinate, None;
    Revise: "mx_revise", Delegating, DirectChild, Assignment, Coordination, Coordinate, None;
    Deliver: "mx_deliver", Delegating, DirectChild, Assignment, Coordination, Coordinate, None;
    Cancel: "mx_cancel", Delegating, DirectChild, Assignment, Coordination, Coordinate, None;
    ReadEvidence: "mx_read_evidence", Delegating, DirectChild, Evidence, Coordination, Read, None;
    Cleanup: "mx_cleanup", Delegating, DirectChild, Workspace, Coordination, Read, None;
    Ask: "mx_ask", All, Current, Inbox, Coordination, Coordinate, Question;
    Reply: "mx_reply", All, Current, Inbox, Coordination, Coordinate, None;
    Wait: "mx_wait", Delegating, Current, Inbox, Coordination, Coordinate, None;
    ListCapabilities: "mx_list_capabilities", All, Current, Library, AssignedLibrary, Read, Bridge;
    ReadSkill: "mx_read_skill", All, Current, Library, AssignedLibrary, Read, Bridge;
    ListMcpTools: "mx_list_mcp_tools", All, Current, Integration, EffectiveMcp, Connect, Bridge;
    CallMcp: "mx_call_mcp", All, Current, Integration, EffectiveMcp, Invoke, Bridge;
    Images: "mx_images", All, Current, Images, TurnImages, Publish, None;
    RecordEvidence: "mx_record_evidence", Child, Current, Evidence, Coordination, Coordinate, None;
    ReportStatus: "mx_report_status", Child, ParentRoute, Inbox, Coordination, Coordinate, None;
    StartHold: "mx_start_hold", Researcher, Current, Assignment, Coordination, Coordinate, None;
}

impl Capability {
    pub fn available(self, role: &str) -> bool {
        super::schema::known_role(role)
            && match self.roles {
                Roles::All => true,
                Roles::Delegating => role != "worker",
                Roles::Child => !matches!(role, "orchestrator" | "worker"),
                Roles::Researcher => role == "researcher",
            }
    }

    // The SDK may submit these intents. This never answers a question, grants
    // MCP access, or accepts a configuration proposal on the user's behalf.
    pub fn can_submit(self) -> bool {
        matches!(
            (self.grant, self.resource, self.effect, self.review),
            (
                Grant::Coordination,
                Resource::Workspace | Resource::Assignment | Resource::Evidence | Resource::Inbox,
                Effect::Read | Effect::Coordinate,
                Review::None
            ) | (
                Grant::Coordination,
                Resource::Inbox,
                Effect::Coordinate,
                Review::Question
            ) | (
                Grant::AssignedLibrary,
                Resource::Library,
                Effect::Read,
                Review::Bridge
            ) | (
                Grant::EffectiveMcp,
                Resource::Integration,
                Effect::Connect | Effect::Invoke,
                Review::Bridge
            ) | (
                Grant::TurnImages,
                Resource::Images,
                Effect::Publish,
                Review::None
            ) | (
                Grant::ApplicationAccess,
                Resource::Application,
                Effect::Configure,
                Review::Application
            )
        )
    }

    pub fn resolve<'a>(
        self,
        scope: &'a Scope<'_>,
        args: &Value,
    ) -> Result<Option<&'a Agent>, String> {
        if !self.can_submit() || !self.available(&scope.actor.role) {
            return Err("tool unavailable for this assignment".into());
        }
        match self.assignment {
            Assignment::DirectChild => {
                let binding = args["binding"].as_str().ok_or("missing child binding")?;
                if self.operation == Operation::Revise && binding.starts_with(super::REPAIR_PREFIX)
                {
                    // A separate owner validates both exact review targets.
                    return Ok(None);
                }
                scope.child(binding).map(Some)
            }
            Assignment::ParentRoute if scope.actor.parent_id.is_none() => {
                Err("missing parent route".into())
            }
            Assignment::ParentRoute | Assignment::Current | Assignment::Descendants => Ok(None),
        }
    }
}
