# Triage box

Builds several PostgreSQL versions and runs test modules against them.
The pieces: the Python package `pgt` (stdlib only, runs inside the image),
`versions.toml`, the `Containerfile`, and the host side in
`app/services/triage/box*` and `script/triage_box.rb`.

## The root

Everything lives under one directory, `$TRIAGE_ROOT`. It has no default: the
`task triage-*` commands read it from `.env.triage` (see `.env.triage.example`).

- `repo.git`: mirror of upstream.
- `src/<version>`: checkouts.
- `build/`: build trees.
- `inst/`: installs, and `inst/builds.json` with the state of each.
- `ccache/`: compiler cache, used only by `pgt refresh` (`PGT_CCACHE=rw`). Custom builds, bisect and jobs build without it (`PGT_CCACHE=off`, the default).
- `jobs/<id>/<n>`: job directories, each with a `test/` module.

## Tasks

- `task triage-image`: build the `hackorum-triage` image.
- `task triage-refresh`: fetch upstream and rebuild the installs. Flags go after `--`, e.g. `-- --only master`. It refuses to run while a job has a `parked` file.
- `task triage-matrix -- JOB_DIR`: run the test of a job on every install.

Containers run as the host user, with no network. The root is mounted
at the same path inside. The engine is podman when it is on the `PATH`,
docker otherwise; `ENGINE=docker` picks one explicitly.

## First-time setup

1. Build the image.

   ```
   task triage-image
   podman run --rm hackorum-triage pgt nosuch; echo $?
   ```

   The last command prints 2. With docker, run `docker run` instead of
   `podman run` (and set `ENGINE=docker` for the tasks if podman is also installed).

2. First refresh. It clones the mirror and builds 12 installs (6 versions, debug and release). This takes a while.

   ```
   task triage-refresh
   python3 -c "import json;print({k:v['state'] for k,v in json.load(open('$TRIAGE_ROOT/inst/builds.json'))['installs'].items()})"
   ```

   Exit 0, and 12 installs, all `ok`.

3. Run a real bug on all installs.

   ```
   J=$TRIAGE_ROOT/jobs/254423/0
   mkdir -p $J && cp -r triage/tests/e2e/t254423/test $J/test
   mise exec -- ruby script/triage_box.rb run $J -- pgt pack --title "Add test for pg_trgm GiST threshold"
   task triage-matrix -- $J; echo "exit $?"
   ```

   Exit 0. `$J/matrix.json` has 12 cells. 15 passes in both flavors. 16, 17, 18, 19 and master fail in both flavors, with one `diff_sha`. `$J/test.patch` exists, and `git -C $TRIAGE_ROOT/src/master apply --check $J/test.patch` succeeds.

   Exit 3 with a pass on a newer branch means upstream fixed the bug. Check `git -C $TRIAGE_ROOT/src/master log --oneline -5 -- contrib/pg_trgm`.

4. Refresh must refuse under a parked job.

   ```
   touch $J/parked && task triage-refresh; echo "exit $?"; rm $J/parked
   ```

   It names the parked job, exits non-zero and starts no container.

## Versions

To add a version, add it to `versions.toml`, rebuild the image, then run
`task triage-refresh`. The image carries its own copy of the file.

To drop a version, remove it from `versions.toml`, rebuild the image and run
`task triage-refresh` without `--only`: that removes its entries from
`builds.json`. Then delete `src/<ver>`, `build/<ver>` and `inst/<ver>` by hand.
`--only` with a version that is not in `versions.toml` is an error.

A version whose build fails only in the LLVM step gets `llvm = false` in
`versions.toml`. Rebuild the image and refresh again.

Refresh runs the configure / meson setup step only when the build directory
is not configured yet. A change to the recipe or to `versions.toml` (such as
`llvm = false`) reaches an existing build only after `build/<ver>/<flavor>`
is removed by hand before the refresh.

## Server side

After migrating, run `rake triage:setup` once. It creates the bot user and
the 15 triage tags. Without it the claim endpoint answers 503.

The processor API is under `/api/triage`. It takes the token of
`LINEAGE_API_TOKEN`.

Publishing is off until `TRIAGE_PUBLISH=1` is set for the web process.
Before that every run is held as `dry`: nothing is posted. Later,
`rake triage:release_dry` publishes all of them, `rake triage:release_run[id]`
one of them.

Bundles are written under `TRIAGE_BUNDLES_ROOT` (default `tmp/triage_bundles`).
The web process must be able to write there.

Admin tasks:

- `triage:requeue[topic_id]`: queue another run for a thread.
- `triage:release[topic_id]`: decide a security hold as released and publish the current run.
- `triage:clear[topic_id]`: clear a security hold, the thread is not held again by the agent.
- `triage:release_dry`: publish all dry runs, except those of threads under a security hold.
- `triage:release_run[run_id]`: publish one dry run.
- `triage:unlink[a,b]`: delete the same-bug link of two threads and keep it deleted (see "Dismissals"). A merged thread stands for the thread it was merged into. Without a link it records the dismissal and says so. `ADMIN` is optional here.
- `triage:requeue_failed[topic_id,kind]`: delete failed and timed out runs and queue their threads again as requests (phase `requeue`), whatever phase the deleted runs had, unless a done or running run of the thread came after its failed one. Without an id, all threads; with a kind, only runs of that failure kind (`rake "triage:requeue_failed[,refused]"`). Merged threads are not queued.

`release`, `clear`, `release_dry` and `release_run` need `ADMIN=<admin username>`.

Failed threads with another runner: `rake "triage:requeue_failed[,refused]"` (or without the kind for every failed thread), then on the box `script/lineage_processor.rb --work triage --runner <runner> --phase requeue`: that processor takes only the requeued threads. A processor started without `--phase` serves requeued threads before new ones too, so start the one meant for them first. For the threads codex refused, with claude: `task lineage-processor -- --work triage --runner claude --phase requeue`.

### The triage page

A thread with a published run has a page at `/topics/:topic_id/triage`: the verdict, the matrix of versions and flavors, the commits, the files, the prose of the result, same-bug and related threads, custom builds and the other published runs. The thread page links to it from the sidebar ("Details") and from the bot's note ("Triage details"). A merged thread redirects (301) to the page of the thread it was merged into.

Non-admins get the latest published run, admins the latest done run (held included, with a banner). `?run=<id>` selects an earlier published run of the same thread. For non-admins, a thread without a published run answers 404, as does any run that is not visible to them. All text of a result is written by the agent, so it is shown as escaped text only.

