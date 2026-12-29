//! Typed agent operations. Only the owner may apply an operation after
//! authenticating the provider, turn and home through its live custody ticket.
//! There is no public transport, independent state writer or command runner.

mod authority;
mod images;
mod mcp;
mod schema;
mod scope;

pub(crate) use images::image_handle;
pub use images::{ImageInput, ImageRequest};
pub use mcp::{Mcp, McpEvent, mcp_result};
pub use schema::schemas;
pub use scope::{instructions, launch_instructions};
pub(crate) use scope::{launch_for_inventory, outcome_targets, widget_task};

use crate::protocol::{BatchItem, MAX_FRAME_BYTES, Question, Snapshot, Target};
use scope::Scope;
use serde::Serialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// The owner chooses a single inventory for the entire provider session.
/// A denial never enables another entry point for the same operation.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Inventory {
    Current,
    BeforeImages,
}

impl Inventory {
    pub(crate) fn schemas(self, role: &str) -> Vec<Value> {
        let mut tools = schemas(role);
        if self == Self::BeforeImages {
            tools.retain(|spec| spec["name"] != "mx_images");
        }
        tools
    }

    pub(crate) fn check_image_route(self, name: &str) -> Result<(), String> {
        match (self, name) {
            (Self::Current, "mx_images") | (Self::BeforeImages, "mx_application") => Ok(()),
            _ => Err("This image operation is unavailable in this session.".into()),
        }
    }
}

pub(crate) enum SdkSubmission {
    Standard,
    Conversation,
}

/// Classify only verified SDK requests. A conversation operation has no file
/// authority. The host still validates the arguments, actor and live grant.
pub(crate) fn sdk_submission(role: &str, name: &str, args: &Value) -> Option<SdkSubmission> {
    use crate::application::Request;
    if role == "side_chat" {
        side_reference(name, args).ok()?;
        return Some(SdkSubmission::Conversation);
    }
    let capability = schema::validate(role, name, args).ok()?;
    if !capability.can_submit() {
        return None;
    }
    match capability.operation {
        authority::Operation::Application => {
            let Action::Application(request) = application_action(role, args).ok()? else {
                return None;
            };
            let conversation = match &*request {
                Request::Inspect { operation, .. } => matches!(
                    operation.as_str(),
                    "read_chat_reference" | "list_peers" | "peer_status"
                ),
                Request::Invoke { operation, .. } => operation == "send_peer",
                _ => false,
            };
            if conversation {
                return Some(SdkSubmission::Conversation);
            }
        }
        authority::Operation::Images => {
            ImageRequest::parse(args).ok()?;
        }
        _ => {}
    }
    Some(SdkSubmission::Standard)
}

fn application_request(args: &Value) -> Result<crate::application::Request, String> {
    let request = args["request"]
        .as_str()
        .ok_or("missing application request")?;
    crate::application::Request::untrusted(
        serde_json::from_str(request).map_err(|_| "Expected a JSON object string.")?,
    )
}

/// Side chats have no assignment scope, receipts or settings access. Only
/// the live reference owner can resolve a handle and authorize its source.
pub(crate) fn side_reference(
    name: &str,
    args: &Value,
) -> Result<crate::application::Values, String> {
    schema::validate("side_chat", name, args)?;
    match application_request(args)? {
        crate::application::Request::Inspect {
            operation,
            arguments,
        } if operation == "read_chat_reference"
            && arguments.get("handle").and_then(Value::as_str) == Some("source") =>
        {
            Ok(arguments)
        }
        _ => Err("Side Chat can only read its source conversation.".into()),
    }
}

fn application_action(role: &str, args: &Value) -> Result<Action, String> {
    let request = application_request(args)?;
    // A resumed thread may retain its original tool inventory. Preserve the
    // existing application authorization and validate the exact same schema.
    if let crate::application::Request::Invoke {
        operation,
        arguments,
    } = &request
        && operation == "chat_images"
    {
        let args = serde_json::json!(arguments);
        schema::validate(role, "mx_images", &args)?;
        return ImageRequest::parse(&args).map(Action::Images);
    }
    Ok(Action::Application(Box::new(request)))
}

pub(crate) const MAX_INSPECT_BYTES: usize = 128 * 1024;

#[derive(Debug, PartialEq)]
pub struct Invocation {
    pub id: String,
    pub action: Action,
}

/// New assignments use batch indices. An earlier accepted implementation
/// requires the current direct-child binding. The coordinator resolves these
/// to exact accepted Targets and rejects cycles before publication.
#[derive(Debug, PartialEq, Default)]
pub struct Schedule {
    pub priority: i32,
    pub prerequisites: Vec<usize>,
    pub(crate) review_source: Option<Target>,
    pub(crate) task_route: Option<String>,
    pub(crate) effort: Option<String>,
    pub(crate) forward_routes: Vec<String>,
}

