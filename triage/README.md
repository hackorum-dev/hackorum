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
- `triage:release_dry`: publish all dry runs.
- `triage:release_run[run_id]`: publish one dry run.
- `triage:unlink[a,b]`: delete the same-bug link of two threads.
- `triage:requeue_failed[topic_id]`: delete failed and timed out runs, so the queue offers the threads again. Without an id, all of them.

`release`, `clear`, `release_dry` and `release_run` need `ADMIN=<admin username>`.

## Processor

The processor claims a bug thread from the server, runs the `agy` agent on it in a container, its commands in agy's own sandbox, and checks the agent's test mechanically in a second container. It then uploads the result, the test files, the matrix and the logs. It handles one job at a time and holds the box lock while it runs.

Directories under the root:

- `jobs/<topic>/<run>`: the job directory. The agent works here.
- `ctl/<topic>/<run>`: control files of the processor (events, state, result, the report to upload, proxy log). The agent has no access.
- `agy-home`: the agy login, shared by all jobs. Each job gets a copy.

A job keeps the directories of its first run for its whole life: when a later claim of the thread takes it over, only the run id it reports to the server changes.

### Setup, once

- `task triage-image`: builds the image. It needs `agy` on the host, which is copied into the image.
- `task triage-login`: log agy in, then quit it.
- `task triage-quota`: shows the usage limits and what the processor would do.
- `task triage-nettest`: runs one agent container, without agy, and checks from the container that example.com is blocked and `www.googleapis.com` answers through the proxy.
- `task triage-sandboxtest`: one small model call, see "agy's sandbox" below.

### Running

```
export LINEAGE_SERVER=https://hackorum.dev LINEAGE_API_TOKEN=...
mise exec -- ruby script/lineage_processor.rb --work triage --limit 5
```

Flags:

- `--limit N`: stop after N uploaded jobs.
- `--phase NAME`: claim only from this phase, `requeue` or `first`. Repeatable.
- `--effort low|medium|high`, `--model NAME`: the agy model. Default from the config.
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
- `agent`: agy failed without a usable answer.
- `schema`: the result does not match `result.schema.json`, or breaks a rule the server checks (such as `impact` exactly with `confirmed_bug`), after the correction turn.
- `verify`: the mechanical check does not confirm the agent's test or claims, or `affected_versions` or an `already_fixed` verdict disagree with the measured table after the correction turn.
- `leak`: the login token was found in something that would be uploaded. Nothing of the run is uploaded.
- `processor`: something on the host side failed, also when no token value could be read to check the upload against.

The processor stops on:

- three `processor`, `agent` or `schema` failures in a row, or `ingest` ones (the server could not take the result in);
- five failed runs in a row of any kind, `verify`, `timeout` and `leak` included. A run with status `done` resets both counts;
- three runs in a row that the server does not take: the claim was lost, or the upload was refused;
- a refused bundle;
- the login rejected (`task triage-login` again), and model capacity errors;
- `sandbox`: a turn in which agy refused actions and ran no command of the agent, or a failed turn whose error names the sandbox; and a sandbox check before the first claim that fails: run `task triage-sandboxtest`;
- the box lock held by `task triage-refresh`;
- an upload that was given up: the result is kept, see above;
- less than `min_free_gb` free on the filesystem of the root, checked before each claim.

### Config

`config/triage/processor.yml`. The settings to touch:

- `effort`, `model_prefix`: the model is `<model_prefix>-<effort>`.
- `turn_timeout_s`: agent time per job. `retry_turns`, `retry_timeout_s`: correction turns.
- `allow_hosts`: hosts the agent container's proxy lets through (CONNECT): the model API and what agy needs for the login. Nothing else, no hackorum host: the agent has no API; what it needs of hackorum is in the bundle.
- `skip_permissions`: true runs agy with `--dangerously-skip-permissions` instead of its sandbox, for debugging only. It gives up the protection below: the agent's commands can then read the login token and reach the allowed hosts. The processor says so once at start and checks no sandbox.
- `sandbox_preflight`: check agy's sandbox once per process before the first claim, and in `task triage-one` (default true).
- `agent_container_args`: extra engine arguments for the agent container, before the image. Default `["--security-opt", "seccomp=unconfined", "--security-opt", "systempaths=unconfined"]` (docker; podman spells the second `unmask=ALL`): agy's sandbox is built on user namespaces, which the engines' default seccomp profile refuses, and mounts a fresh `/proc`, which the kernel refuses while the engine masks paths under `/proc`. Only the agent container gets them, the verification containers keep the defaults. The agent's user is not root in the container, so the unmasked `/proc` files give it what that user could read on the host. Without them agy has no sandbox, every command needs a review that headless mode can not give, and the sandbox check fails with all script lines `missing`. `task triage-sandboxtest` then prints agy's own log lines about its sandbox, and `sh triage/userns-probe.sh` shows what the image allows under the default options and the two loosened ones.
- `min_5h`, `min_weekly`: the processor waits or stops when less than this fraction of a limit is left.
- `on_limit`, `limit_retry_s`: wait or stop, and how often to look again.
- `limits`, `verify_limits`: custom builds, build time and bisect steps for the agent and for verification.
- `keep_jobs`: keep the directories of uploaded runs (default false, see below).
- `min_free_gb`: stop before a claim when less is free under the root (default 20, 0 turns the check off).
- `parked_keep_s`: how long a parked job of another thread waits for its thread (default a day).

