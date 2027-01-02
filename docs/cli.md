<!-- Generated from ArgumentParser metadata by `crow generate-docs`. Do not edit by hand. -->
<!-- Regenerate with `make docs` after changing anything in Packages/CrowCLI/Sources/CrowCLILib/Commands/. -->

# `crow` CLI — generated reference

CLI for Crow — manage sessions, terminals, and metadata.

Every subcommand and flag the `crow` binary accepts, generated from the commands themselves so it cannot drift. For prose, worked examples, JSON response shapes and the gotchas that matter in practice, read [`cli-reference.md`](cli-reference.md) instead — this file is the exhaustive surface, that one is the guide.

`--help` is accepted everywhere and `crow --version` prints the build version; neither is repeated per command below. Commands marked **hidden** are omitted from `crow --help` but still work.

---

## Command index

| Command | Summary |
| --- | --- |
| [`crow add-link`](#crow-add-link) | Add a link to a session (idempotent for --type pr) |
| [`crow add-merge-label`](#crow-add-merge-label) | Set the session's PR to Ship and add crow:merge, unless it has ci:full |
| [`crow add-worktree`](#crow-add-worktree) | Register a worktree for a session |
| [`crow agent-events`](#crow-agent-events) | Print an SDK session's runtime events after a cursor |
| [`crow agents`](#crow-agents) | Show and change which coding agent Crow launches |
| [`crow agents auth-status`](#crow-agents-auth-status) | Show which Claude account Agent SDK sessions run as, and whether it is signed in |
| [`crow agents list`](#crow-agents-list) | Show known agents, the configured default, and the agent each role resolves to |
| [`crow agents runtime-status`](#crow-agents-runtime-status) | Show whether this host can run the Agent SDK runtime: the bundle, Node, Claude Code, Codex, OpenCode, Grok Build and Antigravity |
| [`crow agents set`](#crow-agents-set) | Change the default agent, a per-role override, or the SDK runtime flag |
| [`crow answer-question`](#crow-answer-question) | Answer the question a session's agent is waiting on |
| [`crow approve`](#crow-approve) | Answer an approval an SDK session's agent is waiting on |
| [`crow attribution`](#crow-attribution) | Print the Crow footer line for a review or an authored artifact |
| [`crow automation`](#crow-automation) | View or change the automation settings |
| [`crow automation get`](#crow-automation-get) | Show the current automation settings |
| [`crow automation set`](#crow-automation-set) | Change the automation settings |
| [`crow autostart`](#crow-autostart) | Start crowd at login (install/uninstall/status) |
| [`crow autostart install`](#crow-autostart-install) | Register crowd to start at login (idempotent; re-points after an upgrade) |
| [`crow autostart status`](#crow-autostart-status) | Report whether crowd is set to start at login, and whether it's running |
| [`crow autostart uninstall`](#crow-autostart-uninstall) | Remove the login item (leaves a running crowd alone) |
| [`crow aws`](#crow-aws) | Wait for an AWS sign-in: Crow notices it and tells the session |
| [`crow aws cancel-wait`](#crow-aws-cancel-wait) | Withdraw a session's wait: it no longer needs the sign-in |
| [`crow aws check`](#crow-aws-check) | Ask now whether an AWS profile is signed in to the expected account |
| [`crow aws status`](#crow-aws-status) | List the AWS profiles Crow knows and the sessions that wait on one |
| [`crow aws wait`](#crow-aws-wait) | Say that a session waits on an AWS profile, and which steps wait |
| [`crow backfill`](#crow-backfill) | Reconcile and upload historical on-disk session transcripts |
| [`crow backfill scan`](#crow-backfill-scan) | List on-disk sessions with reconstructed metadata and upload status |
| [`crow backfill upload`](#crow-backfill-upload) | Upload selected historical sessions (idempotent) |
| [`crow batch-explore-issues`](#crow-batch-explore-issues) | Start exploring several tickets in one batch |
| [`crow batch-work-on-issues`](#crow-batch-work-on-issues) | Start working on several tickets in one batch |
| [`crow ci-queue`](#crow-ci-queue) | Serialize the ci:full suite across session PRs (experimental) |
| [`crow ci-queue ack`](#crow-ci-queue-ack) | Keep waiting on the holder's failed suite for another 45 minutes |
| [`crow ci-queue hold`](#crow-ci-queue-hold) | Hold a PR: never labeled, and stripped if it carries ci:full |
| [`crow ci-queue leave`](#crow-ci-queue-leave) | Put a session's PR on Hold: the queue and the rest of Crow leave it alone |
| [`crow ci-queue let-run`](#crow-ci-queue-let-run) | Let a PR run outside the queue: ci:full back on, never stripped, never labeled |
| [`crow ci-queue order`](#crow-ci-queue-order) | Move a PR to the front of its repo's queue |
| [`crow ci-queue relabel`](#crow-ci-queue-relabel) | Re-add ci:full to a PR and make it the holder |
| [`crow ci-queue release`](#crow-ci-queue-release) | Release a PR: off hold, back from let-run or merged-by-hand, into the queue |
| [`crow ci-queue set`](#crow-ci-queue-set) | Turn the CI queue controller on or off |
| [`crow ci-queue start`](#crow-ci-queue-start) | Resume a stopped repo's queue |
| [`crow ci-queue status`](#crow-ci-queue-status) | Show each repo's CI queue: holder, order, why PRs aren't ready, open decisions |
| [`crow ci-queue stop`](#crow-ci-queue-stop) | Stop one repo's queue: no more queue writes there |
| [`crow cleanup`](#crow-cleanup) | View or change automatic session cleanup |
| [`crow cleanup get`](#crow-cleanup-get) | Show the current cleanup settings |
| [`crow cleanup set`](#crow-cleanup-set) | Change automatic session cleanup |
| [`crow close-terminal`](#crow-close-terminal) | Close a terminal tab in a session |
| [`crow complete-session`](#crow-complete-session) | Mark a session completed |
| [`crow corveil`](#crow-corveil) | Verify the Corveil CLI binary and manage the Corveil connection |
| [`crow corveil connect`](#crow-corveil-connect) | Store or update the Corveil connection (local-only) |
| [`crow corveil deselect-org`](#crow-corveil-deselect-org) | Revoke a Corveil org's gateway key (local-only) |
| [`crow corveil detect-gateways`](#crow-corveil-detect-gateways) | Detect manual x-citadel-api-key gateways to link to the connection (local-only) |
| [`crow corveil disconnect`](#crow-corveil-disconnect) | Clear the Corveil connection (local-only) |
| [`crow corveil link-gateway`](#crow-corveil-link-gateway) | Adopt a manual gateway's key into the connection as an org's key (local-only) |
| [`crow corveil list-orgs`](#crow-corveil-list-orgs) | List the Corveil orgs you belong to (local-only) |
| [`crow corveil orgs`](#crow-corveil-orgs) | List the connection's per-org gateway keys (local-only) |
| [`crow corveil reinstall-skill`](#crow-corveil-reinstall-skill) | Reinstall every embedded slash command from the corveil binary |
| [`crow corveil select-org`](#crow-corveil-select-org) | Provision or reuse the gateway key for a Corveil org (local-only) |
| [`crow corveil status`](#crow-corveil-status) | Show the Corveil connection state (local-only) |
| [`crow corveil verify`](#crow-corveil-verify) | Run `corveil --version` and report what came back |
| [`crow create-manager`](#crow-create-manager) | Create an additional Manager session |
| [`crow defaults`](#crow-defaults) | View or change workspace and automation defaults |
| [`crow defaults get`](#crow-defaults-get) | Show the current workspace and automation defaults |
| [`crow defaults set`](#crow-defaults-set) | Change workspace and automation defaults |
| [`crow delete-session`](#crow-delete-session) | Delete a session |
| [`crow dispatch`](#crow-dispatch) | Send a session to another of your machines through Corveil |
| [`crow dispatch-log`](#crow-dispatch-log) | List recent starts from ticket links, newest first |
| [`crow dispatch-status`](#crow-dispatch-status) | Show a dispatched run's state, and its session once started |
| [`crow edit-link`](#crow-edit-link) | Edit a link's label, URL, type, pin or visibility in place |
| [`crow explore-issue`](#crow-explore-issue) | Start exploring a ticket (read-only) |
| [`crow find-session`](#crow-find-session) | Find the Crow session that ran an agent conversation, or that a request key created |
| [`crow flag`](#crow-flag) | Trial flags: one-week trials with an owner, a metric and a keep-or-kill verdict |
| [`crow flag clear`](#crow-flag-clear) | Remove one session's override, so it follows the global state again |
| [`crow flag list`](#crow-flag-list) | List every trial flag: owner, metric, scope, state, dates, days left, verdict |
| [`crow flag off`](#crow-flag-off) | Turn a flag off and end its trial, or turn it off for one session |
| [`crow flag on`](#crow-flag-on) | Start or restart a trial, or turn a flag on for one session |
| [`crow flag verdict`](#crow-flag-verdict) | Record a trial's verdict: keep (leave it on) or kill (turn it off) |
| [`crow gateway`](#crow-gateway) | Manage AI gateways (local-only) |
| [`crow gateway clear`](#crow-gateway-clear) | Remove a gateway |
| [`crow gateway get`](#crow-gateway-get) | Show a gateway's base URL and header names |
| [`crow gateway set`](#crow-gateway-set) | Set a gateway's base URL and headers |
| [`crow generate-docs`](#crow-generate-docs) | Regenerate the generated CLI reference from ArgumentParser metadata |
| [`crow get-agent-options`](#crow-get-agent-options) | Show the model, effort and permission mode an SDK session runs with |
| [`crow get-merge-numbers`](#crow-get-merge-numbers) | Print what each merge costs, and the last eval results, as JSON |
| [`crow get-scorecard`](#crow-get-scorecard) | Print the efficiency scorecard as JSON |
| [`crow get-session`](#crow-get-session) | Get session details |
| [`crow get-state`](#crow-get-state) | Print the daemon's full render-state snapshot as JSON |
| [`crow handoff-agent`](#crow-handoff-agent) | Switch a session to a different coding agent (e.g. when credits run out) |
| [`crow hook-event`](#crow-hook-event) | Forward an agent hook event to the app (reads JSON from stdin) |
| [`crow inbox`](#crow-inbox) | Put away Inbox cards that have nothing to answer |
| [`crow inbox dismiss`](#crow-inbox-dismiss) | Dismiss a merge alert, a failing job or an unreadable release from the Inbox |
| [`crow interrupt`](#crow-interrupt) | Stop an SDK session's running turn |
| [`crow job`](#crow-job) | Manage scheduled jobs |
| [`crow job add`](#crow-job-add) | Create a job |
| [`crow job delete`](#crow-job-delete) | Delete a job |
| [`crow job disable`](#crow-job-disable) | Disable a job |
| [`crow job duplicate`](#crow-job-duplicate) | Duplicate a job (the copy starts disabled with a unique name) |
| [`crow job edit`](#crow-job-edit) | Update fields on an existing job |
| [`crow job enable`](#crow-job-enable) | Enable a job |
| [`crow job get`](#crow-job-get) | Show one job's full details |
| [`crow job list`](#crow-job-list) | List all jobs |
| [`crow job run`](#crow-job-run) | Run a job now, regardless of its schedule or enabled flag |
| [`crow job share`](#crow-job-share) | Move a local job into the shared jobs repo |
| [`crow job shared-repo`](#crow-job-shared-repo) | Show or set the repo that holds shared jobs |
| [`crow job shared-repo clear`](#crow-job-shared-repo-clear) | Stop taking part in shared jobs on this machine |
| [`crow job shared-repo get`](#crow-job-shared-repo-get) | Show the shared jobs repo, where it's cloned, and the last fetch |
| [`crow job shared-repo set`](#crow-job-shared-repo-set) | Use a repo for shared jobs |
| [`crow job unshare`](#crow-job-unshare) | Take a shared job out of the shared jobs repo and keep it on this machine |
| [`crow launch-agent`](#crow-launch-agent) | Launch the session's coding agent in a ready terminal |
| [`crow list-artifacts`](#crow-list-artifacts) | List a session's artifacts: the images and videos its agent dropped, and the decision pages it published |
| [`crow list-links`](#crow-list-links) | List links for a session |
| [`crow list-reviews`](#crow-list-reviews) | List requested PR reviews (with unseen count and loading state) |
| [`crow list-sessions`](#crow-list-sessions) | List all sessions |
| [`crow list-terminals`](#crow-list-terminals) | List terminals for a session |
| [`crow list-tickets`](#crow-list-tickets) | List the ticket board (issues, per-status counts, loading state) |
| [`crow list-worktrees`](#crow-list-worktrees) | List worktrees for a session |
| [`crow logsync`](#crow-logsync) | View or change session-log upload behavior knobs |
| [`crow logsync get`](#crow-logsync-get) | Show the session-log collector behavior knobs |
| [`crow logsync set`](#crow-logsync-set) | Change session-log upload behavior knobs |
| [`crow machine`](#crow-machine) | This machine's identity: its machine id, its label and its Corveil heartbeat |
| [`crow machine dispatch`](#crow-machine-dispatch) | Whether this machine takes sessions sent from your other machines through Corveil |
| [`crow machine dispatch approve`](#crow-machine-dispatch-approve) | Approve a dispatched run waiting in the Inbox: claim it and start its session |
| [`crow machine dispatch decline`](#crow-machine-dispatch-decline) | Decline a dispatched run waiting in the Inbox: it fails with "declined by the operator" |
| [`crow machine dispatch disable`](#crow-machine-dispatch-disable) | Stop taking dispatched sessions (the allowlists are kept for the next enable) |
| [`crow machine dispatch enable`](#crow-machine-dispatch-enable) | Let this machine take dispatched sessions for some workspaces and kinds |
| [`crow machine dispatch show`](#crow-machine-dispatch-show) | Show the opt-in, the poller's state, runs waiting for approval and recent runs |
| [`crow machine doctor`](#crow-machine-doctor) | Check whether this machine can take work sent from another, and say what fixes each problem |
| [`crow machine fleet-preview`](#crow-machine-fleet-preview) | Print exactly what the next live-state push to Corveil would send, without sending it |
| [`crow machine label`](#crow-machine-label) | Name this machine in Corveil, or go back to the host name |
| [`crow machine set`](#crow-machine-set) | Say whether this machine stays up, for the machine picker |
| [`crow machine show`](#crow-machine-show) | Show the machine id, the label and each heartbeat destination's last result |
| [`crow machines`](#crow-machines) | Your machines: those registered in Corveil, how the machine picker weighs them, the Crows on your tailnet, and each one's build |
| [`crow machines builds`](#crow-machines-builds) | Show which Crow build each of your machines runs, and how far behind main it is |
| [`crow machines list`](#crow-machines-list) | List your registered machines: online, workspaces, agents and whether each takes dispatch |
| [`crow machines peers`](#crow-machines-peers) | List your other Crows, found on your tailnet |
| [`crow machines picks`](#crow-machines-picks) | Sum the machine picks of the last few days: each machine's share |
| [`crow machines weight`](#crow-machines-weight) | Set how much this machine's picker likes sending work to a machine |
| [`crow mark-in-review`](#crow-mark-in-review) | Move a session to In Review |
| [`crow mark-issue-done`](#crow-mark-issue-done) | Close the session's linked issue and complete the session |
| [`crow mark-session-visited`](#crow-mark-session-visited) | Record that a session was opened (clears an SDK session's unseen_completion) |
| [`crow mark-wip`](#crow-mark-wip) | Turn the session's PR into a draft titled "WIP: …" (on pushback) |
| [`crow mcp`](#crow-mcp) | Serve Crow over MCP, and manage the tokens remote clients use |
| [`crow mcp connect`](#crow-mcp-connect) | Show how to connect an MCP client: URLs, config snippets and setup prompts |
| [`crow mcp public-url`](#crow-mcp-public-url) | Set or clear the public URL remote MCP clients use |
| [`crow mcp public-url clear`](#crow-mcp-public-url-clear) | Clear the public URL |
| [`crow mcp public-url set`](#crow-mcp-public-url-set) | Set the public URL (an https origin, no path) |
| [`crow mcp serve`](#crow-mcp-serve) | Serve the MCP surface over stdio (for a local client) |
| [`crow mcp token`](#crow-mcp-token) | Mint, list and revoke MCP bearer tokens (local-only) |
| [`crow mcp token list`](#crow-mcp-token-list) | List MCP bearer tokens and OAuth grants (never the secrets themselves) |
| [`crow mcp token mint`](#crow-mcp-token-mint) | Mint a scoped MCP bearer token |
| [`crow mcp token revoke`](#crow-mcp-token-revoke) | Revoke an MCP bearer token or an OAuth grant |
| [`crow merge-gate`](#crow-merge-gate) | Say whether Crow's automation may merge a PR now, and if not, why |
| [`crow merge-train`](#crow-merge-train) | Merge each repo's Ship PRs as one train, or only plan it |
| [`crow merge-train compare`](#crow-merge-train-compare) | Compare what the merge train planned with what happened, per PR |
| [`crow merge-train set`](#crow-merge-train-set) | Turn the merge train on for a repo, or back to only planning |
| [`crow merge-train status`](#crow-merge-train-status) | Show each repo's train: every PR's place, state, next step and why it waits |
| [`crow new-session`](#crow-new-session) | Create a new session |
| [`crow new-terminal`](#crow-new-terminal) | Create a terminal tab inside Crow (tmux) |
| [`crow notifications`](#crow-notifications) | Read and write notification settings |
| [`crow notifications add-sound`](#crow-notifications-add-sound) | Add a custom notification sound |
| [`crow notifications devices`](#crow-notifications-devices) | List the phones and browsers that get push notifications |
| [`crow notifications get`](#crow-notifications-get) | Show notification settings |
| [`crow notifications remove-device`](#crow-notifications-remove-device) | Stop push notifications to a device |
| [`crow notifications remove-sound`](#crow-notifications-remove-sound) | Remove a custom notification sound |
| [`crow notifications set`](#crow-notifications-set) | Change notification settings |
| [`crow notifications set-device`](#crow-notifications-set-device) | Choose which notifications a device gets by push |
| [`crow notifications test-push`](#crow-notifications-test-push) | Send a test push to one device, or to all |
| [`crow open-in-vscode`](#crow-open-in-vscode) | Open the session's worktree in VS Code on the host |
| [`crow open-terminal`](#crow-open-terminal) | Open a macOS Terminal.app window at the session's worktree (host GUI) |
| [`crow page`](#crow-page) | Register and list the decision pages this machine published |
| [`crow page get`](#crow-page-get) | Show one registered page's items and the decision on each |
| [`crow page list`](#crow-page-list) | List the registered decision pages, newest run first |
| [`crow page register`](#crow-page-register) | Record a decision page, or update the one at the same URL |
| [`crow page remove`](#crow-page-remove) | Forget a registered page |
| [`crow pr-offer`](#crow-pr-offer) | Second PRs a session opened that no session watches |
| [`crow pr-offer dismiss`](#crow-pr-offer-dismiss) | Say a second PR isn't separate work: never offer it to this session again |
| [`crow pr-offer list`](#crow-pr-offer-list) | List the open second-PR offers, oldest first |
| [`crow queue`](#crow-queue) | List, remove or send an SDK session's queued messages |
| [`crow queue list`](#crow-queue-list) | List an SDK session's queued messages, in the order they go |
| [`crow queue remove`](#crow-queue-remove) | Take a message out of an SDK session's queue |
| [`crow queue send-now`](#crow-queue-send-now) | Send a queued message now |
| [`crow quick-action`](#crow-quick-action) | Dispatch a PR quick action into a session's agent terminal |
| [`crow rebuild-scorecard`](#crow-rebuild-scorecard) | Backfill analytics snapshots and recompute the scorecard |
| [`crow recreate-terminal`](#crow-recreate-terminal) | Recreate a terminal to restore full scrollback (CROW-804) |
| [`crow refresh-tickets`](#crow-refresh-tickets) | Re-poll the ticket provider now |
| [`crow relaunch-agent`](#crow-relaunch-agent) | Relaunch a session's agent into a new terminal (CROW-1295) |
| [`crow release`](#crow-release) | Plan releases, follow them, and record how each repo releases. Never tags, approves or deploys |
| [`crow release add-read`](#crow-release-add-read) | Note a read-only check a planned release turned out to need |
| [`crow release ask`](#crow-release-ask) | Record a question that blocks a release until it is answered |
| [`crow release changes`](#crow-release-changes) | List what a release of a repo would ship, and record nothing |
| [`crow release clear`](#crow-release-clear) | End a hold, or answer a question |
| [`crow release hold`](#crow-release-hold) | Say a release must not be tagged, and why |
| [`crow release list`](#crow-release-list) | List the releases, newest first |
| [`crow release note`](#crow-release-note) | Note a risky change, a check, a baseline, a test, a check for later, a finding or a test object, for the release's card |
| [`crow release order`](#crow-release-order) | Make a release wait until another one is live |
| [`crow release plan`](#crow-release-plan) | Record a release: pin its commit and list the changes since the last tag |
| [`crow release recipe`](#crow-release-recipe) | Read and write how a repo releases |
| [`crow release recipe set`](#crow-release-recipe-set) | Save a repo's recipe as a draft |
| [`crow release recipe show`](#crow-release-recipe-show) | Show a repo's recipe, and whether it is a draft |
| [`crow release rollback`](#crow-release-rollback) | Write down the commands that roll a release back, or how running them went. Runs nothing |
| [`crow release show`](#crow-release-show) | Show one release's whole record |
| [`crow release urls`](#crow-release-urls) | List the version URLs in the recipes, and which of them Crow may read |
| [`crow release watch`](#crow-release-watch) | Look at a release on GitHub now, and go on following it |
| [`crow reload-tmux-config`](#crow-reload-tmux-config) | Reload the bundled tmux config into the running server |
| [`crow remove-link`](#crow-remove-link) | Remove a link from a session |
| [`crow rename-session`](#crow-rename-session) | Rename a session |
| [`crow rename-terminal`](#crow-rename-terminal) | Rename a terminal tab |
| [`crow reorder-manager`](#crow-reorder-manager) | Move an extra Manager above or below another in the sidebar |
| [`crow restart-manager`](#crow-restart-manager) | Relaunch the Manager's agent process in place |
| [`crow restart-tmux-server`](#crow-restart-tmux-server) | Restart the tmux server, rebuilding every terminal (destructive) |
| [`crow resync-jira`](#crow-resync-jira) | Re-sync Jira ticket statuses from Crow session state |
| [`crow retry-auto-merge`](#crow-retry-auto-merge) | Retry auto-merge on the session's PR after its blocker is fixed |
| [`crow retry-readiness`](#crow-retry-readiness) | Re-arm the readiness watch for a stuck terminal |
| [`crow review`](#crow-review) | Act on a PR review session's clone |
| [`crow review body-dir`](#crow-review-body-dir) | Make a private directory for one PR review's body |
| [`crow review line`](#crow-review-line) | Write this round's review line into the PR body |
| [`crow review post`](#crow-review-post) | Check a review body against its PR and verdict, then post it with gh pr review |
| [`crow review restrip`](#crow-review-restrip) | Remove PR-supplied harness config from a review session's clone |
| [`crow review self-start`](#crow-review-self-start) | If this review is of your own PR in a self-review repo, set crow/review to pending |
| [`crow select-session`](#crow-select-session) | Switch to a session |
| [`crow send`](#crow-send) | Send text to a session's agent, or to a terminal |
| [`crow set-agent-options`](#crow-set-agent-options) | Change an SDK session's model, effort, permission mode or ultracode |
| [`crow set-autonomy`](#crow-set-autonomy) | Set who merges a session's PR: ship, ask or hold |
| [`crow set-goal`](#crow-set-goal) | Set or clear the org-goal tag on a session |
| [`crow set-locked`](#crow-set-locked) | Lock/unlock a session to protect it from auto-cleanup |
| [`crow set-mcp-writes-blocked`](#crow-set-mcp-writes-blocked) | Block/allow MCP writes (send_prompt, answer_question, set_session_status, retry_auto_merge, set_merge_setting, start_work, explore_todo, ticket_todo) for a session |
| [`crow set-pinned`](#crow-set-pinned) | Deprecated alias for set-locked |
| [`crow set-runtime`](#crow-set-runtime) | Switch a work session between the terminal and the SDK runtime, keeping its conversation |
| [`crow set-session-active`](#crow-set-session-active) | Return a session to active |
| [`crow set-status`](#crow-set-status) | Set session status |
| [`crow set-ticket`](#crow-set-ticket) | Set ticket metadata |
| [`crow setup`](#crow-setup) | First-time setup for Crow |
| [`crow skin`](#crow-skin) | List, make, install and remove web UI skins |
| [`crow skin add`](#crow-skin-add) | Validate a skin file and install it as a custom skin |
| [`crow skin create`](#crow-skin-create) | Make a custom skin from an existing one |
| [`crow skin default`](#crow-skin-default) | Set or clear the daemon-wide default skin |
| [`crow skin default clear`](#crow-skin-default-clear) | Reset the default skin to Corveil |
| [`crow skin default set`](#crow-skin-default-set) | Make a skin the default for browsers that haven't chosen one |
| [`crow skin export`](#crow-skin-export) | Write a skin as a self-contained skin file |
| [`crow skin get`](#crow-skin-get) | Show one skin with every token resolved |
| [`crow skin list`](#crow-skin-list) | List the skins crowd serves, built in and custom, and the default |
| [`crow skin remove`](#crow-skin-remove) | Remove a custom skin (built-ins cannot be removed) |
| [`crow snooze-session`](#crow-snooze-session) | Set a session aside until a time; it wakes early only when it needs you |
| [`crow spawn-child`](#crow-spawn-child) | Start a ticketless child session that owns one PR |
| [`crow start-agent`](#crow-start-agent) | Start an SDK session's agent with its first prompt |
| [`crow start-options`](#crow-start-options) | List the agents a session can start with, and their models, efforts and modes |
| [`crow start-preview`](#crow-start-preview) | Say what an issue or pull request link would start |
| [`crow start-review`](#crow-start-review) | Start a review session for a pull request |
| [`crow start-work`](#crow-start-work) | Set up a work session for a ticket URL, with no LLM (deterministic /crow-workspace) |
| [`crow stop-agent-task`](#crow-stop-agent-task) | Stop one background task of an SDK session (a command, Monitor or subagent), or all of them |
| [`crow telemetry`](#crow-telemetry) | View or change session-analytics collection |
| [`crow telemetry get`](#crow-telemetry-get) | Show the current telemetry settings |
| [`crow telemetry set`](#crow-telemetry-set) | Change telemetry settings |
| [`crow terminal`](#crow-terminal) | View or change terminal wheel-scroll speed |
| [`crow terminal get`](#crow-terminal-get) | Show the current terminal wheel-scroll settings |
| [`crow terminal set`](#crow-terminal-set) | Change terminal wheel-scroll speed |
| [`crow todo`](#crow-todo) | Capture and promote Scratch items |
| [`crow todo add`](#crow-todo-add) | Capture a Scratch item |
| [`crow todo delete`](#crow-todo-delete) | Delete a Scratch item |
| [`crow todo done`](#crow-todo-done) | Mark a Scratch item done |
| [`crow todo drop`](#crow-todo-drop) | Drop a Scratch item without filing a ticket |
| [`crow todo edit`](#crow-todo-edit) | Update fields on an existing Scratch item |
| [`crow todo explore`](#crow-todo-explore) | Open a Manager and seed the item as an explore brief |
| [`crow todo get`](#crow-todo-get) | Show one Scratch item |
| [`crow todo link`](#crow-todo-link) | Attach a session, ticket, PR, or custom URL to a Scratch item |
| [`crow todo list`](#crow-todo-list) | List Scratch items |
| [`crow todo park`](#crow-todo-park) | Park a Scratch item for later |
| [`crow todo reopen`](#crow-todo-reopen) | Reopen a done, parked, or dropped item |
| [`crow todo talk`](#crow-todo-talk) | Send text to the item's linked Manager |
| [`crow todo ticket`](#crow-todo-ticket) | Open a Manager that runs /crow-diagnose on the item |
| [`crow todo work`](#crow-todo-work) | Start a work session from the item's linked ticket |
| [`crow transition-ticket`](#crow-transition-ticket) | Transition a session's ticket to a pipeline status |
| [`crow tui`](#crow-tui) | TUI form-factor recording |
| [`crow tui record`](#crow-tui-record) | Start, stop, and inspect TUI recordings |
| [`crow tui record delete`](#crow-tui-record-delete) | Delete a recording directory |
| [`crow tui record export`](#crow-tui-record-export) | Copy a recording to --dir (local filesystem; no RPC) |
| [`crow tui record get`](#crow-tui-record-get) | Show report.json plus dir/byte_size |
| [`crow tui record hud`](#crow-tui-record-hud) | Toggle the on-device diagnostics HUD for a session |
| [`crow tui record list`](#crow-tui-record-list) | List recordings |
| [`crow tui record log`](#crow-tui-record-log) | Poll observations (CLI watch is this + --since, not a push transport) |
| [`crow tui record mark`](#crow-tui-record-mark) | Drop a marker and history dump |
| [`crow tui record start`](#crow-tui-record-start) | Start a recording (tmux sampler until a surface binds) |
| [`crow tui record stop`](#crow-tui-record-stop) | Stop and seal a recording |
| [`crow ui`](#crow-ui) | View or change UI display preferences |
| [`crow ui get`](#crow-ui-get) | Show the current UI display preferences |
| [`crow ui set`](#crow-ui-set) | Change UI display preferences |
| [`crow unsnooze-session`](#crow-unsnooze-session) | End a session's snooze now |
| [`crow update`](#crow-update) | Update this machine's Crow with a trial start, or go back to the build before |
| [`crow update rollback`](#crow-update-rollback) | Go back to the build before the last update |
| [`crow update start`](#crow-update-start) | Build the newest Crow here, try it, and keep it if it works |
| [`crow update status`](#crow-update-status) | Show the running build, the one before it, and the last update |
| [`crow version`](#crow-version) | Show the local build and check for upstream updates |
| [`crow version check`](#crow-version-check) | Compare this build against corveil/crow main |
| [`crow version get`](#crow-version-get) | Show version-update settings and the cached check result |
| [`crow version set`](#crow-version-set) | Change version-update settings |
| [`crow wait`](#crow-wait) | Wait until a session's agent reaches a state (idle, working, ...) |
| [`crow web-diag`](#crow-web-diag) | Read the web UI's diagnostic log |
| [`crow web-diag tail`](#crow-web-diag-tail) | Print the newest web UI diagnostic events, oldest first |
| [`crow web-password`](#crow-web-password) | Manage the web-access password (local-only) |
| [`crow web-password clear`](#crow-web-password-clear) | Remove the web-access password |
| [`crow web-password set`](#crow-web-password-set) | Set or change the web-access password |
| [`crow web-password status`](#crow-web-password-status) | Report whether a web-access password is set |
| [`crow webhook`](#crow-webhook) | Post an agent's last reply to Slack, Discord or a bot when it finishes |
| [`crow webhook list`](#crow-webhook-list) | List the webhooks, their last delivery, and the routes |
| [`crow webhook remove`](#crow-webhook-remove) | Remove a webhook |
| [`crow webhook route`](#crow-webhook-route) | Choose the webhook for everything, a workspace, a repo or a session |
| [`crow webhook set`](#crow-webhook-set) | Add a webhook, or replace the one with this name |
| [`crow webhook test`](#crow-webhook-test) | Send a sample message to a webhook |
| [`crow work-on-issue`](#crow-work-on-issue) | Start a session on a ticket |
| [`crow workspace`](#crow-workspace) | Manage workspaces (Settings → Workspaces) |
| [`crow workspace add`](#crow-workspace-add) | Create a workspace |
| [`crow workspace edit`](#crow-workspace-edit) | Change fields on an existing workspace |
| [`crow workspace get`](#crow-workspace-get) | Show one workspace's full configuration |
| [`crow workspace list`](#crow-workspace-list) | List every configured workspace |
| [`crow workspace remove`](#crow-workspace-remove) | Delete a workspace from the configuration |
| [`crow workspace repos`](#crow-workspace-repos) | List the repos cloned in a workspace's folder |

---

## `crow add-link`

Add a link to a session (idempotent for --type pr).

```
crow add-link --session <session> --label <label> --url <url> [--type <type>] [--secondary]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--label` | `<label>` | yes | Link label |
| `--url` | `<url>` | yes | Link URL |
| `--type` | `<type>` | no | Link type: ticket, pr, repo, custom. Default: `custom`. |
| `--secondary` | — | no | A page the session produced or pointed at (dashboard, docs, CI run): shown in the Artifacts strip, never read by automation. Always type custom. |

---

## `crow add-merge-label`

Set the session's PR to Ship and add crow:merge, unless it has ci:full.

```
crow add-merge-label --session <session>
```

The same setting as `crow set-autonomy --session <uuid> ship`, with the label put on the PR right away. Requires a linked PR (attach one with `crow add-link --type pr --url …`) and a provider whose backend supports labels.

The setting is stored even when the auto-merge watcher is off. In that case the response carries an additional `warning` field explaining why nothing will merge; `ok` is still true, because the label did land.

Run inside a session, it is refused for that session's own PR unless the PR is already set to Ship: loosening the setting is the operator's call.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow add-worktree`

Register a worktree for a session.

```
crow add-worktree --session <session> --repo <repo> --path <path> --branch <branch> [--repo-path <repo-path>] [--primary]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--repo` | `<repo>` | yes | Repo name |
| `--path` | `<path>` | yes | Worktree path |
| `--branch` | `<branch>` | yes | Branch name |
| `--repo-path` | `<repo-path>` | no | Main repo path (for git commands) |
| `--primary` | — | no | Mark as primary worktree. The first worktree of a session is primary even without this flag. |

---

## `crow agent-events`

Print an SDK session's runtime events after a cursor.

```
crow agent-events --session <session> [--after <after>] [--limit <limit>]
```

Reads the session's events from crowd's event store, oldest first: those whose `session_seq` is above --after (default 0), up to --limit (default 100, at most 1000) and about 1 MiB. `high_water` is the session's newest `session_seq` and `has_more` says more follow; to read on, pass the last event's `session_seq` as --after.

The store keeps a day of events, and at least the newest 2000 of each session. A cursor older than `pruned_through` gets `snapshot_required: true` and no events: start again from `pruned_through`.

Only sessions that run, or ran, on the SDK runtime have events. A browser follows the same stream live over its /rpc WebSocket.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--after` | `<after>` | no | Print events after this session_seq (default 0) |
| `--limit` | `<limit>` | no | Print at most this many events, 1 to 1000 (default 100) |

---

## `crow agents`

Show and change which coding agent Crow launches.

```
crow agents <list|set|runtime-status|auth-status>
```

Resolution is agentsByKind[<role>] falling back to defaultAgentKind. The four roles are work (coding sessions), review (PR reviews), job (scheduled jobs), and manager (the Manager session).

Only agents whose CLI binary crowd found at startup can be selected — run `crow agents list` for the set. Changes apply within about one board poll; no restart.

The SDK runtime flag (experimental, off by default) decides whether new sessions run their agent in a terminal or on the Agent SDK: --sdk-runtime turns it on or off, --work-runtime picks the runtime for new coding sessions while it is on, --job-runtime the runtime for scheduled job runs, and --manager-runtime the one for new Managers. `crow agents runtime-status` says whether this host can run it, and `crow agents auth-status` which Claude account its sessions run as.

Subcommands: [`list`](#crow-agents-list), [`set`](#crow-agents-set), [`runtime-status`](#crow-agents-runtime-status), [`auth-status`](#crow-agents-auth-status).

---

## `crow agents auth-status`

Show which Claude account Agent SDK sessions run as, and whether it is signed in.

```
crow agents auth-status [--refresh]
```

One row per Claude account: `default` (the login shell's CLAUDE_CONFIG_DIR, or ~/.claude), plus one per distinct CLAUDE_CONFIG_DIR a workspace sets in its sessionEnv. Rows are named after their workspaces, never paths. Each has `signed_in`, `method` (subscription, api_key, bedrock, custom_endpoint or null), `label` (e.g. "Claude Max Subscription"), `email` and plan `usage` (null when unavailable).

crowd runs `claude auth status --json` and asks the Agent SDK runtime's probe for the account; it never reads a credential. Answers are cached for a minute. --refresh checks again now (up to a minute).

To sign in or out, run `claude auth login` / `claude auth logout` (with the account's CLAUDE_CONFIG_DIR), or use Settings → Integrations → Claude Code.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--refresh` | — | no | Check again now instead of answering from the cache |

---

## `crow agents list`

Show known agents, the configured default, and the agent each role resolves to.

```
crow agents list
```

`known` lists every agent Crow ships, each flagged `available` — an agent whose binary wasn't on PATH when crowd started is listed but not selectable, so it reads as "not installed" rather than vanishing. `default_agent_kind` and `by_kind` are what you configured; `effective` is what a new session of each role would get.

`config_readable` is false when config.json exists but could not be decoded — the values shown are then defaults, not your settings.

`sdk_runtime` is the SDK runtime flag: `enabled`, the stored `by_kind`, and `effective`, the runtime (`terminal` or `sdk`) a new session of each role would get. Every role is `terminal` while the flag is off. `continue_after_restart` says whether Crow asks an SDK session's agent to continue a turn its runner's exit cut short, once it resumes the conversation (on unless you turned it off). `prompt_suggestions` says whether an SDK session suggests your next message after each reply (on unless you turned it off).

---

## `crow agents runtime-status`

Show whether this host can run the Agent SDK runtime: the bundle, Node, Claude Code, Codex, OpenCode, Grok Build and Antigravity.

```
crow agents runtime-status [--refresh]
```

`bundle` is the Agent SDK runtime crowd ships: whether it is present, its protocol, the SDK and Claude Code versions it was built with, and the oldest Codex, OpenCode and Antigravity it accepts (`codex_min`, `opencode_min`, `antigravity_min`), and the oldest Grok Build of each major version (`grok_min`). `node`, `claude`, `codex`, `opencode`, `grok` and `antigravity` are what crowd found on this host (versions only, never paths). `harnesses` says which agents this host can start on it, and `ready` is true when the bundle and Node can run at least one. Node must be 18.14.0 or newer, Codex 0.171.0 or newer, OpenCode 2.6.7 or newer, Grok Build 1.0.122 or a newer 1.x, or 2.0.31 or a newer 2.x, and Antigravity 1.6.1 or newer. A Claude Code older than the SDK's version is a warning, not a failure.

`codex_account` is Codex's sign-in (signed_in, signed_out or not_required) and its 5-hour and weekly usage, asked of Codex itself (`account/read`); Crow never reads Codex's credential files. Signed out, run `codex login`.

`opencode_account` is the sign-in of Crow's own OpenCode, which has its own database and shares none of yours: signed_in, environment (only a provider key in an environment variable) or signed_out, and the providers by name. Crow asks OpenCode; it never reads or copies a credential, nor asks for one. `sign_in_command` signs in to Crow's. Signed out, with no model chosen, OpenCode would run a session on a free model it hosts. Crow sends nothing there: each message fails, and says how to sign in or choose a model.

`grok_account` is Grok Build's sign-in: signed_in, environment (no stored sign-in, but an API key) or signed_out. Crow asks Grok itself which sign-ins it has; it never reads or copies its credential file. Signed out, run `grok login`.

`antigravity_account` is Antigravity's sign-in: signed_in or signed_out, which Crow asks with `agy login --status`; it never reads its token. Signed out, run `agy login`.

crowd checks at startup and when config.json changes, and answers from that cache. --refresh checks again now (the `--version` of `claude`, `codex`, `opencode`, `grok` and `agy` can take up to 20 seconds, and the sign-ins up to 15 more, 25 with Antigravity or 35 with Grok Build). Whether a session can start never waits on a sign-in.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--refresh` | — | no | Check again now instead of answering from the cache |

---

## `crow agents set`

Change the default agent, a per-role override, or the SDK runtime flag.

```
crow agents set [--default <default>] [--work <work>] [--review <review>] [--job <job>] [--manager <manager>] [--clear <clear> ...] [--sdk-runtime <sdk-runtime>] [--work-runtime <work-runtime>] [--review-runtime <review-runtime>] [--job-runtime <job-runtime>] [--manager-runtime <manager-runtime>] [--sdk-continue-after-restart <sdk-continue-after-restart>] [--sdk-prompt-suggestions <sdk-prompt-suggestions>] [--opencode-jobs-without-asking <opencode-jobs-without-asking>] [--opencode-managers-without-asking <opencode-managers-without-asking>]
```

Only the flags you pass change; at least one is required.

--sdk-runtime true|false is the global SDK runtime opt-in (experimental, off by default). --work-runtime terminal|sdk is the runtime new coding sessions get while it is on, --review-runtime terminal|sdk the runtime new PR reviews get (a review on the SDK loads none of the pull request's own .claude/ config), --job-runtime terminal|sdk the runtime of scheduled job runs whose job doesn't pick one (`crow job edit --runtime`), and --manager-runtime terminal|sdk the one new Managers (the primary Manager, when it is first created, included) get. Coding sessions, reviews, scheduled jobs and Managers can run on the SDK in this release with Claude Code, Codex or OpenCode, and coding sessions with Grok Build or Antigravity too (all but Claude Code where `crow agents runtime-status` says this host can start them); anything else stays in a terminal. --sdk-continue-after-restart true|false decides whether, after an SDK session's runner exits mid-turn and Crow resumes the conversation, Crow asks the agent to continue the cut turn (on by default; at most 3 times in 5 minutes). Off, the session waits for your next message. --sdk-prompt-suggestions true|false decides whether an SDK session suggests your next message after each reply, shown grayed out in its message box (on by default; each suggestion is a small extra model call). It applies to runners started after the change.

--opencode-jobs-without-asking true|false and --opencode-managers-without-asking true|false let OpenCode's scheduled jobs, or its Managers, on the SDK runtime run every command and edit without asking you (both off by default). OpenCode has no sandbox, so nothing else holds such an agent back. The auto permission mode settings don't turn them on: without one, a job or Manager that needs an approval waits for you in the Inbox. On, new ones start in Auto, and a running one can be put in Auto. Off again, a session in Auto asks from its next turn. Reviews always ask.

--clear <role> removes that role's override so the role falls back to the default; repeat the flag per role. Setting and clearing the same role in one call is rejected.

An agent kind that is not currently available is rejected and nothing is written — run `crow agents list` for the set. Note availability is decided when crowd starts, so a newly installed agent needs a daemon restart before it can be selected.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--default` | `<default>` | no | Agent for sessions with no per-role override |
| `--work` | `<work>` | no | Agent for new coding sessions |
| `--review` | `<review>` | no | Agent for PR-review sessions |
| `--job` | `<job>` | no | Agent for scheduled-job sessions |
| `--manager` | `<manager>` | no | Agent for the Manager session |
| `--clear` | `<clear>` _(repeatable)_ | no | Role whose override to remove, falling back to the default (repeatable). Values: `work`, `review`, `job`, `manager`. |
| `--sdk-runtime` | `<sdk-runtime>` | no | Turn the experimental SDK runtime flag on or off (true\|false) |
| `--work-runtime` | `<work-runtime>` | no | Runtime for new coding sessions while the SDK runtime flag is on. Values: `terminal`, `sdk`. |
| `--review-runtime` | `<review-runtime>` | no | Runtime for new PR reviews while the SDK runtime flag is on. Values: `terminal`, `sdk`. |
| `--job-runtime` | `<job-runtime>` | no | Runtime for scheduled job runs while the SDK runtime flag is on (a job's --runtime overrides it). Values: `terminal`, `sdk`. |
| `--manager-runtime` | `<manager-runtime>` | no | Runtime for new Managers while the SDK runtime flag is on. Values: `terminal`, `sdk`. |
| `--sdk-continue-after-restart` | `<sdk-continue-after-restart>` | no | Continue an SDK session's turn after its runner exits mid-turn (true\|false) |
| `--sdk-prompt-suggestions` | `<sdk-prompt-suggestions>` | no | Suggest your next message after each reply in an SDK session (true\|false) |
| `--opencode-jobs-without-asking` | `<opencode-jobs-without-asking>` | no | Let OpenCode's scheduled jobs on the SDK runtime run everything without asking (true\|false). OpenCode has no sandbox |
| `--opencode-managers-without-asking` | `<opencode-managers-without-asking>` | no | Let OpenCode's Managers on the SDK runtime run everything without asking (true\|false). OpenCode has no sandbox |

---

## `crow answer-question`

Answer the question a session's agent is waiting on.

```
crow answer-question --session <session> [--tool-id <tool-id>] [--request <request>] --answers <answers>
```

--answers is a JSON array with one object per question, in the order asked: {"selected": [0], "other": "…"}, where selected holds 0-based option indices and other holds free text instead of (or, for a multi-select question, as well as) an option. For a session on the SDK runtime the answers go to the agent as data ("delivered": "runtime"); for a terminal session Crow picks them in the agent's picker ("delivered": "picker", or "fallback" when it had to send them as a message). Name the question with --tool-id (the AskUserQuestion tool call) or, on an SDK session, --request (pending_request.id in get-session, or any id in agent_runner.pending_requests when several are open); without either it answers the session's one open question, and fails when there is none or more than one. A question that is no longer pending or live is refused: answer it with crow send instead.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--tool-id` | `<tool-id>` | no | The AskUserQuestion tool call's id |
| `--request` | `<request>` | no | SDK sessions: the question's request id |
| `--answers` | `<answers>` | yes | JSON array, one {"selected":[…],"other":"…"} per question |

---

## `crow approve`

Answer an approval an SDK session's agent is waiting on.

```
crow approve --session <session> [--request <request>] --decision <decision> [--feedback|--message <feedback>] [--answer <answer> ...]
```

For a session on the SDK runtime. --decision accept lets this one tool call run; always also allows calls like it for the rest of the session ("Always allow this session", only where the request offers it; accept-for-session is the same decision); decline refuses it and the turn goes on, with --feedback telling the agent what to do instead; cancel refuses it and stops the turn. --request names it (pending_request.id in get-session, or any id in agent_runner.pending_requests); without it, it answers the session's one open approval, and fails when there is none or several (listing their ids). An MCP server's form is filled in with --answer <question id>=<answer> and --decision accept: a choice by its label, anything else as typed, and the flag again for another field or another choice of a multi-select one; a field left out gets its default, and <question id>= sends it empty. get-session lists a pending form's fields as pending_request.questions (id, question, options, default, required) beside its reason. Refused for terminal sessions and for a request that is no longer pending or live. Prints {session_id, request_id, decision}.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--request` | `<request>` | no | The approval's request id (pending_request.id in get-session) |
| `--decision` | `<decision>` | yes | accept, always, decline or cancel |
| `--feedback`, `--message` | `<feedback>` | no | With --decision decline: what the agent should do instead (--message is the same) |
| `--answer` | `<answer>` _(repeatable)_ | no | With --decision accept: <question id>=<answer> for an MCP server's form (ids in get-session's pending_request.questions), or <question id>= to send it empty; repeat it for more |

---

## `crow attribution`

Print the Crow footer line for a review or an authored artifact.

```
crow attribution --kind <kind> [--session <session>] [--no-model]
```

Prints one line, for example:

```
[🐦‍⬛ Reviewed by Crow via Claude Code · claude-opus-5-5](https://github.com/corveil/crow)
```

--kind review prints the review footer; --kind created prints the footer for issues, PR descriptions and other artifacts Crow wrote.

The model is the session's context.model (see `crow get-session`), read when you run this. Claude Code and Codex sessions report one; other harnesses don't. --session defaults to $CROW_SESSION_ID.

The model is left out when `crow automation set --attribution-model false` is set, when --no-model is passed, when the session is unset or unknown, when the harness reports no model, or when the model id is anything but 1-64 characters of A-Z, a-z, 0-9, '.', '_' and '-'. The footer is still printed and the exit status is 0.

Prints plain text, not JSON.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--kind` | `<kind>` | yes | Which footer to print: review or created. Values: `review`, `created`. |
| `--session` | `<session>` | no | Session UUID (default: $CROW_SESSION_ID) |
| `--no-model` | — | no | Leave the model out of this footer |

---

## `crow automation`

View or change the automation settings.

```
crow automation <get|set>
```

The Settings → Automation toggles: which sessions launch in auto permission mode, whether Crow watches for crow:auto / crow:explore / crow:merge labels, whether it responds to changes-requested reviews and failed checks on your behalf, and whether the backlog brief may start tickets that pass its litmus (auto kick-off).

--jobs-auto-permission-mode is included here so all five permission modes read and write as one group, even though the web UI renders that one under the Jobs tab.

The tab's three board-filter lists are `AppConfig.defaults` fields and are written by `crow defaults set`; `get` echoes them read-only here.

Subcommands: [`get`](#crow-automation-get), [`set`](#crow-automation-set).

---

## `crow automation get`

Show the current automation settings.

```
crow automation get
```

The `defaults` block is echoed read-only for context — write those three lists with `crow defaults set`. Within it, effective_exclude_review_repos is additionally *derived*: the global exclude list unioned with every workspace's own, which is what the review board actually filters on and is not stored anywhere as such.

config_readable is false when config.json exists but could not be decoded — the settings shown are then defaults, not what is on disk.

---

## `crow automation set`

Change the automation settings.

```
crow automation set [--remote-control-enabled <remote-control-enabled>] [--manager-auto-permission-mode <manager-auto-permission-mode>] [--review-auto-permission-mode <review-auto-permission-mode>] [--coder-view-auto-permission-mode <coder-view-auto-permission-mode>] [--jobs-auto-permission-mode <jobs-auto-permission-mode>] [--attribution-trailers <attribution-trailers>] [--attribution-model <attribution-model>] [--auto-create-watcher-enabled <auto-create-watcher-enabled>] [--auto-merge-watcher-enabled <auto-merge-watcher-enabled>] [--review-in-progress-label <review-in-progress-label>] [--respond-to-changes-requested <respond-to-changes-requested>] [--respond-to-failed-checks <respond-to-failed-checks>] [--auto-rebase-and-resolve-conflicts <auto-rebase-and-resolve-conflicts>] [--auto-re-request-review <auto-re-request-review>] [--pr-update-strategy <pr-update-strategy>] [--modernize-after-days <modernize-after-days>] [--auto-compact <auto-compact>] [--auto-compact-min-context-tokens <auto-compact-min-context-tokens>] [--auto-compact-idle-minutes <auto-compact-idle-minutes>] [--auto-kickoff-enabled <auto-kickoff-enabled>] [--auto-kickoff-daily-limit <auto-kickoff-daily-limit>]
```

Only the flags you pass change; at least one is required.

Everything here is live within about one board poll (~60s) — the daemon re-reads config.json rather than holding a snapshot, so no crowd restart is needed. The permission modes and --remote-control-enabled apply to newly launched sessions, and --attribution-trailers to newly created worktrees; running sessions and existing worktrees are untouched. --attribution-model applies to the next `crow attribution` call.

--manager-auto-permission-mode is the one exception: it is baked into the Manager terminal's stored command, so it needs `crow restart-manager` (or an app relaunch) to take effect. A change to it returns "manager_restart_required": true.

--auto-compact sends /compact into idle Claude Code sessions whose context is at least --auto-compact-min-context-tokens, once they have been idle --auto-compact-idle-minutes and while their prompt cache is still warm. Compaction keeps a summary, not the conversation: the agent loses detail. See docs/context-compaction.md.

--modernize-after-days applies while --auto-rebase-and-resolve-conflicts is on. A Crow PR that has gone longer than that without its base's newer commits is not rebased or merged: Crow asks the session's agent once per head to run /crow-catch-up, which decides MODERNIZE, REWORK or CLOSE first. 0 turns the check off. See docs/automation.md.

--auto-kickoff-enabled lets a /crow-backlog-brief round label crow:auto on up to --auto-kickoff-daily-limit tickets in any 24 hours that pass the brief's written litmus. The crow:auto watcher (--auto-create-watcher-enabled) starts their work sessions; while it is off the brief labels nothing. Off by default. See docs/automation.md.

The tab's three board-filter lists (excluded review repos, ignored review labels, excluded ticket repos) are `AppConfig.defaults` fields, so they belong to `crow defaults set` — one writer, one set of semantics. `crow automation get` echoes them read-only for context.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--remote-control-enabled` | `<remote-control-enabled>` | no | Launch new Claude Code sessions with --rc (true or false) |
| `--manager-auto-permission-mode` | `<manager-auto-permission-mode>` | no | Launch the Manager terminal in auto permission mode (true or false) |
| `--review-auto-permission-mode` | `<review-auto-permission-mode>` | no | Launch code-review sessions in auto permission mode (true or false) |
| `--coder-view-auto-permission-mode` | `<coder-view-auto-permission-mode>` | no | Launch new work coder views in auto permission mode (true or false) |
| `--jobs-auto-permission-mode` | `<jobs-auto-permission-mode>` | no | Run scheduled jobs in auto permission mode (true or false) |
| `--attribution-trailers` | `<attribution-trailers>` | no | Add a Crow-Session trailer to commits in new worktrees (true or false) |
| `--attribution-model` | `<attribution-model>` | no | Include the model in Crow footers printed by `crow attribution` (true or false) |
| `--auto-create-watcher-enabled` | `<auto-create-watcher-enabled>` | no | Auto-launch a workspace for crow:auto / crow:explore labeled issues (true or false) |
| `--auto-merge-watcher-enabled` | `<auto-merge-watcher-enabled>` | no | Auto-merge Crow-authored PRs labeled crow:merge (true or false) |
| `--review-in-progress-label` | `<review-in-progress-label>` | no | Set a crow/reviewing commit status on PRs while a Crow review is in progress (true or false) |
| `--respond-to-changes-requested` | `<respond-to-changes-requested>` | no | Type a fix-it instruction into the session on a changes-requested review (true or false) |
| `--respond-to-failed-checks` | `<respond-to-failed-checks>` | no | Type a fix-it instruction into the session when CI checks fail (true or false) |
| `--auto-rebase-and-resolve-conflicts` | `<auto-rebase-and-resolve-conflicts>` | no | Bring behind or conflicting Crow PRs up to date with the base, per --pr-update-strategy, and hand conflicts to the agent (true or false) |
| `--auto-re-request-review` | `<auto-re-request-review>` | no | Re-request review once a changes-requested PR's findings are addressed, or when only a stale approval holds a PR set to Ship (true or false) |
| `--pr-update-strategy` | `<pr-update-strategy>` | no | How behind or conflicting PRs are updated, by auto-rebase and in the conflict prompt: rebase (rebase + force-with-lease, the default; the prompt merges once a PR has a review) or merge (merge the base in and push without force; never rewrites history). A workspace's own setting wins. Values: `rebase`, `merge`. |
| `--modernize-after-days` | `<modernize-after-days>` | no | Days a Crow PR may go without its base's newer commits before auto-rebase stops updating it and asks the agent to run /crow-catch-up (MODERNIZE, REWORK or CLOSE) instead. 0 turns this off (0-365, default 7) |
| `--auto-compact` | `<auto-compact>` | no | Type /compact into large, idle Claude Code sessions before their prompt cache expires. Compaction loses detail (true or false) |
| `--auto-compact-min-context-tokens` | `<auto-compact-min-context-tokens>` | no | Context size, in tokens, that counts as large (10000-10000000) |
| `--auto-compact-idle-minutes` | `<auto-compact-idle-minutes>` | no | Minutes since the session's last model call before it is compacted (1-1440) |
| `--auto-kickoff-enabled` | `<auto-kickoff-enabled>` | no | Let /crow-backlog-brief label crow:auto on tickets that pass its litmus. Needs --auto-create-watcher-enabled to start them (true or false) |
| `--auto-kickoff-daily-limit` | `<auto-kickoff-daily-limit>` | no | Most tickets the brief labels crow:auto in any 24 hours, across every brief (1-25) |

---

## `crow autostart`

Start crowd at login (install/uninstall/status).

```
crow autostart [install|uninstall|status]
```

Subcommands: [`install`](#crow-autostart-install), [`uninstall`](#crow-autostart-uninstall), [`status`](#crow-autostart-status).

Bare `crow autostart` runs `status`.

---

## `crow autostart install`

Register crowd to start at login (idempotent; re-points after an upgrade).

```
crow autostart install [--binary <binary>] [--host <host>] [--port <port>] [--dev-root <dev-root>] [--socket <socket>] [--json]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--binary` | `<binary>` | no | Path to the crowd binary, launched at login as-is (default: next to this crow, then PATH) |
| `--host` | `<host>` | no | Bind host to pass to crowd (default: crowd's own default) |
| `--port` | `<port>` | no | HTTP port to pass to crowd |
| `--dev-root` | `<dev-root>` | no | Development root to pass to crowd |
| `--socket` | `<socket>` | no | Unix socket path to pass to crowd |
| `--json` | — | no | Print the status as JSON |

---

## `crow autostart status`

Report whether crowd is set to start at login, and whether it's running.

```
crow autostart status [--binary <binary>] [--socket <socket>] [--json]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--binary` | `<binary>` | no | Path to the crowd binary to compare against (stale-plist detection) |
| `--socket` | `<socket>` | no | Unix socket to probe for a running crowd (default: the login item's, else the well-known socket) |
| `--json` | — | no | Print the status as JSON |

---

## `crow autostart uninstall`

Remove the login item (leaves a running crowd alone).

```
crow autostart uninstall [--json]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--json` | — | no | Print the status as JSON |

---

## `crow aws`

Wait for an AWS sign-in: Crow notices it and tells the session.

```
crow aws <wait|cancel-wait|check|status>
```

A session whose next steps need AWS says so with crow aws wait, then ends its turn. The Inbox shows what it waits on, with buttons to sign in on this Mac or from a phone. When the profile is signed in to the expected account, wherever that was done, the session gets one message naming the steps it can now run. Nobody has to type that they signed in.

The operator adds each profile once, with the account number it should reach, in Settings → Integrations → AWS. There is no verb for that. Until then Crow runs no AWS command for it.

Crow asks with aws sts get-caller-identity and keeps only the account number and whether it worked. It opens no file under ~/.aws. It asks only while a session waits (when a sign-in is written there, and once a minute), and for crow aws check and crow aws wait.

Subcommands: [`wait`](#crow-aws-wait), [`cancel-wait`](#crow-aws-cancel-wait), [`check`](#crow-aws-check), [`status`](#crow-aws-status).

---

## `crow aws cancel-wait`

Withdraw a session's wait: it no longer needs the sign-in.

```
crow aws cancel-wait --session <session> [--profile <profile>]
```

Without --profile, every wait of the session goes. cancelled lists the profiles it no longer waits on.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--profile` | `<profile>` | no | Only the wait on this AWS profile |

---

## `crow aws check`

Ask now whether an AWS profile is signed in to the expected account.

```
crow aws check --profile <profile>
```

For just before a step that needs AWS. Go on only with signed_in: true. Anything else: crow aws wait. It exits 0 either way.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--profile` | `<profile>` | yes | AWS profile name |

---

## `crow aws status`

List the AWS profiles Crow knows and the sessions that wait on one.

```
crow aws status
```

Reads what Crow has stored and last heard. It runs no AWS command.

---

## `crow aws wait`

Say that a session waits on an AWS profile, and which steps wait.

```
crow aws wait --session <session> --profile <profile> [--step <step> ...]
```

Asks AWS first. With waiting: false the profile is signed in to the expected account, so run the steps now: no message follows. With waiting: true, do what needs no AWS and end the turn: Crow sends the session one message when it can go on, after its turn if it is busy.

state says where the profile stands: signed_in, signed_out, other_account (found_account is the one it reached), not_added (the operator adds it in Settings → Integrations → AWS), no_profile, no_cli, no_answer or failed. message says it in words.

Waiting again on the same profile adds steps to the wait. The wait survives a crowd restart, and ends when the session is completed, archived or deleted.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--profile` | `<profile>` | yes | AWS profile name |
| `--step` | `<step>` _(repeatable)_ | no | A step that waits on the sign-in, in a few words (repeatable) |

---

## `crow backfill`

Reconcile and upload historical on-disk session transcripts.

```
crow backfill <scan|upload>
```

Scans the coding-session transcripts already on disk (Claude Code under ~/.claude/projects, Codex under ~/.codex/sessions, Grok Build under ~/.grok/sessions, Cursor under ~/.cursor/chats, OpenCode in ~/.local/share/opencode/opencode.db and, for sessions on Crow's SDK runtime, ~/.local/share/crow/opencode/crow.db, and Muse Code under ~/.local/share/muse/sessions), reconstructs each one's workspace, repo, and ticket/PR, and uploads the ones you choose to Corveil as session artifacts — so a backfilled session lands in the ontology indistinguishable from a live-captured one.

A reconstructed ticket becomes a link only when the provider confirms it exists; otherwise the session uploads repo-only, and a true orphan uploads attributed but unlinked. Uploads reuse the named workspace's AI gateway for the destination and credential (no AWS credentials on this machine) and are idempotent — re-running never duplicates.

Subcommands: [`scan`](#crow-backfill-scan), [`upload`](#crow-backfill-upload).

---

## `crow backfill scan`

List on-disk sessions with reconstructed metadata and upload status.

```
crow backfill scan [--output <path>]
```

Disk- and git-only (no provider calls), so it's fast over hundreds of sessions. Each row carries the recovered workspace/repo/ticket, a confidence tier (high = repo + ticket, medium = repo only, low = orphan), and its ledger upload status. Ticket links are validated at upload, not here.

The rows go to a JSON file ({"sessions":[...],"summary":{...}}, mode 0600): --output <path>, or by default a new crow-backfill-scan-<timestamp>.json under $TMPDIR. Stdout carries only {summary, rows_file, row_count}, so a large history can't overflow the reply. Filter the rows with jq, e.g. jq '.sessions[] | select(.confidence == "high") | .uid' <rows_file>.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--output` | `<path>` | no | Write the scan's rows to this file (default: a new crow-backfill-scan-<timestamp>.json under $TMPDIR) |

---

## `crow backfill upload`

Upload selected historical sessions (idempotent).

```
crow backfill upload --workspace <workspace> [--session <session> ...] [--all-high-confidence] [--all] [--allow-orphans] [--allow-manager-transcripts]
```

Choose sessions with repeated --session <uid> (UIDs come from `crow backfill scan`), or bulk-select this workspace's history with --all-high-confidence (repo + validated ticket) or --all. Exactly one selection mode is required.

--workspace names the workspace whose AI gateway supplies the upload destination and credential; it must have a gateway configured. Uploads are serial and idempotent, so a re-run only fills gaps.

Two kinds of row are refused (reported as skipped, with a reason) unless you opt in, because neither belongs to the workspace whose gateway would carry it: orphans (low confidence — no repo could be attributed; --allow-orphans) and Manager transcripts (workspace `.crow`; --allow-manager-transcripts). A Manager tagged with a workspace ships its own transcripts through that workspace's gateway as it runs.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | yes | Workspace whose gateway supplies the upload destination + credential |
| `--session` | `<session>` _(repeatable)_ | no | A session UID to upload (repeatable; Claude Code, Codex, Grok Build, Cursor, OpenCode, or Muse Code — UIDs come from `crow backfill scan`). Mutually exclusive with --all/--all-high-confidence. |
| `--all-high-confidence` | — | no | Upload every not-yet-uploaded high-confidence session in this workspace |
| `--all` | — | no | Upload every not-yet-uploaded session in this workspace |
| `--allow-orphans` | — | no | Also upload selected rows no repo could be attributed to (confidence low) |
| `--allow-manager-transcripts` | — | no | Also upload selected Manager transcripts (workspace .crow) under this workspace's gateway |

---

## `crow batch-explore-issues`

Start exploring several tickets in one batch.

```
crow batch-explore-issues [--url <url> ...] [--urls-file <urls-file>]
```

URLs are sent in order: every --url first, then the lines of --urls-file. Malformed URLs are not rejected locally — the daemon drops them into the `rejected` array and starts the rest, so one bad ticket can't block the batch.

crowd runs `crow start-work` for each URL, with no LLM and no Manager, and answers once the start is under way: "route":"start-work" and a status of dispatched or already_dispatching. What came of it goes to the dispatch log (`crow dispatch-log`). A setup that fails opens a Manager to finish it. A batch gets one `results` row per URL; at most three run at once.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` _(repeatable)_ | no | Ticket / issue URL (repeatable) |
| `--urls-file` | `<urls-file>` | no | Read newline-delimited URLs from a file; '-' reads stdin |

---

## `crow batch-work-on-issues`

Start working on several tickets in one batch.

```
crow batch-work-on-issues [--url <url> ...] [--urls-file <urls-file>]
```

URLs are sent in order: every --url first, then the lines of --urls-file. Malformed URLs are not rejected locally — the daemon drops them into the `rejected` array and starts the rest, so one bad ticket can't block the batch.

crowd runs `crow start-work` for each URL, with no LLM and no Manager, and answers once the start is under way: "route":"start-work" and a status of dispatched or already_dispatching. What came of it goes to the dispatch log (`crow dispatch-log`). A setup that fails opens a Manager to finish it. A batch gets one `results` row per URL; at most three run at once.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` _(repeatable)_ | no | Ticket / issue URL (repeatable) |
| `--urls-file` | `<urls-file>` | no | Read newline-delimited URLs from a file; '-' reads stdin |

---

## `crow ci-queue`

Serialize the ci:full suite across session PRs (experimental).

```
crow ci-queue <status|set|hold|release|order|stop|start|let-run|ack|relabel|leave>
```

Experimental and off by default. While on, crowd keeps at most one queued session PR per CI Gate repo carrying ci:full (the holder), strips it from the others, and labels the next ready PR (updated from its base first) when the holder merges, with no agent in the loop. Queued means: an open PR of an active or in-review work session, on that session's branch, carrying crow:merge, in a repo that follows the CI Gate convention. Other PRs are reported, never touched.

Decisions only you can make (a holder lost ci:full, a failure got no fix, a session PR has no crow:merge, a green PR won't merge) arrive as ciQueueDecision notifications, with their buttons on the Merge train page; each button is one of these verbs. Hold, order, let-run and stop choices live in {devRoot}/.claude/ci-queues/{owner}-{name}.json. See docs/ci-queue-controller.md.

Subcommands: [`status`](#crow-ci-queue-status), [`set`](#crow-ci-queue-set), [`hold`](#crow-ci-queue-hold), [`release`](#crow-ci-queue-release), [`order`](#crow-ci-queue-order), [`stop`](#crow-ci-queue-stop), [`start`](#crow-ci-queue-start), [`let-run`](#crow-ci-queue-let-run), [`ack`](#crow-ci-queue-ack), [`relabel`](#crow-ci-queue-relabel), [`leave`](#crow-ci-queue-leave).

---

## `crow ci-queue ack`

Keep waiting on the holder's failed suite for another 45 minutes.

```
crow ci-queue ack --repo <repo> --pr <pr>
```

The "Keep waiting" answer when a failed holder gets no new commit in 45 minutes.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue hold`

Hold a PR: never labeled, and stripped if it carries ci:full.

```
crow ci-queue hold --repo <repo> --pr <pr>
```

The "Skip" answer to a holder whose ci:full was removed or whose failure got no fix: the queue moves on to the next PR.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue leave`

Put a session's PR on Hold: the queue and the rest of Crow leave it alone.

```
crow ci-queue leave --repo <repo> --pr <pr>
```

The same as crow set-autonomy --session <uuid> hold. To queue the PR instead, set it to ship.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue let-run`

Let a PR run outside the queue: ci:full back on, never stripped, never labeled.

```
crow ci-queue let-run --repo <repo> --pr <pr>
```

The rule for a PR you labeled by hand (for early signal before approval): you and the coder sessions share one GitHub identity, so the queue can't tell your label from an approval's. It strips any queued PR that isn't the holder and tells you; let-run is the answer. crow ci-queue release puts it back in the queue.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue order`

Move a PR to the front of its repo's queue.

```
crow ci-queue order --repo <repo> --pr <pr>
```

The rest stay oldest first. The PR runs next once the holder merges, if it's ready.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue relabel`

Re-add ci:full to a PR and make it the holder.

```
crow ci-queue relabel --repo <repo> --pr <pr>
```

The "Re-add" answer when someone removed ci:full from the holder. The queue never re-adds it on its own.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue release`

Release a PR: off hold, back from let-run or merged-by-hand, into the queue.

```
crow ci-queue release --repo <repo> --pr <pr>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |
| `--pr` | `<pr>` | yes | The PR number |

---

## `crow ci-queue set`

Turn the CI queue controller on or off.

```
crow ci-queue set --enabled <enabled>
```

Writes ciQueue.enabled in config.json, the Settings → Experimental toggle. Off stops every queue write at once and leaves each PR as it is (at most one ci:full per repo). No restart needed.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--enabled` | `<enabled>` | yes | Serialize the ci:full suite across session PRs (true or false) |

---

## `crow ci-queue start`

Resume a stopped repo's queue.

```
crow ci-queue start --repo <repo>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |

---

## `crow ci-queue status`

Show each repo's CI queue: holder, order, why PRs aren't ready, open decisions.

```
crow ci-queue status [--repo <repo>]
```

Reads crowd's last pass (every minute, sooner while a PR is being advanced). enabled is the ciQueue.enabled setting; repos is empty while it is off. ignored lists the session PR links the queue doesn't take, with the reason. decisions lists the questions waiting on you, each with the verb that answers it (cli).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | no | Show one repo only (owner/name) |

---

## `crow ci-queue stop`

Stop one repo's queue: no more queue writes there.

```
crow ci-queue stop --repo <repo>
```

Every PR is left as it is. crow ci-queue start resumes it. To stop every repo, use crow ci-queue set --enabled false.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo, as owner/name |

---

## `crow cleanup`

View or change automatic session cleanup.

```
crow cleanup <get|set>
```

Subcommands: [`get`](#crow-cleanup-get), [`set`](#crow-cleanup-set).

---

## `crow cleanup get`

Show the current cleanup settings.

```
crow cleanup get
```

---

## `crow cleanup set`

Change automatic session cleanup.

```
crow cleanup set [--enabled <enabled>] [--retention-hours <retention-hours>]
```

Only the flags you pass change; at least one is required.

Auto-cleanup deletes completed and archived sessions after the retention period, including their worktree and branch. Manager, virtual, and locked sessions are never deleted.

This setting is live: the board poll re-reads it from disk each cycle, so enabling it starts deleting eligible sessions within about a minute. No restart, and no confirmation prompt.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--enabled` | `<enabled>` | no | Enable auto-cleanup (true or false) |
| `--retention-hours` | `<retention-hours>` | no | Hours to keep completed/archived sessions (minimum 1, default 24) |

---

## `crow close-terminal`

Close a terminal tab in a session.

```
crow close-terminal --session <session> --terminal <terminal>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--terminal` | `<terminal>` | yes | Terminal UUID |

---

## `crow complete-session`

Mark a session completed.

```
crow complete-session --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow corveil`

Verify the Corveil CLI binary and manage the Corveil connection.

```
crow corveil <verify|reinstall-skill|connect|status|disconnect|orgs|list-orgs|select-org|deselect-org|detect-gateways|link-gateway>
```

Subcommands: [`verify`](#crow-corveil-verify), [`reinstall-skill`](#crow-corveil-reinstall-skill), [`connect`](#crow-corveil-connect), [`status`](#crow-corveil-status), [`disconnect`](#crow-corveil-disconnect), [`orgs`](#crow-corveil-orgs), [`list-orgs`](#crow-corveil-list-orgs), [`select-org`](#crow-corveil-select-org), [`deselect-org`](#crow-corveil-deselect-org), [`detect-gateways`](#crow-corveil-detect-gateways), [`link-gateway`](#crow-corveil-link-gateway).

---

## `crow corveil connect`

Store or update the Corveil connection (local-only).

```
crow corveil connect [--base-url <base-url>] [--client-id <client-id>] [--user-id <user-id>] [--user-email <user-email>] [--user-name <user-name>] [--access-token <access-token>] [--refresh-token <refresh-token>] [--registration-access-token <registration-access-token>] [--access-token-expires-at <access-token-expires-at>]
```

Writes the OAuth connection Crow uses to reach Corveil — the door the browser Connect flow persists through. Every field is optional; a blank or omitted one keeps whatever is already stored, so a token refresh can update just the access token and its expiry:

```
crow corveil connect --access-token "$AT" --access-token-expires-at 2026-01-01T00:00:00Z
```

The merged connection must have at least a client id and an access token. Tokens passed on the command line are visible to local `ps` and shell history; the browser Connect flow is the primary writer. Local-only: this runs over the Unix socket and is refused for remote web clients, because the tokens are credentials.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--base-url` | `<base-url>` | no | Corveil API base URL |
| `--client-id` | `<client-id>` | no | OAuth client id (from Dynamic Client Registration) |
| `--user-id` | `<user-id>` | no | Connected Corveil user id |
| `--user-email` | `<user-email>` | no | Connected Corveil user email |
| `--user-name` | `<user-name>` | no | Connected Corveil user display name |
| `--access-token` | `<access-token>` | no | OAuth access token (secret) |
| `--refresh-token` | `<refresh-token>` | no | OAuth refresh token (secret) |
| `--registration-access-token` | `<registration-access-token>` | no | RFC 7592 registration access token (secret) |
| `--access-token-expires-at` | `<access-token-expires-at>` | no | Access-token expiry as an ISO-8601 timestamp (e.g. 2026-01-01T00:00:00Z) |

---

## `crow corveil deselect-org`

Revoke a Corveil org's gateway key (local-only).

```
crow corveil deselect-org --org <org>
```

Revokes the org's provisioned gateway key on the Corveil side and removes its local metadata and stored secret. Idempotent — deselecting an org with no key is a no-op. Local-only: it acts with a credential over the Unix socket and is refused for remote web clients.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--org` | `<org>` | yes | Corveil organization id whose key to revoke |

---

## `crow corveil detect-gateways`

Detect manual x-citadel-api-key gateways to link to the connection (local-only).

```
crow corveil detect-gateways
```

Scans the Manager and every workspace gateway for a hand-entered `x-citadel-api-key` header — the legacy way to reach Corveil before the first-class connection — and classifies each:

```
managed   — already equals the connection's key for a provisioned org; nothing to do
linkable  — a plaintext key on the connection's base URL; adopt it with `corveil link-gateway`
manual    — not linkable yet (no connection, an op:// value, or a mismatched base URL); `reason` says why
```

Key material is never printed — only a redacted prefix. Offer to link a `linkable` row with:

```
crow corveil link-gateway --workspace <name> --org <org-id>
crow corveil link-gateway --manager --org <org-id>
```

---

## `crow corveil disconnect`

Clear the Corveil connection (local-only).

```
crow corveil disconnect
```

Removes the stored connection block, so gateway resolution and the log collector stop using it. Revoking the per-org gateway keys on the Corveil side is a separate step (corveil/crow#1121); this clears the local record.

---

## `crow corveil link-gateway`

Adopt a manual gateway's key into the connection as an org's key (local-only).

```
crow corveil link-gateway [--workspace <workspace>] [--manager] --org <org> [--org-name <org-name>]
```

Records the target's existing plaintext `x-citadel-api-key` value as `--org`'s key in the Corveil connection, so the connection now owns it and the org shows as provisioned. Non-disruptive — the running key is unchanged — and offline: the Corveil backend has no key→org lookup, so you name the org. The adopted key is stored with no key id (it was minted by hand); a later `corveil select-org` on that org mints a real managed key.

```
crow corveil link-gateway --workspace MyOrg --org <org-id>
crow corveil link-gateway --manager --org <org-id> --org-name "My Org"
```

Only a gateway on the connection's own base URL is adopted (the key would otherwise be sent to the wrong host), and op:// references are refused. If the org already has a *provisioned* key, retire it with `corveil deselect-org --org <org-id>` first — that revokes it on Corveil — then link. Local-only: it authors a credential into the connection over the Unix socket and is refused for remote web clients.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | no | Workspace whose gateway to link (name or UUID) |
| `--manager` | — | no | Link the Manager gateway instead of a workspace |
| `--org` | `<org>` | yes | Corveil organization id to record the key under |
| `--org-name` | `<org-name>` | no | Org display name to store (optional) |

---

## `crow corveil list-orgs`

List the Corveil orgs you belong to (local-only).

```
crow corveil list-orgs [--refresh]
```

Fetches your Corveil memberships with the connection's OAuth token and prints each org's id, name, role, active flag, and whether it already has a provisioned gateway key. The result is cached briefly; pass `--refresh` to force a re-fetch. This is the list you pick from — `corveil orgs` shows only the orgs already provisioned locally. Local-only: it acts with a credential, so it runs over the Unix socket and is refused for remote web clients.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--refresh` | — | no | Bypass the cache and re-fetch the org list from Corveil. |

---

## `crow corveil orgs`

List the connection's per-org gateway keys (local-only).

```
crow corveil orgs
```

Prints the metadata for each auto-provisioned per-org gateway key — org id and name, key id, display prefix, and mint time — never the key material itself. This is the LOCAL record of what has been provisioned; use `corveil list-orgs` to see every org you could select. Empty until an org is provisioned with `corveil select-org` (corveil/crow#1121).

---

## `crow corveil reinstall-skill`

Reinstall every embedded slash command from the corveil binary.

```
crow corveil reinstall-skill [--path <path>]
```

Re-runs the `corveil skill install` that `crowd` runs at launch, writing every embedded skill the binary ships (`corveil skill list`) into `{devRoot}/.claude/commands/` — one `<skill>.md` per skill. Use it after rebuilding corveil locally to pick up its new embedded skills without restarting the daemon. `skill_path` in the response is that directory.

A run also updates the launch-time corveil warning: succeeding clears it, a per-skill failure replaces it, so there is one answer to "is corveil broken?" rather than a startup one and a button one.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--path` | `<path>` | no | Binary to act on. Defaults to the path in Settings → General → Corveil CLI. |

---

## `crow corveil select-org`

Provision or reuse the gateway key for a Corveil org (local-only).

```
crow corveil select-org --org <org> [--name <name>] [--rotate]
```

Mints exactly one `sk-citadel-…` gateway key for the org, reusing the stored one if the org already has a key — so every workspace bound to the org shares it. The key value is stored as a secret; only its metadata (id, prefix, mint time) is ever printed. Pass `--rotate` to force a fresh key (the old one is revoked). The org name is taken from `--name` if given, else looked up from your memberships. Local-only: it mints a credential over the Unix socket and is refused for remote web clients.

```
crow corveil select-org --org <org-id>
crow corveil select-org --org <org-id> --rotate
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--org` | `<org>` | yes | Corveil organization id to provision a key for |
| `--name` | `<name>` | no | Org display name to store (looked up if omitted) |
| `--rotate` | — | no | Revoke the existing key and mint a fresh one. |

---

## `crow corveil status`

Show the Corveil connection state (local-only).

```
crow corveil status
```

Reports whether a connection exists and its non-secret fields — base URL, client id, connected user, org count, access-token expiry, and presence booleans for the tokens. It never prints a token value.

---

## `crow corveil verify`

Run `corveil --version` and report what came back.

```
crow corveil verify [--path <path>]
```

Prints `{"ok": true|false, "message": "…", "path": "…"}`. Branch on `ok`, not on the exit code — a corveil that is missing, not executable, exits non-zero, or hangs past 5s is a successful *report* of a broken binary.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--path` | `<path>` | no | Binary to act on. Defaults to the path in Settings → General → Corveil CLI. |

---

## `crow create-manager`

Create an additional Manager session.

```
crow create-manager [--agent <agent>] [--runtime <terminal|sdk>] [--workspace <workspace>] [--name <name>] [--prompt <prompt>] [--prompt-file <prompt-file>] [--host <machine|auto>] [--model <model>] [--effort <effort>] [--permission-mode <plan|default|acceptEdits|auto>]
```

--workspace tags the new Manager with a workspace for its whole life: it launches with that workspace's AI gateway (and with none when the workspace has none; it never uses the Manager gateway), ships its transcripts when the workspace has session-log upload on, and starts with the workspace's provider, repos and custom instructions. Every extra Manager needs one. Omitted, it comes from the tagged Manager this runs in ($CROW_SESSION_ID), then `defaults.managerWorkspace` (`crow defaults set --manager-workspace`); if neither resolves, the command fails rather than guess. The tag cannot be changed later, and the primary Manager is never tagged.

--prompt / --prompt-file hand the new Manager a brief in the same call: the text is written to a brief file and passed to the agent as its first prompt on launch (argv, nothing pasted), after the workspace brief. --prompt-file - reads stdin. The response's `seeded` says whether it rode the launch. --name names the Manager at creation (same rules as rename-session), so it never comes up as "Manager N" and skips the Manager context's rename step.

--runtime terminal|sdk picks how the Manager's agent runs; omitted, it is the configured runtime for new Managers (`crow agents set --manager-runtime`). sdk needs the SDK runtime on (`crow agents set --sdk-runtime true`) and Claude Code, Codex or OpenCode (the last two where this host can start them on the SDK); an explicit sdk the Manager can't use is refused, and no Manager is created. An SDK Manager has no terminal: it opens in the session view, its prompt is its first message, and `seeded` says whether the agent acknowledged it. --model, --effort and --permission-mode pick how it runs, need the SDK runtime and go only to a Manager on this machine; `crow start-options` lists what each agent takes.

--host (the machines.picker trial) picks the machine it runs on: this (here, as without it), another of your machines by id or label, or auto for the least-loaded one that can take it (crow machines list --workspace shows the scores). Another machine gets it through Corveil dispatch, pinned to it, and must have taken dispatch for the workspace (crow machine dispatch enable there); it needs --prompt (up to 16 KB), which becomes its first message, and it names and runs the Manager by its own defaults. Automatic never picks a machine whose opt-in Corveil doesn't report; picked by hand, the reply's warning says so. The reply then has dispatched, run_id and host (crow dispatch-status <run_id> follows it). Every pick is logged (crow machines picks). Local-only for another machine or auto.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--agent` | `<agent>` | no | Coding agent kind (claude-code, cursor, codex, opencode, antigravity, grok, muse); default agent when omitted |
| `--runtime` | `<terminal\|sdk>` | no | How the Manager's agent runs: terminal or sdk. Defaults to the configured runtime for new Managers. |
| `--workspace` | `<workspace>` | no | Workspace to tag the Manager with (name or UUID); when omitted, the calling Manager's workspace, then defaults.managerWorkspace |
| `--name` | `<name>` | no | Session name (same rules as rename-session); the lowest unused "Manager N" when omitted |
| `--prompt` | `<prompt>` | no | First prompt for the new Manager, passed as argv on launch |
| `--prompt-file` | `<prompt-file>` | no | Read the first prompt from a file ('-' for stdin) |
| `--host` | `<machine\|auto>` | no | The machine it runs on: this, a machine id or label, or auto (machines.picker trial) |
| `--model` | `<model>` | no | The SDK session's model |
| `--effort` | `<effort>` | no | The SDK session's effort level |
| `--permission-mode` | `<plan\|default\|acceptEdits\|auto>` | no | The SDK session's permission mode |

---

## `crow defaults`

View or change workspace and automation defaults.

```
crow defaults <get|set>
```

These are the `defaults` block of config.json: the forge provider and CLI used for new workspaces, the branch prefix for new session branches, the repo/label lists that filter the review and ticket boards, and the binary path overrides. --corveil-auto-update downloads the host-platform CLI from corveil/corveil-releases (on by default). When on, Crow owns binaries[corveil]; pass false to keep a source-build path.

Subcommands: [`get`](#crow-defaults-get), [`set`](#crow-defaults-set).

---

## `crow defaults get`

Show the current workspace and automation defaults.

```
crow defaults get
```

Echoes the whole defaults block, including `exclude_dirs` and `mirror_claude_mcp_to_codex`, which `set` does not write — neither has a Settings UI either, and omitting them would make this a worse answer to "what is my config?".

`config_readable` is false when config.json exists but could not be decoded: the values shown are then the built-in defaults rather than yours, which matters when you are working out why a filter isn't firing.

---

## `crow defaults set`

Change workspace and automation defaults.

```
crow defaults set [--provider <provider>] [--cli <cli>] [--branch-prefix <branch-prefix>] [--binary <binary> ...] [--corveil-auto-update <corveil-auto-update>] [--corveil-version <corveil-version>] [--manager-workspace <manager-workspace>] [--max-live-children <max-live-children>] [--child-notice-minutes <child-notice-minutes>] [--add-exclude-review-repo <add-exclude-review-repo> ...] [--remove-exclude-review-repo <remove-exclude-review-repo> ...] [--clear-exclude-review-repos] [--add-exclude-ticket-repo <add-exclude-ticket-repo> ...] [--remove-exclude-ticket-repo <remove-exclude-ticket-repo> ...] [--clear-exclude-ticket-repos] [--add-ignore-review-label <add-ignore-review-label> ...] [--remove-ignore-review-label <remove-ignore-review-label> ...] [--clear-ignore-review-labels]
```

Only the flags you pass change; at least one is required.

Most of these are live. The provider and CLI are re-read on each repo scan, the board lists are re-read on each board poll (about a minute), and the branch prefix is read when a workspace is created. --binary is the exception: agent binary discovery and the .claude/bin symlinks are both set up at startup, so a change there returns "restart_required" and needs a crowd restart — including when you remove one, since the stale symlink keeps shadowing PATH until then.

--provider and --cli are stored independently and neither implies the other, matching how GitManager reads them; setting only one warns if the resulting pair is crossed. --corveil-auto-update is live and on by default: Crow downloads from corveil/corveil-releases, verifies checksums, and hot-swaps the symlink. When it is on, Crow owns binaries[corveil] (a previous source-build path is adopted, not skipped). Pass false to leave an operator path, including out/, alone.

--manager-workspace is the workspace `crow create-manager` tags a new extra Manager with when it names none, and the one the web's New starts on. Every extra Manager needs a workspace, so with this unset, `create-manager` without --workspace fails. It is stored by name, follows a workspace rename, is cleared when that workspace is removed, and never applies to the primary Manager; pass '' to clear it.

--max-live-children is how many live children (not completed or archived) one session may have at once through `crow spawn-child` (crow#1823): 1 to 50, default 5. The next spawn is refused and lists the live ones. Other sessions that record it as parent, such as a Manager's tickets, don't count.

--child-notice-minutes is the fewest minutes between two lines about one child in its parent's child notices (crow#1831): 1 to 1440, default 10. Newer news from that child waits for the next notice after it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--provider` | `<provider>` | no | Forge for new workspaces (github or gitlab) |
| `--cli` | `<cli>` | no | Forge CLI for new workspaces (gh or glab) |
| `--branch-prefix` | `<branch-prefix>` | no | Prefix for new session branches, e.g. 'feature/' (empty for none) |
| `--binary` | `<binary>` _(repeatable)_ | no | Binary path override as NAME=PATH, e.g. corveil=/opt/corveil/bin/corveil; NAME= removes it (repeatable) |
| `--corveil-auto-update` | `<corveil-auto-update>` | no | Download and link the host-platform corveil CLI from corveil/corveil-releases (true or false; default true) |
| `--corveil-version` | `<corveil-version>` | no | corveil-releases tag to keep linked: 'latest' or a pin like v0.4.32 |
| `--manager-workspace` | `<manager-workspace>` | no | Workspace new extra Managers are tagged with when create-manager names none (name or UUID; '' clears) |
| `--max-live-children` | `<max-live-children>` | no | Live children one session may have at once through spawn-child (1-50; default 5) |
| `--child-notice-minutes` | `<child-notice-minutes>` | no | Fewest minutes between two lines about one child in its parent's notices (1-1440; default 10) |
| `--add-exclude-review-repo` | `<add-exclude-review-repo>` _(repeatable)_ | no | Repo to hide from the review board; supports one wildcard, e.g. 'owner/*' (repeatable) |
| `--remove-exclude-review-repo` | `<remove-exclude-review-repo>` _(repeatable)_ | no | Repo to stop hiding from the review board (repeatable) |
| `--clear-exclude-review-repos` | — | no | Empty the review-board repo exclusions |
| `--add-exclude-ticket-repo` | `<add-exclude-ticket-repo>` _(repeatable)_ | no | Repo to hide from the ticket board; supports one wildcard (repeatable) |
| `--remove-exclude-ticket-repo` | `<remove-exclude-ticket-repo>` _(repeatable)_ | no | Repo to stop hiding from the ticket board (repeatable) |
| `--clear-exclude-ticket-repos` | — | no | Empty the ticket-board repo exclusions |
| `--add-ignore-review-label` | `<add-ignore-review-label>` _(repeatable)_ | no | PR label that hides a review from the board; exact match, no wildcards (repeatable) |
| `--remove-ignore-review-label` | `<remove-ignore-review-label>` _(repeatable)_ | no | PR label to stop ignoring (repeatable) |
| `--clear-ignore-review-labels` | — | no | Empty the ignored review labels |

---

## `crow delete-session`

Delete a session.

```
crow delete-session --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow dispatch`

Send a session to another of your machines through Corveil.

```
crow dispatch [--host <host>] --workspace <workspace> [--url <url>] [--prompt <prompt>] [--repo <repo>] [--mode <mode>] [--agent <agent>] [--autonomy <autonomy>] [--expires-in <expires-in>] [--no-wait] [--wait-seconds <wait-seconds>]
```

Queues a crow-session run in Corveil for the machine --host names (its machine id or label, or auto for any of your machines that has the workspace and is online), then waits for that machine to start it and prints the session id. With the machines.picker trial on, auto runs the picker (crow machines list --workspace --mode work shows the scores): the run is pinned to the best machine that can take it and has confirmed it takes dispatch (this one only if its own dispatch policy would take the run as sent). When the best one is a machine whose opt-in Corveil doesn't report, or such a machine sends no load sample and so might be the best, the run isn't pinned: it is left to Corveil's routing, as with the trial off (routing: corveil, best_unconfirmed and a warning name the machine passed over). When none fits, the error says why each was skipped and nothing is sent. --url takes an issue (work, explore) or a pull request (review); --prompt starts a Manager, or with --repo a ticketless work session on that repo (the receiving machine needs the SDK runtime on for work sessions). --mode defaults from the URL. --autonomy (ship, ask or hold) is for work sessions; a setting the machine couldn't put in force comes back as output.autonomy_error, and a session whose agent didn't start or a Manager that didn't get its prompt as output.start_warning, both printed as a warning. The run goes only through --workspace's own Corveil gateway, so the workspace must be configured here. The receiving machine checks the run against its own allowlist (crow machine dispatch enable). Local-only.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--host` | `<host>` | no | Machine id or label, or auto. Default: `auto`. |
| `--workspace` | `<workspace>` | yes | The workspace the session runs in |
| `--url` | `<url>` | no | An issue or pull request URL |
| `--prompt` | `<prompt>` | no | A Manager's first message |
| `--repo` | `<repo>` | no | The repository a prompt is for (owner/repo) |
| `--mode` | `<mode>` | no | work, explore, review or manager |
| `--agent` | `<agent>` | no | The agent kind (manager runs only) |
| `--autonomy` | `<autonomy>` | no | The merge setting of a work session: ship, ask or hold |
| `--expires-in` | `<expires-in>` | no | How long the run may wait: seconds or a duration (24h) |
| `--no-wait` | — | no | Print the queued run and return without waiting |
| `--wait-seconds` | `<wait-seconds>` | no | How long to wait for the session (default 900). Default: `900`. |

---

## `crow dispatch-log`

List recent starts from ticket links, newest first.

```
crow dispatch-log [--limit <limit>]
```

Each entry is one URL that New, the board, crow:auto / crow:explore, Scratch or MCP sent through start-work: url, at, origin, explore, status (ok or error), session_id and session_name when it worked, step and message when it didn't, and fallback_session_id / fallback_session_name (or no_fallback_reason) for the fallback Manager a failure was handed to, and cloned_path, the clone start-work made when the repo had none. crowd keeps the last 200 in ~/.local/share/crow/dispatch-log.json, across restarts.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--limit` | `<limit>` | no | At most this many entries (default all, up to 200) |

---

## `crow dispatch-status`

Show a dispatched run's state, and its session once started.

```
crow dispatch-status <run-id>
```

Prints {run_id, status, output, error, worker_id, expires_at, base_url}. output carries session_id, machine_uid and session_name once the machine started it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<run-id>` | yes | The run id crow dispatch printed |

---

## `crow edit-link`

Edit a link's label, URL, type, pin or visibility in place.

```
crow edit-link --session <session> [--id <id>] [--url <url>] [--label <label>] [--new-url <new-url>] [--type <type>] [--pinned <pinned>] [--hidden <hidden>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--id` | `<id>` | no | Link ID (from list-links) |
| `--url` | `<url>` | no | Current link URL to match (alternative to --id) |
| `--label` | `<label>` | no | New label |
| `--new-url` | `<new-url>` | no | New URL |
| `--type` | `<type>` | no | New link type: ticket, pr, repo, custom |
| `--pinned` | `<pinned>` | no | Pin a secondary link to the front of the Artifacts strip: true or false |
| `--hidden` | `<hidden>` | no | Hide a secondary link from the Artifacts strip (it is kept, so it isn't captured again): true or false |

---

## `crow explore-issue`

Start exploring a ticket (read-only).

```
crow explore-issue --url <url>
```

crowd runs `crow start-work` for each URL, with no LLM and no Manager, and answers once the start is under way: "route":"start-work" and a status of dispatched or already_dispatching. What came of it goes to the dispatch log (`crow dispatch-log`). A setup that fails opens a Manager to finish it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | Ticket / issue URL |

---

## `crow find-session`

Find the Crow session that ran an agent conversation, or that a request key created.

```
crow find-session [--agent-session <agent-session>] [--request-key <uuid>]
```

--agent-session takes the agent's own conversation id (a Claude Code session id, a Codex thread id, a Cursor chat id, …): the full id, a unique prefix of at least 4 characters, or a transcript path such as ~/.claude/projects/<dir>/<id>.jsonl. Prints {session_id, name, status, kind, agent_kind, conversation}. Fails when nothing matches or the prefix matches more than one conversation.

--request-key takes the key a crow new-session was given and prints {request_key, session_id, name}, the last two null when no session has it. Exits 75 when crowd didn't answer.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--agent-session` | `<agent-session>` | no | Agent conversation id, unique prefix, or transcript path |
| `--request-key` | `<uuid>` | no | The key crow new-session was given |

---

## `crow flag`

Trial flags: one-week trials with an owner, a metric and a keep-or-kill verdict.

```
crow flag <list|on|off|clear|verdict>
```

Each trial flag is defined in Crow's code, with an owner (a GitHub handle), the metric the trial reports against, and a scope: global, or perSession (sessions can override it). crow flag on starts a trial (7 days unless --days says otherwise). Past its expiry with no verdict the flag stays on and shows as needs_verdict here, in Settings → Experimental → Trials and on the control room. crow flag verdict records keep (leave it on) or kill (turn it off); either one means a follow-up that deletes the flag. An unknown key is refused with the list of known keys. See docs/trial-flags.md.

Subcommands: [`list`](#crow-flag-list), [`on`](#crow-flag-on), [`off`](#crow-flag-off), [`clear`](#crow-flag-clear), [`verdict`](#crow-flag-verdict).

---

## `crow flag clear`

Remove one session's override, so it follows the global state again.

```
crow flag clear <key> --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<key>` | yes | The flag's key (crow flag list) |
| `--session` | `<session>` | yes | The session whose override to remove (session UUID) |

---

## `crow flag list`

List every trial flag: owner, metric, scope, state, dates, days left, verdict.

```
crow flag list
```

state is off, on, needs_verdict (past expiry with no verdict: still on), kept or killed. started_at and expires_at are null while off. days_left is whole days to expiry, 0 once past. waiting is true when the flag needs a person: it needs a verdict, or expires within 2 days. overrides lists the sessions that override a perSession flag. earlier_verdicts lists the verdicts on earlier trials that crow flag on or off replaced, oldest first: they never change whether the flag is on, and the control room still records them in Corveil.

---

## `crow flag off`

Turn a flag off and end its trial, or turn it off for one session.

```
crow flag off <key> [--session <session>]
```

Without --session: off for every session that doesn't override it, and the trial ends; a verdict already given moves to earlier_verdicts. To end a trial with a record, use crow flag verdict <key> kill instead. With --session: that session overrides a perSession flag to off until crow flag clear.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<key>` | yes | The flag's key (crow flag list) |
| `--session` | `<session>` | no | Turn it off for this session only (session UUID) |

---

## `crow flag on`

Start or restart a trial, or turn a flag on for one session.

```
crow flag on <key> [--days <days>] [--session <session>]
```

Without --session: starts a trial now, for 7 days unless --days says otherwise (1 to 30). On a flag that already ran, this is a new trial with no verdict; a verdict the last trial had moves to earlier_verdicts. With --session: that session overrides a perSession flag to on, whatever the global state, until crow flag clear. A killed flag can't be turned on in a session.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<key>` | yes | The flag's key, such as ci.fullChip (crow flag list) |
| `--days` | `<days>` | no | How long the trial runs, in days (1 to 30, default 7) |
| `--session` | `<session>` | no | Turn it on for this session only (session UUID) |

---

## `crow flag verdict`

Record a trial's verdict: keep (leave it on) or kill (turn it off).

```
crow flag verdict <key> <verdict> [--note <note>] [--by <by>]
```

The flag must have a trial (crow flag on). A later verdict on the same trial replaces this one. --by defaults to the connected Corveil user's name, else this machine's user. /crow-control-room copies each verdict into Corveil as a Decision.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<key>` | yes | The flag's key (crow flag list) |
| _(positional)_ | `<verdict>` | yes | keep or kill. Values: `keep`, `kill`. |
| `--note` | `<note>` | no | Why, in a sentence or two (recorded with the verdict) |
| `--by` | `<by>` | no | Who decided, as a display name (default: the Corveil user, else you) |

---

## `crow gateway`

Manage AI gateways (local-only).

```
crow gateway <get|set|clear>
```

Subcommands: [`get`](#crow-gateway-get), [`set`](#crow-gateway-set), [`clear`](#crow-gateway-clear).

---

## `crow gateway clear`

Remove a gateway.

```
crow gateway clear [--manager] [--workspace <workspace>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--manager` | — | no | Target the Manager AI gateway |
| `--workspace` | `<workspace>` | no | Target a workspace's AI gateway (workspace name or UUID) |

---

## `crow gateway get`

Show a gateway's base URL and header names.

```
crow gateway get [--manager] [--workspace <workspace>] [--reveal]
```

Header values are blanked by default so the output is safe to share. Pass --reveal to print the stored values (which may be op:// references rather than the secrets themselves).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--manager` | — | no | Target the Manager AI gateway |
| `--workspace` | `<workspace>` | no | Target a workspace's AI gateway (workspace name or UUID) |
| `--reveal` | — | no | Print header values instead of blanking them |

---

## `crow gateway set`

Set a gateway's base URL and headers.

```
crow gateway set [--manager] [--workspace <workspace>] --base-url <base-url> [--header <header> ...] [--codex-upstream <codex-upstream>]
```

Replaces the whole gateway: --base-url and at least one --header are both required (a gateway needs both, or neither). A --header with a blank value keeps the secret already stored under that name, so the base URL can be changed without restating credentials:

```
crow gateway set --manager --base-url https://gw.example.com --header "X-Api-Key:"
```

Header values may be op:// 1Password references, resolved at agent launch so the secret never rests in config.json.

--codex-upstream opts Codex launches into the same gateway (CROW-1407). The gateway must carry an x-citadel-api-key header; Codex keeps its own sign-in and sends the key as X-Corveil-Key. `auto` picks chatgpt_codex or openai_api from how Codex is signed in; `off` stops routing Codex. Omitted, the stored setting is kept (Codex is not routed by default):

```
crow gateway set --workspace corveil --base-url https://corveil.io \
--header "x-citadel-api-key:" --codex-upstream auto
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--manager` | — | no | Target the Manager AI gateway |
| `--workspace` | `<workspace>` | no | Target a workspace's AI gateway (workspace name or UUID) |
| `--base-url` | `<base-url>` | yes | Gateway base URL |
| `--header` | `<header>` _(repeatable)_ | no | Header as 'Name: Value' (repeatable) |
| `--codex-upstream` | `<codex-upstream>` | no | Route Codex through this gateway: auto \| chatgpt_codex \| openai_api \| off (omit to keep) |

---

## `crow generate-docs`

Regenerate the generated CLI reference from ArgumentParser metadata.

**Hidden** — not listed in `crow --help`.

```
crow generate-docs [--output <output>] [--check]
```

Writes every subcommand and flag the binary accepts to docs/cli.md. Run it after adding or changing a command; `make docs` does exactly this. Use --check in a script to assert the committed file is current without writing anything — it exits non-zero when the file is stale or missing.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--output` | `<output>` | no | Path to write (default: docs/cli.md, relative to the current directory) |
| `--check` | — | no | Verify the file on disk instead of writing it; exits non-zero when stale |

---

## `crow get-agent-options`

Show the model, effort and permission mode an SDK session runs with.

```
crow get-agent-options --session <session>
```

Also lists what it can change to: "models" (each with its effort levels and whether it has Auto mode), "effort_levels" for the current model, and "permission_modes". The models are the ones this session's Claude Code offers ("catalog": "live"), read from its runner: reading never starts the session's Claude Code. Until this session's list is known, another session's is shown ("cached"); with neither the list is empty ("none"). "model_default" and "effort_default" are true when none was chosen: "model" and "effort" are then the defaults in effect, null when not known. "auto_per_model" is false when Auto doesn't depend on the model (Codex, whose Auto is its own reviewer). "context_window" is the current model's window in tokens.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow get-merge-numbers`

Print what each merge costs, and the last eval results, as JSON.

```
crow get-merge-numbers [--repo <repo>]
```

pipeline: per repo and UTC day for 30 days, full suites and branch updates per merged PR, unasked suites on held PRs, minutes from Ship to merge, and minutes spent waiting for a person, with targets and each repo's own normal. evals: per suite, its last run on this machine, or a null last and the command that runs it. A number that can't be given is null. Reading never starts an eval.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | no | Only this repo, as owner/name |

---

## `crow get-scorecard`

Print the efficiency scorecard as JSON.

```
crow get-scorecard
```

Grade, weekly rollups, baseline medians, and per-session rows. Grading runs daemon-side so the CLI, web, and desktop can never drift. With telemetry off the result is an empty shell — check telemetryEnabled and snapshotCount. All timestamps are epoch milliseconds.

---

## `crow get-session`

Get session details.

```
crow get-session --session <session>
```

Prints the session as JSON: its status, agent, ticket and timestamps, and whether its agent takes input (agent_state, last_prompt_at, agent_terminal_id). A session on the SDK runtime also carries its runtime fields (pending_request, doing_now, background_tasks, ...). docs/cli-reference.md describes every field.

parent_session_id is the session that spawned this one, or null. crowd records it once at creation: the session whose $CROW_SESSION_ID new-session, create-manager, start-review, start-work or todo explore|ticket sent as from_session, or the session crow mcp serve runs in for an MCP spawn, when that session exists. The web UI, token and OAuth MCP callers, and crowd's own automations record none. It never changes afterwards, and stays when the parent is deleted.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow get-state`

Print the daemon's full render-state snapshot as JSON.

```
crow get-state
```

Sessions, terminals, worktrees, links, PR status, review requests, assigned issues, and config (credentials stripped). This is the whole snapshot in one call and it is large — prefer list-sessions / get-session / list-links when you want one slice.

---

## `crow handoff-agent`

Switch a session to a different coding agent (e.g. when credits run out).

```
crow handoff-agent --session <session> --agent <agent> [--note <note>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--agent` | `<agent>` | yes | Target agent kind (claude-code, cursor, codex, opencode, grok, antigravity, muse) |
| `--note` | `<note>` | no | Optional note for the incoming agent about where to resume |

---

## `crow hook-event`

Forward an agent hook event to the app (reads JSON from stdin).

```
crow hook-event [--session <session>] --event <event> [--agent <agent>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | no | Session UUID (omit to resolve from payload cwd) |
| `--event` | `<event>` | yes | Event name (e.g., Stop, Notification, PreToolUse) |
| `--agent` | `<agent>` | no | Agent kind (e.g., claude-code, codex). Defaults to the session's stored agent. |

---

## `crow inbox`

Put away Inbox cards that have nothing to answer.

```
crow inbox <dismiss>
```

The Inbox lists every session that needs you, and a few things that are no session. This is for those. Set a session aside with crow snooze-session, and decline a second PR with crow pr-offer dismiss.

Subcommands: [`dismiss`](#crow-inbox-dismiss).

---

## `crow inbox dismiss`

Dismiss a merge alert, a failing job or an unreadable release from the Inbox.

```
crow inbox dismiss --kind <kind> --id <id>
```

Hides what the card says now, in every browser. It comes back only for something new: another alert on the repo, a job that succeeded and then kept failing again, or another reason the record can't be read. Dismissing fixes nothing: the Scorecard still shows the alert and the job still runs. dismissed is false when there is no such card.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--kind` | `<kind>` | yes | What the card is about: merge_alert, failing_job or release. Values: `merge_alert`, `failing_job`, `release`. |
| `--id` | `<id>` | yes | Which one: the repo (owner/name), the job's UUID or the release's id |

---

## `crow interrupt`

Stop an SDK session's running turn.

```
crow interrupt --session <session> [--force] [--with-children]
```

For a session on the SDK runtime. Asks the agent to stop its turn, then waits (polling get-session) up to 20 seconds for it to stop working, and prints "stopped". If it still runs, it says so and exits non-zero: use --force, which kills the agent's process group at once (the runner stays, and the next message starts it again). Interrupting a session with no turn running does nothing and exits 0. --force kills the agent whenever a runner is attached, turn or no turn: it is the way out when the agent is stuck whatever state it reports. --with-children also stops the running turn of each of the session's live children, the sessions crow spawn-child started from it, and lists them under children; it waits for the session itself only. Without it, only the session stops.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--force` | — | no | Kill the agent's process group now instead of asking it to stop |
| `--with-children` | — | no | Also stop the running turns of the session's live children |

---

## `crow job`

Manage scheduled jobs.

```
crow job <list|get|add|edit|enable|disable|run|delete|duplicate|share|unshare|shared-repo>
```

Subcommands: [`list`](#crow-job-list), [`get`](#crow-job-get), [`add`](#crow-job-add), [`edit`](#crow-job-edit), [`enable`](#crow-job-enable), [`disable`](#crow-job-disable), [`run`](#crow-job-run), [`delete`](#crow-job-delete), [`duplicate`](#crow-job-duplicate), [`share`](#crow-job-share), [`unshare`](#crow-job-unshare), [`shared-repo`](#crow-job-shared-repo).

---

## `crow job add`

Create a job.

```
crow job add --name <name> [--workspace <workspace>] [--repo <repo>] [--manager <manager>] [--new-manager] [--prompt <prompt> ...] [--prompt-file <prompt-file> ...] [--interval-seconds <interval-seconds>] [--daily-at <daily-at>] [--weekdays <weekdays>] [--disabled] [--shared] [--time-zone <time-zone>] [--runtime <runtime>]
```

A job runs in a repo (--workspace and --repo: each run makes a fresh worktree and session) or in a Manager (--manager: no repo, no worktree). --manager takes a Manager's session id, which gets the prompts once it is idle (a scheduled run waits for a busy Manager, then skips; if the Manager no longer exists, the run opens another in its workspace and the job uses that one from then on), or a workspace name, which opens a fresh Manager there each run. --new-manager --workspace W says the latter outright. Those Managers stay open until you close them, so give such a job a schedule measured in hours or days.

Prompts are sent in order: every --prompt first, then the contents of every --prompt-file. Exactly one schedule is required: --interval-seconds or --daily-at HH:MM (optionally restricted with --weekdays). --shared publishes the job to the shared jobs repo (`crow job shared-repo set`) instead of this machine's config: every machine that uses the repo sees it, and one of them fires it per period. A shared job runs in a repo or in a fresh Manager, never in an existing Manager, which is one machine's. A shared fresh-Manager run gets $CROW_JOB_STATE_DIR: Crow restores it from the shared repo before the first prompt and saves it back when the run ends, so the next run, on either machine, starts from it (1 MiB a file, 4 MiB in all; no symlinks).

--runtime terminal|sdk|default picks where a repo job's runs run their agent. sdk runs each prompt as one turn on the Agent SDK runtime, the next one sent once the last one finished. A run uses it only while the SDK runtime flag is on (`crow agents set --sdk-runtime true`) and the job agent is Claude Code; otherwise it runs in a terminal. default (the default) follows `crow agents set --job-runtime`. A Manager job runs on its Manager's runtime, so it takes no sdk; terminal keeps the fresh Managers it opens off the SDK (else `crow agents set --manager-runtime`).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--name` | `<name>` | yes | Job name (must be unique) |
| `--workspace` | `<workspace>` | no | Workspace name (folder under the dev root); with --repo |
| `--repo` | `<repo>` | no | Repository slug (owner/repo); with --workspace |
| `--manager` | `<manager>` | no | Run in a Manager instead of a repo: a Manager session id, or a workspace name for a fresh Manager each run |
| `--new-manager` | — | no | Run in a fresh Manager tagged with --workspace each run (no repo) |
| `--prompt` | `<prompt>` _(repeatable)_ | no | Prompt text (repeatable; sent in order) |
| `--prompt-file` | `<prompt-file>` _(repeatable)_ | no | Read a prompt from a file; '-' reads stdin (repeatable) |
| `--interval-seconds` | `<interval-seconds>` | no | Run every N seconds |
| `--daily-at` | `<daily-at>` | no | Run daily at HH:MM (24-hour, local time) |
| `--weekdays` | `<weekdays>` | no | Comma-separated weekdays for --daily-at (sun,mon,… or 1-7); omit for every day |
| `--disabled` | — | no | Create the job disabled |
| `--shared` | — | no | Publish to the shared jobs repo; one machine fires it per period |
| `--time-zone` | `<time-zone>` | no | IANA time zone for --daily-at, e.g. America/New_York (shared jobs default to this machine's) |
| `--runtime` | `<runtime>` | no | Where runs run their agent: terminal, sdk, or default (follow --job-runtime). Values: `terminal`, `sdk`, `default`. |

---

## `crow job delete`

Delete a job.

```
crow job delete --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow job disable`

Disable a job.

```
crow job disable --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow job duplicate`

Duplicate a job (the copy starts disabled with a unique name).

```
crow job duplicate --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow job edit`

Update fields on an existing job.

```
crow job edit --id <id> [--name <name>] [--workspace <workspace>] [--repo <repo>] [--manager <manager>] [--prompt <prompt> ...] [--prompt-file <prompt-file> ...] [--interval-seconds <interval-seconds>] [--daily-at <daily-at>] [--weekdays <weekdays>] [--time-zone <time-zone>] [--runtime <runtime>]
```

Only the provided flags change; everything else keeps its value. Any --prompt/--prompt-file replaces the job's whole prompt list, and any schedule flag replaces the whole schedule — so changing --weekdays requires restating --daily-at. --manager makes it a Manager job; --repo makes it a repo job again. --runtime terminal|sdk|default changes where its runs run their agent (see `crow job add --help`); a run already going keeps the prompts it started with. Use enable/disable to toggle the enabled flag. Editing a shared job publishes the change for every machine; use share/unshare to move a job in or out of the shared repo.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |
| `--name` | `<name>` | no | New job name (must be unique) |
| `--workspace` | `<workspace>` | no | New workspace name |
| `--repo` | `<repo>` | no | New repository slug (owner/repo); makes it a repo job |
| `--manager` | `<manager>` | no | Run in a Manager instead: a Manager session id, or a workspace name for a fresh Manager each run |
| `--prompt` | `<prompt>` _(repeatable)_ | no | Replacement prompt text (repeatable; replaces all prompts) |
| `--prompt-file` | `<prompt-file>` _(repeatable)_ | no | Read a replacement prompt from a file; '-' reads stdin (repeatable) |
| `--interval-seconds` | `<interval-seconds>` | no | Run every N seconds |
| `--daily-at` | `<daily-at>` | no | Run daily at HH:MM (24-hour, local time) |
| `--weekdays` | `<weekdays>` | no | Comma-separated weekdays for --daily-at (sun,mon,… or 1-7); omit for every day |
| `--time-zone` | `<time-zone>` | no | IANA time zone the schedule is read in, e.g. America/New_York |
| `--runtime` | `<runtime>` | no | Where runs run their agent: terminal, sdk, or default (follow --job-runtime). Values: `terminal`, `sdk`, `default`. |

---

## `crow job enable`

Enable a job.

```
crow job enable --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow job get`

Show one job's full details.

```
crow job get --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow job list`

List all jobs.

```
crow job list
```

---

## `crow job run`

Run a job now, regardless of its schedule or enabled flag.

```
crow job run --id <id>
```

Returns the launched session and terminal ids, and agent_runtime; for a Manager job, the Manager's. A run on the SDK runtime (agent_runtime sdk) has no terminal: terminal_id is null, the session opens in the SDK view, and the command returns once its first prompt went to the agent. A Manager job doesn't wait for a busy Manager: it fails, and its run history records the skip. The run continues in the app even if the CLI times out waiting (e.g. while a repo is cloned on demand).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow job share`

Move a local job into the shared jobs repo.

```
crow job share --id <id> [--time-zone <time-zone>]
```

The job leaves this machine's config and is published to the shared jobs repo, so every machine that uses the repo sees it and one of them fires it per period. Its schedule is read in --time-zone, else its own zone, else this machine's. If it already ran here in the current period, that period counts as run. A job that opens a fresh Manager each run can be shared; one that targets an existing Manager can't: that Manager is on this machine.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |
| `--time-zone` | `<time-zone>` | no | IANA time zone for the schedule, e.g. America/New_York |

---

## `crow job shared-repo`

Show or set the repo that holds shared jobs.

```
crow job shared-repo <get|set|clear>
```

Subcommands: [`get`](#crow-job-shared-repo-get), [`set`](#crow-job-shared-repo-set), [`clear`](#crow-job-shared-repo-clear).

---

## `crow job shared-repo clear`

Stop taking part in shared jobs on this machine.

```
crow job shared-repo clear
```

Shared jobs stop showing and firing here. Nothing in the shared repo changes, so other machines keep running them.

---

## `crow job shared-repo get`

Show the shared jobs repo, where it's cloned, and the last fetch.

```
crow job shared-repo get
```

---

## `crow job shared-repo set`

Use a repo for shared jobs.

```
crow job shared-repo set --workspace <workspace> --repo <repo>
```

Every operator sets the same repo. Crow keeps shared jobs in its refs/crow/* refs, never in a branch, and pushes with this machine's git credentials, so each operator needs push access. The repo must be cloned at {devRoot}/<workspace>/<repo name>.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | yes | Workspace whose folder holds the clone |
| `--repo` | `<repo>` | yes | Repository slug (owner/repo) |

---

## `crow job unshare`

Take a shared job out of the shared jobs repo and keep it on this machine.

```
crow job unshare --id <id>
```

Every other machine stops seeing the job on its next refresh. Here it becomes a local job again, and its last shared run counts as its last run.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Job UUID |

---

## `crow launch-agent`

Launch the session's coding agent in a ready terminal.

```
crow launch-agent --terminal <terminal>
```

Takes only `--terminal` — the terminal id alone identifies the surface, so unlike `new-terminal` / `send` there is no `--session` flag.

The daemon applies this only to a terminal that is shell-ready and still pending auto-launch; in any other state it is a no-op. `{"ok": true}` means the request was accepted, not that an agent was started.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--terminal` | `<terminal>` | yes | Terminal UUID |

---

## `crow list-artifacts`

List a session's artifacts: the images and videos its agent dropped, and the decision pages it published.

```
crow list-artifacts --session <session>
```

Each file reports an absolute on-disk path plus a url that only resolves against the daemon's own web server. `files` lists images and videos (mp4, webm, mov), each with a `kind` of image or video; `images` lists the images alone, as it always has. The directory is the one agents see as $CROW_ARTIFACTS_DIR; it lives under $TMPDIR and does not survive a reboot. `pages` lists the decision pages the session registered with `crow page register`, each with `kind` page and the fields `crow page list` gives it, among them `url` (the page's claude.ai address), `title`, and `waiting`, the number of items still waiting on a person.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow list-links`

List links for a session.

```
crow list-links --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow list-reviews`

List requested PR reviews (with unseen count and loading state).

```
crow list-reviews
```

---

## `crow list-sessions`

List all sessions.

```
crow list-sessions
```

---

## `crow list-terminals`

List terminals for a session.

```
crow list-terminals --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow list-tickets`

List the ticket board (issues, per-status counts, loading state).

```
crow list-tickets
```

---

## `crow list-worktrees`

List worktrees for a session.

```
crow list-worktrees --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow logsync`

View or change session-log upload behavior knobs.

```
crow logsync <get|set>
```

The session-log collector uploads each opted-in workspace's coding-session transcripts to Corveil as session artifacts, reusing that workspace's AI gateway for the destination and credential (no AWS credentials are stored on this machine). Opt a workspace in with `crow workspace edit --workspace NAME --upload-session-logs true` (or the Settings → Workspaces checkbox); it uploads once it also has a gateway.

These verbs tune only global behavior — ledger retention, the quiet period before a transcript is captured, and the per-upload size cap. Uploads are best-effort and never block or fail a session. Claude Code, Codex, Grok Build, Cursor, OpenCode, and Muse Code transcripts are collected today (CROW-1089 / CROW-1098 / CROW-1095 / CROW-1096 / CROW-1106); other harnesses are wired as their on-disk log locations are confirmed.

Subcommands: [`get`](#crow-logsync-get), [`set`](#crow-logsync-set).

---

## `crow logsync get`

Show the session-log collector behavior knobs.

```
crow logsync get
```

---

## `crow logsync set`

Change session-log upload behavior knobs.

```
crow logsync set [--retention-days <retention-days>] [--quiet-period-minutes <quiet-period-minutes>] [--max-upload-bytes <max-upload-bytes>]
```

Only the flags you pass change; at least one is required.

Opt a workspace in (and set its gateway) elsewhere — with `crow workspace edit --upload-session-logs true` and `crow gateway set`. These flags only tune collector behavior.

Live: the collector re-reads config each tick, so changes apply within a few minutes with no restart.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--retention-days` | `<retention-days>` | no | Days to keep the local upload ledger (0 = forever, default 30) |
| `--quiet-period-minutes` | `<quiet-period-minutes>` | no | Wait this long after a session's last activity before uploading (default 30) |
| `--max-upload-bytes` | `<max-upload-bytes>` | no | Per-transcript upload cap in bytes, after gzip (default 8388608) |

---

## `crow machine`

This machine's identity: its machine id, its label and its Corveil heartbeat.

```
crow machine <show|label|set|fleet-preview|doctor|dispatch>
```

crowd mints a machine id once per install and keeps it in machine.json in Application Support, checked against a hash of this machine's hardware UUID on every start: a copy from another machine gets a new id. The raw hardware UUID is never stored or sent. While the machines.identity trial flag is on (crow flag on machines.identity), crowd registers the machine with each Corveil destination of the workspaces that upload session logs, with a heartbeat every 30 s, and each session-log upload carries the machine id.

Subcommands: [`show`](#crow-machine-show), [`label`](#crow-machine-label), [`set`](#crow-machine-set), [`fleet-preview`](#crow-machine-fleet-preview), [`doctor`](#crow-machine-doctor), [`dispatch`](#crow-machine-dispatch).

---

## `crow machine dispatch`

Whether this machine takes sessions sent from your other machines through Corveil.

```
crow machine dispatch <show|enable|disable|approve|decline>
```

Off by default. While the machines.dispatch and machines.identity trial flags are on and this machine is opted in, crowd polls each Corveil destination every 15 s for sessions queued for it (crow dispatch on another machine, or a Corveil decision). A run must name an allowlisted workspace and kind, come from the person this machine is registered to, open a URL in a repository the workspace tracks, and fit the hourly budget and the concurrency cap. A run that didn't come from your own crow dispatch waits in the Inbox for Approve or Decline. The opt-in is kept in machine.json beside the machine id, so it never travels with a copied config.json.

Subcommands: [`show`](#crow-machine-dispatch-show), [`enable`](#crow-machine-dispatch-enable), [`disable`](#crow-machine-dispatch-disable), [`approve`](#crow-machine-dispatch-approve), [`decline`](#crow-machine-dispatch-decline).

---

## `crow machine dispatch approve`

Approve a dispatched run waiting in the Inbox: claim it and start its session.

```
crow machine dispatch approve <run-id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<run-id>` | yes | The run id (crow machine dispatch show lists them) |

---

## `crow machine dispatch decline`

Decline a dispatched run waiting in the Inbox: it fails with "declined by the operator".

```
crow machine dispatch decline <run-id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<run-id>` | yes | The run id (crow machine dispatch show lists them) |

---

## `crow machine dispatch disable`

Stop taking dispatched sessions (the allowlists are kept for the next enable).

```
crow machine dispatch disable
```

Local-only. Runs already starting finish.

---

## `crow machine dispatch enable`

Let this machine take dispatched sessions for some workspaces and kinds.

```
crow machine dispatch enable [--workspaces <workspaces>] [--kinds <kinds>] [--agents <agents>] [--max-concurrent <max-concurrent>] [--per-hour <per-hour>] [--require-approval|--no-require-approval]
```

--workspaces and --kinds are allowlists: a run for anything else is refused. --kinds takes work, explore, review and manager. --agents limits which agent a run may name (default: any installed here). A flag left out keeps its current value. Local-only.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspaces` | `<workspaces>` | no | Comma-separated workspace names |
| `--kinds` | `<kinds>` | no | Comma-separated kinds: work, explore, review, manager |
| `--agents` | `<agents>` | no | Comma-separated agent kinds a run may name |
| `--max-concurrent` | `<max-concurrent>` | no | Dispatched sessions starting at once (1–10, default 2) |
| `--per-hour` | `<per-hour>` | no | Dispatched sessions started in any hour (1–60, default 6) |
| `--require-approval`, `--no-require-approval` | — | no | Ask in the Inbox before every run, even your own |

---

## `crow machine dispatch show`

Show the opt-in, the poller's state, runs waiting for approval and recent runs.

```
crow machine dispatch show
```

Prints {machine_id, label, flag, identity_flag_on, enabled, settings, active, idle_reason, destinations, pending_approvals, in_flight, recent}. idle_reason says why nothing is polled (a flag off, or dispatch not enabled). Each recent run has its state: starting, started, completed, failed, refused or declined.

---

## `crow machine doctor`

Check whether this machine can take work sent from another, and say what fixes each problem.

```
crow machine doctor [--workspace <workspace>]
```

Run it on the machine that should do the work, before you send it some. It checks the crowd build, the heartbeat to each Corveil gateway, the dispatch opt-in, whether each gateway's key can be read and is accepted, the agents and the SDK runtime, each workspace's folder, gateway and upload, which tracked repos are cloned, and whether tailscale serve gives this Crow an address. It changes nothing.

Prints {ok, failures, warnings, checks:[{check, status, subject, text, fix}]} on stdout, and each problem with its fix on stderr. A fail means no work starts here, or none for that workspace or gateway; a warn that some work is refused, or that your other machines can't open this Crow. Exits 1 when anything failed. No key is printed.

Without --workspace it checks the workspaces dispatch is on for, or those that upload session logs when dispatch was never set up. Corveil doesn't tell a machine whether its crow_dispatch switch is on: crow dispatch says so when you send. Local-only.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | no | Check only what concerns this workspace |

---

## `crow machine fleet-preview`

Print exactly what the next live-state push to Corveil would send, without sending it.

```
crow machine fleet-preview [--destination <destination>] [--workspace <workspace>]
```

While the machines.fleet and machines.identity trial flags are on, crowd pushes each Corveil destination a snapshot of its own workspaces' live sessions (only workspaces with Upload session logs on), the decision pages they registered and the reviews waiting on you, within 15 s of a change and every 5 minutes. This prints the next body for one destination as JSON: {sessions, pages, reviews}. A line on stderr names the destination and says whether the flag is on; it works with the flag off, so you can look first. With several destinations, pick one with --destination or --workspace. Local-only: run it on the machine itself.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--destination` | `<destination>` | no | The destination's base URL, as in crow machine show |
| `--workspace` | `<workspace>` | no | Pick the destination this workspace uploads to |

---

## `crow machine label`

Name this machine in Corveil, or go back to the host name.

```
crow machine label [<name>] [--clear]
```

The label is what Corveil shows for this machine; it rides on the next heartbeat. It defaults to the short host name. At most 200 bytes, with no control characters. --clear (or an empty name) goes back to the host name. Local-only: run it on the machine itself.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<name>` | no | The label, such as "Mac mini (reviews)" |
| `--clear` | — | no | Go back to the short host name |

---

## `crow machine set`

Say whether this machine stays up, for the machine picker.

```
crow machine set --always-on <true|false|auto>
```

--always-on true or false overrides the rule the heartbeat follows (a machine with no battery stays up); auto goes back to it. The machine picker (the machines.picker trial) prefers a machine that stays up over one that doesn't, whatever their load: a laptop can leave in the middle of the work it is given. Prints what crow machine show prints. Local-only: run it on the machine itself.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--always-on` | `<true\|false\|auto>` | yes | Whether this machine stays up: true, false, or auto for the battery rule |

---

## `crow machine show`

Show the machine id, the label and each heartbeat destination's last result.

```
crow machine show
```

Prints {machine_id, label, label_source, always_on, always_on_source, flag, interval_seconds, destinations}. label_source is host_name until crow machine label sets one. always_on is what the heartbeat says: true for a machine with no battery, unless crow machine set --always-on overrides it (always_on_source custom). destinations is empty while machines.identity is off; each entry has base_url, workspaces, last_ok_at, last_attempt_at, last_error, consecutive_failures, next_attempt_at and paused (feature_disabled when the organization doesn't have machine registration, conflict when another member registered this id). A paused destination waits until the flag or its own workspaces' config changes, or crowd restarts; a feature_disabled one is also checked once an hour.

---

## `crow machines`

Your machines: those registered in Corveil, how the machine picker weighs them, the Crows on your tailnet, and each one's build.

```
crow machines <list|weight|picks|peers|builds>
```

Subcommands: [`list`](#crow-machines-list), [`weight`](#crow-machines-weight), [`picks`](#crow-machines-picks), [`peers`](#crow-machines-peers), [`builds`](#crow-machines-builds).

---

## `crow machines builds`

Show which Crow build each of your machines runs, and how far behind main it is.

```
crow machines builds [--refresh]
```

Joins this machine, the Crows found on your tailnet (machines.tailnet) and the machines registered in Corveil. Prints {version, machines, unknown, errors, checked_at}. Each machine has machine_id, label, this_machine, online, last_seen_at, sources (this, tailscale, corveil), version, sha, commit_date, state (up_to_date, behind or unknown), behind_by, stale, compare_url and reason. stale is true for a build that is behind and more than a week old; the web UI then says so at the top. unknown lists the machines on your tailnet whose build can't be read, with the reason crow machines peers gives: not_crow is also what a Crow too old to answer looks like. A source that can't be read is in errors and hides nothing else.

crowd looks once an hour while the version check is on, and keeps an answer for five minutes. --refresh asks every machine, Corveil and GitHub now.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--refresh` | — | no | Ask everything again, instead of printing the last answers |

---

## `crow machines list`

List your registered machines: online, workspaces, agents and whether each takes dispatch.

```
crow machines list [--sessions] [--workspace <workspace>] [--agent <agent>] [--mode <mode>]
```

Prints {machines, errors}. Each machine has id, machine_uid, label, os, arch, crow_version, always_on, online, last_seen_at, workspaces, agent_kinds, dispatch (null when Corveil doesn't report it), this_machine and base_url. Asks each Corveil destination of the workspaces that upload session logs; one that fails is listed in errors.

With the machines.picker trial on, each machine also has its score inputs (cores, cpu, free_memory, sampled_at, weight, always_on) and its score, or skip with the reason the picker passes it over (offline, busy, low_memory, stale_sample, manual_only, dispatch_unconfirmed, …), pickable (whether you can still pick it by hand) and dispatch_confirmed. Automatic never picks a machine whose dispatch opt-in Corveil doesn't report (dispatch_confirmed false); you still can. This machine is listed from its own sample, even when no gateway answers. --workspace asks only that workspace's gateway, scores each machine for a session there (--agent and --mode narrow it), and adds auto: the machine Automatic would pick now, or auto_error when none fits, and best_unconfirmed when it passed over a better machine whose opt-in is unknown. --mode work, explore or review scores this machine as crow dispatch does, through its own opt-in, so auto is what crow dispatch --host auto picks; auto_routing corveil means it would leave the run to Corveil's routing.

--sessions adds to each machine the live sessions Corveil has for it: {id, name, kind, status, agent_kind, activity, activity_since, stuck_reasons, repo, workspace, ticket_url, pr_url, last_seen_at, stale}. They are read only while machines.fleet and machines.identity are on here (sessions_flag says so), and a machine sends its own only with both on there, for workspaces that upload session logs. So an empty list means none was reported, not that none runs. sessions is null, and sessions_errors says why, when a gateway couldn't say. It doesn't go with --workspace.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--sessions` | — | no | Add each machine's live sessions, as Corveil has them (machines.fleet) |
| `--workspace` | `<workspace>` | no | Score for a session in this workspace (machines.picker) |
| `--agent` | `<agent>` | no | Score for a session with this agent kind (machines.picker) |
| `--mode` | `<mode>` | no | work, explore, review or manager (machines.picker) |

---

## `crow machines peers`

List your other Crows, found on your tailnet.

```
crow machines peers [--refresh]
```

While the machines.tailnet trial flag is on, crowd reads tailscale status once a minute and asks each of your online Macs and Linux machines whether it runs Crow, at https://<its tailnet name>. Only a Crow with the flag on too, behind tailscale serve on port 443, says so. Nothing secret is sent. Needs no Corveil.

Prints {version, flag, tailscale: {state, error, checked_at}, this_machine, peers, others}. Each peer has machine_id, label, build, protocol, web_url, node, node_id, os, owner, online, reachable, path (direct or relayed, null while idle), last_seen_at, last_ok_at and last_error. A machine that went away stays listed with reachable false until crowd restarts. others are your machines that aren't in peers, with the reason: offline, not_asked, no_answer, not_crow, this_machine_id or duplicate_machine_id. this_machine.web_url is this Crow's own tailnet address, and hint says what keeps the others from finding it. With the flag off, nothing is asked and the lists are empty.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--refresh` | — | no | Ask every machine now, instead of printing the last answers |

---

## `crow machines picks`

Sum the machine picks of the last few days: each machine's share.

```
crow machines picks [--days <days>]
```

Reads {devRoot}/.claude/machine-picks.jsonl, where crowd logs every pick (crow create-manager --host and spawn-child --host, New's Host, crow dispatch with machines.picker on): when, manual or automatic, the machine chosen and every candidate's score or skip reason. Prints {days, since, total, landed, automatic, manual, no_fit, corveil_routed, failed, others_unasked, machines: [{machine_uid, label, this_machine, picks, automatic, manual, share}], log}. share is each machine's part of the landed picks; no_fit counts picks no machine could take, and failed those whose start or send failed; corveil_routed counts crow dispatch --host auto runs left to Corveil's routing; others_unasked counts picks made among this machine alone because the workspace's gateway couldn't be asked. A Manager started without a host isn't a pick.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--days` | `<days>` | no | How many days back (1–365, default 7). Default: `7`. |

---

## `crow machines weight`

Set how much this machine's picker likes sending work to a machine.

```
crow machines weight <machine> <weight>
```

prefer (100), normal (50, a machine with none set), less (25) or manual (0: Automatic never picks it, but you still can). The picker's score is weight × cores × (1 − CPU) × free memory. A run crow dispatch --host auto leaves to Corveil's routing (when the best machine's opt-in is unknown) isn't scored: the first opted-in machine to poll takes it, whatever its weight or load. The weights are this crowd's own, kept in machine.json, so each of your machines weighs the others its own way. <machine> is a machine id, a label (looked up among your registered machines) or this. Prints {machine_uid, label, weight, weight_value, weights}.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<machine>` | yes | A machine id or label, or this |
| _(positional)_ | `<weight>` | yes | prefer, normal, less or manual |

---

## `crow mark-in-review`

Move a session to In Review.

```
crow mark-in-review --session <session>
```

Moves the session's linked ticket to In Review on the provider's board (GitHub Projects, Jira workflow), then sets the session's status. Requires a linked ticket (attach one with `crow set-ticket --url …`).

Fails without moving the session if the board transition fails. When the provider has no In Review status to move to — GitLab, or a board whose column isn't named "In Review" — the session still moves and the result carries an additive `warning` saying the ticket did not.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow mark-issue-done`

Close the session's linked issue and complete the session.

```
crow mark-issue-done --session <session>
```

GitHub/GitLab close the issue; Jira transitions it to the mapped done status. On success the session flips to completed. Requires a linked ticket and a provider-configured daemon.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow mark-session-visited`

Record that a session was opened (clears an SDK session's unseen_completion).

```
crow mark-session-visited --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow mark-wip`

Turn the session's PR into a draft titled "WIP: …" (on pushback).

```
crow mark-wip --session <session>
```

The agent decides what counts as pushback and runs this once; crowd does the rest: the PR becomes a draft and its title gets "WIP: " in front. A PR already a draft, or already titled "WIP:", is left as it is, so running it again changes nothing (made_draft and retitled are then false).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow mcp`

Serve Crow over MCP, and manage the tokens remote clients use.

```
crow mcp <serve|connect|public-url|token>
```

Subcommands: [`serve`](#crow-mcp-serve), [`connect`](#crow-mcp-connect), [`public-url`](#crow-mcp-public-url), [`token`](#crow-mcp-token).

---

## `crow mcp connect`

Show how to connect an MCP client: URLs, config snippets and setup prompts.

```
crow mcp connect
```

Prints one JSON object. `cases` has one entry per way to connect, each with `ready` and `missing` (`token`, `public_url`, `web_password`):

```
local_stdio       a client on this machine that can launch a command:
`crow mcp serve`, no URL and no token
local_http        a client on this machine over HTTP:
http://127.0.0.1:<port>/mcp, with the port crowd bound
remote_token      a client on another device: <base>/mcp plus an
Authorization: Bearer <token> header
claude_connector  Claude web, Desktop or mobile: <base>/mcp over OAuth
```

<base> comes from `crow mcp public-url set` (`base_source: "setting"`), else the last origin seen through a trusted proxy such as tailscale serve or ngrok (`"seen"`, kept in memory until crowd restarts), else a placeholder (`"placeholder"`). Crow never runs `tailscale` to find it.

Each case carries a copyable `snippet` and, except the connector, a `prompt` to paste into a coding agent. Settings → Web access shows the same thing.

```
crow mcp connect | jq '.cases[] | select(.id=="local_http") | .url'
crow mcp connect | jq -r '.cases[] | select(.id=="local_stdio") | .prompt'
```

---

## `crow mcp public-url`

Set or clear the public URL remote MCP clients use.

```
crow mcp public-url <set|clear>
```

The https origin your proxy serves Crow at, such as https://crow.example.ts.net. `crow mcp connect` and Settings → Web access build the remote MCP URLs from it. Read it back with `crow mcp connect | jq .public_url`.

Subcommands: [`set`](#crow-mcp-public-url-set), [`clear`](#crow-mcp-public-url-clear).

---

## `crow mcp public-url clear`

Clear the public URL.

```
crow mcp public-url clear
```

---

## `crow mcp public-url set`

Set the public URL (an https origin, no path).

```
crow mcp public-url set <url>
```

crow mcp public-url set https://crow.example.ts.net
```
crow mcp public-url set https://crow.example.ts.net:8443
```

Must be https, with no path, query or fragment: Crow appends /mcp itself. A trailing slash and the default port 443 are dropped.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<url>` | yes | The https origin, e.g. https://crow.example.ts.net |

---

## `crow mcp serve`

Serve the MCP surface over stdio (for a local client).

```
crow mcp serve [--scope <scope> ...]
```

Speaks MCP on stdin/stdout and forwards each tool call to the running `crowd` over its Unix socket. Point a local MCP client at it:

```
{"mcpServers": {"crow": {"command": "crow", "args": ["mcp", "serve"]}}}
```

No token is needed. The socket is 0600 and reachable only from this machine, so a caller that can run this command could already run every other `crow` verb — a token would gate nothing. Remote clients use `POST /mcp` with a token from `crow mcp token mint` instead.

The surface is identical either way: eleven read tools over twelve read RPCs, plus fourteen writes. list_pages and get_page (sessions:read) list the decision pages and what waits on each. add_todo (todos:write) adds a Scratch item and nothing else. set_session_status (sessions:status) sets a work session to active, paused or inReview, and can move its ticket to In Review; it refuses completed, archived and Manager sessions. retry_auto_merge (sessions:status) has the auto-merge watcher look again at a stuck PR. set_merge_setting (sessions:merge) sets a session's PR to Ship, Ask me or Hold, as `crow set-autonomy` does. send_prompt, answer_question, approve_request and interrupt_session (sessions:prompt) reach a running session's agent, behind crowd's MCP write guards: a [via MCP: …] marker on the text, a crowd.log audit line, the session's MCP opt-out (`crow set-mcp-writes-blocked`), and an agent-in-pane check (an attached runner for an SDK session). create_manager, start_work, start_review, explore_todo and ticket_todo (sessions:spawn) start a new agent, behind the same guards. start_work and start_review also have a URL rule: only issues and pull requests in repositories a workspace tracks. explore_todo and ticket_todo take a Scratch item's id and open a Manager on it. spawn_child (sessions:spawn) starts a work session with no ticket that owns one PR. get_session_activity reads agent transcripts and needs transcripts:read, which no other scope implies. This command cannot delete, complete or archive sessions, or touch config.

sessions:prompt, sessions:spawn and sessions:merge are not served by default: a stdio client is an LLM application that may be reading untrusted mail or web pages when it decides to call a tool. Name them with --scope to serve them.

Unlike every other `crow` verb, stdout here carries framed JSON-RPC rather than one JSON object — it is a transport, not a query. Diagnostics go to stderr.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--scope` | `<scope>` _(repeatable)_ | no | Serve the tools of these scopes (repeatable). Defaults to board:read, sessions:read, sessions:status, todos:read, todos:write, transcripts:read. Served only when named: sessions:merge, sessions:prompt, sessions:spawn. |

---

## `crow mcp token`

Mint, list and revoke MCP bearer tokens (local-only).

```
crow mcp token <list|mint|revoke>
```

Subcommands: [`list`](#crow-mcp-token-list), [`mint`](#crow-mcp-token-mint), [`revoke`](#crow-mcp-token-revoke).

---

## `crow mcp token list`

List MCP bearer tokens and OAuth grants (never the secrets themselves).

```
crow mcp token list
```

`tokens` are the ones minted here. `grants` are apps connected with OAuth, such as Claude's connectors (web, Desktop, mobile), each approved on the consent page with the web password. A grant's access tokens rotate hourly and are counted on the grant rather than listed.

---

## `crow mcp token mint`

Mint a scoped MCP bearer token.

```
crow mcp token mint --name <name> [--scope <scope> ...] [--expires-in <expires-in>] [--no-expiry]
```

Prints the token once. It is stored only as a SHA-256 hash, so it cannot be recovered — losing it means minting another and revoking this one.

```
crow mcp token mint --name grok-bot --scope board:read
crow mcp token mint --name capture-bot --scope todos:read --scope todos:write
```

todos:write lets the holder add Scratch items, and nothing else. sessions:prompt lets the holder type prompts into running sessions' agents, and sessions:spawn lets it start new ones; either way the agent runs with your permissions, so a token carrying either must expire, and --no-expiry refuses it. sessions:status lets the holder move work sessions between active, paused and inReview, move a ticket to In Review on its board, and retry a stuck auto-merge. sessions:merge lets it set a session's PR to Ship, which can end in a merge, so it must expire too. transcripts:read lets the holder read what session agents said and did, which can include file contents and pasted text; name it only for a client that needs it.

Expiry defaults to 90 days. Pass --expires-in to choose another, or --no-expiry for a token that never expires — which has to be typed, because an off-box credential that never lapses is a decision, not a default.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--name` | `<name>` | yes | A label for this token, e.g. "grok-bot" |
| `--scope` | `<scope>` _(repeatable)_ | no | Capability to grant (repeatable). One of: board:read, sessions:merge, sessions:prompt, sessions:read, sessions:spawn, sessions:status, todos:read, todos:write, transcripts:read. |
| `--expires-in` | `<expires-in>` | no | Lifetime — a number with a unit: s (seconds), m (minutes), h (hours), d (days), w (weeks) — e.g. 90d. Defaults to 90d. |
| `--no-expiry` | — | no | Mint a token that never expires (mutually exclusive with --expires-in) |

---

## `crow mcp token revoke`

Revoke an MCP bearer token or an OAuth grant.

```
crow mcp token revoke [--id <id>] [--name <name>]
```

Revoke by --id (from `crow mcp token list`), or by --name when only one token or grant carries that name (a grant's name is its client name). An ambiguous name is refused rather than guessed. Revoking a grant also revokes every access token issued under it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | no | Token or grant UUID, from `crow mcp token list` |
| `--name` | `<name>` | no | Token name or grant client name, when it is unambiguous |

---

## `crow merge-gate`

Say whether Crow's automation may merge a PR now, and if not, why.

```
crow merge-gate --pr <pr>
```

Reads the PR fresh and writes nothing. This is the gate Crow's own merges, Merge PR and the CI queue share: open, not a draft, crow:merge, MERGEABLE, checks passing, CLEAN, and the review rule. The review rule is an approval of the current head, or, in a repo on a merge-without-review list, an empty review decision with at least one check, no standing change request and, in a self-review repo, a passing crow/review. A PR set to Ask me or Hold never passes.

Prints {pass, reasons, codes, review: {pass, rule, reasons}} plus the PR, its session and that session's merge setting (autonomy, autonomy_source).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--pr` | `<pr>` | yes | The PR URL |

---

## `crow merge-train`

Merge each repo's Ship PRs as one train, or only plan it.

```
crow merge-train <status|compare|set>
```

One train per repo takes every branch update, ci:full and merge of its Ship PRs, approved ones first, one at a time where the base takes only up-to-date branches. It does this only in the repos you turn on with crow merge-train set, and nothing else in crowd takes these steps there. Elsewhere it can only plan: with the trial flag merge.trainShadow on, it logs what it would do and changes nothing on GitHub. See docs/merge-train.md.

Subcommands: [`status`](#crow-merge-train-status), [`compare`](#crow-merge-train-compare), [`set`](#crow-merge-train-set).

---

## `crow merge-train compare`

Compare what the merge train planned with what happened, per PR.

```
crow merge-train compare [--repo <repo>] [--days <days>]
```

planned and happened have the suites per merged PR for the PRs both sides have numbers for (compared). merges_refused counts merges the gate stopped right before the train would have planned them. forced_suites are ones another PR's merge out of turn cost, which the train would not have made. What happened is read every minute, so a suite that started and was replaced within one can be missed: crow get-merge-numbers has the exact counts.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | no | Compare one repo only (owner/name) |
| `--days` | `<days>` | no | How far back to look, 1 to 14 days. Default: `7`. |

---

## `crow merge-train set`

Turn the merge train on for a repo, or back to only planning.

```
crow merge-train set --repo <repo> --acting <acting>
```

With --acting true the train updates, labels (ci:full) and merges the repo's Ship PRs. The auto-merge watcher, auto-rebase (but for conflicts) and the CI queue then leave the repo to it, and Merge PR puts a PR at its front. With --acting false they take over again, and the train at most plans. Writes mergeTrain.actingRepos in config.json and takes effect at once, without a restart. If several people run Crow on one repo, each train sees only its own Crow's PRs.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo (owner/name) |
| `--acting` | `<acting>` | yes | Whether the train acts in the repo (true or false) |

---

## `crow merge-train status`

Show each repo's train: every PR's place, state, next step and why it waits.

```
crow merge-train status [--repo <repo>]
```

Reads crowd's last pass (every minute). state is queued, ready, updating, testing, merging or needs_you, and stop says what needs you: conflict, red_checks or stale_approval. next_step is what the train does next, or would do where it only plans. acting_repos are the repos where it acts, and each repo's acting says the same. merged lists the last 24 hours. A repo where the train doesn't act is in repos only while the trial is on.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | no | Show one repo only (owner/name) |

---

## `crow new-session`

Create a new session.

```
crow new-session --name <name> [--kind <kind>] [--agent <agent>] [--explore] [--cascade] [--runtime <terminal|sdk>] [--autonomy <ship|ask|hold>] [--request-key <uuid>] [--model <model>] [--effort <effort>] [--permission-mode <plan|default|acceptEdits|auto>]
```

Run inside a Crow session, it sends $CROW_SESSION_ID as from_session, and the new session records that session as its parent_session_id (crow get-session). setup.sh runs it with the CROW_SESSION_ID of the agent that ran /crow-workspace (crow start-work passes it on), so a work session a Manager sets up records that Manager. A missing, stale or unknown $CROW_SESSION_ID records none and is never an error.

Exits 75 when crowd didn't answer (no connection, a timeout, or a connection closed before the reply): the session may exist. Run it again with the same --request-key to get that session, or to create it if the first request never arrived.

--model, --effort and --permission-mode are kept with the session and used when crow start-agent starts it. They need the SDK runtime.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--name` | `<name>` | yes | Session name |
| `--kind` | `<kind>` | no | Session kind: work (default) or manager |
| `--agent` | `<agent>` | no | Agent kind (e.g. claude-code). Defaults to the configured default agent. |
| `--explore` | — | no | Mark this as an exploration session (read/explain only; no build) |
| `--cascade` | — | no | Mark this as the session that runs an epic's cascade (crow start-work --cascade) |
| `--runtime` | `<terminal\|sdk>` | no | How the agent runs: terminal or sdk. Defaults to the configured runtime for work sessions. |
| `--autonomy` | `<ship\|ask\|hold>` | no | The session's merge setting: ship, ask (Ask me) or hold. |
| `--request-key` | `<uuid>` | no | A UUID you generate for this session, so the command can be repeated safely. |
| `--model` | `<model>` | no | The SDK session's model |
| `--effort` | `<effort>` | no | The SDK session's effort level |
| `--permission-mode` | `<plan\|default\|acceptEdits\|auto>` | no | The SDK session's permission mode |

---

## `crow new-terminal`

Create a terminal tab inside Crow (tmux).

```
crow new-terminal --session <session> --cwd <cwd> [--name <name>] [--command <command>] [--managed]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--cwd` | `<cwd>` | yes | Working directory |
| `--name` | `<name>` | no | Terminal name |
| `--command` | `<command>` | no | Command to run |
| `--managed` | — | no | Mark as managed Claude Code terminal |

---

## `crow notifications`

Read and write notification settings.

```
crow notifications <get|set|add-sound|remove-sound|devices|set-device|remove-device|test-push>
```

Notifications cascade: a notification fires only if globalMute is off, the matching global category toggle is on, AND the per-event toggle is on. Global flags apply to every event; the --event-* flags apply to the single event named by --event.

Subcommands: [`get`](#crow-notifications-get), [`set`](#crow-notifications-set), [`add-sound`](#crow-notifications-add-sound), [`remove-sound`](#crow-notifications-remove-sound), [`devices`](#crow-notifications-devices), [`set-device`](#crow-notifications-set-device), [`remove-device`](#crow-notifications-remove-device), [`test-push`](#crow-notifications-test-push).

---

## `crow notifications add-sound`

Add a custom notification sound.

```
crow notifications add-sound <path> [--name <name>]
```

Copies a .wav, .mp3, or .aiff file into Crow's sound library (~/Library/Application Support/crow/sounds/). The stem becomes the name shown in Settings and accepted by --event-sound-name. Dropping a file into that directory also works — get lists whatever is there.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<path>` | yes | Path to a .wav, .mp3, or .aiff file |
| `--name` | `<name>` | no | Display name (defaults to the file's name) |

---

## `crow notifications devices`

List the phones and browsers that get push notifications.

```
crow notifications devices
```

Push reaches a device with Crow closed. It is turned on from the device itself: Settings → Notifications → Push. On an iPhone or iPad, add Crow to the Home Screen first and open it from there.

---

## `crow notifications get`

Show notification settings.

```
crow notifications get [--event <event>]
```

Lists the global toggles, every event's effective settings, the built-in sound names, and any custom sounds in the library. Events absent from config.json are reported with the defaults they will actually fire with. --event narrows the event list to one entry; the global toggles are always included, since they can be the reason an event never fires.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--event` | `<event>` | no | Restrict the event list to one event. Values: `taskComplete`, `agentWaiting`, `reviewRequested`, `changesRequested`, `checksFailing`, `autoWorkspaceCreated`, `autoMergeEnabled`, `autoMergeBlocked`, `autoRebasePushed`, `autoRebaseConflicts`, `autoRebaseStuck`, `claudeOutsideReadsBlocked`, `agentExited`, `agentRuntimeFallback`, `ciQueueDecision`, `reviewFailed`, `configReloaded`. |

---

## `crow notifications remove-device`

Stop push notifications to a device.

```
crow notifications remove-device <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<id>` | yes | Device id, from `crow notifications devices` |

---

## `crow notifications remove-sound`

Remove a custom notification sound.

```
crow notifications remove-sound <name>
```

Deletes the file from the sound library. Events that still name it keep the reference in config.json; playback falls back to a default until you pick another sound.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<name>` | yes | Custom sound name (as listed by notifications get) |

---

## `crow notifications set`

Change notification settings.

```
crow notifications set [--global-mute|--no-global-mute] [--sound-enabled|--no-sound-enabled] [--system-notifications-enabled|--no-system-notifications-enabled] [--voice-enabled|--no-voice-enabled] [--voice-name <voice-name>] [--voice-rate <voice-rate>] [--voice-volume <voice-volume>] [--chime-before-voice|--no-chime-before-voice] [--event <event>] [--event-enabled|--no-event-enabled] [--event-sound-enabled|--no-event-sound-enabled] [--event-system-notification-enabled|--no-event-system-notification-enabled] [--event-sound-name <event-sound-name>] [--event-voice-enabled|--no-event-voice-enabled] [--event-voice-template <event-voice-template>]
```

Only the provided flags change; everything else keeps its value. Each toggle takes a --flag / --no-flag pair. The --event-* flags require --event and apply to that event alone. --event-sound-name accepts a built-in or custom sound listed by `crow notifications get` (case-insensitive).

Spoken notifications: --voice-enabled turns on speech globally (off by default); --event-voice-enabled / --event-voice-template control one event. Templates may use {session}, {repo}, {pr}, {event}, {title} and {body}. Pass "" to --voice-name or --event-voice-template to reset to the default.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--global-mute`, `--no-global-mute` | — | no | Master mute — suppresses every sound and system notification |
| `--sound-enabled`, `--no-sound-enabled` | — | no | Global sound-playback toggle |
| `--system-notifications-enabled`, `--no-system-notifications-enabled` | — | no | Global system-notification toggle |
| `--voice-enabled`, `--no-voice-enabled` | — | no | Global spoken-notification toggle (off by default) |
| `--voice-name` | `<voice-name>` | no | Voice to speak with, by name (e.g. Samantha); "" for the system default |
| `--voice-rate` | `<voice-rate>` | no | Speech rate, 0.5–2 (1 = normal) |
| `--voice-volume` | `<voice-volume>` | no | Speech volume, 0–1 |
| `--chime-before-voice`, `--no-chime-before-voice` | — | no | Play the event's chime before speaking (otherwise the voice replaces it) |
| `--event` | `<event>` | no | Event to change (required by every --event-* flag). Values: `taskComplete`, `agentWaiting`, `reviewRequested`, `changesRequested`, `checksFailing`, `autoWorkspaceCreated`, `autoMergeEnabled`, `autoMergeBlocked`, `autoRebasePushed`, `autoRebaseConflicts`, `autoRebaseStuck`, `claudeOutsideReadsBlocked`, `agentExited`, `agentRuntimeFallback`, `ciQueueDecision`, `reviewFailed`, `configReloaded`. |
| `--event-enabled`, `--no-event-enabled` | — | no | Whether this event notifies at all |
| `--event-sound-enabled`, `--no-event-sound-enabled` | — | no | Whether this event plays a sound |
| `--event-system-notification-enabled`, `--no-event-system-notification-enabled` | — | no | Whether this event posts a system notification |
| `--event-sound-name` | `<event-sound-name>` | no | Sound for this event (a built-in or custom sound name) |
| `--event-voice-enabled`, `--no-event-voice-enabled` | — | no | Whether this event is spoken |
| `--event-voice-template` | `<event-voice-template>` | no | What this event says, e.g. "{session} needs you"; "" resets to the default |

---

## `crow notifications set-device`

Choose which notifications a device gets by push.

```
crow notifications set-device <id> --events <events>
```

needs_you sends only what waits on you. all adds finished turns, merges, branch updates and new workspaces. The settings of `crow notifications set` apply on top.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<id>` | yes | Device id, from `crow notifications devices` |
| `--events` | `<events>` | yes | needs_you or all. Values: `needs_you`, `all`. |

---

## `crow notifications test-push`

Send a test push to one device, or to all.

```
crow notifications test-push [--device <device>]
```

Sent whatever the notification settings say, also while muted.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--device` | `<device>` | no | Device id (default: every device) |

---

## `crow open-in-vscode`

Open the session's worktree in VS Code on the host.

```
crow open-in-vscode --session <session>
```

Launches the `code` CLI at the session's primary worktree. Requires that CLI on PATH (or in a standard VS Code install location) and a worktree attached to the session.

Host-app launches are restricted to local callers; the CLI qualifies, since it talks to the daemon over its Unix socket.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow open-terminal`

Open a macOS Terminal.app window at the session's worktree (host GUI).

```
crow open-terminal --session <session>
```

This is NOT a Crow terminal tab — it opens Terminal.app on the daemon host, cd'd to the session's primary worktree. Use `new-terminal` to create a tab inside Crow.

macOS only. Host-app launches are restricted to local callers; the CLI qualifies, since it talks to the daemon over its Unix socket.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow page`

Register and list the decision pages this machine published.

```
crow page <register|list|get|remove>
```

Subcommands: [`register`](#crow-page-register), [`list`](#crow-page-list), [`get`](#crow-page-get), [`remove`](#crow-page-remove).

---

## `crow page get`

Show one registered page's items and the decision on each.

```
crow page get --url <url>
```

Prints page (the page as `crow page list` shows it) and items, in page order: each is {id, waiting, decision, item}. item is the item as the page's items.json holds it; decision is its decision doc from the last read-back ({status, note, by, at}, plus ticket, result and corveil once Claude acted), or null when it has none. waiting is true when the item waits on a person, as list counts it. items is null when the page has no readable items.json.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | The page's URL, as `crow page list` shows it |

---

## `crow page list`

List the registered decision pages, newest run first.

```
crow page list [--surface <surface>] [--session <session>]
```

Each page has surface, url, title, last_run, session (and session_name while it exists), run_id and run_at from its items.json, item_count, and waiting: the items with no decision in the last decisions read (no doc, or no status and no note), with waiting_ids. decisions_at is when that read happened; until one has, every item counts as waiting. A page with no items.json has null counts; one whose items.json can't be read says why in problem.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--surface` | `<surface>` | no | Only pages from this skill, e.g. crow-backlog-brief |
| `--session` | `<session>` | no | Only pages this session registered |

---

## `crow page register`

Record a decision page, or update the one at the same URL.

```
crow page register --surface <surface> --url <url> [--items <items>] [--decisions <decisions>] [--session <session>] [--title <title>]
```

Run it on every publish. The URL is the key: registering it again updates the page in place, sets last_run to now, and replaces each field whose flag you pass; a flag you leave out keeps what was stored. --items is the page's local published/items.json (docs/decision-pages.md), checked now. --decisions is where the skill reads the page's decisions back (the ArtifactData out_dir's decisions/ folder, or one JSON file); it may not exist yet. --session defaults to $CROW_SESSION_ID. Relative paths resolve against this directory. Local only: the daemon reads the paths, so it is refused over remote /rpc.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--surface` | `<surface>` | yes | The skill that publishes the page, e.g. crow-triage |
| `--url` | `<url>` | yes | The page's claude.ai URL |
| `--items` | `<items>` | no | The page's local published/items.json |
| `--decisions` | `<decisions>` | no | The page's last decisions read: a directory of <id>.json docs, or one JSON file |
| `--session` | `<session>` | no | The session that publishes it (default: $CROW_SESSION_ID) |
| `--title` | `<title>` | no | A title, for a page with no items.json |

---

## `crow page remove`

Forget a registered page.

```
crow page remove --url <url>
```

Removes the page from the registry only. The claude.ai page, its decisions and the skill's folder are untouched; a later publish that registers it again brings it back.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | The page's URL, as `crow page list` shows it |

---

## `crow pr-offer`

Second PRs a session opened that no session watches.

```
crow pr-offer <list|dismiss>
```

One session, one PR: Crow's automation watches one PR per session. Crow looks at your open PRs on each poll and offers each one that a live work session opened but no session holds as its pr link: the session links it as custom, its branch is checked out in one of the session's worktrees other than the primary, or the session's add-link --type pr was skipped for it. A link the agent only mentioned (a secondary link) doesn't count, nor does a fork's PR.

Each offer shows in the Inbox as "PR #N in owner/repo isn't watched". Accept one with crow spawn-child --parent <session> --pr <url>: a child session takes the PR (and the worktree it is checked out in) and watches it, and crowd tells the session's agent if its worktree was taken over. Dismiss one with crow pr-offer dismiss when it isn't separate work; that PR is never offered to that session again. Crow only offers: it never spawns the child by itself.

Subcommands: [`list`](#crow-pr-offer-list), [`dismiss`](#crow-pr-offer-dismiss).

---

## `crow pr-offer dismiss`

Say a second PR isn't separate work: never offer it to this session again.

```
crow pr-offer dismiss --session <session> --url <url>
```

Records the PR (by owner/repo and number, so another spelling of the URL matches) on the session, and its offer goes at once. Dismissing a PR twice changes nothing (already_dismissed). To give the PR its own session instead, run crow spawn-child --parent <session> --pr <url>.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | The session the offer is for (session UUID) |
| `--url` | `<url>` | yes | The pull request's URL |

---

## `crow pr-offer list`

List the open second-PR offers, oldest first.

```
crow pr-offer list [--session <session>]
```

Each offer has session_id, session_name, url, number, repo, branch, since and reasons: custom_link (the session links it as custom), worktree (its branch is checked out in a non-primary worktree of the session) and add_link_skip (add-link --type pr skipped it). The same offers ride on each list-sessions row as pr_offers.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | no | Only this session's offers (session UUID) |

---

## `crow queue`

List, remove or send an SDK session's queued messages.

```
crow queue <list|remove|send-now>
```

A message sent to an SDK session with crow send --queue (or queued in the web view) waits in crowd's queue for the session. When a turn ends normally crowd sends the first queued message as the next turn. After a Stop, a Force stop or a failed turn the queue is paused ("paused": true) and nothing starts on its own: send a message, or crow queue send-now, to go on.

Subcommands: [`list`](#crow-queue-list), [`remove`](#crow-queue-remove), [`send-now`](#crow-queue-send-now).

---

## `crow queue list`

List an SDK session's queued messages, in the order they go.

```
crow queue list --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow queue remove`

Take a message out of an SDK session's queue.

```
crow queue remove --session <session> --id <id>
```

Prints the queue after it, with "removed" and the message taken out ("entry"). Removing a message that is no longer queued (sent or removed already) prints "removed": false and exits 0.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--id` | `<id>` | yes | The queued message's id (crow queue list) |

---

## `crow queue send-now`

Send a queued message now.

```
crow queue send-now --session <session> [--id <id>]
```

Sends the message (the first queued one without --id) into the running turn, as a steer, or as a new turn when none is running, and lifts a pause. Prints the queue after it, with "sent" and "mode" (steer or queue). A message that is no longer queued prints "sent": false and exits 0. Refused while the agent waits on an approval or a question.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--id` | `<id>` | no | The queued message's id (default: the first) |

---

## `crow quick-action`

Dispatch a PR quick action into a session's agent terminal.

```
crow quick-action --session <session> --action <action> [--head-sha <head-sha>] [--via-agent]
```

A skipped dispatch is reported as {"dispatched": false, "reason": "…"} with a zero exit code — the RPC succeeded, the session just had no terminal to send to (or no linked PR). Check `dispatched` rather than the exit code. On a GitHub session, mergePR merges through the daemon after re-checking the PR, with no agent involved, and prints {"direct": true, "result": "merged|refused|branch_updating|on_train|merge_failed", …}. Check `result` there: `dispatched` is true only for "merged". --via-agent sends the merge prompt instead. Where the merge train acts (crow merge-train set), mergePR sets the PR to Ship and puts it at the front of the train, which merges it: "on_train", also with --via-agent. Run inside a Crow session ($CROW_SESSION_ID set), the action names that session as its sender (from_session), so the target's attention record counts it under session, not as the operator's.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--action` | `<action>` | yes | Action: fixConflicts, addressChanges, fixChecks, mergePR, reReview |
| `--head-sha` | `<head-sha>` | no | mergePR only: merge only if the PR's head is still this commit (full or abbreviated SHA) |
| `--via-agent` | — | no | mergePR only: send the merge prompt to the agent instead of merging directly |

---

## `crow rebuild-scorecard`

Backfill analytics snapshots and recompute the scorecard.

```
crow rebuild-scorecard
```

Idempotent, and overlapping callers coalesce into one rebuild. Errors when telemetry is disabled — there is no database to rebuild from.

---

## `crow recreate-terminal`

Recreate a terminal to restore full scrollback (CROW-804).

```
crow recreate-terminal --session <session> --terminal <terminal>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--terminal` | `<terminal>` | yes | Terminal UUID |

---

## `crow refresh-tickets`

Re-poll the ticket provider now.

```
crow refresh-tickets
```

---

## `crow relaunch-agent`

Relaunch a session's agent into a new terminal (CROW-1295).

```
crow relaunch-agent --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow release`

Plan releases, follow them, and record how each repo releases. Never tags, approves or deploys.

```
crow release <plan|changes|hold|ask|clear|order|add-read|note|rollback|watch|list|show|urls|recipe>
```

Subcommands: [`plan`](#crow-release-plan), [`changes`](#crow-release-changes), [`hold`](#crow-release-hold), [`ask`](#crow-release-ask), [`clear`](#crow-release-clear), [`order`](#crow-release-order), [`add-read`](#crow-release-add-read), [`note`](#crow-release-note), [`rollback`](#crow-release-rollback), [`watch`](#crow-release-watch), [`list`](#crow-release-list), [`show`](#crow-release-show), [`urls`](#crow-release-urls), [`recipe`](#crow-release-recipe).

---

## `crow release add-read`

Note a read-only check a planned release turned out to need.

```
crow release add-read --release <release> --check <check>
```

Crow only lists it, marked as added after the plan. It runs none of them. Checks known in time go in the plan: `crow release plan --read`.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--check` | `<check>` | yes | The check, in words or as the command |

---

## `crow release ask`

Record a question that blocks a release until it is answered.

```
crow release ask --release <release> --question <question> [--change <change>]
```

Answer it with `crow release clear --id q1 --note "<answer>"`.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--question` | `<question>` | yes | The question |
| `--change` | `<change>` | no | The change it is about: a pull request (123 or #123) or a commit in the list |

---

## `crow release changes`

List what a release of a repo would ship, and record nothing.

```
crow release changes --repo <repo> [--commit <commit>] [--since <since>]
```

The last tag is the nearest v* tag of origin before the commit. For other tag names, pass --since.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo: owner/name |
| `--commit` | `<commit>` | no | The end of the range: a SHA, or a tag or branch of origin (default: origin's default branch) |
| `--since` | `<since>` | no | The start of the range: a SHA, or a tag or branch of origin (default: the last tag) |

---

## `crow release clear`

End a hold, or answer a question.

```
crow release clear --release <release> --id <id> [--note <note>]
```

It stays in the record, with when it ended and the note.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--id` | `<id>` | yes | The hold or question, e.g. h1 or q1, as `crow release show` lists them |
| `--note` | `<note>` | no | Why the hold ended, or the answer. A question needs one |

---

## `crow release hold`

Say a release must not be tagged, and why.

```
crow release hold --release <release> --reason <reason> [--change <change>]
```

A hold blocks the whole release, also when it names one change: a pinned commit can't leave a change out. End it with `crow release clear`.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--reason` | `<reason>` | yes | Why it must wait |
| `--change` | `<change>` | no | The change it is about: a pull request (123 or #123) or a commit in the list |

---

## `crow release list`

List the releases, newest first.

```
crow release list [--repo <repo>]
```

blockers says what stands between each one and its tag. unreadable lists the records and recipes whose file is damaged, and where it is.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | no | Only this repo: owner/name |

---

## `crow release note`

Note a risky change, a check, a baseline, a test, a check for later, a finding or a test object, for the release's card.

```
crow release note --release <release> --kind <kind> --name <name> [--result <result>] [--note <note>] [--effect <effect> ...] [--does <does>] [--when <when>] [--test <test>] [--by <by>] [--remove]
```

The card in the release's session shows them. Crow runs none of them, and starts a session only for a later check. The same kind and name again replaces the note. A check counts only for the commit the release was pinned to when you noted it. A plan reads Ready to tag once it has a passed check for its commit, none that failed or is still to repeat from another commit, no missing baseline, and nothing that blocks it.

risk      --name is a change (#123, 123 or a SHA), --note says why
check     --result passed or failed
baseline  --result taken or missing
test      --result open, passed, failed or skipped
later     --result open, passed, failed, skipped or not_needed: a check that waits for a date
finding   --result open or filed: what the tests turned up
object    --result left or cleaned: what a test made in production, with how to clean it up in --note

While the trial release.approvals is on, say what a test does when you list it, with --does and one --effect for each thing it does. `--effect none` is for a test that only reads. The operator approves those words, and changed words need a new approval. A result leaves both as they are.

List a check that has to wait, such as "no new errors after a day", as later: --when deploy+1d is one day after the version was live, --test names the test whose approval covers it, and --note says what to look at. With the trial on, Crow starts a session when it is due and covered. With --by person it asks the operator. A result other than passed needs a --note: the evidence, or why it isn't checked.

Give a test that needs AWS the same name in `crow aws wait --step`, so the card can tell it from the tests that can run without it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--kind` | `<kind>` | yes | What it is: risk, check, baseline, test, later, finding or object |
| `--name` | `<name>` | yes | The change, or what was checked, measured, tested, found or left |
| `--result` | `<result>` | no | How it went. What it can be depends on the kind |
| `--note` | `<note>` | no | Why the change is risky, or a few words more |
| `--effect` | `<effect>` _(repeatable)_ | no | What a test does besides reading: writes, spends or reaches_people, or none. Repeatable |
| `--does` | `<does>` | no | What a test does, in words, for the operator to approve |
| `--when` | `<when>` | no | When a later check is due: deploy+1d to deploy+99d, days after the version is live |
| `--test` | `<test>` | no | The --name of the test a later check belongs to: its approval covers the check |
| `--by` | `<by>` | no | Who does a later check: session (the default) or person |
| `--remove` | — | no | Take the note away |

---

## `crow release order`

Make a release wait until another one is live.

```
crow release order --release <release> --after <after> [--remove]
```

Both must be planned. A circle is refused.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--after` | `<after>` | yes | The release that must be live first: owner/name@version |
| `--remove` | — | no | Stop waiting for it |

---

## `crow release plan`

Record a release: pin its commit and list the changes since the last tag.

```
crow release plan --release <release> [--commit <commit>] [--since <since>] [--move] [--session <session>] [--page <page>] [--read <read> ...] [--no-tag <no-tag> ...]
```

Nothing is tagged. Run it again to list the changes again: the holds, questions and order stay, and so does the pinned commit unless --commit names another one and you pass --move. A start you chose with --since stays until you pass another. A version origin already has a tag for is refused. From then on Crow looks for the tag on GitHub and follows what it starts: see `crow release show`.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--commit` | `<commit>` | no | What to ship: a SHA, or a tag or branch of origin (default: origin's default branch) |
| `--since` | `<since>` | no | Where the changes start: a SHA, or a tag or branch of origin (default: the last tag) |
| `--move` | — | no | Pin an existing plan to another commit |
| `--session` | `<session>` | no | The session that works on it (default for a new plan: $CROW_SESSION_ID) |
| `--page` | `<page>` | no | The release's page on claude.ai |
| `--read` | `<read>` _(repeatable)_ | no | A read-only check this release needs that isn't in the recipe, in words or as the command. Repeatable. Crow only lists it |
| `--no-tag` | `<no-tag>` _(repeatable)_ | no | Hours in which it must not be tagged, in this Mac's time: 22:00-06:00, or with days 'fri 16:00-24:00'. Repeatable. 'none' ends them |

---

## `crow release recipe`

Read and write how a repo releases.

```
crow release recipe <set|show>
```

Subcommands: [`set`](#crow-release-recipe-set), [`show`](#crow-release-recipe-show).

---

## `crow release recipe set`

Save a repo's recipe as a draft.

```
crow release recipe set --repo <repo> --file <file>
```

The format is in docs/releases.md. A recipe holds three kinds of check: github_job, version_url and release_files. Anything else is refused with a reason, a shell command included. A changed recipe is a new version and a draft until the operator approves it. The same recipe again changes nothing.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo: owner/name |
| `--file` | `<file>` | yes | The recipe, a JSON file, or - for stdin |

---

## `crow release recipe show`

Show a repo's recipe, and whether it is a draft.

```
crow release recipe show --repo <repo> [--recipe-version <recipe-version>]
```

lane_shared_with lists the other repos whose recipe names the same lane.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | yes | The repo: owner/name |
| `--recipe-version` | `<recipe-version>` | no | An earlier version, by number (default: the newest) |

---

## `crow release rollback`

Write down the commands that roll a release back, or how running them went. Runs nothing.

```
crow release rollback --release <release> [--command <command> ...] [--result <result>] [--note <note>] [--remove]
```

The card shows the exact commands, and the operator approves those words. Run them only once rollback.approval in `crow release show` names an approval: those commands, in that order, once. Other commands end the approval, and need a new one. Then say how it went with --result. Until then no other release of the repo or its lane is tagged.

It needs the trial release.approvals.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |
| `--command` | `<command>` _(repeatable)_ | no | A command, as it will be run, on one line. Repeatable, in order |
| `--result` | `<result>` | no | How running them went: done or failed |
| `--note` | `<note>` | no | What the commands do, or what happened |
| `--remove` | — | no | Take the commands away |

---

## `crow release show`

Show one release's whole record.

```
crow release show --release <release>
```

watch.state says where it is: planned, tagged_elsewhere, tagged, running, failed_before_deploy, deploy_failed, live, live_with_failed_check, published, published_with_failed_check, publish_failed, nothing_to_deploy or cant_tell. watch.detail says it in words, watch.history has each change with its time, and watch.red_jobs lists the jobs that ended red. watching is false once Crow stopped looking.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |

---

## `crow release urls`

List the version URLs in the recipes, and which of them Crow may read.

```
crow release urls [--repo <repo>]
```

Only the operator allows one, in the web UI: Settings → Integrations → Releases.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--repo` | `<repo>` | no | Only this repo: owner/name |

---

## `crow release watch`

Look at a release on GitHub now, and go on following it.

```
crow release watch --release <release>
```

Crow follows a planned release by itself. Use this for an answer right now, or to follow one again that Crow stopped looking at, such as a failed run someone re-ran days later. It only reads.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--release` | `<release>` | yes | The release: owner/name@version, e.g. acme/api@v0.6.0 |

---

## `crow reload-tmux-config`

Reload the bundled tmux config into the running server.

```
crow reload-tmux-config
```

Runs `tmux source-file` against the bundled crow-tmux.conf. Non-destructive: windows, sessions, and running agents are unaffected. Errors if the tmux server isn't running or the bundled config is missing.

---

## `crow remove-link`

Remove a link from a session.

```
crow remove-link --session <session> [--id <id>] [--url <url>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--id` | `<id>` | no | Link ID (from list-links) |
| `--url` | `<url>` | no | Link URL (alternative to --id) |

---

## `crow rename-session`

Rename a session.

```
crow rename-session --session <session> <name>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<name>` | yes | New name |

---

## `crow rename-terminal`

Rename a terminal tab.

```
crow rename-terminal --session <session> --terminal <terminal> <name>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--terminal` | `<terminal>` | yes | Terminal UUID |
| _(positional)_ | `<name>` | yes | New name |

---

## `crow reorder-manager`

Move an extra Manager above or below another in the sidebar.

```
crow reorder-manager --session <session> [--before <before>] [--after <after>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Extra Manager session UUID to move |
| `--before` | `<before>` | no | Place it immediately before this extra Manager |
| `--after` | `<after>` | no | Place it immediately after this extra Manager |

---

## `crow restart-manager`

Relaunch the Manager's agent process in place.

```
crow restart-manager
```

Tears down the Manager's dead terminal surface and recreates a fresh one (new terminal UUID) with the current remote-control / auto-permission args. The Manager session row and its id are preserved.

Only the primary Manager session is restarted — secondary Managers are untouched.

---

## `crow restart-tmux-server`

Restart the tmux server, rebuilding every terminal (destructive).

```
crow restart-tmux-server
```

Kills the shared tmux server — every agent in every session dies — then relaunches each persisted terminal (the Manager via its stored command, work sessions via `claude --continue`).

The web UI confirms first; from the CLI the caller owns that choice, the same stance as `recreate-terminal`.

Returns as soon as the teardown is done — the per-terminal rebuild continues in the background, so don't chain a `crow send` straight after this or you'll race a half-rebuilt surface.

---

## `crow resync-jira`

Re-sync Jira ticket statuses from Crow session state.

```
crow resync-jira
```

---

## `crow retry-auto-merge`

Retry auto-merge on the session's PR after its blocker is fixed.

```
crow retry-auto-merge --session <session>
```

Crow's auto-merge watcher stops trying a PR it can't merge (a failed merge, no Crow-Session trailer, an update-branch that already ran at this commit) and remembers that until crowd restarts. Once the blocker is fixed, this clears what the watcher remembers about the PR and re-evaluates it now, on a fresh fetch, with every merge gate applied again.

The response lists what was cleared (`cleared`), the attempt the re-evaluation started (`dispatch`: none, updateBranch or directMerge), and the verdict before and after (`previous_state`, `auto_merge_state`). A `warning` means nothing will merge the PR: the watcher is off, or the same block came back. Refused for review sessions, sessions and Managers without a linked PR, and while an attempt is running on the PR.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow retry-readiness`

Re-arm the readiness watch for a stuck terminal.

```
crow retry-readiness --terminal <terminal>
```

Starts a longer-budget readiness watch on a terminal whose first attempt timed out, clearing the Retry overlay in the UI.

Takes only `--terminal` — no `--session` flag.

The daemon applies this only to a terminal that timed out or never reached shell-ready; in any other state it is a no-op. `{"ok": true}` means the request was accepted, not that a watch was re-armed.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--terminal` | `<terminal>` | yes | Terminal UUID |

---

## `crow review`

Act on a PR review session's clone.

```
crow review <restrip|body-dir|post|self-start|line>
```

Subcommands: [`restrip`](#crow-review-restrip), [`body-dir`](#crow-review-body-dir), [`post`](#crow-review-post), [`self-start`](#crow-review-self-start), [`line`](#crow-review-line).

---

## `crow review body-dir`

Make a private directory for one PR review's body.

```
crow review body-dir --pr <pr> [--session <session>]
```

Creates a new directory under $TMPDIR (mode 0700, random name) and records the PR in it. Write the review body to the printed body_file, then post it with `crow review post`, which refuses a body from any other PR's directory. Every review gets its own directory, so two reviews that overlap can't post each other's text.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--pr` | `<pr>` | yes | Pull request URL (https://<host>/<owner>/<repo>/pull/<N>) |
| `--session` | `<session>` | no | Review session UUID, used in the directory name (usually "$CROW_SESSION_ID") |

---

## `crow review line`

Write this round's review line into the PR body.

```
crow review line --pr <pr> [--round <round>] [--baseline <baseline>] --approve --request-changes [--growth-note] [--agent <agent>]
```

Reads the PR with `gh pr view`, replaces the line that starts with `<!-- crow:review-line -->` (or adds one at the end), and saves the body with `gh pr edit --body-file`, changing nothing else. The line names the reviewing agent, the round, the diff size, the growth note's baseline and the verdict. Pass --round, --baseline and --growth-note exactly as Crow passed them to the review; --growth-note only adds "growth note" to the line. Nothing reads the line back: Crow keeps the round count and the baseline itself. Exits non-zero when gh can't read or save the PR.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--pr` | `<pr>` | yes | Pull request URL (https://<host>/<owner>/<repo>/pull/<N>) |
| `--round` | `<round>` | no | The round Crow passed to the review, a number |
| `--baseline` | `<baseline>` | no | The baseline Crow passed to the review, <lines>@<round> |
| `--approve` | — | yes | The round's verdict |
| `--request-changes` | — | yes | The round's verdict |
| `--growth-note` | — | no | Crow passed --growth-note to the review: the diff has grown since the baseline. Doesn't affect the verdict |
| `--agent` | `<agent>` | no | The reviewing agent's name (default: from CROW_AGENT_DISPLAY_NAME / CROW_AGENT_KIND) |

---

## `crow review post`

Check a review body against its PR and verdict, then post it with gh pr review.

```
crow review post --pr <pr> --body-file <body-file> --approve --request-changes [--check-only] [--self-review] [--head-sha <head-sha>]
```

Posts only when the body file is the one `crow review body-dir` made for this PR, the body has exactly one `**Recommendation:** Approve` or `**Recommendation:** Request Changes` line matching the flag, and exactly one `**PR:** owner/repo#N` line naming this PR. Otherwise it prints `REFUSED to post:` and why, exits non-zero, calls nothing and keeps the file. After a successful post it removes the body directory.

With --self-review --head-sha <sha> (CROW-1766), for a PR the gh viewer wrote in a repo a workspace opts in with --self-review-repo: the same checks, then `gh pr review --comment` and the crow/review commit status on that SHA, success for --approve and failure for --request-changes. It refuses a PR someone else wrote and a repo no workspace opts in.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--pr` | `<pr>` | yes | Pull request URL (https://<host>/<owner>/<repo>/pull/<N>) |
| `--body-file` | `<body-file>` | yes | The body_file `crow review body-dir` printed |
| `--approve` | — | yes | The verdict: --approve or --request-changes (never a comment) |
| `--request-changes` | — | yes | The verdict: --approve or --request-changes (never a comment) |
| `--check-only` | — | no | Run every check and print the result, but don't post |
| `--self-review` | — | no | Your own PR in a self-review repo: post a comment review and set the crow/review status (needs --head-sha) |
| `--head-sha` | `<head-sha>` | no | With --self-review: the full SHA of the commit the review read |

---

## `crow review restrip`

Remove PR-supplied harness config from a review session's clone.

```
crow review restrip --session <session>
```

Run right after `gh pr checkout` in a review session. Checkout restores the PR head's harness config (.cursor, .grok, .agents, .agent, _agents, _agent, .gemini, .muse, .codex, .mcp.json, .claude/settings.json, .claude/settings.local.json), and this removes it again (CROW-960).

The daemon does the removal, outside the agent's sandbox, because Claude Code's sandbox blocks writes to .claude/settings*.json. It acts only on the session's own clone under {devRoot}/crow-reviews/, and refuses any other kind of session. Working tree only: the files stay in git, so `git show HEAD:<path>` still shows them. It never deletes .claude/ itself.

After removing, it checks every path again. If anything is left, it exits non-zero with the paths and reasons, and the review must stop.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Review session UUID (usually "$CROW_SESSION_ID") |

---

## `crow review self-start`

If this review is of your own PR in a self-review repo, set crow/review to pending.

```
crow review self-start --pr <pr> --head-sha <head-sha>
```

Run after `gh pr checkout` and `crow review restrip`, with --head-sha set to the commit the review will read (`git rev-parse HEAD`). When a workspace opts the repo in with --self-review-repo and the gh viewer wrote the PR, it sets the crow/review commit status to pending on that SHA and prints "self_review": true; post the review later with `crow review post --self-review --head-sha <the same SHA>`. Otherwise it sets nothing and prints "self_review": false with the reason. With "own_pr": false, someone else wrote the PR: post with --approve or --request-changes as usual. With "own_pr": true, the viewer wrote it and self-review is off for the repo: stop the review. If gh or the daemon can't answer, or the status can't be set, it exits non-zero.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--pr` | `<pr>` | yes | Pull request URL (https://<host>/<owner>/<repo>/pull/<N>) |
| `--head-sha` | `<head-sha>` | yes | The full SHA of the commit the review will read |

---

## `crow select-session`

Switch to a session.

```
crow select-session --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow send`

Send text to a session's agent, or to a terminal.

```
crow send --session <session> [--terminal <terminal>] [--queue] [--wait-ready] [--wait-ack] [--timeout <timeout>] [--allow-shell] <text>
```

Without --terminal the text goes to the session's agent: typed into its agent terminal, or, for a session on the SDK runtime, sent as one message (a trailing newline is dropped; inner newlines stay in it). A message sent to an SDK session while its agent works steers the running turn; --queue puts it in crowd's queue for the session (crow queue list), which sends it as a next turn once the running turn ends; after a Stop the queue waits until you send. When the agent is idle and nothing is queued, either starts a turn. Sending to an SDK session is refused while it waits on an approval or a question: answer it with crow approve or crow answer-question. --terminal types into that tmux terminal instead (a Shell tab, say). --wait-ready waits until the session's agent is idle before sending, and fails on timeout. An SDK session whose runner has stopped (a completed session left idle, or one whose idle runner Crow parked) needs no wait: the send starts a new runner on the same conversation, plain or with --queue. --wait-ack waits after the send until the agent picks the text up (agent_state moves to working, or last_prompt_at changes) and reports "accepted"; it exits non-zero with "accepted": false on timeout. Both wait on the session's agent, so with --terminal it must be the agent terminal (agent_terminal_id in get-session). Sending to the agent of a session whose context is large and whose prompt cache has expired (context.large and context.cache_expired in get-session) prints a warning on stderr; the text is still sent and stdout is unchanged. Text for a session's agent terminal is refused when the agent has exited and its pane is back at a shell, since the shell would run it as a command; relaunch the agent, or pass --allow-shell to type into the shell anyway. A bare agent launch (e.g. "claude --continue": the binary and its flags, nothing else) is allowed into a shell. Run inside a Crow session ($CROW_SESSION_ID set, as in a Manager), the send names that session as its sender (from_session): the target's attention record (get-session attention) counts it under session, not as one of the operator's touches.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--terminal` | `<terminal>` | no | Terminal UUID to type into (default: the session's agent) |
| `--queue` | — | no | SDK sessions: queue the message for after the running turn, instead of steering it |
| `--wait-ready` | — | no | Wait until the agent is idle and ready for input before sending |
| `--wait-ack` | — | no | After sending, wait until the agent picks the text up and report "accepted" |
| `--timeout` | `<timeout>` | no | Seconds each wait may take (default 60, max 3600). Default: `60.0`. |
| `--allow-shell` | — | no | Type into an agent terminal even when its pane is at a shell (the agent exited) |
| _(positional)_ | `<text>` | yes | Text to send |

---

## `crow set-agent-options`

Change an SDK session's model, effort, permission mode or ultracode.

```
crow set-agent-options --session <session> [--model <model>] [--effort <effort>] [--permission-mode <permission-mode>] [--ultracode <ultracode>]
```

The session keeps the change, so every later start, restart or recovery of its runner uses it. The running agent gets it now when no turn runs ("applied": "now"), or when the running turn ends ("after_turn"); with no runner it applies at the next start ("next_start"). --permission-mode is default (Supervised), acceptEdits (Auto-accept edits) or auto (Auto; on Claude Code, on models that have it; OpenCode and Antigravity have none). Grok Build has only default. --effort is a level of the session's agent: Claude Code's low, medium, high, xhigh or max, Codex's none, minimal, low, medium, high or xhigh, a variant of the OpenCode model, or one the Grok or Antigravity model lists. Another level, a model this session's agent doesn't offer, an effort level the model doesn't support, or Auto on a model without it, is refused. When that list isn't known (the session's Claude Code isn't running and hasn't reported it), the change is saved unchecked: "checked" is false and "warning" says so. --model default and --effort default go back to Claude Code's default model and the model's default effort. A new model keeps the session's effort only when its list shows the model offers it; otherwise the effort goes back to the default and "note" says so. "permission_mode" in the output is the mode Claude Code reports. --ultracode turns Claude Code's standing workflow orchestration on or off, which can use many more tokens. It needs the agent running, is not kept, and is off again once the session's runner stops.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--model` | `<model>` | no | Model id (get-agent-options lists them), or default |
| `--effort` | `<effort>` | no | Effort: a level of the session's agent (above), or default |
| `--permission-mode` | `<permission-mode>` | no | default, acceptEdits or auto |
| `--ultracode` | `<ultracode>` | no | true or false: Claude Code's ultracode, while its runner lasts |

---

## `crow set-autonomy`

Set who merges a session's PR: ship, ask or hold.

```
crow set-autonomy --session <session> <ship|ask|hold|clear>
```

The one merge setting per PR (crow#1977). The crow:merge label on the PR mirrors it: adding the label on GitHub sets ship, removing it sets ask.

ship: Crow merges the PR once it is approved, its checks pass and the merge gate has nothing else against it (crow merge-gate). Crow puts crow:merge on it, except while it has ci:full, when the label would run its full suite again.

ask (Ask me): Crow never merges it on its own. Once it is approved, the session shows as needing you, with Ship and Hold buttons.

hold: Crow leaves the PR alone: no merge, no branch update for being behind, no full test suite (ci:full comes off), and no place in the CI queue. You can still press Merge PR.

clear: back to the setting the session starts with. That is ask, unless the workspace sets another (crow workspace edit --default-merge), or lists the repo with --ship-repo and the session has no ticket. A Manager's PR always starts as ask.

A Manager has a setting while it has a PR linked (crow add-link --type pr); without one it is refused. Review sessions have none.

The older words still work: send and full-send mean ship, stop and full-stop mean hold.

The response carries the setting in force (autonomy, autonomy_source) and its seed: the text that tells the session's agent what the setting means for it. crowd gives the seed to the agent itself, so there is nothing to pass on; seed_delivery says what became of it (sent, held, pending, or given when the agent already has it).

Run inside a session, it can only tighten that session's own setting (ship to ask to hold): loosening it is the operator's call.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<ship\|ask\|hold\|clear>` | yes | The setting |

---

## `crow set-goal`

Set or clear the org-goal tag on a session.

```
crow set-goal --session <session> [--goal <goal>] [--clear]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--goal` | `<goal>` | no | Org goal/KPI this session's work ladders up to |
| `--clear` | — | no | Clear the org-goal tag |

---

## `crow set-locked`

Lock/unlock a session to protect it from auto-cleanup.

```
crow set-locked --session <session> <locked>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<locked>` | yes | Locked state: true or false |

---

## `crow set-mcp-writes-blocked`

Block/allow MCP writes (send_prompt, answer_question, set_session_status, retry_auto_merge, set_merge_setting, start_work, explore_todo, ticket_todo) for a session.

```
crow set-mcp-writes-blocked --session <session> <blocked>
```

With true, no MCP client can type into the session or change its status or merge setting: send_prompt and answer_question (sessions:prompt), set_session_status and retry_auto_merge (sessions:status) and set_merge_setting (sessions:merge) refuse it. On the primary Manager, start_work (sessions:spawn) refuses too, though nothing is typed there: that is how you turn it off. On a Manager a Scratch item is linked to, explore_todo and ticket_todo (sessions:spawn) refuse to point it at a new brief. It doesn't touch `set-locked`, which only exempts a session from auto-cleanup.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<blocked>` | yes | Blocked state: true or false |

---

## `crow set-pinned`

Deprecated alias for set-locked.

**Hidden** — not listed in `crow --help`.

```
crow set-pinned --session <session> <pinned>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<pinned>` | yes | Locked state: true or false |

---

## `crow set-runtime`

Switch a work session between the terminal and the SDK runtime, keeping its conversation.

```
crow set-runtime --session <session> <runtime> [--force]
```

Stops the session's agent on one runtime and resumes the same conversation by id on the other. Refused (and nothing changes) for a session mid-turn unless --force is given, for sessions other than a Claude Code or Codex work session, review or Manager (OpenCode keeps each runtime's conversations in a database of its own, so start a new session instead; Grok Build and Antigravity don't switch yet), for a session with no conversation to resume, for a Codex thread recorded in another folder or under another model provider, for terminal when Codex has archived the thread (run codex unarchive first), and for sdk while the SDK runtime flag is off. Switching to the runtime the session already uses prints changed:false.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<runtime>` | yes | Target runtime: terminal or sdk |
| `--force` | — | no | Switch even mid-turn: an SDK turn is interrupted, a terminal agent is closed |

---

## `crow set-session-active`

Return a session to active.

```
crow set-session-active --session <session>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow set-status`

Set session status.

```
crow set-status --session <session> <status> [--with-children]
```

paused is an older name for setting a session aside: it snoozes the session with no end time, as crow snooze-session --indefinitely --wake-on review,checks,closed does. An open session keeps its status; a completed or archived one is reopened as active. active ends a snooze.

Archiving a session that has live children (sessions crow spawn-child started from it, not completed or archived) leaves them running and says so in a warning. --with-children archives them too; it goes with archived only. Archiving a child never touches its parent.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<status>` | yes | Status: active, paused, inReview, completed, archived |
| `--with-children` | — | no | With archived: archive the session's live children too |

---

## `crow set-ticket`

Set ticket metadata.

```
crow set-ticket --session <session> [--url <url>] [--title <title>] [--number <number>] [--priority <priority>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--url` | `<url>` | no | Ticket URL |
| `--title` | `<title>` | no | Ticket title |
| `--number` | `<number>` | no | Ticket number |
| `--priority` | `<priority>` | no | Ticket priority: highest, high, medium, low, or lowest |

---

## `crow setup`

First-time setup for Crow.

```
crow setup [--dev-root <dev-root>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--dev-root` | `<dev-root>` | no | Development root path |

---

## `crow skin`

List, make, install and remove web UI skins.

```
crow skin <list|get|create|add|export|remove|default>
```

Subcommands: [`list`](#crow-skin-list), [`get`](#crow-skin-get), [`create`](#crow-skin-create), [`add`](#crow-skin-add), [`export`](#crow-skin-export), [`remove`](#crow-skin-remove), [`default`](#crow-skin-default).

---

## `crow skin add`

Validate a skin file and install it as a custom skin.

```
crow skin add <path> [--id <id>]
```

Copies the file into ~/Library/Application Support/crow/skins/. It must be a skin JSON file (see docs/web-skins.md); a malformed or invalid one is rejected with the reason. --id installs it under another id. Local only: the daemon reads the path, so it is refused over remote /rpc.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<path>` | yes | Path to a skin .json file |
| `--id` | `<id>` | no | Install under this id instead of the file's |

---

## `crow skin create`

Make a custom skin from an existing one.

```
crow skin create --from <from> --name <name> [--id <id>] [--set <TOKEN=VALUE> ...] [--set-light <TOKEN=VALUE> ...]
```

Copies --from, renames it, and applies --set (dark) and --set-light (light) overrides. TOKEN may omit the leading dashes: `--set accent=#7AA2F7` sets `--accent`. --set-light on a dark-only source gives the new skin a light mode built on Corveil's light palette.

```
crow skin create --from corveil-classic --name "Dusty" --set accent=#7AA2F7
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--from` | `<from>` | yes | Skin to start from (an id from `skin list`) |
| `--name` | `<name>` | yes | Display name |
| `--id` | `<id>` | no | Skin id (default: the name, lowercased and dashed) |
| `--set` | `<TOKEN=VALUE>` _(repeatable)_ | no | Dark-mode override (repeatable) |
| `--set-light` | `<TOKEN=VALUE>` _(repeatable)_ | no | Light-mode override (repeatable) |

---

## `crow skin default`

Set or clear the daemon-wide default skin.

```
crow skin default <set|clear>
```

A browser that has not picked a skin in Settings uses the default; one that has keeps its own choice.

Subcommands: [`set`](#crow-skin-default-set), [`clear`](#crow-skin-default-clear).

---

## `crow skin default clear`

Reset the default skin to Corveil.

```
crow skin default clear
```

---

## `crow skin default set`

Make a skin the default for browsers that haven't chosen one.

```
crow skin default set <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<id>` | yes | Skin id |

---

## `crow skin export`

Write a skin as a self-contained skin file.

```
crow skin export --id <id> [--out <out>]
```

Every token is written out, resolved against Corveil, so the file is a complete starting point: edit it, then `crow skin add` it under a new --id. Prints to stdout unless --out is given.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Skin id |
| `--out` | `<out>` | no | File to write (default: stdout) |

---

## `crow skin get`

Show one skin with every token resolved.

```
crow skin get --id <id>
```

A skin file only holds the tokens it changes; the rest fall back to Corveil. `get` fills them in, so `skin` lists every token as it applies.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Skin id |

---

## `crow skin list`

List the skins crowd serves, built in and custom, and the default.

```
crow skin list
```

---

## `crow skin remove`

Remove a custom skin (built-ins cannot be removed).

```
crow skin remove --id <id>
```

Browsers using it fall back to the default. If it was the default, the default is cleared back to Corveil (`default_cleared`).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Custom skin id |

---

## `crow snooze-session`

Set a session aside until a time; it wakes early only when it needs you.

```
crow snooze-session --session <session> [--until <until>] [--for <for>] [--indefinitely] [--wake-on <wake-on>]
```

The session moves to Later in the sidebar, folded by default, and an SDK session's runner parks as soon as nothing holds it. It keeps working: Crow's own prompts (a failing check, a change request) still reach its agent and don't end the snooze.

crowd checks every 30 s, browsers or not, and ends the snooze at its time, or earlier on the first of these that happens after it was snoozed: an approval, a question, a failed run, a message you send it (not another session's, an MCP client's or Crow's), its agent stopping, anything else that puts a session under Needs you (a merge or rebase Crow gave up on, an approved PR set to Ask me, a second PR, a release that waits on you), or a PR event named in --wake-on (review: a change request or a failing self-review; checks: a check newly failing; closed: merged or closed). A finished run never wakes it. A woken session shows a Woke pill until you open it.

Give one of --until (ISO 8601; with no zone it is local time), --for (90m, 3h, 1h30m, 2d, 1w) or --indefinitely. It is refused while the agent waits on an approval; with a question open it is allowed, and the question stays open. The primary Manager and a completed or archived session can't be snoozed.

With --indefinitely Crow also starts no work in the session by itself: it doesn't continue a turn a runner's exit cut short, a job run's remaining prompts wait until the snooze ends, and its PR isn't on the CI queue. A PR set to Ship still merges.

Crow snoozes a session by itself, with no end time, once it has been idle for 7 days (snoozed_for_idle: true). Such a snooze also ends when the agent works again. Turn it off with crow ui set --move-idle-to-later false.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--until` | `<until>` | no | Wake at this time: 2026-12-22T09:00 (local), or with a zone (…T15:00:00Z) |
| `--for` | `<for>` | no | Wake after this long: 90m, 3h, 1h30m, 2d, 1w |
| `--indefinitely` | — | no | Wake only on an event or crow unsnooze-session |
| `--wake-on` | `<wake-on>` | no | Also wake on these PR events: review, checks, closed (comma-separated) |

---

## `crow spawn-child`

Start a ticketless child session that owns one PR.

```
crow spawn-child [--parent <parent>] [--repo <repo>] [--task <task>] [--pr <pr>] [--workspace <workspace>] [--name <name>] [--base-branch <base-branch>] [--host <host>] [--agent <agent>] [--model <model>] [--effort <effort>] [--permission-mode <plan|default|acceptEdits|auto>] [--no-notify]
```

One session, one PR: Crow's automation watches one PR per session. When the work needs a second PR, start a child for it instead of opening it in this session. The child is a work session with no ticket, on the SDK runtime, with this session as its parent.

--repo REPO --task TEXT starts new work: a worktree {devRoot}/{workspace}/{repo}-{slug} on feature/{slug} off the default branch (or --base-branch), the slug made from the task, -2, -3 on a collision. The repo must be cloned in the workspace. The PR the child opens is linked to it by its branch.

--pr URL hands an open pull request to a child: the worktree {devRoot}/{workspace}/{repo}-pr-{number}-{slug} on the PR's branch, and the PR as the child's pr link from the start. If the branch is checked out in one of the parent's other worktrees, the child takes that worktree over. Refused for a fork, a closed PR, a PR another live session already holds, and a branch checked out anywhere else.

--parent defaults to $CROW_SESSION_ID, so a session's agent spawns its own child with no extra flags; --workspace defaults to the parent's. When --parent names a session other than the one this runs in (a Manager or the operator accepting a second-PR offer), crowd tells that session's agent when the child takes over one of its worktrees, and the output's parent_notice says whether it was told (sent, queued or not_sent). The child runs Claude Code, and inherits the parent's model and effort when the parent runs it too. --agent, --model, --effort and --permission-mode override them (crow start-options lists what each agent takes). A child's mode never allows more than its parent's. A parent may have defaults.maxLiveChildren live spawned children (5; crow defaults set --max-live-children). Needs the SDK runtime on for work sessions. Run outside a session with no --parent, it starts a top-level ticketless session (name its --workspace).

--host (the machines.picker trial, crow#1941) picks the machine a session with no parent runs on: this, another of your machines by label or id, or auto. It needs --workspace, --repo and --task, and takes no --parent: run inside a session, --host doesn't make that session the parent. This machine starts it as without --host. Another machine gets a ticketless work run through Corveil dispatch, pinned to it, with the repo as owner/repo (from its clone's origin here, or as given) and the task as its prompt, which it starts with its own spawn-child; the output is the run (run_id, dispatched, host), and crow dispatch-status <run_id> follows it. That machine needs the SDK runtime on for work sessions, the repo tracked by the workspace, and a clone of it in the workspace's folder, which Crow can't see from here, so auto keeps the session on this machine. Every pick goes to the pick log (crow machines picks).

Crow tells the parent about the child with one "[crow] Child ..." line in a message when the child's run ends, its PR merges or closes, or it opens a question or an approval, at most one line per child every defaults.childNoticeMinutes (10). A parent that is working gets it after its turn; one whose runner is stopped is resumed for it. --no-notify turns that off for this child.

The output is the new session: session_id, name, worktree_path, branch, parent_session_id, notify_parent, permission_mode, agent_started and, with --pr, pr_url and pr_link_id.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--parent` | `<parent>` | no | Parent session UUID (default: $CROW_SESSION_ID) |
| `--repo` | `<repo>` | no | Workspace repo the child works in (with --task) |
| `--task` | `<task>` | no | What the child should do: its first message (with --repo) |
| `--pr` | `<pr>` | no | An open GitHub pull request for the child to own |
| `--workspace` | `<workspace>` | no | Workspace name or UUID (default: the parent's) |
| `--name` | `<name>` | no | Session name (default: the worktree folder's) |
| `--base-branch` | `<base-branch>` | no | Branch a --task starts from (default: the repo's default branch) |
| `--host` | `<host>` | no | Machine a session with no parent runs on: this, a machine label or id, or auto (machines.picker trial) |
| `--agent` | `<agent>` | no | Agent kind (e.g. claude-code, codex); the configured one when omitted |
| `--model` | `<model>` | no | The SDK session's model |
| `--effort` | `<effort>` | no | The SDK session's effort level |
| `--permission-mode` | `<plan\|default\|acceptEdits\|auto>` | no | The SDK session's permission mode |
| `--no-notify` | — | no | Don't tell the parent when this child's run ends, its PR merges or closes, or it needs a person |

---

## `crow start-agent`

Start an SDK session's agent with its first prompt.

```
crow start-agent --session <session> [--prompt-file <prompt-file>] [--prompt <prompt>]
```

For a session created with `crow new-session --runtime sdk` (or with the SDK runtime as the configured default). The agent runs in the session's primary worktree, in plan mode, or auto mode when Settings → Automation launches new coder views in auto. A session that already has a conversation resumes it by id (for Codex, its thread; for OpenCode, Grok Build and Antigravity, their session). Refused for a terminal session, a session with no worktree, a session whose agent is already running, a Codex, OpenCode, Grok Build or Antigravity session when this host's codex, opencode, grok or agy is missing or too old or Crow's runner can't start it (the error says which), and an Antigravity session in a workspace with a gateway. Returns once the runner is up and, with a prompt, has accepted it; fails after 60 s (160 s for Grok Build, which can be slow to start, and 75 s for Antigravity), naming the step that didn't finish. Running it again after a failure finishes that launch: the runner left without its first message gets the prompt, once.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--prompt-file` | `<prompt-file>` | no | Read the first prompt from a file; '-' reads stdin |
| `--prompt` | `<prompt>` | no | The first prompt's text |

---

## `crow start-options`

List the agents a session can start with, and their models, efforts and modes.

```
crow start-options
```

One row per agent New offers (Claude Code, Codex, OpenCode, Grok Build and Antigravity): whether it is installed (available), the runtime a work session, a Manager and a review would get, sdk_problem when this host can't start it on the SDK runtime, and its models, effort_levels and permission_modes. The models are the ones a running session last reported. manager_permission_modes and manager_permission_mode are the modes a Manager on that agent takes and the one it starts in: OpenCode's have auto only while the operator lets its Managers run without asking, Grok Build has only plan and default, and Antigravity has no auto. defaults names the agent and mode each kind of session starts with.

---

## `crow start-preview`

Say what an issue or pull request link would start.

```
crow start-preview --url <url>
```

Reads the link and creates nothing. kind is issue, pull_request or unsupported; repo, number, title, author and state come from the tracker; workspace is where the session would be set up, and clones_repo whether the repo would be cloned there first; mine says whether a pull request is yours, and self_review whether its workspace reviews your own; session is the live session that already has the link; problem says why it can't be started, or what couldn't be read.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | An issue or pull request URL, or a Jira key |

---

## `crow start-review`

Start a review session for a pull request.

```
crow start-review --url <url> [--runtime <runtime>] [--agent <agent>] [--model <model>] [--effort <effort>] [--permission-mode <plan|default|acceptEdits|auto>]
```

Refuses a pull request the gh account wrote unless a workspace lists its repo as a self-review repo: nothing is cloned, no session is created, and it exits non-zero with the reason.

--runtime picks where the review agent runs: terminal (a tmux pane) or sdk (Crow's SDK runtime, whose agent loads none of the pull request's own .claude/ config, CLAUDE.md or .mcp.json, nor its .codex/, AGENTS.md or .agents/ skills, which Crow strips; a PR's skills can come back only between gh pr checkout and crow review restrip; nor its opencode.json or .opencode/). An OpenCode review asks you before each command. Without it, the review gets the runtime set for reviews (crow agents set --review-runtime). sdk needs the SDK runtime on (crow agents set --sdk-runtime true) and Claude Code, Codex or OpenCode as the review agent, the last two only where this host can start them on the SDK; otherwise it is refused and nothing is cloned.

--agent, --model, --effort and --permission-mode pick how the session's agent runs; `crow start-options` lists what each agent takes. A model, an effort or a mode needs the SDK runtime: a session that would run in a terminal refuses them, and nothing is created.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | Pull request URL |
| `--runtime` | `<runtime>` | no | How the review agent runs: terminal or sdk. Defaults to the runtime set for reviews. |
| `--agent` | `<agent>` | no | Agent kind (e.g. claude-code, codex); the configured one when omitted |
| `--model` | `<model>` | no | The SDK session's model |
| `--effort` | `<effort>` | no | The SDK session's effort level |
| `--permission-mode` | `<plan\|default\|acceptEdits\|auto>` | no | The SDK session's permission mode |

---

## `crow start-work`

Set up a work session for a ticket URL, with no LLM (deterministic /crow-workspace).

```
crow start-work --url <url> [--explore] [--cascade] [--cascade-flags <flags>] [--unattended] [--runtime <runtime>] [--agent <agent>] [--model <model>] [--effort <effort>] [--permission-mode <plan|default|acceptEdits|auto>]
```

Parses the GitHub, GitLab or Jira ticket URL, finds the workspace and clone, fetches the ticket, its default branch and any open PR, renders the skill's prompt, and runs the crow-workspace setup.sh. Names are fixed: {repo}-{number}-{slug}, the slug being the title's first four non-stopwords; an existing PR's branch is used as is. A GitHub repo with no clone here is cloned into the one workspace that claims it, unless a clone's origin has the repo's old name: then that clone is used. --cascade starts an epic's cascade session: it orders the epic's sub-tickets into waves, starts one child session per sub-ticket and opens no PR of its own. --cascade-flags is what /crow-cascade-epic takes after the URL. --explore starts an exploration session. --unattended embeds only comments from the repo's owners, members and collaborators, the ticket's author and you. --runtime terminal|sdk is passed to setup.sh. The output is setup.sh's JSON (status ok with session_id, terminal_id, runtime, worktree_path and branch; or status error with step, message and partial), plus retries, the known errors retried on the way, and cloned_path, the clone it made, if any. Exits 1 on status error.

--agent, --model, --effort and --permission-mode pick how the session's agent runs; `crow start-options` lists what each agent takes. A model, an effort or a mode needs the SDK runtime: a session that would run in a terminal refuses them, and nothing is created.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | Ticket / issue URL (GitHub, GitLab or Jira) |
| `--explore` | — | no | Start an exploration session (maps the ticket, no edits) |
| `--cascade` | — | no | Start the epic's cascade session, which starts a child session per sub-ticket |
| `--cascade-flags` | `<flags>` | no | What /crow-cascade-epic takes after the URL, as one argument, e.g. "--gate auto --wave 2" |
| `--unattended` | — | no | Embed only trusted comments, as a label-started session does |
| `--runtime` | `<runtime>` | no | How the agent runs: terminal or sdk. Defaults to the configured runtime. |
| `--agent` | `<agent>` | no | Agent kind (e.g. claude-code, codex); the configured one when omitted |
| `--model` | `<model>` | no | The SDK session's model |
| `--effort` | `<effort>` | no | The SDK session's effort level |
| `--permission-mode` | `<plan\|default\|acceptEdits\|auto>` | no | The SDK session's permission mode |

---

## `crow stop-agent-task`

Stop one background task of an SDK session (a command, Monitor or subagent), or all of them.

```
crow stop-agent-task --session <session> [--task <task>] [--all]
```

For a session on the SDK runtime. Stops the task named by --task (its task_id: the task.updated events in crow agent-events name it), or with --all every running task that isn't housekeeping, without stopping the session: the turn, if one runs, and the agent go on. Claude Code stops background commands, Monitors and subagents alike; stopping a subagent stops the commands it runs. Waits for each task to end, about 5 seconds at most, and prints {task_id, stopped, status} for one task, or {all, stopped, tasks: [...]} for all of them. A task that wasn't stopped carries a reason: not_running (it ended on its own first; status says how), timeout (it hadn't ended in time; the stop may still land), unsupported, failed or unknown_task. A --task that isn't running is refused. Exits non-zero when a task may still be running.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--task` | `<task>` | no | The task's task_id |
| `--all` | — | no | Stop every running task that isn't housekeeping |

---

## `crow telemetry`

View or change session-analytics collection.

```
crow telemetry <get|set>
```

Subcommands: [`get`](#crow-telemetry-get), [`set`](#crow-telemetry-set).

---

## `crow telemetry get`

Show the current telemetry settings.

```
crow telemetry get
```

---

## `crow telemetry set`

Change telemetry settings.

```
crow telemetry set [--enabled <enabled>] [--port <port>] [--retention-days <retention-days>]
```

Only the flags you pass change; at least one is required.

--enabled and --port are read once when crowd starts, and the port is baked into every agent launch's OTEL_EXPORTER_OTLP_ENDPOINT, so changing either returns "restart_required": true — restart crowd to apply it. --retention-days drives the prune that runs at startup, so it likewise applies at the next daemon start.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--enabled` | `<enabled>` | no | Enable the OTLP receiver (true or false) |
| `--port` | `<port>` | no | OTLP HTTP receiver port (1024-65535, default 4318) |
| `--retention-days` | `<retention-days>` | no | Days of telemetry to keep; 0 keeps forever (default 180) |

---

## `crow terminal`

View or change terminal wheel-scroll speed.

```
crow terminal <get|set>
```

Wheel-scroll tuning for the web terminal (CROW-835, ADR 0013). The wheel is routed by surface: plain-shell / review surfaces scroll their own scrollback, so the knob is lines per physical notch; agent TUIs (Claude Code, Cursor, the Manager) own their scrolling, so the knob is how many wheel notches are forwarded to the app per physical notch. Each surface gets its own value.

These are the two `AppConfig.terminal` fields the web Settings sliders write; this is the CLI half. Not to be confused with the terminal-*tab* verbs (`new-terminal`, `list-terminals`, `send`, …), which manage panes.

Subcommands: [`get`](#crow-terminal-get), [`set`](#crow-terminal-set).

---

## `crow terminal get`

Show the current terminal wheel-scroll settings.

```
crow terminal get
```

---

## `crow terminal set`

Change terminal wheel-scroll speed.

```
crow terminal set [--wheel-scroll-lines <wheel-scroll-lines>] [--agent-wheel-notches <agent-wheel-notches>]
```

Only the flags you pass change; at least one is required. Connected browsers pick the change up on their next scroll — no reload.

--wheel-scroll-lines sets scrollback lines per wheel notch on plain-shell and review surfaces (default 3). --agent-wheel-notches sets how many wheel reports are forwarded to the agent per physical notch (default 1 — one detent in, one out; raise it if agent scrolling feels too slow). Both floor at 1: a value of 0 would disable wheel scrolling on that surface.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--wheel-scroll-lines` | `<wheel-scroll-lines>` | no | Scrollback lines per wheel notch on plain-shell/review surfaces (minimum 1, default 3) |
| `--agent-wheel-notches` | `<agent-wheel-notches>` | no | Wheel notches forwarded to the agent per physical notch (minimum 1, default 1) |

---

## `crow todo`

Capture and promote Scratch items.

```
crow todo <add|list|get|edit|done|reopen|park|drop|delete|link|explore|ticket|work|talk>
```

Subcommands: [`add`](#crow-todo-add), [`list`](#crow-todo-list), [`get`](#crow-todo-get), [`edit`](#crow-todo-edit), [`done`](#crow-todo-done), [`reopen`](#crow-todo-reopen), [`park`](#crow-todo-park), [`drop`](#crow-todo-drop), [`delete`](#crow-todo-delete), [`link`](#crow-todo-link), [`explore`](#crow-todo-explore), [`ticket`](#crow-todo-ticket), [`work`](#crow-todo-work), [`talk`](#crow-todo-talk).

---

## `crow todo add`

Capture a Scratch item.

```
crow todo add <text> [--tag <tag>] [--priority <priority>] [--note <note>] [--workspace <workspace>] [--agent <agent>]
```

Every item carries an agent and a workspace, which Explore and Ticket launch the Manager with. Each resolves from the flag, then the Manager running this command when it is tagged with a workspace ($CROW_SESSION_ID), then the defaults (defaults.managerWorkspace; the Manager agent). Fails only when no workspace resolves.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<text>` | yes | Item text |
| `--tag` | `<tag>` | no | Comma-separated tags |
| `--priority` | `<priority>` | no | Priority: p1, p2, p3, or p4 |
| `--note` | `<note>` | no | Longer note |
| `--workspace` | `<workspace>` | no | Workspace the item belongs to (name or UUID) |
| `--agent` | `<agent>` | no | Coding agent Explore/Ticket launch with (e.g. claude-code, cursor) |

---

## `crow todo delete`

Delete a Scratch item.

```
crow todo delete --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow todo done`

Mark a Scratch item done.

```
crow todo done --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow todo drop`

Drop a Scratch item without filing a ticket.

```
crow todo drop --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow todo edit`

Update fields on an existing Scratch item.

```
crow todo edit --id <id> [--text <text>] [--note <note>] [--append-note <append-note>] [--priority <priority>] [--workspace <workspace>] [--agent <agent>] [--add-tag <add-tag> ...] [--remove-tag <remove-tag> ...]
```

Only the provided flags change. --add-tag / --remove-tag compose; they do not replace the whole list. --append-note adds a paragraph after the existing note (after --note, when both are given) instead of replacing it. --workspace "" clears the workspace; --agent "" clears the agent.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |
| `--text` | `<text>` | no | Replacement item text |
| `--note` | `<note>` | no | Replacement note |
| `--append-note` | `<append-note>` | no | Paragraph to add after the existing note |
| `--priority` | `<priority>` | no | Priority: p1, p2, p3, or p4 |
| `--workspace` | `<workspace>` | no | Workspace name or UUID; "" clears it |
| `--agent` | `<agent>` | no | Coding agent kind; "" clears it |
| `--add-tag` | `<add-tag>` _(repeatable)_ | no | Tag to add (repeatable) |
| `--remove-tag` | `<remove-tag>` _(repeatable)_ | no | Tag to remove (repeatable) |

---

## `crow todo explore`

Open a Manager and seed the item as an explore brief.

```
crow todo explore --id <id> [--agent <agent>] [--workspace <workspace>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |
| `--agent` | `<agent>` | no | Coding agent for this launch; the item's agent when omitted |
| `--workspace` | `<workspace>` | no | Workspace to tag the Manager with for this launch; the item's when omitted |

---

## `crow todo get`

Show one Scratch item.

```
crow todo get --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow todo link`

Attach a session, ticket, PR, or custom URL to a Scratch item.

```
crow todo link --id <id> --type <type> [--url <url>] [--session <session>] [--label <label>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |
| `--type` | `<type>` | yes | Link type: session, ticket, pr, or custom |
| `--url` | `<url>` | no | URL (required for ticket/pr/custom) |
| `--session` | `<session>` | no | Session UUID (for --type session) |
| `--label` | `<label>` | no | Badge label |

---

## `crow todo list`

List Scratch items.

```
crow todo list [--state <state>] [--tag <tag>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--state` | `<state>` | no | Only items in this state |
| `--tag` | `<tag>` | no | Only items with this tag |

---

## `crow todo park`

Park a Scratch item for later.

```
crow todo park --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow todo reopen`

Reopen a done, parked, or dropped item.

```
crow todo reopen --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow todo talk`

Send text to the item's linked Manager.

```
crow todo talk --id <id> <text>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |
| _(positional)_ | `<text>` | yes | Text to send (a trailing newline is added if missing) |

---

## `crow todo ticket`

Open a Manager that runs /crow-diagnose on the item.

```
crow todo ticket --id <id> [--agent <agent>] [--workspace <workspace>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |
| `--agent` | `<agent>` | no | Coding agent for this launch; the item's agent when omitted |
| `--workspace` | `<workspace>` | no | Workspace to tag the Manager with for this launch; the item's when omitted |

---

## `crow todo work`

Start a work session from the item's linked ticket.

```
crow todo work --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Todo UUID |

---

## `crow transition-ticket`

Transition a session's ticket to a pipeline status.

```
crow transition-ticket --session <session> --to <to>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--to` | `<to>` | yes | Target status: inProgress, inReview, or done |

---

## `crow tui`

TUI form-factor recording.

```
crow tui <record>
```

Subcommands: [`record`](#crow-tui-record).

---

## `crow tui record`

Start, stop, and inspect TUI recordings.

```
crow tui record <start|stop|mark|list|get|log|delete|hud|export>
```

Recordings live under Application Support/crow/tui-recordings/. They capture PTY bytes and keystrokes — opt-in, local-first, never uploaded. Watch is a poll of `log --since`, not a second tmux attach.

Subcommands: [`start`](#crow-tui-record-start), [`stop`](#crow-tui-record-stop), [`mark`](#crow-tui-record-mark), [`list`](#crow-tui-record-list), [`get`](#crow-tui-record-get), [`log`](#crow-tui-record-log), [`delete`](#crow-tui-record-delete), [`hud`](#crow-tui-record-hud), [`export`](#crow-tui-record-export).

---

## `crow tui record delete`

Delete a recording directory.

```
crow tui record delete --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Recording UUID |

---

## `crow tui record export`

Copy a recording to --dir (local filesystem; no RPC).

```
crow tui record export --id <id> --dir <dir> [--fixture]
```

Reads ~/Library/Application Support/crow/tui-recordings/<id>/ (or the Linux equivalent) on this host. --fixture writes geometry + detector inputs only — never the raw PTY byte stream.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Recording UUID |
| `--dir` | `<dir>` | yes | Destination directory |
| `--fixture` | — | no | Geometry + detector inputs only; no raw PTY bytes |

---

## `crow tui record get`

Show report.json plus dir/byte_size.

```
crow tui record get --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Recording UUID |

---

## `crow tui record hud`

Toggle the on-device diagnostics HUD for a session.

```
crow tui record hud --session <session> <mode>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| _(positional)_ | `<mode>` | yes | on or off |

---

## `crow tui record list`

List recordings.

```
crow tui record list [--session <session>] [--status <status>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | no | Filter by session UUID |
| `--status` | `<status>` | no | Filter by status (unbound\|recording\|sealed\|abandoned) |

---

## `crow tui record log`

Poll observations (CLI watch is this + --since, not a push transport).

```
crow tui record log --id <id> [--kind <kind>] [--since <since>]
```

Returns at most 256 KiB or 200 rows, plus next_since. Loop with --since to tail a live recording. There is no tui-record-watch RPC.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Recording UUID |
| `--kind` | `<kind>` | no | Only this observation kind |
| `--since` | `<since>` | no | Only observations with t > this daemon timestamp |

---

## `crow tui record mark`

Drop a marker and history dump.

```
crow tui record mark --id <id> [--note <note>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Recording UUID |
| `--note` | `<note>` | no | Marker note |

---

## `crow tui record start`

Start a recording (tmux sampler until a surface binds).

```
crow tui record start --session <session> [--terminal <terminal>] [--note <note>]
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--terminal` | `<terminal>` | no | Terminal UUID (required unless the session has exactly one) |
| `--note` | `<note>` | no | Operator note |

---

## `crow tui record stop`

Stop and seal a recording.

```
crow tui record stop --id <id>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--id` | `<id>` | yes | Recording UUID |

---

## `crow ui`

View or change UI display preferences.

```
crow ui <get|set>
```

Display preferences only — this does not start, stop, or open the web UI.

Settings are grouped by the config block they belong to, so `get` returns {"ui": {"sidebar": {...}}} and gains further blocks as more view options become configurable.

Subcommands: [`get`](#crow-ui-get), [`set`](#crow-ui-set).

---

## `crow ui get`

Show the current UI display preferences.

```
crow ui get
```

---

## `crow ui set`

Change UI display preferences.

```
crow ui set [--hide-session-details <hide-session-details>] [--brandmark-color <brandmark-color>] [--move-idle-to-later <move-idle-to-later>] [--switcher-enabled <switcher-enabled>] [--switcher-binding <switcher-binding>] [--switcher-capture-in-terminal <switcher-capture-in-terminal>] [--switcher-order <switcher-order>] [--switcher-preview <switcher-preview>] [--switcher-include <switcher-include> ...] [--chat-view <chat-view>] [--debug-mode <debug-mode>]
```

Only the flags you pass change; at least one is required. Connected browsers pick the change up within a couple of seconds — no reload.

--switcher-binding takes a modifier chord like `cmd+/` (the default) or `ctrl+space`, plus one sequence form: a leading `esc` is a prefix, not a modifier, so `esc+tab` means tap Esc, then Tab. A modifier chord commits on release of the modifier; a prefix chord holds nothing down, so the overlay stays open — the key or ←→ cycle, Enter switches, Esc cancels. Esc itself is never swallowed and still reaches the terminal.

`shift+tab` is rejected: coding agents cycle permission modes with it, and the switcher would swallow that keystroke in every focused terminal. A config still carrying it from an older Crow is migrated to the default on load. On a keyboard with no Cmd, use `ctrl+/`.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--hide-session-details` | `<hide-session-details>` | no | Hide ticket title and repo/branch lines in sidebar rows (true or false) |
| `--brandmark-color` | `<brandmark-color>` | no | Color of the particle crow brandmark: gold (default) or pink |
| `--move-idle-to-later` | `<move-idle-to-later>` | no | Move a session to Later by itself after 7 days idle (true or false; default true) |
| `--switcher-enabled` | `<switcher-enabled>` | no | Enable the session switcher overlay (true or false) |
| `--switcher-binding` | `<switcher-binding>` | no | Session switcher key chord (default: cmd+/; shift+tab is reserved by agents) |
| `--switcher-capture-in-terminal` | `<switcher-capture-in-terminal>` | no | Capture the switcher binding inside focused terminals (true or false) |
| `--switcher-order` | `<switcher-order>` | no | Session switcher ordering: mru or sidebar |
| `--switcher-preview` | `<switcher-preview>` | no | Fetch a tmux pane preview for the highlighted switcher card (true or false) |
| `--switcher-include` | `<switcher-include>` _(repeatable)_ | no | Include filter as key=value (managers, jobs, reviews, active, paused, in_review, completed, archived) |
| `--chat-view` | `<chat-view>` | no | Show the experimental web Chat view toggle in session headers (true or false; default false) |
| `--debug-mode` | `<debug-mode>` | no | Debug mode: diagnostic features such as the sidebar recording indicator (true or false; default false) |

---

## `crow unsnooze-session`

End a session's snooze now.

```
crow unsnooze-session --session <session>
```

The session goes back to Needs you or Working in the sidebar. This is your choice, not a wake, so it shows no Woke pill and last_snooze_wake_at stays as it was. A session that isn't snoozed is left as it is (was_snoozed: false).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |

---

## `crow update`

Update this machine's Crow with a trial start, or go back to the build before.

```
crow update <status|start|rollback>
```

crowd builds the new version while it keeps working, copies its state, and starts the new build on trial. A build that doesn't start, can't read the state or doesn't answer is taken back by itself, with the state as it was. Sessions keep running through all of it. crow machines builds shows your other machines.

Subcommands: [`status`](#crow-update-status), [`start`](#crow-update-start), [`rollback`](#crow-update-rollback).

---

## `crow update rollback`

Go back to the build before the last update.

```
crow update rollback [--wait]
```

Needs no network and no build. What happened since the update is kept: only what the newer build changed in Crow's files so that it could read them is taken back. Where the older build can't read a file that way, it gets the copy from the update plus the sessions, workspaces and jobs added since, and notes in crow update status says so. The older build gets a trial too, and the newer one comes back if it fails.

It works with crowd down: Crow then goes back when you next start it. One build is kept to go back to, so after a rollback there is none.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--wait` | — | no | Wait until the older build runs |

---

## `crow update start`

Build the newest Crow here, try it, and keep it if it works.

```
crow update start [--commit <commit>] [--build <build>] [--wait]
```

Builds the newest main in a clone of Crow's own, which takes minutes, so this returns at once with crow update status's answer and the update's id. --wait follows it to the end and exits 1 when Crow didn't end up on the new build. The clone you built Crow from isn't touched, and building there again by hand puts that build back in charge.

--commit takes another commit of main, not one older than this Crow: for that there is crow update rollback. --build tries a build you made yourself: the folder with crowd, crow and their bundles, such as .build/debug. A Crow app from a release can't be updated this way.

Only for this machine, and only from it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--commit` | `<commit>` | no | A commit of main to update to, by its hash (default: the newest) |
| `--build` | `<build>` | no | A folder with a finished build to try, instead of building |
| `--wait` | — | no | Wait until the new build is kept or taken back |

---

## `crow update status`

Show the running build, the one before it, and the last update.

```
crow update status
```

Prints {running, can_update, cannot_update_reason, can_roll_back, cannot_roll_back_reason, previous, last, log, log_line}. last is the last update or rollback: {id, kind, automatic, phase, from, to, reason, notes, started_at, updated_at}, or null. Its phase goes through building, stopping, snapshotting, preparing (a rollback), trial and watching (passed; a crash or a hang in the next 10 minutes still goes back by itself), to done, failed (nothing was changed) or rolled_back. automatic means that Crow went back by itself after the trial. notes says what a rollback couldn't keep. log_line is the build's last line of output while it builds.

---

## `crow version`

Show the local build and check for upstream updates.

```
crow version <check|get|set> [--check]
```

Bare `crow version` prints the stamped build version. Pass `--check` or run `crow version check` to compare against corveil/crow main via the daemon.

Subcommands: [`check`](#crow-version-check), [`get`](#crow-version-get), [`set`](#crow-version-set).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--check` | — | no | Compare this build against corveil/crow main |

---

## `crow version check`

Compare this build against corveil/crow main.

```
crow version check
```

---

## `crow version get`

Show version-update settings and the cached check result.

```
crow version get
```

---

## `crow version set`

Change version-update settings.

```
crow version set [--enabled <enabled>] [--interval-hours <interval-hours>]
```

Only the flags you pass change; at least one is required. --interval-hours is floored at 1 (hourly checks stay within GitHub's unauthenticated 60 req/hr limit).

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--enabled` | `<enabled>` | no | Enable periodic upstream checks (true or false) |
| `--interval-hours` | `<interval-hours>` | no | Hours between automatic checks (minimum 1, default 1) |

---

## `crow wait`

Wait until a session's agent reaches a state (idle, working, ...).

```
crow wait --session <session> --until <until> [--timeout <timeout>]
```

Polls the session's agent_state (see get-session) until it equals --until, then prints the session's readiness fields. Fails when the agent exits first (unless --until exited), when the session has no agent terminal, or on timeout.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | yes | Session UUID |
| `--until` | `<until>` | yes | State to wait for: starting, idle, working, waiting_permission, usage_limited, exited |
| `--timeout` | `<timeout>` | no | Seconds to wait before failing (default 60, max 3600). Default: `60.0`. |

---

## `crow web-diag`

Read the web UI's diagnostic log.

```
crow web-diag <tail>
```

Each open web UI page sends crowd a snapshot about every 60 s (DOM, chat and sidebar counts, running animations, canvases, main-thread stalls, the current view) and an event for each WebGL context loss, visibility change, pagehide/pageshow, online/offline and /rpc reconnect. Every event carries the page load's client_id, the browser's user agent (ua), ts (the browser's clock), t (ms since that page loaded) and received_at (crowd's clock). No prompts, transcript text or keys are logged.

The log is ~/.local/share/crow/web-diag.jsonl, capped at 2 MiB with one rotated generation (web-diag.jsonl.1).

Subcommands: [`tail`](#crow-web-diag-tail).

---

## `crow web-diag tail`

Print the newest web UI diagnostic events, oldest first.

```
crow web-diag tail [--client <client>] [--since <since>] [--type <type>] [--limit <limit>]
```

clients lists one row per page load that matched (client_id, ua, events, first_received_at, last_received_at); events are the newest --limit of them. --since filters on received_at. Look for webgl_context_lost and compare the snapshots before it.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--client` | `<client>` | no | One page load's client_id (or a prefix of it) |
| `--since` | `<since>` | no | Only events crowd received since then: 30s, 10m, 2h, 1d, or an ISO 8601 time |
| `--type` | `<type>` | no | Only this event type (snapshot, webgl_context_lost, visibility, ...) |
| `--limit` | `<limit>` | no | At most this many events (default 200, max 5000) |

---

## `crow web-password`

Manage the web-access password (local-only).

```
crow web-password <status|set|clear>
```

Subcommands: [`status`](#crow-web-password-status), [`set`](#crow-web-password-set), [`clear`](#crow-web-password-clear).

---

## `crow web-password clear`

Remove the web-access password.

```
crow web-password clear
```

With no password set, remote web access is off: crowd refuses every new web request that doesn't come from the machine it runs on. A remote tab that is already connected keeps its connection until it drops; restart crowd to end it now. Set a password again to turn remote access back on.

---

## `crow web-password set`

Set or change the web-access password.

```
crow web-password set [--stdin]
```

Prompts twice with echo off. For scripts, pipe the password and pass --stdin:

```
printf '%s' "$PW" | crow web-password set --stdin
```

There is no --password flag on purpose — a plaintext password in argv is visible in shell history and to local `ps`. Changing the password does not require the old one; the local-only gate is the control.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--stdin` | — | no | Read the password from stdin instead of prompting |

---

## `crow web-password status`

Report whether a web-access password is set.

```
crow web-password status
```

---

## `crow webhook`

Post an agent's last reply to Slack, Discord or a bot when it finishes.

```
crow webhook <list|set|remove|route|test>
```

crowd sends it, and the agent isn't told. It needs the trial session.webhooks (`crow flag on session.webhooks`).

`set` stores a webhook under a name. `route` says which one is used: by default, for a workspace, for a repo, or for one session. The nearest route wins and replaces the wider ones. A Manager follows only a route of its own.

Subcommands: [`list`](#crow-webhook-list), [`set`](#crow-webhook-set), [`remove`](#crow-webhook-remove), [`route`](#crow-webhook-route), [`test`](#crow-webhook-test).

---

## `crow webhook list`

List the webhooks, their last delivery, and the routes.

```
crow webhook list [--session <session>]
```

Addresses and header values are never printed.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--session` | `<session>` | no | Also say where this session's reply goes, and which route decided |

---

## `crow webhook remove`

Remove a webhook.

```
crow webhook remove <name>
```

Refused while a route uses it: its sessions would go to a wider route unnoticed.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<name>` | yes | The webhook's name |

---

## `crow webhook route`

Choose the webhook for everything, a workspace, a repo or a session.

```
crow webhook route <to> [--default] [--workspace <workspace>] [--repo <repo>] [--session <session>]
```

Give a webhook's name, off to send nothing, or inherit to drop the route and follow the next wider one: session, repo, workspace, default.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<to>` | yes | A webhook's name, off or inherit |
| `--default` | — | no | Every session no other route covers |
| `--workspace` | `<workspace>` | no | A workspace, by name or UUID |
| `--repo` | `<repo>` | no | A repo, as owner/repo |
| `--session` | `<session>` | no | One session, by UUID |

---

## `crow webhook set`

Add a webhook, or replace the one with this name.

```
crow webhook set <name> [--format <format>] [--header <header> ...] [--stdin]
```

Run it yourself, not through an agent: the address is a secret. It is asked for without showing it, and so is the value of each --header. With --stdin the first line is the address, and each further line a header as 'Name: value'.

The address is https://, or http:// to this machine. Replacing a webhook replaces its headers too, and keeps its routes.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<name>` | yes | A name for it: letters, digits, - and _ |
| `--format` | `<format>` | no | auto (by the address), json, slack or discord. Default: `auto`. |
| `--header` | `<header>` _(repeatable)_ | no | Name of a header to send, such as Authorization (repeatable) |
| `--stdin` | — | no | Read the address and headers from stdin |

---

## `crow webhook test`

Send a sample message to a webhook.

```
crow webhook test <name>
```

It is sent with the trial off too, and tried once.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| _(positional)_ | `<name>` | yes | The webhook's name |

---

## `crow work-on-issue`

Start a session on a ticket.

```
crow work-on-issue --url <url> [--wait] [--cascade] [--cascade-flags <flags>] [--agent <agent>] [--model <model>] [--effort <effort>] [--permission-mode <plan|default|acceptEdits|auto>]
```

crowd runs `crow start-work` for each URL, with no LLM and no Manager, and answers once the start is under way: "route":"start-work" and a status of dispatched or already_dispatching. What came of it goes to the dispatch log (`crow dispatch-log`). A setup that fails opens a Manager to finish it.

--cascade starts an epic's cascade session, as the board's Cascade does (crow start-work --cascade).

--wait answers when the setup has finished: status ok with session_id and session_name, or status error with step, message and the fallback_manager finishing it (exit 1). When the ticket is already being set up there is nothing to wait for: status already_dispatching, and exit 1 too.

--agent, --model, --effort and --permission-mode pick how the session's agent runs; `crow start-options` lists what each agent takes. A model, an effort or a mode needs the SDK runtime: a session that would run in a terminal refuses them, and nothing is created.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--url` | `<url>` | yes | Ticket / issue URL |
| `--wait` | — | no | Wait for the setup to finish and print what it did |
| `--cascade` | — | no | Start the epic's cascade session, which starts a child session per sub-ticket |
| `--cascade-flags` | `<flags>` | no | What /crow-cascade-epic takes after the URL, as one argument, e.g. "--gate auto --wave 2" |
| `--agent` | `<agent>` | no | Agent kind (e.g. claude-code, codex); the configured one when omitted |
| `--model` | `<model>` | no | The SDK session's model |
| `--effort` | `<effort>` | no | The SDK session's effort level |
| `--permission-mode` | `<plan\|default\|acceptEdits\|auto>` | no | The SDK session's permission mode |

---

## `crow workspace`

Manage workspaces (Settings → Workspaces).

```
crow workspace <list|get|repos|add|edit|remove>
```

A workspace maps to a folder under the dev root and decides which forge its repos live on, where its tickets come from, and what extra context its sessions get. --workspace accepts a name (case-insensitive) or a workspace UUID.

`add` and `edit` take the same field flags. On `edit` only the flags you pass change; an optional scalar clears with an empty string (--host ""), and a list or map clears with its --clear-* flag.

Subcommands: [`list`](#crow-workspace-list), [`get`](#crow-workspace-get), [`repos`](#crow-workspace-repos), [`add`](#crow-workspace-add), [`edit`](#crow-workspace-edit), [`remove`](#crow-workspace-remove).

---

## `crow workspace add`

Create a workspace.

```
crow workspace add --name <name> [--provider <provider>] [--host <host>] [--task-provider <task-provider>] [--jira-site <jira-site>] [--jira-project-key <jira-project-key>] [--jira-jql <jira-jql>] [--jira-status-backlog <jira-status-backlog>] [--jira-status-ready <jira-status-ready>] [--jira-status-in-progress <jira-status-in-progress>] [--jira-status-in-review <jira-status-in-review>] [--jira-status-done <jira-status-done>] [--clear-jira-status-map] [--custom-instructions <custom-instructions>] [--custom-instructions-file <custom-instructions-file>] [--review-instructions <review-instructions>] [--review-instructions-file <review-instructions-file>] [--always-include <always-include> ...] [--clear-always-include] [--auto-review-repo <auto-review-repo> ...] [--clear-auto-review-repos] [--exclude-review-repo <exclude-review-repo> ...] [--clear-exclude-review-repos] [--merge-without-review-repo <merge-without-review-repo> ...] [--clear-merge-without-review-repos] [--self-review-repo <self-review-repo> ...] [--clear-self-review-repos] [--hold-merge-for-self-review <hold-merge-for-self-review>] [--default-merge <default-merge>] [--clear-default-merge] [--ship-repo|--full-send-repo <ship-repo> ...] [--clear-ship-repos|--clear-full-send-repos] [--cross-model-review <cross-model-review>] [--session-env <session-env> ...] [--clear-session-env] [--upload-session-logs <upload-session-logs>] [--review-blocking-severity <review-blocking-severity> ...] [--clear-review-blocking-severities] [--pr-update-strategy <pr-update-strategy>] [--clear-pr-update-strategy]
```

Only --name is required; every other field takes its documented default and can be set later with `crow workspace edit`. The name becomes a directory under the dev root, so it cannot contain / or :, cannot be "." or "..", and must not collide with an existing workspace (case-insensitively).

Creating a workspace does not create its directory — the daemon scaffolds it on next launch.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--name` | `<name>` | yes | Workspace name (becomes a folder under the dev root) |
| `--provider` | `<provider>` | no | Code/PR host: github or gitlab |
| `--host` | `<host>` | no | GitLab host, e.g. gitlab.example.com (GitLab workspaces only; "" clears) |
| `--task-provider` | `<task-provider>` | no | Where tickets live: github, gitlab, or jira ("" follows the code provider) |
| `--jira-site` | `<jira-site>` | no | Atlassian site, e.g. acme.atlassian.net ("" clears) |
| `--jira-project-key` | `<jira-project-key>` | no | Jira project key, e.g. PROPS ("" clears) |
| `--jira-jql` | `<jira-jql>` | no | JQL for this workspace's ticket board ("" clears) |
| `--jira-status-backlog` | `<jira-status-backlog>` | no | Jira status name for Backlog ("" clears) |
| `--jira-status-ready` | `<jira-status-ready>` | no | Jira status name for Ready ("" clears) |
| `--jira-status-in-progress` | `<jira-status-in-progress>` | no | Jira status name for In Progress ("" clears) |
| `--jira-status-in-review` | `<jira-status-in-review>` | no | Jira status name for In Review ("" clears) |
| `--jira-status-done` | `<jira-status-done>` | no | Jira status name for Done ("" clears) |
| `--clear-jira-status-map` | — | no | Drop every Crow→Jira status mapping |
| `--custom-instructions` | `<custom-instructions>` | no | Free text appended to this workspace's session prompts ("" clears) |
| `--custom-instructions-file` | `<custom-instructions-file>` | no | Read --custom-instructions from a file; '-' reads stdin |
| `--review-instructions` | `<review-instructions>` | no | Free text added to this workspace's review-session prompts ("" clears) |
| `--review-instructions-file` | `<review-instructions-file>` | no | Read --review-instructions from a file; '-' reads stdin |
| `--always-include` | `<always-include>` _(repeatable)_ | no | Repo always listed in the prompt table (repeatable; replaces the whole list) |
| `--clear-always-include` | — | no | Empty the always-include list |
| `--auto-review-repo` | `<auto-review-repo>` _(repeatable)_ | no | Repo whose review requests auto-create a session (repeatable; replaces the whole list) |
| `--clear-auto-review-repos` | — | no | Empty the auto-review list |
| `--exclude-review-repo` | `<exclude-review-repo>` _(repeatable)_ | no | Repo hidden from the review board (repeatable; replaces the whole list) |
| `--clear-exclude-review-repos` | — | no | Empty the exclude-from-reviews list |
| `--merge-without-review-repo` | `<merge-without-review-repo>` _(repeatable)_ | no | Repo whose Ship PRs Crow may merge without a review (repeatable; replaces the whole list) |
| `--clear-merge-without-review-repos` | — | no | Empty the merge-without-review list |
| `--self-review-repo` | `<self-review-repo>` _(repeatable)_ | no | Repo where a review of your own PR posts a comment review and a crow/review status (repeatable; replaces the whole list) |
| `--clear-self-review-repos` | — | no | Empty the self-review list |
| `--hold-merge-for-self-review` | `<hold-merge-for-self-review>` | no | No longer needed: every PR set to Ship waits for the merge gate. Accepted and stored, true or false, and does nothing |
| `--default-merge` | `<default-merge>` | no | The merge setting this workspace's sessions start with: ship, ask or hold (unset means ask) |
| `--clear-default-merge` | — | no | Go back to starting sessions as ask |
| `--ship-repo`, `--full-send-repo` | `<ship-repo>` _(repeatable)_ | no | Repo whose ticketless sessions start as Ship (repeatable; replaces the whole list). --full-send-repo is its older name |
| `--clear-ship-repos`, `--clear-full-send-repos` | — | no | Empty the Ship list |
| `--cross-model-review` | `<cross-model-review>` | no | Review a PR with the other model family from its work session's agent (Claude Code ↔ Codex): true or false |
| `--session-env` | `<session-env>` _(repeatable)_ | no | KEY=VALUE exported into agents in this workspace (repeatable; replaces the whole map) |
| `--clear-session-env` | — | no | Drop every session env var |
| `--upload-session-logs` | `<upload-session-logs>` | no | Upload this workspace's coding-session transcripts to Corveil, reusing its gateway credential: true or false (needs the local-only log-sync master switch on) |
| `--review-blocking-severity` | `<review-blocking-severity>` _(repeatable)_ | no | Review finding severity that forces --request-changes (repeatable; replaces the whole list; default red + yellow). Values: `red`, `yellow`, `green`. |
| `--clear-review-blocking-severities` | — | no | Restore the default review blocking set (red + yellow) |
| `--pr-update-strategy` | `<pr-update-strategy>` | no | How this workspace's behind or conflicting PRs are updated: rebase (rebase + force-with-lease) or merge (merge the base in, push without force). Overrides `crow automation set --pr-update-strategy`. Values: `rebase`, `merge`. |
| `--clear-pr-update-strategy` | — | no | Drop this workspace's PR update strategy so it follows the global setting |

---

## `crow workspace edit`

Change fields on an existing workspace.

```
crow workspace edit --workspace <workspace> [--name <name>] [--provider <provider>] [--host <host>] [--task-provider <task-provider>] [--jira-site <jira-site>] [--jira-project-key <jira-project-key>] [--jira-jql <jira-jql>] [--jira-status-backlog <jira-status-backlog>] [--jira-status-ready <jira-status-ready>] [--jira-status-in-progress <jira-status-in-progress>] [--jira-status-in-review <jira-status-in-review>] [--jira-status-done <jira-status-done>] [--clear-jira-status-map] [--custom-instructions <custom-instructions>] [--custom-instructions-file <custom-instructions-file>] [--review-instructions <review-instructions>] [--review-instructions-file <review-instructions-file>] [--always-include <always-include> ...] [--clear-always-include] [--auto-review-repo <auto-review-repo> ...] [--clear-auto-review-repos] [--exclude-review-repo <exclude-review-repo> ...] [--clear-exclude-review-repos] [--merge-without-review-repo <merge-without-review-repo> ...] [--clear-merge-without-review-repos] [--self-review-repo <self-review-repo> ...] [--clear-self-review-repos] [--hold-merge-for-self-review <hold-merge-for-self-review>] [--default-merge <default-merge>] [--clear-default-merge] [--ship-repo|--full-send-repo <ship-repo> ...] [--clear-ship-repos|--clear-full-send-repos] [--cross-model-review <cross-model-review>] [--session-env <session-env> ...] [--clear-session-env] [--upload-session-logs <upload-session-logs>] [--review-blocking-severity <review-blocking-severity> ...] [--clear-review-blocking-severities] [--pr-update-strategy <pr-update-strategy>] [--clear-pr-update-strategy] [--force]
```

Only the provided flags change. A repeatable list flag replaces the whole list rather than appending, matching `crow job edit`; use the matching --clear-* flag to empty one. The --jira-status-* flags patch individually — each sets one mapping and leaves the other four alone.

Renaming is guarded. Sessions are tied to a workspace only by their worktree living under {devRoot}/{workspace}/, and jobs only by the workspace name string, so a rename silently orphans both — it does not move any directory. --force renames anyway and reports the counts.

An edit whose values already hold is reported as "saved": false and skips the write, so re-running the same command doesn't churn config.json.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | yes | Workspace name or UUID |
| `--name` | `<name>` | no | New workspace name (see the rename guard above) |
| `--provider` | `<provider>` | no | Code/PR host: github or gitlab |
| `--host` | `<host>` | no | GitLab host, e.g. gitlab.example.com (GitLab workspaces only; "" clears) |
| `--task-provider` | `<task-provider>` | no | Where tickets live: github, gitlab, or jira ("" follows the code provider) |
| `--jira-site` | `<jira-site>` | no | Atlassian site, e.g. acme.atlassian.net ("" clears) |
| `--jira-project-key` | `<jira-project-key>` | no | Jira project key, e.g. PROPS ("" clears) |
| `--jira-jql` | `<jira-jql>` | no | JQL for this workspace's ticket board ("" clears) |
| `--jira-status-backlog` | `<jira-status-backlog>` | no | Jira status name for Backlog ("" clears) |
| `--jira-status-ready` | `<jira-status-ready>` | no | Jira status name for Ready ("" clears) |
| `--jira-status-in-progress` | `<jira-status-in-progress>` | no | Jira status name for In Progress ("" clears) |
| `--jira-status-in-review` | `<jira-status-in-review>` | no | Jira status name for In Review ("" clears) |
| `--jira-status-done` | `<jira-status-done>` | no | Jira status name for Done ("" clears) |
| `--clear-jira-status-map` | — | no | Drop every Crow→Jira status mapping |
| `--custom-instructions` | `<custom-instructions>` | no | Free text appended to this workspace's session prompts ("" clears) |
| `--custom-instructions-file` | `<custom-instructions-file>` | no | Read --custom-instructions from a file; '-' reads stdin |
| `--review-instructions` | `<review-instructions>` | no | Free text added to this workspace's review-session prompts ("" clears) |
| `--review-instructions-file` | `<review-instructions-file>` | no | Read --review-instructions from a file; '-' reads stdin |
| `--always-include` | `<always-include>` _(repeatable)_ | no | Repo always listed in the prompt table (repeatable; replaces the whole list) |
| `--clear-always-include` | — | no | Empty the always-include list |
| `--auto-review-repo` | `<auto-review-repo>` _(repeatable)_ | no | Repo whose review requests auto-create a session (repeatable; replaces the whole list) |
| `--clear-auto-review-repos` | — | no | Empty the auto-review list |
| `--exclude-review-repo` | `<exclude-review-repo>` _(repeatable)_ | no | Repo hidden from the review board (repeatable; replaces the whole list) |
| `--clear-exclude-review-repos` | — | no | Empty the exclude-from-reviews list |
| `--merge-without-review-repo` | `<merge-without-review-repo>` _(repeatable)_ | no | Repo whose Ship PRs Crow may merge without a review (repeatable; replaces the whole list) |
| `--clear-merge-without-review-repos` | — | no | Empty the merge-without-review list |
| `--self-review-repo` | `<self-review-repo>` _(repeatable)_ | no | Repo where a review of your own PR posts a comment review and a crow/review status (repeatable; replaces the whole list) |
| `--clear-self-review-repos` | — | no | Empty the self-review list |
| `--hold-merge-for-self-review` | `<hold-merge-for-self-review>` | no | No longer needed: every PR set to Ship waits for the merge gate. Accepted and stored, true or false, and does nothing |
| `--default-merge` | `<default-merge>` | no | The merge setting this workspace's sessions start with: ship, ask or hold (unset means ask) |
| `--clear-default-merge` | — | no | Go back to starting sessions as ask |
| `--ship-repo`, `--full-send-repo` | `<ship-repo>` _(repeatable)_ | no | Repo whose ticketless sessions start as Ship (repeatable; replaces the whole list). --full-send-repo is its older name |
| `--clear-ship-repos`, `--clear-full-send-repos` | — | no | Empty the Ship list |
| `--cross-model-review` | `<cross-model-review>` | no | Review a PR with the other model family from its work session's agent (Claude Code ↔ Codex): true or false |
| `--session-env` | `<session-env>` _(repeatable)_ | no | KEY=VALUE exported into agents in this workspace (repeatable; replaces the whole map) |
| `--clear-session-env` | — | no | Drop every session env var |
| `--upload-session-logs` | `<upload-session-logs>` | no | Upload this workspace's coding-session transcripts to Corveil, reusing its gateway credential: true or false (needs the local-only log-sync master switch on) |
| `--review-blocking-severity` | `<review-blocking-severity>` _(repeatable)_ | no | Review finding severity that forces --request-changes (repeatable; replaces the whole list; default red + yellow). Values: `red`, `yellow`, `green`. |
| `--clear-review-blocking-severities` | — | no | Restore the default review blocking set (red + yellow) |
| `--pr-update-strategy` | `<pr-update-strategy>` | no | How this workspace's behind or conflicting PRs are updated: rebase (rebase + force-with-lease) or merge (merge the base in, push without force). Overrides `crow automation set --pr-update-strategy`. Values: `rebase`, `merge`. |
| `--clear-pr-update-strategy` | — | no | Drop this workspace's PR update strategy so it follows the global setting |
| `--force` | — | no | Rename even when sessions or jobs reference this workspace |

---

## `crow workspace get`

Show one workspace's full configuration.

```
crow workspace get --workspace <workspace>
```

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | yes | Workspace name or UUID |

---

## `crow workspace list`

List every configured workspace.

```
crow workspace list
```

---

## `crow workspace remove`

Delete a workspace from the configuration.

```
crow workspace remove --workspace <workspace> [--force]
```

Removes the config entry only. The workspace directory under the dev root, its worktrees, and its branches are left on disk — same as the web UI. Any AI gateway stored for this workspace is discarded with it, and there is no undo.

Refuses when sessions or jobs still reference the workspace; --force removes it anyway.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | yes | Workspace name or UUID |
| `--force` | — | no | Remove even when sessions or jobs reference this workspace |

---

## `crow workspace repos`

List the repos cloned in a workspace's folder.

```
crow workspace repos --workspace <workspace>
```

Lists each repository cloned directly in {devRoot}/{workspace}/, sorted by name, as {name, path}, as Crow's repo discovery finds them. Worktrees in the folder are not listed. `crow spawn-child --repo` takes any of these; it also finds a repo through a worktree in the folder whose clone lives elsewhere, which this list leaves out.

| Flag | Value | Required | Description |
| --- | --- | --- | --- |
| `--workspace` | `<workspace>` | yes | Workspace name or UUID |

---

