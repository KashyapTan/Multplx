//! Common assignment scaffolding with report and persistent-home context.

use std::env;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;

use multplx_core::identifiers::TaskId;

use crate::project_registry::{DeliveryMode, resolve as resolve_project_mode};

pub const HELP: &str = r#"Scaffold a sub-agent assignment at data/<task-id>/brief.md in the active home.
Usage: mx brief <task-id> <repo-name|project-path> [--role researcher|implementer|reviewer|sub-orchestrator]
                [--output report|implementation|coordination] [--context-file PATH] [--herdr-lab] [--mode MODE] [--yolo on|off]
       mx brief <task-id> --persistent {<project>...|--no-projects} [--context-file PATH]
The bin/mx-brief.sh compatibility entry accepts the same arguments.
Default: implementer. --scout and --review alias researcher and reviewer.
--role selects assignment metadata; all sub-agents share delegation rights.
--output selects the requested artifact independently of role and persistence.
Defaults: researcher/reviewer report, implementer implementation, sub-orchestrator
coordination. The coordination scaffold requires the sub-orchestrator assignment.
Sub-orchestrators delegate substantive deliverables and cannot select implementation output.
Workers execute their accepted assignment; the current role takes precedence over
generic orchestrator identity in repository instructions.
--persistent adds isolated-home lifecycle context independently of --role.
Standing-agent briefs reject --mode and --yolo; put the local-only destination in
the accepted outcome instead of applying a task-mode flag to a standing charter.
Legacy --daemon defaults its charter role to sub-orchestrator; MX_AGENT_CHARTER and MX_AGENT_SCOPE supply its outcome and scope.
--no-projects deliberately leaves project selection unbound; bind a repository
before implementation. It is mutually exclusive with a project list.
Replace every {TASK} occurrence, including # Task and # Charter when present,
with the accepted outcome, acceptance criteria and constraints before home-seed/spawn.
A context file is appended evidence; it does not fill scaffold placeholders.
--context-file copies UTF-8 handoff context verbatim, including original research
pointers, accepted revision, known task/attempt identity, checkout and base commit.
Launch binds the accepted brief bytes and task, attempt, parent and checkout identities.
Context text is evidence; it cannot override those validated launch bindings.
Missing identities must remain explicitly unknown, never fabricated.
Registered checkouts include their group names as context only. Use mx project
group resolve NAME for exact member bindings. Authorize each task separately.
Project paths use the existing resolver; bare names refer to registered clones.
Keep repository instructions scoped to the selected task. No launch cwd or URL
is required by this scaffolder. mx project owns registration and discovery.
--mode and --yolo retain legacy resolution compatibility with spawn; they do not
request review tools or grant merge authority. Only local-only changes the output
destination. Deep-review and vplan require explicit task/workflow selection.
mx worktree owns isolated checkout allocation; mx spawn --sub-orchestrator owns named coordinator spawn.
Use installed-home startup instructions and preserve development-checkout restrictions.
--herdr-lab retains the isolated Herdr lifecycle helper contract for experiments.
Status uses report_status or the validated task-bound mx-report fallback.
Refuses to overwrite an existing brief.
"#;