/// A library handle is valid only for its reviewed item and active turn.
/// The agent cannot supply executable paths, URLs or approval decisions.
#[derive(Debug, PartialEq)]
pub enum LibraryAction {
    Inventory,
    Read {
        id: String,
        reference: Option<String>,
    },
    List {
        id: String,
        query: Option<String>,
        cursor: Option<String>,
    },
    Call {
        id: String,
        tool: String,
        arguments: Value,
        schema_digest: String,
    },
}

/// Host-local intents only. Do not implement Deserialize on this type.
/// Human answers, approvals, merge, steering and credential management
/// intentionally have no corresponding operation here.
#[derive(Debug, PartialEq)]
pub enum Action {
    Application(Box<crate::application::Request>),
    Inspect(Value),
    Images(ImageRequest),
    Library(LibraryAction),
    Batch(Vec<BatchItem>),
    ScheduleBatch {
        items: Vec<BatchItem>,
        schedule: Vec<Schedule>,
    },
    Send {
        target: Target,
        text: String,
    },
    RepinReview {
        review: Target,
        implementation: Box<Target>,
        expected_old_revision: u64,
        evidence_id: String,
    },
    Revise {
        target: Target,
        text: String,
    },
    Deliver {
        target: Target,
        text: String,
    },
    Cancel {
        target: Target,
    },
    ReadEvidence {
        target: Target,
        evidence_id: String,
    },
    Cleanup {
        target: Target,
    },
    Ask {
        text: String,
        choices: Vec<String>,
    },
    Reply {
        answer_message_id: String,
        text: String,
    },
    Report {
        status: String,
        text: String,
        evidence_id: Option<String>,
    },
    Wait {
        trigger: String,
        deadline_ms: Option<u64>,
    },
    StartHold,
    Record {
        summary: String,
        artifact: Option<String>,
        commit: Option<String>,
        checks: Vec<String>,
        limitations: String,
    },
}

pub(crate) fn digest(data: &impl Serialize) -> String {
    let bytes = serde_json::to_vec(data).expect("infallible binding tuple");
    format!("{:x}", Sha256::digest(bytes))
}

/// The durable store keys the exact (name, arguments) receipt by this ID.
/// Exclude process/transport lifetime from retry identity. The provider call
/// ID must be stable within its session, never an ephemeral RPC sequence.
pub fn request_id(actor: &Target, call_id: &str) -> String {
    let hash = digest(&(
        "mx-tool/v1",
        &actor.home_id,
        &actor.conversation_id,
        &actor.task_id,
        &actor.attempt_id,
        actor.generation,
        actor.revision,
        &actor.session_id,
        call_id,
    ));
    format!("tool-{hash}")
}

