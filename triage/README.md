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