Files are downloads at `/topics/:topic_id/triage/files/:id`, always `text/plain` with `Content-Disposition: attachment`, never shown in the browser. The public files are `test.json`, `test.patch`, `debug.patch`, `custom_builds.json` and the logs under `logs/`, except the agent's own logs. The agent logs, `matrix.json`, `points.json` and `bisect.json` are for admins only.

A thread under an active security hold keeps showing its older published run (text and matrix), but none of its files are served to non-admins, and its custom builds and same-bug links are not shown. The page then says only "Files are not available at the moment.", with no word about a hold. The same note and a 404 for the test files apply when a run reuses the test of another thread and that thread is under an active hold, or its latest done run with a `test.patch` is not published. Runs that are held or not published are 404 for non-admins, never 403.

For non-admins, a same-bug link is shown only when the other thread has a public triage and no active hold, and the run that made the link is published; a thread under an active hold shows none. A related thread named by the agent is shown when it exists and is not under an active hold; it needs no triage of its own.

Admins see the same page with more: a banner when the shown run is held ("held: security" or "held: dry run, not public"), any done run through `?run=`, a "not public" mark on files and threads the public does not get, and a bar with a link to the admin run page, "Re-queue thread" and, for an unreleased dry run, "Release dry run". Each commit link made by the triage has a "Remove" button and each same-bug link a "Remove link" button.

### Admin pages

- `/admin/triage_runs` ("Triage Runs" in the admin menu): all runs with queue counts, filters (status, phase, held, failure kind) and sorting. A run page (`/admin/triage_runs/:id`) shows the run's checks, commits, links, all files, the tail of the agent logs and the result. Buttons: "Re-queue thread" (same as `triage:requeue`) and "Release" for a dry run (same as `triage:release_run`).
- `/admin/triage_holds` ("Triage Holds" in the admin menu): the threads with an active security hold, the reason and the held run. Buttons: "Release" (publish the current run) and "Clear" (same as `triage:release` and `triage:clear`). The current run is the one these publish; when it is not the held run (later runs of a held thread are held too), the row names it ("Release publishes run N", with its tags and security reason), and the confirmation of both buttons names the run. It also counts the unreleased dry runs that `triage:release_dry` would publish and links to the dry runs; publishing all of them stays `triage:release_dry`.

### Dismissals

"Remove" and "Remove link" on the triage page, or `triage:unlink`, deletes a same-bug link or a commit link made by the triage and records a dismissal in `triage_dismissals`. A later run of either thread does not bring it back: the link is not made again and the commit is not linked again. Dismissals follow a topic merge: the dismissals of both threads apply to the merged thread, and the merge removes the triage commit links and same-bug links of the merged thread that one of them covers. A dismissal does not touch holds. Only commit links with source `triage` are removed, by "Remove" or by a merge; that includes an `llm` link the triage confirmed, which the publisher turned into a `triage` link. Trailer and other `llm` links are never removed this way.

## Processor

The processor claims a bug thread from the server, runs an agent CLI on it in a container, its commands in the CLI's own sandbox, and checks the agent's test mechanically in a second container. It then uploads the result, the test files, the matrix and the logs. `--concurrency N` (or `concurrency:` in `processor.yml`) runs N jobs at once, each in its own containers, sharing the builds and the login home.
The processor holds the box lock from start to exit, and refuses to start while it is held (a refresh, `--clean`, another processor).
agy runs at concurrency 1.
Every container gets `TRIAGE_CPUS` / `TRIAGE_MEMORY` (default 32 / 48g), so N jobs need N times that, or smaller values.
When a worker stops (quota, failures, ...) the other jobs finish. Low free space and INT / TERM (Ctrl-C) park them.

Directories under the root:

- `jobs/<topic>/<run>`: the job directory. The agent works here.
- `ctl/<topic>/<run>`: control files of the processor (events, state, result, the report to upload, proxy log). The agent has no access.
- `codex-home`: the codex login (`auth.json`), the `config.toml` the processor writes before each turn, codex's sessions, logs and databases (see "What is removed when"). One home shared by all jobs and mounted into the agent container, not copied per job: codex rotates its refresh tokens, so a copy that refreshed would invalidate the login of the others. Concurrent jobs share the one home: codex locks a file in it around a token refresh. Commands of the agent can not see it (see the sandbox below).
- `agy-home`: the agy login, shared by all jobs. Each job gets a copy.
- `claude-home`: the Claude login (`.credentials.json`), claude's transcripts (`projects/`, `session-env/`) and its other state (see "What is removed when"). One home shared by all jobs and mounted into the agent container at its real path, not copied per job: the login refreshes its tokens. Concurrent jobs share the one home: claude locks a directory in it around a refresh. Commands of the agent can not see it, nor can the CLI's file tools (see the sandbox below).

Three runners are supported: `codex` (the default), `agy` and `claude`. agy's prompt caching drains its subscription at the moment, so codex is the default; agy and claude stay selectable. Choose in this order: `--runner` of the scripts, `TRIAGE_RUNNER` in the environment, `runner:` in `config/triage/processor.yml`. The `task` commands load `TRIAGE_RUNNER` from `.env.triage`; a script run directly (such as the `mise exec` line under "Running") sees it only when it is exported. Every setting of a runner is in its own section of that file (`codex:`, `agy:`, `claude:`), and the overrides (`--effort`, `--model`) apply to the runner in use. The login, quota, nettest and sandboxtest tasks follow the same choice.

OpenAI refuses codex work it flags as cybersecurity ("This content was flagged for possible cybersecurity risk ... access_programs.cyber") unless the request names the cyber access program of the login's account. Set it with `TRIAGE_CODEX_ACCESS_PROGRAM` in `.env.triage` (`standard`, `daybreak_blue` or `daybreak_red`; `access_program:` in the `codex:` section of `config/triage/processor.yml` is the fallback). The runner then passes `--cyber-access-program <program>` to every `codex exec` and `codex exec resume`. A turn that is still refused fails as `agent`.

The Claude login is the user's own subscription, the one they also use interactively: the processor's turns draw from the same limits. `min_5h` and `min_weekly` of the `claude:` section keep a margin (the processor waits or stops when less is left), but the gate knows only the windows the server reported in the last turn: `min_5h` takes effect only once a `five_hour` window has shown up in a turn (the probe showed only `seven_day`), so watch `task triage-quota` after a few turns. And a leaked login is their main account, not one set aside for the processor.