fn batch(scope: &Scope<'_>, args: &Value) -> Result<Action, String> {
    let mut requested = args["items"].clone();
    let mut edges = Vec::<(Schedule, Vec<String>)>::new();
    // Keep suggestions intact for validation against the host's role
    // settings. Only a native user action can authorize an override.
    for item in requested.as_array_mut().ok_or("expected assignments")? {
        let fields = item.as_object_mut().ok_or("invalid assignment")?;
        let priority = fields
            .remove("priority")
            .and_then(|v| v.as_i64())
            .unwrap_or(0) as i32;
        let dependencies = fields
            .remove("depends_on")
            .map(serde_json::from_value)
            .transpose()
            .map_err(|_| "invalid prerequisites")?
            .unwrap_or_default();
        let task_route = fields
            .remove("task_route")
            .and_then(|v| v.as_str().map(str::to_owned));
        let effort = fields
            .remove("effort")
            .and_then(|v| v.as_str().map(str::to_owned));
        let forward_routes = fields
            .remove("forward_routes")
            .map(serde_json::from_value)
            .transpose()
            .map_err(|_| "Invalid forwarded model references.")?
            .unwrap_or_default();
        edges.push((
            Schedule {
                priority,
                task_route,
                effort,
                forward_routes,
                ..Default::default()
            },
            dependencies,
        ));
        for key in ["provider", "model"] {
            fields
                .entry(key)
                .or_insert_with(|| Value::String(String::new()));
        }
    }
    let mut items: Vec<BatchItem> =
        serde_json::from_value(requested).map_err(|_| "invalid assignments")?;
    let mut ids = BTreeMap::new();
    for (index, item) in items.iter().enumerate() {
        if item.id == "main"
            || item.id.starts_with('.')
            || !item
                .id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
            || ids.insert(item.id.clone(), index).is_some()
        {
            return Err("invalid or duplicate task id".into());
        }
        if item
            .project_id
            .as_deref()
            .is_some_and(|id| !scope.project(id))
            || (item.role == "implementer" && item.project_id.is_none())
        {
            if scope.actor.parent_id.is_some() && scope.actor.project_id.is_none() {
                return Err("This assignment has no project. Ask your parent to delegate the project work separately.".into());
            }
            return Err("Select an available project from mx_inspect.projects.".into());
        }
        if item.hold_seconds != 0 && item.role != "researcher" {
            return Err("timed holds require a researcher".into());
        }
    }
    if edges
        .iter()
        .all(|(plan, deps)| *plan == Schedule::default() && deps.is_empty())
    {
        return Ok(Action::Batch(items));
    }
    let mut schedule = Vec::with_capacity(items.len());
    for (index, (plan, deps)) in edges.into_iter().enumerate() {
        let mut prerequisites = Vec::with_capacity(deps.len());
        let mut review_source = None;
        let mut project = None;
        let review = items[index].role == "reviewer";
        for id in deps {
            let source_project = if let Some(&dep) = ids.get(&id) {
                if index == dep || prerequisites.contains(&dep) {
                    return Err("invalid or repeated prerequisite".into());
                }
                prerequisites.push(dep);
                if review && id.len() == 64 && scope.child(&id).is_ok() {
                    return Err("Use an unambiguous batch task id for the implementation.".into());
                }
                if !review || items[dep].role != "implementer" {
                    continue;
                }
                items[dep].project_id.as_ref()
            } else if review && id.len() == 64 {
                let source = scope.child(&id)?;
                if source.role != "implementer" || source.state != "completed" {
                    return Err("Select a delivered implementation from mx_inspect.".into());
                }
                review_source = Some(source.target.clone());
                source.project_id.as_ref()
            } else {
                return Err("unknown prerequisite in batch".into());
            };
            let source_project = source_project
                .filter(|p| scope.project(p))
                .ok_or("The implementation needs an available project in scope.")?;
            if project.replace(source_project.clone()).is_some() {
                return Err(
                    "Assign separate reviewers for multiple implementation results.".into(),
                );
            }
        }
        if let Some(project) = project {
            if items[index]
                .project_id
                .as_ref()
                .is_some_and(|id| id != &project)
            {
                return Err("Use the same project for the implementation and reviewer.".into());
            }
            items[index].project_id = Some(project);
        }
        schedule.push(Schedule {
            prerequisites,
            review_source,
            ..plan
        });
    }
    Ok(Action::ScheduleBatch { items, schedule })
}

/// Resolve the exact current assignment and produce one intent for an
/// authenticated call. The host checks the durable receipt before dispatch,
/// validates each affected target with its owner and commits the receipt
/// together with all changes before responding to the provider.
pub fn dispatch(
    current: &Snapshot,
    actor: &Target,
    call_id: &str,
    name: &str,
    args: Value,
) -> Result<Invocation, String> {
    dispatch_with_repair(
        current,
        actor,
        call_id,
        name,
        args,
        Inventory::Current,
        |_, _| Err("Review repair requires current assignment evidence.".into()),
    )
}

pub(crate) const REPAIR_PREFIX: &str = "review:";

pub(crate) fn validate_call(call_id: &str, args: &Value) -> Result<(), String> {
    if call_id.trim().is_empty()
        || call_id.len() > 512
        || call_id.chars().any(char::is_control)
        || args.to_string().len() > MAX_FRAME_BYTES
    {
        return Err("invalid provider call".into());
    }
    Ok(())
}