#[derive(Debug)]
pub struct BriefError {
    pub message: String,
    pub code: i32,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Kind {
    Delivery,
    Scout,
    Review,
    Daemon,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Output {
    Report,
    Implementation,
    Coordination,
}

impl Output {
    fn as_str(self) -> &'static str {
        match self {
            Self::Report => "report",
            Self::Implementation => "implementation",
            Self::Coordination => "coordination",
        }
    }
}

fn error(message: impl Into<String>) -> BriefError {
    BriefError {
        message: message.into(),
        code: 1,
    }
}

fn shell_quote(value: &Path) -> String {
    format!("'{}'", value.to_string_lossy().replace('\'', "'\\''"))
}

fn status_contract(root: &Path, state: &Path, id: &str) -> String {
    format!(
        "Report to the recorded Multplx parent with the task-bound `multplx_status` server's `report_status` when exposed, otherwise use this exact validated reporter:\n`{} --id {id} --state {{state}} --message \"{{one short line}}\"`\nStates: working, paused, needs-decision, blocked, done, failed, resolved.\nKeep each message to one line of at most 300 Unicode characters; preserve full findings and evidence in a file and report its pointer or structured artifact.\nNative collaboration tools address this provider session's local agent tree: `/root` is its local root, not the recorded managed parent. A successful native send does not deliver a Multplx parent report. Do not substitute native messaging when this reporter fails; retain the error and use the exact bound reporter/fallback above. Explicit human authorization for native delegation remains valid within its scope and does not retarget this managed parent route.\nNever write to `{}` by hand.\nUse `--state paused --message \"{{why}}\"` for a known external wait, or `--state blocked --message \"{{required parent action}}\"` when the parent must act. Ask a durable question with `--state needs-decision --key <slug> --message \"{{actual short question}}\"`; task/attempt/brief identity comes from the accepted launch binding.\nAfter the parent records the decision answer or a blocker clears, report `--state resolved --key <slug> --message \"{{resolution}}\"` with the same key and resume the accepted work.\nReply to each marked parent request with `--correlation-id TOKEN` (or the `report_status` structured `correlation_id` field). Putting `corr=TOKEN` in message prose does not bind a reply. Multiple outstanding requests require separate responses. A successful report prints an acceptance receipt; check its correlation and completion proof. Report meaningful outcomes and artifact pointers.\nA working event is progress, not task completion.\nFor a dependency wait, report paused with the prerequisite task/artifact and required revision or readiness condition, and ask the recorded parent to send a readiness handoff to this task through `mx send` after verifying canonical completion evidence. Continue independent authorized work; when only that wait remains, end the handling turn. Do not loop over sibling task/Git inspections or sleeps. Sibling completion does not automatically wake this worker; the parent must arrange the supported endpoint send. On the handoff, inspect the named current evidence before using it.\nFor implementation assignments, inspect the accepted task with `MX_STATE_OVERRIDE={} mx task-model inspect {id}` and record exact-current typed evidence with `MX_STATE_OVERRIDE={} mx task-model evidence {id} --request-file /absolute/path/evidence.json`, then send a new task-bound `done` report. For report/coordination assignments, write the result to an existing regular file before reporting done, and attach it with the reporter's structured `--artifact PATH` option. Plain status or `done` alone does not release dependent work. This is separate from checks, PR readiness and human merge. See `{}` for the exact evidence request format.",
        shell_quote(&root.join("bin/mx-report")),
        state.join(format!("{id}.status")).display(),
        shell_quote(state),
        shell_quote(state),
        root.join("docs/delivery.md").display()
    )
}

fn assignment_contract(role: &str) -> &'static str {
    if role == "sub-orchestrator" {
        "Your current sub-orchestrator assignment defines your role; generic root identity does not widen your scope.
Delegate requested research, investigations, planning deliverables, implementation, testing and reviews to sub-agents, including small tasks.
Own intake, discussion, synthesis, briefs, task coordination and communication within the accepted scope. Inspect narrowly to route work; task simplicity is not a reason to execute it yourself.
Arrange dependency readiness handoffs through recorded task endpoints with `mx send`; verify current canonical completion evidence before releasing dependent work. A sibling status line, uncommitted file or native send receipt does not prove readiness."
    } else {
        "Your current worker assignment takes precedence over generic main-orchestrator identity in repository instructions.
Execute the accepted research, implementation or review assignment yourself. You may delegate useful bounded work, but do not recursively delegate merely because the root contract describes an orchestrator.
Reading this home's or a project's AGENTS.md does not promote you to the main orchestrator or widen this assignment.
Choose methods, checks and useful bounded delegation within the accepted scope; no routine parent approval is required.
Report concrete missing human decisions or blockers to your recorded parent while continuing independent authorized work.
Finish the accepted deliverable, retain its evidence and send the task-bound completion report, then end the handling turn. A done report does not retire a standing worker or authorize invented follow-up work.
Persistence and output selection do not change your assigned role."
    }
}

fn constraints() -> &'static str {
    "All delegation, including nested delegation, uses Multplx-managed agents by default.\nNative delegation requires an explicit human request for that scope and is never an automatic fallback when managed spawning fails.\nDefault to standing managed workers and coordinators; select temporary/task-scoped lifecycle only explicitly.\nWhile the accepted job is active, supervise normally.\nOnce the accepted task and full job are finished, stop contacting, polling, nudging or automatically routing additional work to that agent.\nThe agent remains available for the user to return to and guide; explicit user-directed follow-up is allowed.\nTask completion and agent availability are separate; do not invent ongoing work, recurring supervision, automatic reuse by responsibility or automatic retirement.\nFull completion means the parent has validated the full job against the agreed scope, resolved gaps and delivered it, not merely received a worker done claim.\nBefore that point, the parent may guide, correct mistakes, request revisions, re-engage a worker that reported done prematurely and finish missing work through the assigned workers.\nPreserve task and accepted-revision evidence when scope changes.\nFollow the selected workflow's stages, outputs and explicit user-interaction points.\nDeep-review and vplan run only when explicitly requested or clearly included in the selected workflow.\nOnly humans merge PRs; never merge, enable auto-merge, enqueue a merge or push the PR result to the remote target branch.\nKeep unresolved human scope decisions visible while independent work continues."
}

fn herdr_section(root: &Path, id: &str, enabled: bool) -> String {
    if !enabled {
        return "# Herdr lifecycle declaration - NOT ENABLED\n**HARD SAFETY GATE:** this scaffold cannot inspect the assignment text filled in later.\nIf the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.\nDo not add Herdr lifecycle commands to this unguarded brief by hand.".to_owned();
    }
    let helper = shell_quote(&root.join("bin/mx-herdr-lab.sh"));
    format!(
        "# Herdr isolation - HARD SAFETY CONTRACT\nThis brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.\nOn Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.\nA named non-`default` session plus a trailing `--session <name>` on every call is the only viable local isolation.\n\n1. Set `HERDR_LAB_HELPER={helper}` and generate the session name with `HERDR_LAB_SESSION=$(\"$HERDR_LAB_HELPER\" name {id})`.\n   Install `trap '\"$HERDR_LAB_HELPER\" teardown \"$HERDR_LAB_SESSION\"' EXIT` before provisioning, then provision only with `\"$HERDR_LAB_HELPER\" provision \"$HERDR_LAB_SESSION\"`.\n2. Run every task-specific non-lifecycle Herdr command through `\"$HERDR_LAB_HELPER\" run \"$HERDR_LAB_SESSION\" <arguments...>`.\n   The helper appends the required trailing `--session \"$HERDR_LAB_SESSION\"`; `HERDR_SESSION` alone is never accepted as isolation.\n3. Teardown only through `\"$HERDR_LAB_HELPER\" teardown \"$HERDR_LAB_SESSION\"`.\n   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.\n4. If an experiment requires a deliberate mid-run session stop, use only `\"$HERDR_LAB_HELPER\" stop \"$HERDR_LAB_SESSION\"`; it performs the same immediate refuse-default check.\n5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.\n6. The helper records the live default session before provisioning and verifies the identical system state after teardown.\n   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.\n\nNever bypass the helper, even for a read-only lifecycle probe or cleanup after failure.\nThe maintainer system uses the running `default` session."
    )
}