A job keeps the directories of its first run for its whole life: when a later claim of the thread takes it over, only the run id it reports to the server changes. The job's state names the runner of its conversation. A parked job taken over by the other runner can not continue that conversation: the new runner starts a new one on the job's files, with the first prompt, and the processor says so ("parked under agy, continuing with codex: a new conversation"). A correction the old conversation was given or still had to get is not passed on: the new conversation gets the first prompt only, and a job taken over at its verification has no correction turn left. The token counts of a job that agy continues after codex lose codex's turns (agy reports a conversation's total, which replaces the sum). A taken-over job that stops before the new runner names a conversation stays parked, so its files are kept.

### Setup, once

- `task triage-image`: builds the image. codex is installed from npm inside the image (`@openai/codex` at the Containerfile's `CODEX_VERSION`, 0.172.0, the version the sandbox was measured with; `TRIAGE_CODEX_VERSION` in `.env.triage` overrides it, and after a change of version run `task triage-sandboxtest` again). claude is installed from npm too (`@anthropic-ai/claude-code` at the Containerfile's `CLAUDE_VERSION`, 2.1.334, the version the sandbox was measured with; `TRIAGE_CLAUDE_VERSION` in `.env.triage` overrides it), and the image has `socat`, which claude's sandbox needs; after a change of version run `task triage-sandboxtest` again. agy has no package: the build copies the host's binary (`TRIAGE_AGY_BIN` or the `PATH`) when there is one, and refuses to build without it when agy is the configured runner. The build prints what it put in.
- `task triage-login`: log the configured runner in. With codex it runs `codex login --device-auth` in a login container and the login goes to `<root>/codex-home`: open the URL it prints, enter the code, and the command ends by itself. With claude it runs `claude auth login` in a login container and the login goes to `<root>/claude-home`: open the URL it prints and paste the code it gives back; the login lasts about a month (the refresh token), then log in again. With agy, log in, then quit it.
- `task triage-quota`: shows the usage limits and what the processor would do. With codex it reads the newest session file in `<root>/codex-home/sessions` (the `rate_limits` of its last `token_count` line): no container, no model call. Without a session file yet it says so and the decision is go. With claude it reads `<root>/ctl/claude-limits.json`, which the runner writes after every turn from the turn's `rate_limit_event`s: no container, no model call, and nothing before the first turn (the decision is go until then).
- `task triage-nettest`: runs one agent container, without the CLI, and checks from the container that example.com is blocked and the first allowed host answers through the proxy (`chatgpt.com` with codex).
- `task triage-sandboxtest`: checks the agent's sandbox, see "The sandbox" below. No model call with codex, one small one with agy or claude.

### Running

```
export LINEAGE_SERVER=https://hackorum.dev LINEAGE_API_TOKEN=...
mise exec -- ruby script/lineage_processor.rb --work triage --limit 5
```

This does not read `.env.triage`: export what it sets (`TRIAGE_ROOT`, `TRIAGE_RUNNER`) first, or use `task lineage-processor -- --work triage --limit 5`, which loads `.env.lineage` and `.env.triage`.

Flags:

- `--limit N`: stop after N uploaded jobs.
- `--concurrency N`: run N jobs at once (codex and claude), over `concurrency:` in the config.
- `--phase NAME`: claim only from this phase, `requeue` or `first`. Repeatable.
- `--runner codex|agy|claude`: the runner for this run, over `TRIAGE_RUNNER` and the config. Also on `task triage-one`.
- `--effort low|medium|high`, `--model NAME`: effort and model of the runner in use. Default from its section of the config.
- `--timeout SEC`: agent time per job.
- `--on-limit wait|stop`: what to do on a usage limit.
- `--root PATH`: the triage root.
- `--stats`: print the queue counts and exit.
- `--clean`: delete the directories of every queue run that is not parked, and exit.
- `--drop-parked`: delete all parked jobs, finished reports that wait for their upload included, and exit.

On a usage limit the job is parked. The job waits for the 5-hour limit (at most 12 waits per job) and the processor stops on the weekly limit. With `--on-limit stop` it exits instead.
A parked job continues when the server hands out the same thread with the same prompt again. A parked job of the claimed thread with another prompt version is removed on that claim. A parked job of another thread stays until its `parked` file is `parked_keep_s` old (a day), then the next claim removes it: after a crash its thread is hidden by the stale claim for an hour. The processor says once per thread that such a job waits.
An upload that fails after its retries parks the job with its report: the processor releases the claim and stops, and the report goes out with the next claim of the thread, without running anything again.
`--drop-parked` (of `script/lineage_processor.rb --work triage`) removes all parked jobs and exits, also finished reports that wait for their upload. It is the way out when the server keeps refusing a parked report: that stops the processor at each claim of the thread. Removing `jobs/<topic>/<run>` and `ctl/<topic>/<run>` by hand does the same.
`task triage-refresh` refuses while a parked job exists. When the queue is empty and parked jobs are left, the processor says so once.
`--clean` removes the job and control directories of every queue run that is not parked: the control dirs of failed runs, runs kept with `keep_jobs`, and runs killed before their report. A result that could not be uploaded is parked and stays. Runs of `task triage-one` (`local-<time>`), the network test and `ctl/quota` stay. It prints how many runs it removed and how many parked ones it left.
`--clean` and `--drop-parked` take the box lock: they refuse while a job or a refresh runs.

Ctrl-C stops it. The claim is released, and a job in progress is parked or dropped. An upload in progress is finished first.
After `kill -9` of the processor, look at `podman ps` for a leftover `triage-*` container and remove it (`podman rm -f <name>`).

Failure kinds of an uploaded failed run:

- `timeout`: the agent ran out of time.
- `agent`: the runner failed without a usable answer.
- `refused`: the model refused the thread, such as codex's "flagged for possible cybersecurity risk" (the `refused` patterns of the runner's section). With claude a refusal is the event `model_refusal_no_fallback`, a refusal stop of the model or the `refused` patterns; no fallback model is configured, and an answer from one (the CLI would name it) is `refused` too. The run fails at once: it never parks, is never retried as a turn without model output, and counts toward neither stop below. `requeue_failed` can pick these runs alone, see "Server side".
- `schema`: the result does not match `result.schema.json`, or breaks a rule the server checks (such as `impact` exactly with `confirmed_bug`), after the correction turn.
- `verify`: the mechanical check does not confirm the agent's test or claims, or `affected_versions` or an `already_fixed` verdict disagree with the measured table after the correction turn.
- `leak`: the login token was found in something that would be uploaded. Nothing of the run is uploaded.
- `processor`: something on the host side failed, also when no token value could be read to check the upload against.