/// Existing Codex threads retain the original mx_revise schema. Use a
/// distinct non-hex binding namespace so no expired repair can be a brief.
pub(crate) fn dispatch_with_repair(
    current: &Snapshot,
    actor: &Target,
    call_id: &str,
    name: &str,
    args: Value,
    inventory: Inventory,
    repair: impl FnOnce(&str, &str) -> Result<Action, String>,
) -> Result<Invocation, String> {
    let scope = Scope::resolve(current, actor)?;
    if actor.session_id.is_none() || actor.turn_id.is_none() || scope.actor.state != "busy" {
        return Err("active provider turn required".into());
    }
    validate_call(call_id, &args)?;
    use authority::Operation;
    let capability = schema::validate(&scope.actor.role, name, &args)?;
    let child = capability.resolve(&scope, &args)?;
    // The closed schema has already established field presence and types.
    let string = |key: &str| args[key].as_str().map(str::to_owned);
    let required = |key: &str| string(key).ok_or("missing required tool field");
    let action = match capability.operation {
        Operation::Inspect => Action::Inspect(scope.inspect(inventory)?),
        Operation::Application => application_action(&scope.actor.role, &args)?,
        Operation::Images => Action::Images(ImageRequest::parse(&args)?),
        Operation::ListCapabilities => Action::Library(LibraryAction::Inventory),
        Operation::ReadSkill => Action::Library(LibraryAction::Read {
            id: required("id")?,
            reference: string("reference"),
        }),
        Operation::ListMcpTools => Action::Library(LibraryAction::List {
            id: required("id")?,
            query: string("query"),
            cursor: string("cursor"),
        }),
        Operation::CallMcp => {
            let arguments: Value = serde_json::from_str(&required("arguments")?)
                .map_err(|_| "Expected one JSON object in arguments.")?;
            if !arguments.is_object() || arguments.to_string().len() > 4096 {
                return Err("Use a JSON object up to 4096 bytes.".into());
            }
            Action::Library(LibraryAction::Call {
                id: required("id")?,
                tool: required("tool")?,
                arguments,
                schema_digest: required("schema_digest")?,
            })
        }
        Operation::Delegate => batch(&scope, &args)?,
        Operation::Revise if required("binding")?.starts_with(REPAIR_PREFIX) => {
            repair(&required("binding")?, &required("text")?)?
        }
        Operation::Send
        | Operation::Revise
        | Operation::Cleanup
        | Operation::Deliver
        | Operation::Cancel
        | Operation::ReadEvidence => {
            let child = child.ok_or("missing child binding")?;
            let target = child.target.clone();
            match capability.operation {
                Operation::Cancel
                    if matches!(
                        child.state.as_str(),
                        "idle" | "starting" | "busy" | "blocked" | "interrupted"
                    ) =>
                {
                    Action::Cancel { target }
                }
                Operation::ReadEvidence => {
                    let evidence_id = required("evidence_id")?;
                    if !current.evidence.iter().any(|e| {
                        e.verified
                            && e.id == evidence_id
                            && e.target
                                .as_ref()
                                .is_some_and(|t| scope::same_assignment(t, &target))
                    }) {
                        return Err("verified child evidence unavailable".into());
                    }
                    Action::ReadEvidence {
                        target,
                        evidence_id,
                    }
                }
                Operation::Send
                    if !matches!(child.state.as_str(), "completed" | "cancelled" | "failed") =>
                {
                    Action::Send {
                        target,
                        text: required("text")?,
                    }
                }
                Operation::Revise
                    if target.turn_id.is_none()
                        && child.queue.is_empty()
                        && !child.paused
                        && matches!(child.state.as_str(), "idle" | "completed" | "failed") =>
                {
                    Action::Revise {
                        target,
                        text: required("text")?,
                    }
                }
                Operation::Deliver if target.turn_id.is_none() && child.state == "completed" => {
                    Action::Deliver {
                        target,
                        text: required("text")?,
                    }
                }
                Operation::Cleanup
                    if target.turn_id.is_none()
                        && child.queue.is_empty()
                        && matches!(child.state.as_str(), "completed" | "cancelled" | "failed") =>
                {
                    Action::Cleanup { target }
                }
                _ => return Err("child is ineligible for this operation".into()),
            }
        }
        Operation::Ask => {
            let choices: Vec<String> = args
                .get("choices")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|_| "invalid answer choices")?
                .unwrap_or_default();
            Question::validate_choices(&choices)?;
            Action::Ask {
                text: required("text")?,
                choices,
            }
        }
        Operation::Reply => Action::Reply {
            answer_message_id: required("answer_message_id")?,
            text: required("text")?,
        },
        Operation::Wait => Action::Wait {
            trigger: required("trigger")?,
            deadline_ms: args["deadline_ms"].as_u64(),
        },
        Operation::StartHold => Action::StartHold,
        Operation::RecordEvidence => Action::Record {
            // Keep one persisted representation for both legacy tool schemas
            // and newer callers. Existing ledger digests remain unchanged.
            summary: match string("no_change_reason") {
                Some(reason) => format!("[no-change] {reason}\n{}", required("summary")?),
                None => required("summary")?,
            },
            artifact: string("artifact"),
            commit: string("commit"),
            checks: args["checks"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect(),
            limitations: string("limitations").unwrap_or_default(),
        },
        Operation::ReportStatus => {
            let status = required("status")?;
            let text = required("text")?;
            let evidence_id = string("evidence_id");
            if text.contains(['\n', '\r']) {
                return Err("status must fit one line".into());
            }
            if status == "done" {
                if !current.evidence.iter().any(|e| {
                    e.verified
                        && e.target.as_ref() == Some(actor)
                        && Some(&e.id) == evidence_id.as_ref()
                }) {
                    return Err("done requires verified evidence from this turn".into());
                }
            } else if evidence_id.is_some() {
                return Err("evidence_id is valid only for done".into());
            }
            Action::Report {
                status,
                text,
                evidence_id,
            }
        }
    };
    if matches!(action, Action::Images(_)) {
        inventory.check_image_route(name)?;
    }
    Ok(Invocation {
        id: request_id(actor, call_id),
        action,
    })
}
