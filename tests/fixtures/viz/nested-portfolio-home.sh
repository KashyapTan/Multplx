#!/bin/bash
# Seed disposable homes with a coordinator, a nested coordinator and a linked brief.
set -euo pipefail

[[ $# -eq 3 ]] || { echo "usage: $0 ROOT_HOME CHILD_HOME NESTED_HOME" >&2; exit 2; }
root_home=$1
child=$2
nested=$3
if [[ -e "$child" || -e "$nested" ]]; then
  echo "The child and nested fixture directories must not exist." >&2
  exit 2
fi

mkdir -p "$root_home/state" "$root_home/data" "$root_home/config" "$root_home/projects"
[ -e "$root_home/data/backlog.md" ] || printf '%s\n' '# Backlog' >"$root_home/data/backlog.md"
mkdir -p "$child/state/brief-revisions" "$child/data/work" "$child/config" "$child/projects" "$child/bin"
printf '%s\n' '# Isolated fixture contract' >"$child/AGENTS.md"
printf '%s\n' domain >"$child/.mx-daemon-home"
mkdir -p "$nested/state/brief-revisions" "$nested/data/work" "$nested/config" "$nested/projects" "$nested/bin"
printf '%s\n' '# Isolated nested fixture contract' >"$nested/AGENTS.md"
printf '%s\n' nested >"$nested/.mx-daemon-home"
nested_real=$(cd "$nested" && pwd -P)
printf '%s\n' '# Backlog' '## In flight' '- [ ] nested - Coordinate nested fixture (repo: sample, kind: coordination)' >"$child/data/backlog.md"
printf -- '- nested - nested fixture domain (home: %s; scope: fixture; projects: sample; added 2026-09-17)\n' \
  "$nested" >"$child/data/daemons.md"
printf '%s\n' '# Backlog' '## In flight' '- [ ] work - Implement fixture (repo: sample, kind: delivery)' >"$nested/data/backlog.md"
git -C "$nested" init -q
git -C "$nested" config user.email fixture@example.invalid
git -C "$nested" config user.name Fixture
printf '%s\n' fixture >"$nested/.fixture"
git -C "$nested" add .fixture
git -C "$nested" -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm fixture
head=$(git -C "$nested" rev-parse HEAD)
branch=$(git -C "$nested" symbolic-ref --short HEAD)
printf -- '- domain - fixture domain (home: %s; scope: fixture; projects: sample; added 2026-09-17)\n' \
  "$child" >"$root_home/data/daemons.md"
{
  printf '%s\n' 'window=fixture:mx-domain' 'harness=echo' 'kind=daemon' 'mode=daemon' 'yolo=off' 'projects=sample'
  printf '%s\n' "worktree=$child" "project=$child" "home=$child"
} >"$root_home/state/domain.meta"
printf '%s\n' 'working: fixture domain' >"$root_home/state/domain.status"
brief="$nested/state/brief-revisions/work-1.md"
printf '%s\n' '# Accepted brief' '' 'Render this exact accepted child-home brief.' >"$brief"
printf '%s\n' '# Report' >"$nested/data/work/report.md"
coordinator_model=$(jq -nc --arg owner "$child" --arg runtime "$nested" '
  {schema_version:2,task_id:"nested",role:"sub-orchestrator",artifact:"coordination",persistent:false,private_home:false,
   parent_id:"domain",root_id:"domain",owner_home:$owner,owner_state:($owner+"/state"),parent_state:($owner+"/state"),parent_home:$owner,
   persistent_home:$runtime,home_allocation:null,accepted_brief_digest:"fixture-nested",accepted_brief_path:null,
   runtime:{provider:"tmux",session_id:null,endpoint:null},attempt:{id:"attempt-nested-1",generation:1,brief_revision:1},
   accepted_brief_revision:1,briefs:[{revision:1,scope:"Coordinate nested fixture",acceptance_criteria:["nested work is visible"],source_artifacts:[],reason:"fixture"}],
   prior_attempts:[],retained_executions:[],native_observations:[],assignments:[{generation:1,role:"sub-orchestrator",brief_revision:1,reason:"fixture"}],
   schedule:{priority:1,dependencies:[],state:"running",waiting_condition:null,decisions:[]},project:null,allocation:null,
   domain:{domain_id:"nested",coordinator_id:"nested",scope_revision:1,assignment_generation:1,projects:["sample"],idea_id:null,scope:"fixture"},
   owning_coordinator:"domain",transfers:[],delivery:{current_commit:null,history:[]},legacy_unknown:false}'
)
model=$(jq -nc --arg owner "$root_home" --arg runtime "$child" '
  {schema_version:2,task_id:"domain",role:"sub-orchestrator",artifact:"coordination",persistent:true,private_home:false,
   parent_id:"root",root_id:"root",owner_home:$owner,owner_state:($owner+"/state"),parent_state:($owner+"/state"),parent_home:$owner,
   persistent_home:$runtime,home_allocation:null,accepted_brief_digest:"fixture-domain",accepted_brief_path:null,
   runtime:{provider:"tmux",session_id:null,endpoint:"fixture:mx-domain"},attempt:{id:"attempt-domain-1",generation:1,brief_revision:1},
   accepted_brief_revision:1,briefs:[{revision:1,scope:"Coordinate fixture",acceptance_criteria:["nested domain is visible"],source_artifacts:[],reason:"fixture"}],
   prior_attempts:[],retained_executions:[],native_observations:[],assignments:[{generation:1,role:"sub-orchestrator",brief_revision:1,reason:"fixture"}],
   schedule:{priority:1,dependencies:[],state:"running",waiting_condition:null,decisions:[]},project:null,allocation:null,
   domain:{domain_id:"domain",coordinator_id:"domain",scope_revision:1,assignment_generation:1,projects:["sample"],idea_id:null,scope:"fixture"},
   owning_coordinator:"root",transfers:[],delivery:{current_commit:null,history:[]},legacy_unknown:false}'
)
printf '%s\n' 'schema_version=2' >>"$root_home/state/domain.meta"
printf 'canonical_model=%s\n' "$model" >>"$root_home/state/domain.meta"
{
  printf '%s\n' 'backend=tmux' 'project=sample' 'kind=delivery' 'mode=coordination' 'schema_version=2'
  printf 'worktree=%s\n' "$nested"
  printf 'canonical_model=%s\n' "$coordinator_model"
} >"$child/state/nested.meta"
printf '%s\n' 'working: nested fixture coordinator' >"$child/state/nested.status"
mkdir -p "$child/state/nested.gate"
jq -nc --arg worktree "$nested_real" --arg branch "$branch" --arg head "$head" \
  '{version:1,task:"nested",worktree:$worktree,branch:$branch,approved_head:$head,status:"running",step:"test",round:1}' \
  >"$child/state/nested.gate/run.json"
model=$(jq -nc --arg worker_home "$nested" --arg brief "$brief" '
  {schema_version:2,task_id:"work",role:"implementer",artifact:"implementation",persistent:false,private_home:false,
   parent_id:"nested",root_id:"domain",owner_home:$worker_home,owner_state:($worker_home+"/state"),parent_state:($worker_home+"/state"),parent_home:$worker_home,
   persistent_home:null,home_allocation:null,accepted_brief_digest:"fixture",accepted_brief_path:$brief,
   runtime:{provider:"tmux",session_id:null,endpoint:null},attempt:{id:"attempt-work-1",generation:1,brief_revision:1},
   accepted_brief_revision:1,briefs:[{revision:1,scope:"Implement fixture",acceptance_criteria:["brief is visible"],source_artifacts:[],reason:"fixture"}],
   prior_attempts:[],retained_executions:[],native_observations:[],assignments:[{generation:1,role:"implementer",brief_revision:1,reason:"fixture"}],
   schedule:{priority:1,dependencies:[],state:"running",waiting_condition:null,decisions:[]},project:null,allocation:null,domain:null,
   owning_coordinator:"nested",transfers:[],delivery:{current_commit:null,history:[]},legacy_unknown:false}'
)
{
  printf '%s\n' 'backend=tmux' 'project=sample' 'kind=delivery' 'mode=delivery' 'schema_version=2'
  printf 'worktree=%s\n' "$nested"
  printf 'canonical_model=%s\n' "$model"
} >"$nested/state/work.meta"
printf '%s\n' 'working: fixture task' >"$nested/state/work.status"
mkdir -p "$nested/state/work.gate"
jq -nc --arg worktree "$nested_real" --arg branch "$branch" --arg head "$head" \
  '{version:1,task:"work",worktree:$worktree,branch:$branch,approved_head:$head,status:"running",step:"test",round:1}' \
  >"$nested/state/work.gate/run.json"