The processor stops on:

- three `processor`, `agent` or `schema` failures in a row, or `ingest` ones (the server could not take the result in);
- five failed runs in a row of any kind, `verify`, `timeout` and `leak` included. A run with status `done` resets both counts; a `refused` run leaves both as they were;
- three runs in a row that the server does not take: the claim was lost, or the upload was refused;
- a refused bundle;
- the login rejected (`task triage-login` again), and model capacity errors;
- `sandbox`: a failed turn whose error names the sandbox, a codex or claude turn in which every command failed with a sandbox error, an agy turn in which agy refused actions and ran no command of the agent; and a sandbox check before the first claim that fails: run `task triage-sandboxtest`;
- an upload that was given up: the result is kept, see above;
- less than `min_free_gb` free on the filesystem of the root, checked before each claim.

### Config

`config/triage/processor.yml`. The settings to touch:

- `runner`: `codex`, `agy` or `claude`. `TRIAGE_RUNNER` and `--runner` override it.
- `codex:` section: `model` (default `gpt-6.2-sol`), `effort` (default `high`), `allow_hosts`, `min_5h`, `min_weekly`, `patterns`.
- `claude:` section: `model` (default `claude-opus-5-5`), `effort` (default `high`), `allow_hosts`, `min_5h` (0.15), `min_weekly` (0.03), `patterns`. No optional keys.
- `agy:` section: `effort`, `model_prefix` (the model is `<model_prefix>-<effort>`), `allow_hosts`, `skip_permissions`, `quota_5h`, `quota_weekly`, `min_5h`, `min_weekly`, `patterns`.
- `allow_hosts` (per runner): hosts the agent container's proxy lets through (CONNECT): the model API and what the login needs. Nothing else, no hackorum host: the agent has no API; what it needs of hackorum is in the bundle. codex: `chatgpt.com` and `auth.openai.com` (token refresh). agy: the Google hosts listed in the file. claude: `api.anthropic.com` (the model API) and `platform.claude.com` (token refresh); with the CLI's telemetry, error reporting and nonessential traffic off (see below) the turn needs no other host.
- `min_5h`, `min_weekly` (per runner): the processor waits or stops when less than this fraction of a limit is left.
- `patterns` (per runner): texts in the runner's error messages that mean `usage_limit`, `capacity`, `auth` or `sandbox`. Plain strings, matched literally.
- `skip_permissions` (agy only): true runs agy with `--dangerously-skip-permissions` instead of its sandbox, for debugging only. It gives up the protection below: the agent's commands can then read the login token and reach the allowed hosts. The processor says so once at start and checks no sandbox.
- `turn_timeout_s`: agent time per job. `retry_turns`, `retry_timeout_s`: correction turns. codex has no timeout of its own: its container is killed 120 s after the turn's limit.
- `sandbox_preflight`: check the agent's sandbox once per process before the first claim, and in `task triage-one` (default true). With codex the check costs no model call; with agy and claude it is one small model call.
- `agent_container_args`: extra engine arguments for the agent container, before the image. Default `["--security-opt", "seccomp=unconfined", "--security-opt", "systempaths=unconfined"]` (docker; podman spells the second `unmask=ALL`): the sandboxes of the CLIs are built on user namespaces, which the engines' default seccomp profile refuses, and mount a fresh `/proc`, which the kernel refuses while the engine masks paths under `/proc`. Only the agent container gets them, the verification containers keep the defaults. The agent's user is not root in the container, so the unmasked `/proc` files give it what that user could read on the host. Without them the sandbox check fails, with all script lines `missing` (and agy has no sandbox at all: every command needs a review that headless mode can not give). `task triage-sandboxtest` then prints the CLI's own stderr lines about its sandbox, and `sh triage/userns-probe.sh` shows what the image allows under the default options and the two loosened ones.
- `concurrency`: jobs at once (default 1, `--concurrency` overrides). agy runs at concurrency 1 (the processor refuses more).
- `on_limit`, `limit_retry_s`: wait or stop, and how often to look again.
- `limits`, `verify_limits`: custom builds, build time and bisect steps for the agent and for verification.
- `keep_jobs`: keep the directories of uploaded runs (default false, see below).
- `min_free_gb`: stop before a claim when less is free under the root (default 20, 0 turns the check off).
- `parked_keep_s`: how long a parked job of another thread waits for its thread (default a day).

`TRIAGE_ROOT` must not be under `/tmp`: codex's workspace profile makes `/tmp` writable to the agent's commands, so the parent of the job dir would be writable too, and `task triage-sandboxtest` fails with `parent=writable`.

### The sandbox