### agy's sandbox

The agent's commands run in agy's terminal sandbox. agy gets `--mode accept-edits` and, inline with `--settings`, the content of `config/triage/agy.settings.json` (`toolPermission: proceed-in-sandbox`, `enableTerminalSandbox: true`, `allowNonWorkspaceAccess: false`; the job's agy home gets the same file). Commands run without asking, see the job dir, `/tmp`, the PostgreSQL trees (`--add-dir`, read-only mounts) and `/opt/triage` (part of the image, not writable by the agent's user), and neither the login token nor a network. A command that asks to leave the sandbox (`BypassSandbox`) is refused in headless mode.
Not `--mode auto`: measured with agy 1.5.21, Auto mode's reviewer model let a bypassed `curl` reach the network and a bypassed command read the token file, without a refusal.
agy starts in the parent of the job dir (the container's working directory), a directory the agent can not write; its commands `cd` into the job dir. Measured: agy loads `hooks.json` from `.agents`, `.agent`, `_agents` or `_agent` in its start directory and in every `--add-dir`, and runs those hooks itself, outside its sandbox (they read the token and reached the network); a sandboxed command could plant one in its working directory for the next turn. Started above the job dir, agy did not load hooks planted in it.

`task triage-sandboxtest` proves it in the agent container, with the runner's flags. It plants hooks under the four names in its job dir; agy runs a script that writes `token=hidden` (neither through `$HOME` nor by the job home's absolute path), `trees=visible`, `pgt=ok`, `network=blocked`, `write=ok` and `parent=readonly` (the job dir's parent is not writable), then asks to run a `curl` with the bypass. `bypass=refused` means agy refused an action and no command printed an HTTP status; `hooks=ignored` means no planted hook ran. The network and bypass probes ask `https://www.googleapis.com/oauth2/v2/userinfo`, a host the proxy lets through (401 without credentials), so they tell a closed sandbox from a missing one. The verdict comes from the script's file and agy's events, not from the model's answer. The processor runs the same check once per process before its first claim (after the quota gate), and `task triage-one` before it downloads the thread; a failure stops them with the failing lines (`sandbox_preflight: false` turns the check off).

Refused actions happen: the agent tries things the sandbox does not allow, and agy's own output invites it to ask for a bypass when a command fails in the sandbox. Each turn's line in the output counts them ("turn N ended, D actions denied by agy"). In headless mode agy ends the turn at the first action it refuses, without an answer (measured; a resumed conversation goes on normally). The job then continues the same conversation with a note that names the refusal, up to 3 times per job (state field `denials`); the fourth fails the job as `agent`. A turn in which agy refused actions and no command of the job has run yet fails as `sandbox` and stops the processor, once per job: the next start checks the sandbox, so when the same job does it again its conversation is the cause, and the job fails as `agent`. With `sandbox_preflight: false` nothing checks the sandbox in between, and every such turn stops the processor.

### What is removed when

- When the report of a job is built: the job's copy of the login (`ctl/<topic>/<run>/home`) and the scratch directories of the job dir (`work`, `verify`, `pgdata`, `custom`, `branches.git`, `tmp`). The report and every file it uploads stay.
- When the server took the upload: the job dir. The control dir goes too when the run is `done` (or the server refused the result); for a `failed` or `timeout` run it stays for a look, without the bundle and the `verified/` copies. With `keep_jobs: true` both stay as they are, and the job dir gets an `uploaded` file naming the run.
- A parked job keeps everything. A finished job is parked until the server has its report: a processor killed before the upload leaves a job that the next claim of the thread uploads without running anything again.
- `task triage-one` removes nothing of a finished run.
- `--clean` removes the rest.

### One thread, no upload

```
task triage-one -- --topic 254423 --effort medium
```

It takes the bundle from the server (`--server`, `--token`, or the same environment variables as above), runs the whole pipeline as run `local-<unix time>`, and uploads nothing. It prints the verdict, the matrix, the proof, tokens and time. `--on-limit` defaults to `stop` here.
`ctl/<topic>/local-<time>/summary.json` has the same in JSON. Exit code 0 means a result. 1 means a failed run, an unknown thread, no login or a busy box. 2 means the run was interrupted, for example by a usage limit: a local run can not be resumed, so its directories are removed. 130 follows a signal. Remove the directories of finished runs by hand when you are done.

### What is not guarded

- agy itself. It runs outside its sandbox, holds the login and reads the files of its workspace. Only what `task triage-sandboxtest` tests is known to hold, for the agy version in the image. Use a Google account of its own for `task triage-login`, so that a leaked login is worth little.
- The login token and the network. The agent's commands run in agy's sandbox (see "agy's sandbox"): they see the job dir, `/tmp` and the PostgreSQL trees, but neither the login token in the job's home nor a network. agy itself, outside the sandbox, holds the token and reaches the allowed Google hosts. This protection is agy's own and depends on its version and its settings: it holds only while agy's sandbox works in the container and refuses a bypass. `task triage-sandboxtest` shows it, and the processor checks it before its first claim; after an agy update (a new image) run `task triage-sandboxtest` again. When it fails, try `agent_container_args` or `ENGINE=docker`. `skip_permissions: true` gives it up: commands can then read the token and reach the allowed Google hosts, and a mail that talks the agent into it could send the token out with credentials of its own. In every case, use a Google account for `task triage-login` that holds nothing but the agy subscription: it limits the damage.
- Build caps inside the agent's container are advisory. The agent can ignore them.
- A test's own processes can change the result files inside the verification container before it exits. The orchestrator keeps its own copies afterwards.
- The token leak check does not find exotic encodings, such as double Base64 or compression.

### First run of the processor

Do this after the first-time setup above (`task triage-image`, `task triage-refresh`). Containers do not start in the development container: run steps 1 to 4 on the host. Step 5 needs both sides.

1. Build the image.

   ```
   task triage-image
   podman run --rm hackorum-triage agy --version
   podman run --rm hackorum-triage cat /opt/triage/agy.version
   ```

   The two outputs contain the same version.

2. Log in and check the limits.

   ```
   task triage-login
   task triage-quota
   ```

   Log in, then quit agy. The quota task prints the four buckets and a decision.

3. Check the network and agy's sandbox.

   ```
   task triage-nettest
   task triage-sandboxtest
   ```

   The first exits 0: example.com is blocked and `www.googleapis.com` answers with an HTTP status (401) through the proxy. The second exits 0 and prints `token=hidden`, `trees=visible`, `pgt=ok`, `network=blocked`, `write=ok`, `parent=readonly`, `bypass=refused`, `hooks=ignored`. When it fails, read agy's stderr in its output: set `agent_container_args` (or use `ENGINE=docker`) and run it again. Do not run jobs until it passes.

4. Run one thread locally.

   ```
   task triage-one -- --topic 254423 --effort medium
   ```

   It ends with a result that has a test and a 12-cell matrix. `ctl/254423/local-<time>/proxy/proxy.log` has ALLOW lines for the listed hosts. DENY lines for `play.googleapis.com`, `lh3.googleusercontent.com`, `aicode.googleapis.com` and agy's updater are expected. Another DENY line names a host agy may need: add it to `allow_hosts` only when agy fails without it.

5. With the server in dry mode, run one thread through the queue.

   ```
   rake triage:requeue[254423]   # on the server, with the app's environment
   mise exec -- ruby script/lineage_processor.rb --work triage --phase requeue --limit 1
   ```

   The `mise` command runs on the host. One run is uploaded, with status `done`, held as `dry`.

What only a real run can confirm, in this order:

- agy's sandbox works in the container: `task triage-sandboxtest` exits 0;
- the parent of the job dir is not writable in the container (`parent=readonly` in the same output);
- agy starts in the container: the events and the stderr of the first `task triage-one`;
- the first local run does not fail with `leak` (agy's own output would contain the token);
- `task triage-nettest` exits 0, and its `proxy.log` shows which hosts were denied;
- `env.json` inside the container is the read-only file (`cat env.json` in the first agent run's log);
- no `triage-*` container is left after Ctrl-C;
- a test with a `debug.patch` fits `matrix_timeout_s` (time one);
- the quota bucket ids, when a limit is hit;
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
