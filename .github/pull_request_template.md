## Summary

<!-- Describe one outcome, affected callers and remaining risks. -->

<!-- For visible changes add a Visual proof section with matching Before and After screenshots.
For end-to-end flows include a video or explain the limitation and show the key steps. -->

## Verification

<!-- Name the affected behavior, its dependents and the regression tests you ran. -->

### Required for every PR

Keep this PR in draft until Linux checks and local Mac verification pass for the latest commit.
On a trusted, isolated Apple Silicon Mac, review the changes and quit Multplx.
Run `./ci/mac-evidence --disposable-mac --pr NUMBER` with this PR's number from the clean branch.
Review the selected checks with `--plan`. Add missing regression tests for affected callers. The script posts focused results on success. Use `--full` for the entire native suite. Rerun after each push.
The Native Mac verification check reads the generated report after each edit.
If blocked, record the reason here and keep the PR in draft.

See [Contributing](../CONTRIBUTING.md#native-verification) for requirements.