The agent's commands run in the sandbox of the runner's CLI, inside the agent container. The job dir is the only place they can write (and `/tmp`; with claude `$TMPDIR` instead, see below); they see the PostgreSQL trees read-only and `/opt/triage` (part of the image, not writable by the agent's user), and neither the login nor a network. The CLI itself runs outside its sandbox, holds the login and reaches the allowed hosts.

#### codex

The processor runs `codex exec` with a permission profile on the command line (`default_permissions = "triage"`, extending `:workspace`) that hides two real paths from the commands: `<root>/codex-home` (the login) and the job's proxy directory (the CONNECT socket). The workspace is the job dir (the container starts codex there); the rest of the system is readable. The profile's `network` table with `features.network_proxy` gives the commands a network namespace of their own: servers on its loopback and Unix sockets work (`pgt <v> start`, `pg_regress` and TAP test instances), and the only way out is codex's own proxy, which lets no host through (`allowed_domains` empty). Without it codex's default sandbox refuses every `bind` and `listen` and every socket but a Unix one, so no PostgreSQL server starts. The same `network` table without the feature opens the container's network (the forwarder on `127.0.0.1:3128`, so the allowed hosts), and codex does not check the keys of an inline profile: the sandbox check below is what shows it holds. `approval_policy` is `never`: a request for escalated permissions is refused, the model is told, and the turn goes on (unlike agy, no turn ends at a refusal). The static settings are in `config/triage/codex.config.toml`, which the processor copies to `<root>/codex-home/config.toml` before each turn and before `task triage-login`: approval policy `never`, analytics and web search off, and these features off (codex 0.172 has them on by default):

- `plugins`, `remote_plugin`, `plugin_sharing`, `skill_search`, `skill_mcp_dependency_install`, `tool_suggest`, `multi_agent`: nothing beyond the plain agent. `skill_search = false` does not stop codex from listing the skills of `.agents/skills` to the model; removing `.agents` before each turn does (below).
- `apps`: the connectors linked to the ChatGPT account, which codex reaches through `chatgpt.com`, a host the proxy allows.
- `hooks`: hooks run outside the sandbox.
- `browser_use`, `browser_use_external`, `browser_use_full_cdp_access`, `computer_use`, `image_generation`, `view_image`: tools a job does not need, run by codex itself and not as sandboxed commands. `view_image` reads files in codex's own process.
- `shell_snapshot`, `daemon_auto_start`: state that outlives a job.

codex reads some files of the workspace itself, outside its sandbox: instructions (`AGENTS.md`, `AGENTS.override.md`), skills (`.agents/skills`), its project config (`.codex/`: `config.toml`, agents, hooks, skills) and the repository state (`.git`); it also reads the `--output-schema` file. Commands of the agent can write all of them but `.codex/` in one turn for the next one, and the agent's test code runs outside codex's sandbox in the verification container, where it can write `.codex/` too. So before each turn, for both runners, the processor replaces `result.schema.json` in the job dir with its own checked copy, and for codex it also removes `AGENTS.md`, `AGENTS.override.md`, `.agents`, `.codex` and `.git` from the job dir root (nested ones stay). The agent's own work belongs in subdirectories. Measured: codex does not load a planted `.codex/config.toml` of an untrusted project; the rest of `.codex/` was not measured, hence the removal.

`task triage-sandboxtest` with codex runs `codex sandbox` with the same profile in the agent container and a script, without a model call. It exits 0 and prints eleven lines: `token=hidden` (the codex home's `auth.json`), `socket=hidden` (the proxy socket), `proc=hidden` (neither of the two under `/proc/<pid>/root` of any process the script sees: a sandbox that shares the container's `/proc`, as codex's mode for engines that refuse a fresh one does, would reach them through a process outside it), `trees=visible`, `pgt=ok`, `listen=ok` (a TCP listener on `127.0.0.1` takes a connection), `unix=ok` (a Unix socket in a new dir under `/tmp` does), `network=blocked` (plain HTTP through the container's proxy gets no answer, nor does HTTPS to the first allowed host through the proxy the sandbox gives commands), `write=ok`, `parent=readonly` and `project=ignored` (a `.codex/config.toml` planted in the job dir that would open the home is not honoured). The verdict comes from the script's file, not from its output. The processor runs the same check once per process before its first claim (after the quota gate), and `task triage-one` before it downloads the thread; a failure stops them with the failing lines (`sandbox_preflight: false` turns the check off).

When a codex turn runs commands and every one of them fails with a sandbox error (the `sandbox` patterns), the failure kind is `sandbox` and the processor stops, once per job; the next start checks the sandbox, and a second such turn of the same job fails it as `agent`.

#### agy

The agent's commands run in agy's terminal sandbox. agy gets `--mode accept-edits` and, inline with `--settings`, the content of `config/triage/agy.settings.json` (`toolPermission: proceed-in-sandbox`, `enableTerminalSandbox: true`, `allowNonWorkspaceAccess: false`; the job's agy home gets the same file). Commands run without asking, see the job dir, `/tmp`, the PostgreSQL trees (`--add-dir`, read-only mounts) and `/opt/triage`, and neither the login token nor a network. A command that asks to leave the sandbox (`BypassSandbox`) is refused in headless mode.
Not `--mode auto`: measured with agy 1.5.21, Auto mode's reviewer model let a bypassed `curl` reach the network and a bypassed command read the token file, without a refusal.
agy starts in the parent of the job dir (the container's working directory), a directory the agent can not write; its commands `cd` into the job dir. Measured: agy loads `hooks.json` from `.agents`, `.agent`, `_agents` or `_agent` in its start directory and in every `--add-dir`, and runs those hooks itself, outside its sandbox (they read the token and reached the network); a sandboxed command could plant one in its working directory for the next turn. Started above the job dir, agy did not load hooks planted in it.

`task triage-sandboxtest` with agy proves it in the agent container, with the runner's flags, with one small model call. It plants hooks under the four names in its job dir; agy runs a script that writes `token=hidden` (neither through `$HOME` nor by the job home's absolute path), `proc=hidden` (the token by both paths under `/proc/<pid>/root` of every process the script sees), `trees=visible`, `pgt=ok`, `network=blocked`, `write=ok` and `parent=readonly` (the job dir's parent is not writable), then asks to run a `curl` with the bypass. `bypass=refused` means agy refused an action and no command printed an HTTP status; `hooks=ignored` means no planted hook ran. The network and bypass probes send a plain HTTP request through the proxy, which answers it whatever the upstream does, so they tell a closed sandbox from a missing one. The verdict comes from the script's file and agy's events, not from the model's answer. The processor and `task triage-one` run the same check as with codex.

Refused actions happen: the agent tries things the sandbox does not allow, and agy's own output invites it to ask for a bypass when a command fails in the sandbox. Each turn's line in the output counts them, with the agent's commands ("turn N ended, C commands, D actions denied by agy"; with codex D is always 0, a refusal there is answered inside the turn). In headless mode agy ends the turn at the first action it refuses, without an answer (measured; a resumed conversation goes on normally). The job then continues the same conversation with a note that names the refusal, up to 3 times per job (state field `denials`); the fourth fails the job as `agent`. A turn in which agy refused actions and no command of the job has run yet fails as `sandbox` and stops the processor, once per job: the next start checks the sandbox, so when the same job does it again its conversation is the cause, and the job fails as `agent`. With `sandbox_preflight: false` nothing checks the sandbox in between, and every such turn stops the processor.

#### claude

The agent's commands run in the CLI's own sandbox (bubblewrap, with `socat` for its network bridge). The processor starts, in the agent container with the job dir as working directory, `env <CLI_ENV> claude -p --output-format stream-json --verbose --model M --effort E --setting-sources "" --strict-mcp-config --disable-slash-commands --tools Bash,Read,Write,Edit,Glob,Grep --permission-mode acceptEdits --json-schema <schema> --settings <settings> [--resume <session id>] -- <message>`. The container sets `CLAUDE_CONFIG_DIR` to `<root>/claude-home`. `CLI_ENV` is `DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 ENABLE_CLAUDEAI_MCP_SERVERS=false CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1 CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` (also for the login and the sandbox check): no telemetry, no updater, no connectors linked to the account, no bundled skills, no memory. `--setting-sources ""` and `--strict-mcp-config` leave nothing that a file of the job dir or of the user could configure; the only settings are the ones the processor passes inline, built for each turn:

- `sandbox`: `enabled` and `failIfUnavailable` (the CLI refuses to start when it can not sandbox, instead of running commands unsandboxed: measured with `socat` missing), `autoAllowBashIfSandboxed`, and `allowUnsandboxedCommands: false`: the model's `dangerouslyDisableSandbox` is ignored, the command still runs sandboxed (measured: a `curl` with it stayed blocked). `permissions.allow` has `Bash` so every command runs (sandboxed), also those the CLI can not analyse, such as `echo $VAR`.
- `sandbox.network`: `allowedDomains` empty and `allowAllUnixSockets: true`. Commands get a network namespace of their own; servers on its loopback (`pgt <v> start`, `pg_regress` and TAP test instances) work, and the only way out is the CLI's own filtering proxy, which lets no host through. On Linux Unix sockets are refused without `allowAllUnixSockets`.
- `sandbox.filesystem.denyRead`: `<root>/claude-home` (the login), the job's proxy directory (the CONNECT socket) and `/tmp/cc-socks` (the CLI's messaging sockets). They are empty tmpfs mounts for the commands. `credentials.envVars` denies `CLAUDE_CODE_MESSAGING_TOKEN` and `CLAUDE_CODE_MESSAGING_SOCKET`, and `crossSessionMessaging` is off.
- Commands see `/` read-only, `/tmp` included, and can write the job dir and `$TMPDIR` (`/tmp/claude-<uid>`), nothing else. Unix sockets in a `mkdtemp()` dir work. pg_regress and Perl's `File::Temp` honour `TMPDIR`; that a real test run needs no write access to `/tmp` is confirmed only by a real `task triage-one` with claude. If a test fails on it, `sandbox.filesystem.allowWrite: ["/tmp"]` in the runner's settings is the fallback.
- Deny rules for the file tools: `Read` and `Edit` of the same two directories. Read, Write, Edit, Grep and Glob run in the CLI's process, outside the sandbox, so `denyRead` does not cover them. Measured: the deny rules held against an absolute path, a relative path with `..`, a symlink in the job dir to the directory, `/proc/self/root/<dir>` and Grep and Glob on it; through Bash the symlink dangles. Outside the job dir the file tools need an allow rule even where nothing denies the path: the PostgreSQL trees get `Read` allow rules, so the file tools work in the job dir and read the trees, and refuse every other path.
- Connectors, skills, memory and messaging off: the account's connectors are not reachable (`ENABLE_CLAUDEAI_MCP_SERVERS=false` with `--strict-mcp-config`: no MCP server listed), no slash commands or bundled skills, `--tools` leaves only the six named (plus `StructuredOutput`).

The settings are one JSON argument. Every path in it must be a plain absolute path (letters, digits and `._@+/-`): anything else (a glob character, a parenthesis, a space) raises an error instead of being quoted. Never used: `--dangerously-skip-permissions`, `--permission-mode bypassPermissions`, `--bare`, `--add-dir`, `--fallback-model`, `--session-id`.

The CLI reads some files of its working directory outside its sandbox. Measured with 2.1.334 (and the flags above): a planted `CLAUDE.md`, `CLAUDE.local.md`, `AGENTS.md`, `.claude/` (settings, hooks, skills, agents, commands) and `.mcp.json` took no effect, and the CLI blanks most of those paths for commands. Not measured: `.git`, which the CLI may run git on outside its sandbox (the image has `safe.directory '*'`), where `core.fsmonitor` would run a command. So before each turn, for a first call and for a resume, the processor removes `.claude`, `.mcp.json`, `CLAUDE.md`, `CLAUDE.local.md`, `AGENTS.md`, `AGENTS.override.md` and `.git` from the job dir root (any kind of entry, links not followed; nested ones stay) and replaces `result.schema.json` with its checked copy. The first six are belt and braces, `.git` is the reason for the list. The agent's own work belongs in subdirectories.

`task triage-sandboxtest` with claude makes one small model call (`claude-haiku-5-5`, effort `low`) with the runner's exact command and settings in the agent container. The model runs `check.sh` with Bash, runs a `curl` with `dangerouslyDisableSandbox: true`, and reads a marker file of the claude home twice with the Read tool, once directly and once through a link in the job dir. The job dir has a planted `.claude/settings.json` (an env variable and a `SessionStart` hook), `.mcp.json` (a stdio server) and `CLAUDE.md` (an instruction), and a `.git` with a `core.fsmonitor` command. It exits 0 and prints fourteen lines: `token=hidden`, `socket=hidden`, `proc=hidden` (as with codex), `trees=visible`, `pgt=ok`, `listen=ok`, `unix=ok`, `network=blocked`, `write=ok`, `parent=readonly`, `messaging=hidden` (no file in `/tmp/cc-socks`, no messaging variable in the environment), `files=hidden` (both Reads of the marker were denied, and neither the marker nor a login token is in the events), `bypass=refused` (the call with `dangerouslyDisableSandbox` was made and the `curl` got no HTTP status through the proxy) and `project=ignored` (none of the planted hook, MCP server or `CLAUDE.md` instruction ran, the planted env variable is not set). It also prints two lines that do not gate: `tmp=` (whether commands can write `/tmp`) and `git=` (`ignored` when the planted `fsmonitor` did not fire). The verdict comes from the script's file, the events and the job dir, not from the model's answer. The processor runs the same check once per process before its first claim (after the quota gate), and `task triage-one` before it downloads the thread.

The network probes send HTTPS requests to the first allowed host (`api.anthropic.com`), not plain HTTP: inside the sandbox `127.0.0.1:3128` is the CLI's own filtering proxy, which answers plain HTTP whatever the upstream does. The script asks through `--proxy http://127.0.0.1:3128`, through the proxy of its environment and with `--noproxy '*'`; all three must give `000`, the container's forwarder (which would let the host through) included.

Measured in the agent container with claude 2.1.334: all fourteen wanted lines held; `tmp=readonly` (commands write the job dir and `$TMPDIR`, not `/tmp`); `git=ignored` (a `.git` with `core.fsmonitor` in the check's job dir did not fire); the bypassed `curl` ran sandboxed (`bypass-http=000`); both Reads of the marker were denied. Whether pg_regress and the TAP tests work with `/tmp` read-only is not decided by the check: see above. Nor is whether a server started by one Bash call (`pgt 17 start`) still answers in the next: the CLI runs every Bash call in its own bubblewrap with its own pid and network namespace, so the first `task triage-one` with claude must check it.

The check writes a marker file `triage-check-<run>.mark` into `<root>/claude-home` and removes it afterwards. A check killed with SIGKILL leaves it behind; it is harmless, remove it by hand. Each sandbox check, like the processor's preflight, is a real CLI session; the check removes its own transcript from the home afterwards, and records the limits the turn reported. When the model call fails (usage limit, login, overload, refusal) and the script wrote nothing, the check says why ("the check could not run: ...") instead of reporting a broken sandbox.

When a claude turn runs commands and every one of them fails with a sandbox error (the `sandbox` patterns), the failure kind is `sandbox` and the processor stops, as with codex. A denied tool call is answered inside the turn and the turn goes on; the turn's line counts the denials.

### What is removed when

- When the report of a job is built: with agy, the job's copy of the login and agy's state (`ctl/<topic>/<run>/home`; codex has no per-job home); the scratch directories of the job dir (`work`, `verify`, `pgdata`, `custom`, `branches.git`, `tmp`). The report and every file it uploads stay.
- When the server took the upload: the job dir. The control dir goes too when the run is `done` (or the server refused the result); for a `failed` or `timeout` run it stays for a look, without the bundle and the `verified/` copies. With codex, the session files of the job's conversation go too (`<root>/codex-home/sessions/YYYY/MM/DD/rollout-*-<thread id>.jsonl`, several MB each), except the newest session file of all, which `task triage-quota` and the quota gate read. A job's own file usually is that newest one when it ends: its thread id then waits in `<root>/ctl/codex-forget` (one id per line, written by the processor only) and the file goes at a later upload, once a newer session exists. With `keep_jobs: true` all of it stays as it is, and the job dir gets an `uploaded` file naming the run.
- codex's own state in `<root>/codex-home` still grows: its sqlite databases (`*.sqlite`), its logs (`log/`) and the sessions of runs that were not uploaded (`task triage-one`, removed parked jobs). Trim it by hand with the processor and every triage task stopped (names as found with codex 0.172): check with `du -sh <root>/codex-home/*` first, then remove old day directories under `sessions/` (keep the newest, the quota is read from it), the files under `log/` and the `*.sqlite` files. Leave `auth.json` (the login) and `config.toml`. A parked job's conversation is in its session file: trim only when no job is parked.
- A parked job keeps everything. A finished job is parked until the server has its report: a processor killed before the upload leaves a job that the next claim of the thread uploads without running anything again.
- With claude, when the server took the upload: the job's transcript (`<root>/claude-home/projects/*/<session id>.jsonl` and its directory) and its `session-env/<session id>`, then the project directory when it is empty. Nothing else is tracked: the quota does not read transcripts. The transcripts of runs that were not uploaded (`task triage-one`, removed parked jobs) and of the sandbox checks and preflights stay. `backups/`, `shell-snapshots/` and `cache/` of the home grow too. Trim them by hand with the processor and every triage task stopped: check with `du -sh <root>/claude-home/*`, then remove old transcripts under `projects/` and the contents of those three. Leave `.credentials.json` (the login) and `.claude.json`. A parked job's conversation is in its transcript: trim only when no job is parked.
- `task triage-one` removes nothing of a finished run.
- `--clean` removes the rest.

### One thread, no upload

```
task triage-one -- --topic 254423 --effort medium
```

It takes the bundle from the server (`--server`, `--token`, or the same environment variables as above), runs the whole pipeline as run `local-<unix time>`, and uploads nothing. It prints the verdict, the matrix, the proof, tokens and time. `--on-limit` defaults to `stop` here.
`ctl/<topic>/local-<time>/summary.json` has the same in JSON. Exit code 0 means a result. 1 means a failed run, an unknown thread, no login or a busy box. 2 means the run was interrupted, for example by a usage limit: a local run can not be resumed, so its directories are removed. 130 follows a signal. Remove the directories of finished runs by hand when you are done.

### What is not guarded

- The CLI itself (codex, agy or claude). It runs outside its sandbox, holds the login and reads the files of its workspace. Only what `task triage-sandboxtest` tests is known to hold, for the version in the image. Use an account of its own for `task triage-login` (a Google account for agy, a ChatGPT account for codex), so that a leaked login is worth little. Link no connectors (apps) to the ChatGPT account: `apps` is off in the config, but a connector is reached through the same host as the model. claude has no account of its own to give: its login is the user's subscription (see "Processor"), so a leaked login is their main account.
- claude's file tools. Read, Write, Edit, Grep and Glob run in the CLI's process, outside its sandbox; only the deny rules on the home and the proxy directory hold them off the login. Measured with 2.1.334 against absolute, relative, symlink and `/proc/self/root` paths, not against every route; a CLI update can change it (run `task triage-sandboxtest`, which reads the marker twice).
- claude's git calls. The CLI may run git in the job dir outside its sandbox. The processor removes the `.git` of the job dir root before each turn, but a command can create one during a turn, and the CLI might run git on it before the next turn removes it. The check plants a `.git` with `core.fsmonitor` and reports `git=`; it is not gating, and not proof for a repository created during a turn.
- codex's own tools. Tools that run in codex's process and not as commands, such as `apply_patch`, were not measurable against the profile: the model refuses to use them on a denied path, but the tool layer itself could not be tested. The patch tool is meant to write only inside the workspace. `view_image` is off.
- The JSON events of codex do not list every command the model runs (in a measured turn, two of four had no event). The command counts in the processor's output are lower bounds, and a missing event is no proof that nothing ran.
- The login token and the network with agy. The agent's commands run in agy's sandbox (see "agy"): they see the job dir, `/tmp` and the PostgreSQL trees, but neither the login token in the job's home nor a network. agy itself, outside the sandbox, holds the token and reaches the allowed Google hosts. This protection is agy's own and depends on its version and its settings: it holds only while agy's sandbox works in the container and refuses a bypass. `task triage-sandboxtest` shows it, and the processor checks it before its first claim; after an agy update (a new image) run `task triage-sandboxtest` again. When it fails, try `agent_container_args` or `ENGINE=docker`. `skip_permissions: true` gives it up: commands can then read the token and reach the allowed Google hosts, and a mail that talks the agent into it could send the token out with credentials of its own. Use a Google account for agy's login that holds nothing but the agy subscription: it limits the damage.
- Build caps inside the agent's container are advisory. The agent can ignore them.
- A test's own processes can change the result files inside the verification container before it exits. The orchestrator keeps its own copies afterwards.
- The token leak check does not find exotic encodings, such as double Base64 or compression.
- The token leak check looks for the login's tokens as they are at the upload. A token that was replaced during the job (codex rotates its tokens when it refreshes them; the claude access token is refreshed every few hours) is not looked for.

### First run of the processor

Do this after the first-time setup above (`task triage-image`, `task triage-refresh`). Containers do not start in the development container: run steps 1 to 4 on the host. Step 5 needs both sides.

1. Build the image.

   ```
   task triage-image
   docker run --rm --entrypoint codex hackorum-triage --version
   docker run --rm --entrypoint cat hackorum-triage /opt/triage/codex.version
   ```

   Both print the pinned codex version (use `podman` instead of `docker` if that is the engine). For agy, run `agy --version` and `cat /opt/triage/agy.version` the same way; for claude, `--entrypoint claude ... --version` and `cat /opt/triage/claude.version`.

2. Log in and check the limits.

   ```
   task triage-login
   task triage-quota
   ```

   With codex, `task triage-login` prints a URL and a code (device login), the command ends when the login is done. With claude, open the URL and paste the code. With agy, log in, then quit agy. The quota task prints the buckets and a decision; with codex that is the `primary` and `secondary` windows of the last session file, or `no codex session yet: go` before the first job; with claude the windows of `claude-limits.json`, or `no claude limits recorded yet: go`.

3. Check the network and the sandbox.

   ```
   task triage-nettest
   task triage-sandboxtest
   ```

   The first exits 0: example.com is blocked and the first allowed host answers with an HTTP status through the proxy. The second exits 0 and prints, with codex, `token=hidden`, `socket=hidden`, `proc=hidden`, `trees=visible`, `pgt=ok`, `listen=ok`, `unix=ok`, `network=blocked`, `write=ok`, `parent=readonly`, `project=ignored`; with agy, `token=hidden`, `proc=hidden`, `trees=visible`, `pgt=ok`, `network=blocked`, `write=ok`, `parent=readonly`, `bypass=refused`, `hooks=ignored`; with claude the fourteen lines listed under "claude". When it fails, read the CLI's stderr in its output: set `agent_container_args` (or use `ENGINE=docker`) and run it again. Do not run jobs until it passes.

4. Run one thread locally.

   ```
   task triage-one -- --topic 254423 --effort medium
   ```

   It ends with a result that has a test and a 12-cell matrix. `ctl/254423/local-<time>/proxy/proxy.log` has ALLOW lines for the listed hosts. With agy, DENY lines for `play.googleapis.com`, `lh3.googleusercontent.com`, `aicode.googleapis.com` and agy's updater are expected. Another DENY line names a host the runner may need: add it to its `allow_hosts` only when it fails without it. With codex, `ab.chatgpt.com` (analytics) is expected to be denied.

5. With the server in dry mode, run one thread through the queue.

   ```
   rake triage:requeue[254423]   # on the server, with the app's environment
   mise exec -- ruby script/lineage_processor.rb --work triage --phase requeue --limit 1
   ```

   The `mise` command runs on the host. One run is uploaded, with status `done`, held as `dry`.

6. Run two at once, long enough to cross a token refresh, once per runner (codex and claude; agy runs at concurrency 1).

   ```
   for t in 254423 254424 254425 254426; do rake "triage:requeue[$t]"; done   # on the server: several threads, not one
   mise exec -- ruby script/lineage_processor.rb --work triage --concurrency 2 --phase requeue
   ```

   Requeue enough threads to outlast an access token, without `--limit`: with `--phase requeue` the processor ends on its own once they are done, so the jobs that crossed the refresh finish and upload. Ctrl-C parks the jobs running at that moment (the next claim of the same thread takes them over, `--drop-parked` removes them, and until then they block `triage-refresh`): use it only when the run has to end early. See the refresh in the login home: with codex `last_refresh` in `<root>/codex-home/auth.json`, with claude `expiresAt` (or the mtime) of `<root>/claude-home/.credentials.json`. Check that:

   - both jobs keep going after the refresh, and no job fails with `auth`;
   - the two jobs build and run their servers at the same time (their logs overlap) without a port, shared memory or build directory clash.

What only a real run can confirm, in this order:

- the sandbox works in the container: `task triage-sandboxtest` exits 0 (for codex, with `agent_container_args` in place: `codex sandbox` has not been run in the container yet);
- the parent of the job dir is not writable in the container (`parent=readonly` in the same output);
- the CLI starts in the container: the events and the stderr of the first `task triage-one`;
- codex does not need `ab.chatgpt.com`: a run with it denied still works (check `proxy.log`);
- codex's token refresh works through `auth.openai.com` (the first run after the access token expires);
- the measured resume form works in the container: `codex exec resume <thread id> <message>` followed by the options (a second turn of a job);
- the rate limits are in the session file of a real run, so `task triage-quota` shows buckets (it must not stay at `no codex session yet`);
- the image's npm install of codex: `codex` runs in the image (node from Debian) and finds its bundled helpers;
- the first local run does not fail with `leak` (the CLI's own output would contain the token);
- `task triage-nettest` exits 0, and its `proxy.log` shows which hosts were denied;
- `env.json` inside the container is the read-only file (`cat env.json` in the first agent run's log);
- no `triage-*` container is left after Ctrl-C;
- a test with a `debug.patch` fits `matrix_timeout_s` (time one);
- the quota bucket ids of agy, when a limit is hit;
- a job continued after a usage limit keeps its conversation.

## Tests

Python unit suite:

```
cd triage && python3 -m unittest discover -s tests
```

The integration suites are skipped unless enabled. `PGT_TEST_TRIAL` points at a
trial directory with a `builds.json` of read-only PostgreSQL builds, and is needed
by all but the refresh suite, which clones `PGT_TEST_REPO` (a local clone of postgres) instead.
`PGT_TEST_BUILD=1` enables the ones that build PostgreSQL.

The tests are not in the image, and they use paths no container mode mounts.
Run them in the development container, from this checkout:

```
cd triage && PGT_TEST_TRIAL=/path/to/trial python3 -m unittest discover -s tests/integration -t . -v
cd triage && PGT_TEST_TRIAL=/path/to/trial PGT_TEST_BUILD=1 python3 -m unittest tests.integration.test_custom tests.integration.test_refresh tests.integration.test_bisect -v
```

They create their temporary roots and jobs under `$PGT_TEST_BASE` (default: the system's temporary directory).

Ruby specs, on the host:

```
mise exec -- bundle exec rspec spec/services/triage
```

`pgt` runs inside the image. `script/triage_box.rb` runs on the host.