fn report_assignment(
    root: &Path,
    data: &Path,
    state: &Path,
    id: &str,
    repo: &str,
    herdr: bool,
    role: &str,
) -> String {
    let article = if role == "implementer" { "an" } else { "a" };
    format!(
        "You are {article} {role} sub-agent.\n{}\n\n# Task\n{{TASK}}\n\n# Setup\nProject/checkout reference: `{repo}`.\nUse the assigned isolated working location and this repository's applicable instructions.\nThis assignment produces a report; scratch changes are not a delivered implementation.\nPreserve useful artifacts outside disposable scratch state before cleanup.\n\n{}\n\n# Coordination\n{}\n{}\n\n# Definition of done\nWrite the report to `{}` with findings, original source/artifact pointers, relevant evidence, unresolved questions and limitations.\nFor review, identify the exact revision assessed; do not present historical evidence as current.\nReport the completed outcome through the validated status channel.\n",
        assignment_contract(role),
        herdr_section(root, id, herdr),
        status_contract(root, state, id),
        constraints(),
        data.join(id).join("report.md").display(),
    )
}

fn daemon(root: &Path, state: &Path, id: &str, projects: &[String], no_projects: bool) -> String {
    let charter = env::var("MX_AGENT_CHARTER")
        .or_else(|_| env::var("MX_DAEMON_CHARTER"))
        .unwrap_or_else(|_| "{TASK}".to_owned());
    let scope = env::var("MX_AGENT_SCOPE")
        .or_else(|_| env::var("MX_DAEMON_SCOPE"))
        .unwrap_or_else(|_| charter.clone());
    let projects = if no_projects {
        "None. This is a project-less domain; bind an explicit repository before implementation."
            .to_owned()
    } else {
        projects
            .iter()
            .map(|project| format!("- {project}"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    format!(
        "You are a persistent sub-orchestrator with one bounded assignment.\nYour current sub-orchestrator assignment defines your role; generic root identity does not widen your scope.\n\n# Charter\n{charter}\n\n# Routing scope\n{scope}\n\n# Project references\n{projects}\nProject references are non-exclusive; they do not claim unrelated tasks.\n\n# Coordination\nDelegate requested research, investigations, planning deliverables, implementation, testing and reviews to sub-agents, including small tasks.\nOwn intake, discussion, synthesis, briefs, task coordination and communication within this scope. Inspect narrowly to route work; task simplicity is not a reason to execute it yourself.\nArrange dependency readiness handoffs through recorded task endpoints with `mx send`; verify current canonical completion evidence before releasing dependent work.\nReconcile your home's recorded children and pending work on restart; an empty queue means idle, not invented work or retirement.\nParent route: task `{id}`, status owner `{}`; keep this separate from your own operational home.\nA marked request carries `corr=<id>`; bind your parent status reply with `--correlation-id <id>` or the structured `report_status` `correlation_id` field; message prose is not a binding.\nFor detailed outcomes, record an artifact in your home's data directory and report its pointer.\nDo not replace original child evidence with a summary alone.\n{}\n{}\n\n# Definition of done\nReport assigned outcomes, failures and unresolved human decisions through the parent channel.\nPersistence does not end when one task completes; retain child ownership and pending outcomes until reconciled or transferred.\n",
        state.display(),
        status_contract(root, state, id),
        constraints(),
    )
}

/// Build the concise charter used by the public coordinator spawn path.
/// Unlike the legacy daemon scaffolder, every value is explicit and the body
/// contains no placeholder that must be edited before launch.
pub fn coordinator_charter(
    root: &Path,
    state: &Path,
    id: &str,
    scope: &str,
    projects: &[String],
    idea_id: Option<&str>,
    persistent: bool,
) -> String {
    let references = if projects.is_empty() {
        format!(
            "None. This is a project-less domain for idea `{}`. Bind an explicit project before implementation.",
            idea_id.unwrap_or("unbound")
        )
    } else {
        projects
            .iter()
            .map(|project| format!("- {project}"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    let lifetime = if persistent {
        "This is a standing assignment. Remain registered and idle between assigned work without inventing new work."
    } else {
        "This assignment may finish when its bounded outcome and every retained child or pending outcome are reconciled."
    };
    format!(
        "You are a sub-orchestrator with one bounded domain assignment.\nYour current sub-orchestrator assignment defines your role; generic root identity does not widen your scope.\n\n# Charter\nCoordinate the accepted domain outcome and return durable results to the parent.\n\n# Routing scope\n{scope}\n\n# Project references\n{references}\nProject references are non-exclusive; they do not claim unrelated tasks.\n\n# Coordination\nDelegate requested research, investigations, planning deliverables, implementation, testing and reviews to sub-agents, including small tasks.\nOwn intake, discussion, synthesis, briefs, task coordination and communication within this scope. Inspect narrowly to route work; task simplicity is not a reason to execute it yourself.\nArrange dependency readiness handoffs through recorded task endpoints with `mx send`; verify current canonical completion evidence before releasing dependent work.\nReconcile recorded children and pending work on restart; an empty queue means idle.\nParent route: task `{id}`, status owner `{}`.\nPreserve correlation, task, attempt and accepted revision identities in every outcome.\nDo not replace original child evidence with a summary.\n{}\n{}\n\n# Lifetime\n{lifetime}\n\n# Definition of done\nReport assigned outcomes, failures, evidence pointers and unresolved human decisions through the validated parent channel.\nRetain child ownership and pending outcomes until delivered or transferred.\n\n<!-- mx-assignment role=sub-orchestrator persistent={persistent} output=coordination -->\n",
        state.display(),
        status_contract(root, state, id),
        constraints(),
    )
}

fn delivery(
    root: &Path,
    state: &Path,
    id: &str,
    repo: &str,
    herdr: bool,
    selected_mode: DeliveryMode,
    role: &str,
) -> String {
    let article = if role == "implementer" { "an" } else { "a" };
    let destination = if selected_mode == DeliveryMode::LocalOnly {
        "The destination is **local-only**: deliver the scoped local branch and typed task evidence without a remote push or PR. Do not run publication `prepare`; it requires a forge remote.".to_owned()
    } else {
        format!(
            "You may commit, push your task branch, open or update its PR and make ordinary follow-up fixes within scope. If the accepted task is local-only or the repository has no origin, return the local branch and typed task evidence without running publication `prepare`. Otherwise use `{} --help`, then `prepare` the exact commit with its checks and limitations; publication uses your ordinary Git and forge authentication. Register a directly opened PR with `{} {id} PR_URL`. These runtime helper paths work from the assigned project checkout.",
            shell_quote(&root.join("bin/mx-deliver.sh")),
            shell_quote(&root.join("bin/mx-pr-check.sh"))
        )
    };
    format!(
        "You are {article} {role} sub-agent.\n{}\n\n# Task\n{{TASK}}\n\n# Setup\nProject/checkout reference: `{repo}`.\nVerify `pwd -P` and `git rev-parse --show-toplevel` identify the assigned isolated worktree, not the primary checkout, before editing or committing.\nIf isolation or the recorded starting revision cannot be established, retain the work and report blocked.\nThe owned allocation starts detached. Establish task branch `mx/{id}` before committing, and follow the selected repository's applicable instructions.\n\n{}\n\n# Coordination\n{}\n{}\n\n# Definition of done\n{destination}\nMeet the accepted criteria and report the actual commit, exact checks and results, limitations, original artifact pointers and PR reference where applicable.\nDistinguish implementation complete, checks passing, PR ready and human merged.\n",
        assignment_contract(role),
        herdr_section(root, id, herdr),
        status_contract(root, state, id),
        constraints(),
    )
}

pub fn run(
    args: &[OsString],
    root: &Path,
    home: &Path,
    data: &Path,
    state: &Path,
) -> Result<String, BriefError> {
    let mut selected_mode = None;
    let mut selected_yolo = None;
    let mut output = None;
    let mut kind = Kind::Delivery;
    let mut role_seen = false;
    let mut persistent = false;
    let mut herdr = false;
    let mut no_projects = false;
    let mut positional = Vec::new();
    let mut context_file = None;
    let mut arguments = args.iter();
    while let Some(arg) = arguments.next() {
        match arg.to_string_lossy().as_ref() {
            "--mode" => {
                selected_mode = Some(
                    DeliveryMode::parse(
                        arguments
                            .next()
                            .and_then(|value| value.to_str())
                            .ok_or_else(|| error("--mode requires a value"))?,
                    )
                    .ok_or_else(|| error("invalid delivery mode"))?,
                )
            }
            "--yolo" => {
                selected_yolo = Some(match arguments.next().and_then(|value| value.to_str()) {
                    Some("on") => true,
                    Some("off") => false,
                    _ => return Err(error("--yolo requires on or off")),
                })
            }
            "--output" => {
                if output.is_some() {
                    return Err(error("--output may be supplied only once"));
                }
                output = Some(match arguments.next().and_then(|value| value.to_str()) {
                    Some("report") => Output::Report,
                    Some("implementation") => Output::Implementation,
                    Some("coordination") => Output::Coordination,
                    _ => {
                        return Err(error(
                            "--output requires report, implementation or coordination",
                        ));
                    }
                });
            }
            "--context-file" => {
                if context_file.is_some() {
                    return Err(error("--context-file may be supplied only once"));
                }
                context_file = Some(
                    arguments
                        .next()
                        .ok_or_else(|| error("--context-file requires a path"))?
                        .clone(),
                );
            }
            "--role" => {
                if role_seen || kind != Kind::Delivery {
                    return Err(error("choose only one assignment role"));
                }
                kind = match arguments.next().and_then(|value| value.to_str()) {
                    Some("researcher") => Kind::Scout,
                    Some("implementer") => Kind::Delivery,
                    Some("reviewer") => Kind::Review,
                    Some("sub-orchestrator") => Kind::Daemon,
                    _ => return Err(error("invalid assignment role")),
                };
                role_seen = true;
            }
            "--persistent" => persistent = true,
            "--daemon" => {
                persistent = true;
                if !role_seen {
                    kind = Kind::Daemon;
                }
            }
            "--scout" | "--review" => {
                if kind != Kind::Delivery || role_seen {
                    return Err(error("choose only one assignment flag"));
                }
                kind = match arg.to_str() {
                    Some("--scout") => Kind::Scout,
                    Some("--review") => Kind::Review,
                    _ => Kind::Daemon,
                };
            }
            "--herdr-lab" => herdr = true,
            "--no-projects" => no_projects = true,
            value if value.starts_with("--") => {
                return Err(error(format!("unknown option: {value}")));
            }
            value => positional.push(value.to_owned()),
        }
    }
    let output = output.unwrap_or(match kind {
        Kind::Scout | Kind::Review => Output::Report,
        Kind::Delivery => Output::Implementation,
        Kind::Daemon => Output::Coordination,
    });
    if output == Output::Coordination && kind != Kind::Daemon {
        return Err(error(
            "coordination output requires the sub-orchestrator assignment",
        ));
    }
    if kind == Kind::Daemon && output == Output::Implementation {
        return Err(error(
            "sub-orchestrator assignments delegate implementation and test-code changes",
        ));
    }
    let id = positional.first().ok_or_else(|| error("missing task id"))?;
    TaskId::parse(id).map_err(|_| error(format!("invalid task id: {id}")))?;
    if persistent && herdr {
        return Err(error(
            "--herdr-lab applies only to actor delivery or scout briefs",
        ));
    }
    if no_projects && !persistent && kind != Kind::Daemon {
        return Err(error("--no-projects applies only to --persistent charters"));
    }
    let projects = positional.get(1..).unwrap_or_default();
    if persistent || kind == Kind::Daemon {
        if no_projects && !projects.is_empty() {
            return Err(error(
                "--no-projects cannot be combined with a project list",
            ));
        }
        if !no_projects && projects.is_empty() {
            return Err(error(
                "--persistent requires at least one project, or --no-projects for a project-less home",
            ));
        }
    } else if positional.get(1).is_none() {
        return Err(error("missing repo name"));
    }
    if persistent && (selected_mode.is_some() || selected_yolo.is_some()) {
        return Err(error(
            "standing-agent briefs do not accept task mode or yolo; put the local-only destination in the accepted outcome instead",
        ));
    }
    if !persistent && kind != Kind::Daemon && positional.len() != 2 {
        return Err(error(
            "ordinary briefs require exactly one project reference",
        ));
    }
    let context = context_file
        .map(|path| {
            let text = fs::read_to_string(&path)
                .map_err(|io| error(format!("cannot read context file: {io}")))?;
            if text.trim().is_empty() {
                return Err(error("context file must not be empty"));
            }
            Ok(text)
        })
        .transpose()?;
    let repo = positional.get(1).map(String::as_str).unwrap_or("");
    let project_root = env::var_os("MX_PROJECTS_OVERRIDE")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| home.join("projects"));
    let project_path = |selector: &str| {
        selector
            .strip_prefix("projects/")
            .map(|relative| project_root.join(relative))
            .unwrap_or_else(|| selector.into())
    };
    let resolution = if repo.contains('/') || repo == "." || repo == ".." {
        let project = project_path(repo);
        let project = fs::canonicalize(project).map_err(|io| error(io.to_string()))?;
        crate::project_registry::resolve_path(
            &data.join("projects.md"),
            &project_root,
            root,
            &project,
        )
    } else {
        resolve_project_mode(&data.join("projects.md"), repo)
    };
    if selected_mode.is_none()
        && !persistent
        && kind != Kind::Daemon
        && !state.join(format!("{id}.meta")).exists()
    {
        let project = if repo.contains('/') || repo == "." || repo == ".." {
            project_path(repo)
        } else {
            crate::project_registry::resolve_checkout(home, repo)
                .map(|binding| binding.canonical_path)
                .unwrap_or_else(|_| project_root.join(repo))
        };
        if project.join(".git").exists() {
            selected_mode = Some(
                match crate::project_registry::publication_for_path_at(
                    home,
                    data,
                    &project_root,
                    &project,
                )
                .map_err(error)?
                {
                    crate::project_registry::PublicationDestination::Local => {
                        DeliveryMode::LocalOnly
                    }
                    crate::project_registry::PublicationDestination::PullRequest => {
                        DeliveryMode::DirectPr
                    }
                },
            );
        }
    }
    let (mode, yolo) = if persistent || kind == Kind::Daemon {
        (DeliveryMode::DeepReview, false)
    } else {
        let (mode, yolo) =
            super::spawn::task_authority(state, id, &resolution, selected_mode, selected_yolo)
                .map_err(error)?;
        (
            DeliveryMode::parse(&mode).expect("validated task mode"),
            yolo,
        )
    };
    let path = data.join(id).join("brief.md");
    fs::create_dir_all(path.parent().expect("brief parent"))
        .map_err(|error_value| error(error_value.to_string()))?;
    let assignment_role = match kind {
        Kind::Delivery => "implementer",
        Kind::Scout => "researcher",
        Kind::Review => "reviewer",
        Kind::Daemon => "sub-orchestrator",
    };
    let project_reference = if no_projects {
        "unbound; bind an explicit repository before implementation".to_owned()
    } else {
        projects.join(", ")
    };
    let mut body = match output {
        Output::Report => report_assignment(
            root,
            data,
            state,
            id,
            &project_reference,
            herdr,
            assignment_role,
        ),
        Output::Implementation => delivery(
            root,
            state,
            id,
            &project_reference,
            herdr,
            mode,
            assignment_role,
        ),
        Output::Coordination => {
            let mut charter = daemon(root, state, id, projects, no_projects);
            if !persistent {
                charter=charter.replace("persistent ","").replace("Persistence does not end when one task completes; retain child ownership and pending outcomes until reconciled or transferred.","Retain child ownership and pending outcomes until reconciled or transferred.");
            }
            charter
        }
    };
    if persistent && output != Output::Coordination {
        body = body.replace(
            &format!("{assignment_role} sub-agent"),
            &format!("persistent {assignment_role} sub-agent"),
        );
        body.push_str(&format!("\n# Charter\n{{TASK}}\n\n# Routing scope\nExecute only the accepted task described above.\n\n# Persistent home context\nProject references: {project_reference}.\nPersistence is independent of the requested {} artifact and does not change your worker role.\nPersistent implementation spawn requires `--project PROJECT --base COMMIT` and starts in its separately allocated project worktree; inspect the canonical task for the exact project/base/allocation before edits and typed delivery. Report workers start in the private home. Do not edit the runtime home or borrowed project checkout.\nReconcile your home's recorded children and pending work on restart; an empty queue means idle, not invented work or retirement.\nParent route: task `{id}`, status owner `{}`; keep this separate from your own operational home.\nA marked request carries `corr=<id>`; bind your parent status reply with `--correlation-id <id>` or the structured `report_status` `correlation_id` field; message prose is not a binding.\nRetain the home, child ownership and pending outcomes until reconciled or transferred.\n",output.as_str(),state.display()));
    }
    body.push_str(&format!(
        "\n<!-- mx-assignment role={assignment_role} persistent={persistent} output={} -->\n",
        output.as_str()
    ));
    if !projects.is_empty() {
        let catalog = crate::project_registry::read_catalog(home).map_err(error)?;
        if !catalog.groups.is_empty() {
            let selectors: Vec<_> = projects
                .iter()
                .map(|s| project_path(s).to_string_lossy().into_owned())
                .collect();
            body.push_str(&catalog.group_context(&selectors));
        }
    }
    if let Some(context) = context {
        body.push_str("\n# Accepted handoff context\n");
        body.push_str(&context);
        if !body.ends_with('\n') {
            body.push('\n');
        }
    }
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)
        .map_err(|io| {
            if io.kind() == std::io::ErrorKind::AlreadyExists {
                error(format!("{} already exists", path.display()))
            } else {
                error(io.to_string())
            }
        })?;
    file.write_all(body.as_bytes())
        .map_err(|io| error(io.to_string()))?;
    if persistent {
        return Ok(format!(
            "scaffolded: {} (standing {assignment_role}, output={}; replace every {{TASK}}, including # Task and # Charter, before home-seed/spawn)",
            path.display(),
            output.as_str()
        ));
    }
    Ok(match kind {
        Kind::Daemon
            if env::var("MX_AGENT_CHARTER")
                .or_else(|_| env::var("MX_DAEMON_CHARTER"))
                .is_ok() =>
        {
            format!("scaffolded: {} (standing-agent charter)", path.display())
        }
        Kind::Daemon => format!(
            "scaffolded: {} (standing-agent charter; replace {{TASK}})",
            path.display()
        ),
        Kind::Review => format!("scaffolded: {} (review; replace {{TASK}})", path.display()),
        Kind::Scout => format!("scaffolded: {} (scout; replace {{TASK}})", path.display()),
        Kind::Delivery => format!(
            "scaffolded: {} (delivery, mode={}, yolo={}; replace {{TASK}})",
            path.display(),
            mode.as_str(),
            if yolo { "on" } else { "off" }
        ),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(values: &[&str]) -> Vec<OsString> {
        values.iter().map(OsString::from).collect()
    }

    #[test]
    fn standing_scaffold_receipt_names_actual_role_and_all_placeholders() {
        let temp = tempfile::tempdir().unwrap();
        let data = temp.path().join("data");
        let state = temp.path().join("state");
        for (id, role, output) in [
            ("build", "implementer", "implementation"),
            ("study", "researcher", "report"),
        ] {
            let receipt = run(
                &args(&[
                    id,
                    "project",
                    "--persistent",
                    "--role",
                    role,
                    "--output",
                    output,
                ]),
                temp.path(),
                temp.path(),
                &data,
                &state,
            )
            .unwrap();
            assert!(receipt.contains(&data.join(id).join("brief.md").display().to_string()));
            assert!(receipt.contains(&format!("standing {role}, output={output}")));
            assert!(receipt.contains("replace every {TASK}, including # Task and # Charter"));
            assert!(!receipt.contains("mode="));
        }
    }

    #[test]
    fn delivery_helpers_execute_from_external_checkout_with_quoted_runtime_path() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::Command;

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("runtime's install with spaces");
        let external = temp.path().join("external project");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::create_dir_all(&external).unwrap();
        for name in ["mx-deliver.sh", "mx-pr-check.sh"] {
            let path = root.join("bin").join(name);
            fs::write(&path, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n").unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let body = delivery(
            &root,
            &temp.path().join("state"),
            "worker",
            "external",
            false,
            DeliveryMode::DirectPr,
            "implementer",
        );
        for (name, arguments, expected) in [
            ("mx-deliver.sh", "--help", "--help\n"),
            ("mx-pr-check.sh", "worker PR_URL", "worker\nPR_URL\n"),
        ] {
            let command = format!("{} {arguments}", shell_quote(&root.join("bin").join(name)));
            assert!(body.contains(&format!("`{command}`")));
            let result = Command::new("sh")
                .args(["-c", &command])
                .current_dir(&external)
                .output()
                .unwrap();
            assert!(result.status.success());
            assert_eq!(String::from_utf8(result.stdout).unwrap(), expected);
        }
        assert!(!external.join("bin").exists());
    }

    #[test]
    fn scaffolds_every_brief_kind_and_delivery_mode() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path().join("root");
        let home = temp.path().join("home");
        let data = home.join("data");
        let state = home.join("state");
        fs::create_dir_all(root.join("bin")).expect("root");
        fs::create_dir_all(&data).expect("data");
        fs::create_dir_all(&state).expect("state");
        fs::write(
            data.join("projects.md"),
            "- direct [direct-PR] - direct\n- local [local-only] - local\n",
        )
        .expect("registry");

        let direct =
            run(&args(&["deliver", "direct"]), &root, &home, &data, &state).expect("direct brief");
        assert!(direct.contains("mode=direct-PR"));
        let direct_body = fs::read_to_string(data.join("deliver/brief.md")).expect("brief");
        assert!(direct_body.contains("You may commit, push your task branch"));
        assert!(direct_body.contains(&format!(
            "{} --help",
            shell_quote(&root.join("bin/mx-deliver.sh"))
        )));
        assert!(direct_body.contains("Herdr lifecycle declaration - NOT ENABLED"));

        run(
            &args(&["local-task", "local", "--herdr-lab"]),
            &root,
            &home,
            &data,
            &state,
        )
        .expect("local brief");
        let local = fs::read_to_string(data.join("local-task/brief.md")).expect("local");
        assert!(local.contains("local-only"));
        assert!(local.contains("Herdr isolation - HARD SAFETY CONTRACT"));

        run(
            &args(&["scout", "direct", "--scout", "--herdr-lab"]),
            &root,
            &home,
            &data,
            &state,
        )
        .expect("scout brief");
        let scout = fs::read_to_string(data.join("scout/brief.md")).expect("scout");
        assert!(scout.contains("researcher sub-agent"));
        assert!(scout.contains("report.md"));

        let daemon = run(
            &args(&["daemon", "--daemon", "direct", "local"]),
            &root,
            &home,
            &data,
            &state,
        )
        .expect("daemon brief");
        assert!(daemon.contains("replace every {TASK}"));
        assert!(daemon.contains("standing sub-orchestrator, output=coordination"));
        let daemon_body = fs::read_to_string(data.join("daemon/brief.md")).expect("daemon");
        assert!(daemon_body.contains("- direct\n- local"));
        for body in [&direct_body, &local, &scout, &daemon_body] {
            assert!(body.contains("task-bound `multplx_status` server's `report_status`"));
            assert!(body.contains("at most 300 Unicode characters"));
            assert!(body.contains("`/root` is its local root, not the recorded managed parent"));
            assert!(body.contains("Sibling completion does not automatically wake this worker"));
        }
        assert!(
            daemon_body
                .contains("Arrange dependency readiness handoffs through recorded task endpoints")
        );

        run(
            &args(&["no-projects", "--daemon", "--no-projects"]),
            &root,
            &home,
            &data,
            &state,
        )
        .expect("project-less daemon");
        assert!(
            fs::read_to_string(data.join("no-projects/brief.md"))
                .expect("project-less")
                .contains("project-less domain")
        );
    }

    #[test]
    fn explicit_project_identity_matches_spawn_with_same_named_clone() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("Multplx");
        let home = temp.path().join("home");
        let data = home.join("data");
        let state = home.join("state");
        let projects = home.join("projects");
        let clone = projects.join("Multplx");
        for path in [&root, &data, &state, &clone] {
            fs::create_dir_all(path).unwrap();
        }
        fs::write(
            data.join("projects.md"),
            "- Multplx [local-only +yolo] - clone\n",
        )
        .unwrap();
        let context = super::super::spawn::Context {
            root: root.clone(),
            home: home.clone(),
            data: data.clone(),
            state: state.clone(),
            projects,
        };
        for (id, reference, project, expected) in [
            ("self", root.to_str().unwrap(), &root, "direct-PR"),
            ("clone-path", clone.to_str().unwrap(), &clone, "local-only"),
            ("clone-name", "Multplx", &clone, "local-only"),
        ] {
            let output = run(&args(&[id, reference]), &root, &home, &data, &state).unwrap();
            let launch = super::super::spawn::parse(
                &args(&[id, project.to_str().unwrap()]),
                &context,
                "codex",
            )
            .unwrap();
            assert_eq!(launch.mode, expected);
            assert!(output.contains(&format!("mode={}", launch.mode)));
            assert!(output.contains(if launch.yolo { "yolo=on" } else { "yolo=off" }));
            let body = fs::read_to_string(data.join(id).join("brief.md")).unwrap();
            assert!(body.contains(if expected == "local-only" {
                "**local-only**"
            } else {
                "open or update its PR"
            }));
        }
    }

    #[test]
    fn refuses_invalid_or_ambiguous_brief_requests() {
        let temp = tempfile::tempdir().expect("tempdir");
        let data = temp.path().join("data");
        let state = temp.path().join("state");
        for values in [
            vec![],
            vec!["bad/id", "repo"],
            vec!["task"],
            vec!["task", "repo", "--no-projects"],
            vec!["daemon", "--daemon"],
            vec!["daemon", "--daemon", "--herdr-lab", "repo"],
            vec!["daemon", "--daemon", "--no-projects", "repo"],
        ] {
            assert!(run(&args(&values), temp.path(), temp.path(), &data, &state).is_err());
        }
        run(
            &args(&["once", "repo"]),
            temp.path(),
            temp.path(),
            &data,
            &state,
        )
        .expect("first scaffold");
        let error = run(
            &args(&["once", "repo"]),
            temp.path(),
            temp.path(),
            &data,
            &state,
        )
        .expect_err("must not overwrite");
        assert!(error.message.contains("already exists"));
    }
    #[test]
    fn output_is_independent_of_role_and_persistence() {
        let temp = tempfile::tempdir().unwrap();
        let data = temp.path().join("data");
        let state = temp.path().join("state");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&state).unwrap();
        for (id, role, output, persistent) in [
            ("implementer-report", "implementer", "report", false),
            (
                "researcher-implementation",
                "researcher",
                "implementation",
                false,
            ),
            ("persistent-review-report", "reviewer", "report", true),
            (
                "persistent-implementer",
                "implementer",
                "implementation",
                true,
            ),
            ("persistent-researcher", "researcher", "report", true),
            ("coordinator-report", "sub-orchestrator", "report", false),
        ] {
            let mut values = vec![id, "repo", "--role", role, "--output", output];
            if persistent {
                values.push("--persistent");
            }
            run(&args(&values), temp.path(), temp.path(), &data, &state).unwrap();
            let body = fs::read_to_string(data.join(id).join("brief.md")).unwrap();
            assert!(body.contains(&format!("{role} sub-agent")));
            assert!(body.contains(&format!(
                "role={role} persistent={persistent} output={output}"
            )));
            assert!(body.contains(&format!(
                "mx task-model evidence {id} --request-file /absolute/path/evidence.json"
            )));
            assert!(body.contains("structured `--artifact PATH` option"));
            assert!(body.contains(&format!(
                "MX_STATE_OVERRIDE={} mx task-model inspect {id}",
                shell_quote(&state)
            )));
            assert!(body.contains(&format!(
                "MX_STATE_OVERRIDE={} mx task-model evidence {id}",
                shell_quote(&state)
            )));
            assert!(body.contains("All delegation, including nested delegation, uses Multplx-managed agents by default"));
            assert!(body.contains("explicit human request for that scope"));
            assert!(body.contains("never an automatic fallback"));
            assert!(body.contains("Default to standing managed workers and coordinators"));
            assert!(body.contains("stop contacting, polling, nudging"));
            assert!(body.contains("not merely received a worker done claim"));
            assert!(body.contains("re-engage a worker that reported done prematurely"));
            assert!(body.contains("does not release dependent work"));
            assert!(body.contains("at most 300 Unicode characters"));
            assert!(body.contains("`/root` is its local root, not the recorded managed parent"));
            assert!(body.contains("Do not substitute native messaging when this reporter fails"));
            assert!(body.contains("Sibling completion does not automatically wake this worker"));
            assert!(body.contains("parent must arrange the supported endpoint send"));
            assert!(body.contains("when only that wait remains, end the handling turn"));
            assert!(body.contains(&temp.path().join("docs/delivery.md").display().to_string()));
            if output == "report" {
                assert!(body.contains("This assignment produces a report"));
                assert!(body.contains("report.md"));
                assert!(!body.contains("You may commit, push your task branch"));
            } else {
                assert!(body.contains("You may commit, push your task branch"));
                assert!(!body.contains("This assignment produces a report"));
            }
            if persistent {
                assert!(body.contains(&format!("persistent {role} sub-agent")));
                assert!(body.contains("# Charter\n{TASK}"));
                assert!(body.contains("# Routing scope"));
                assert!(body.contains("does not change your worker role"));
                assert!(body.contains("--project PROJECT --base COMMIT"));
                assert!(body.contains("empty queue means idle"));
                assert!(body.contains("--correlation-id <id>"));
            }
            if role == "sub-orchestrator" {
                assert!(body.contains(
                    "Delegate requested research, investigations, planning deliverables"
                ));
                assert!(body.contains("including small tasks"));
                assert!(body.contains("current sub-orchestrator assignment defines your role"));
                assert!(!body.contains("current worker assignment"));
            } else {
                assert!(body.contains("current worker assignment takes precedence"));
                assert!(
                    body.contains(
                        "Reading this home's or a project's AGENTS.md does not promote you"
                    )
                );
                assert!(body.contains("Choose methods, checks and useful bounded delegation"));
                assert!(body.contains(
                    "Report concrete missing human decisions or blockers to your recorded parent"
                ));
                assert!(
                    body.contains(
                        "send the task-bound completion report, then end the handling turn"
                    )
                );
                assert!(body.contains(
                    "does not retire a standing worker or authorize invented follow-up work"
                ));
                assert!(body.contains(
                    "Execute the accepted research, implementation or review assignment yourself"
                ));
                assert!(!body.contains("current sub-orchestrator assignment"));
                assert!(!body.contains("Delegate requested research"));
            }
        }
    }

    #[test]
    fn conflicting_or_invalid_outputs_refuse_before_scaffolding() {
        let temp = tempfile::tempdir().unwrap();
        let data = temp.path().join("data");
        let state = temp.path().join("state");
        for values in [
            vec!["task", "repo", "--output"],
            vec!["task", "repo", "--output", "unknown"],
            vec![
                "task",
                "repo",
                "--role",
                "implementer",
                "--output",
                "coordination",
            ],
            vec![
                "task",
                "repo",
                "--output",
                "report",
                "--output",
                "implementation",
            ],
            vec![
                "task",
                "repo",
                "--role",
                "sub-orchestrator",
                "--output",
                "implementation",
            ],
        ] {
            assert!(run(&args(&values), temp.path(), temp.path(), &data, &state).is_err());
            assert!(!data.join("task/brief.md").exists());
        }
    }
}
