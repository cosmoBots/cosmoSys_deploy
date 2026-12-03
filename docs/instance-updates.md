# How an instance is updated

The version of an instance is the image its `redmine` container runs, whose
name is derived from its content (`scripts/image-tag.sh`), together with the
optional plugin sets it was started with (`COSMOSYS_PLUGINS`).
`scripts/update-instance.sh` moves one instance from the version it runs to the
version this deployment declares, and changes its plugin sets when `--plugins`
asks for it. This document describes what it does in the order it does it, what
each step touches, and what a failure can cost.

The command itself, its options and how to schedule it are in the README.

## The sequence

```mermaid
flowchart TD
    A["Read the instance:<br>variant, modes, running container"] --> B["Read what runs:<br>container labels and image reference"]
    B --> B2{"Does the environment file<br>contradict the running image?"}
    B2 -->|yes| REFUSED(["exit 3<br>refused"])
    B2 -->|no| C["Read what is declared:<br>git fetch and git show, or a pins file"]
    C -->|"remote unreachable"| CONFIG(["exit 2<br>configuration error"])
    C --> D{"Is the declared image<br>the one running?"}
    D -->|yes| UPTODATE(["exit 0<br>up to date"])
    D -->|no| E{"Applying,<br>or only reporting?"}
    E -->|reporting only| AVAILABLE(["exit 10<br>update available"])
    E -->|applying| F{"Safe to apply?"}
    F -->|stale checkout| REFUSED
    F -->|PostgreSQL major version change| REFUSED
    F -->|yes| G{"Is another update<br>of this instance running?"}
    G -->|yes| LOCKED(["exit 4<br>already running"])
    G -->|no| H["Back up the database<br>and the file store"]
    H -->|backup failed| UNTOUCHED(["exit 1<br>instance untouched"])
    H --> I["Write the revisions into the<br>instance environment file"]
    I --> J["Build the image"]
    J --> K["Recreate:<br>migrate, bootstrap, redmine,<br>wait for healthy"]
    K --> L["Verify revisions<br>and plugins"]
    L --> DONE(["exit 0<br>updated"])
    J -->|failed| R["Roll back:<br>previous revisions, previous image"]
    K -->|failed| R
    L -->|failed| R
    R --> FAILED(["exit 1<br>code restored, schema not"])

    classDef irreversible fill:#fff4e5,stroke:#d97706,stroke-width:2px,color:#7c2d12
    class K irreversible
```

The highlighted step is the only irreversible one. Everything before it can be
undone by putting the previous values back; everything it does to the database
can only be undone from a backup.

1. **Read the instance.** Variant, database mode and update mode come from its
   environment file through the same resolution the other scripts use, so a
   shell variable that contradicts the file is an error rather than a silent
   choice. The `redmine` container must be running; otherwise the script stops
   without doing anything. The overlays of the host that the file lists
   (`COSMOSYS_COMPOSE_OVERLAYS`) join every Compose command from here on, the
   recreation and the way back included, so an update never drops them; a
   listed overlay that does not exist stops the script as a configuration
   error. Local plugins declared in `COSMOSYS_LOCAL_PLUGINS` are mounted from
   their pinned Git checkouts through a generated read-only overlay.
2. **Read what runs.** The revisions come from the labels of the running
   container. The plugin sets and local plugin revisions come from its
   environment, because an environment file can already name a version
   that has not been built or activated yet. If those labels contradict the
   environment file, the script stops here. When a plugin with database
   migrations would be turned off, it stops here too unless
   `--allow-plugin-removal` is passed.
3. **Read what is declared.** `git fetch` followed by `git show REF:<file>`, or
   a pins file when one is given. The fetch only moves remote-tracking refs: no
   file of the checkout, no branch and no submodule pointer is modified. A
   remote that cannot be reached stops the script as a configuration error,
   with nothing touched, because it says nothing about the version itself.
4. **Compare and decide.** Identical image references, optional sets and
   local plugin revisions and roots mean there is nothing to do. A local
   plugin update on the same image reuses the running image. Keep the
   previous local checkouts available so rollback can mount them. The script
   reports the difference and decides whether it may
   apply it, which depends on `--check`, on the update mode, on whether the
   checkout still matches the declared reference and on whether PostgreSQL
   would change major version.
5. **Take the lock**, so that a scheduled update and a manual one cannot run
   against the same Compose project at the same time. Prepare any missing
   local plugin checkout using its `COSMOSYS_LOCAL_PLUGIN_SOURCE_<id>` Git
   URL. If the commit cannot be fetched or validated, stop before backup and
   recreation. `--check` reports this work without fetching plugin sources.
6. **Back up.** `scripts/backup.sh` dumps the database, archives the Redmine
   file store and writes a manifest and its checksums into a timestamped
   directory, including the local plugin pins of the running container.
   The backup is assembled under a temporary name and renamed at the end,
   so a half-written backup never looks like a complete one. If the backup
   fails, the update stops here and the instance has not been touched.
7. **Write the revisions** into the instance environment file, after copying it
   aside. The rewrite goes through a temporary file and is then poured into the
   original one, which keeps its permissions and its inode.
8. **Build the image** with the new revisions, verifying inside the build that
   each plugin checkout is exactly the pinned commit. The running instance is
   not touched by this step.
9. **Recreate.** Compose waits for the database to be healthy, runs `migrate`
   to completion, then `bootstrap`, and only then starts the new `redmine`.
   The web container precompiles assets for local plugins before serving
   requests. Compose waits for it to become healthy.
10. **Verify** that the new container carries the revisions and the catalog of
    optional plugins that were asked for, and that it registers exactly the
    plugins of its variant, plugin sets and local declarations. It also
    requests plugin assets over HTTP.

## What each step touches

| Step | Database | File store | Instance environment file | Running container |
| --- | --- | --- | --- | --- |
| Read and decide | no | no | no | no |
| Backup | reads | reads | no | no |
| Write revisions | no | no | rewritten | no |
| Build | no | no | no | no |
| Recreate | **migrated** | no | no | replaced |
| Verify | reads | no | no | no |

Named volumes survive a recreation. The script never runs `down`, never passes
`--volumes`, never removes an image and never prunes anything, so the previous
image is still on the host after an update and is what a rollback starts again.

## What it refuses to do

Three situations stop the script with status 3 instead of being attempted.

**An environment file that contradicts the running image.** An instance
provisioned before the variant was recorded runs the Requirements image while
its file says nothing, so it resolves to the base variant. Updating it would
rebuild it as the base variant and take the requirements plugin away from it.
The script says so and asks for `COSMOSYS_VARIANT=requirements` in that file.

**A major PostgreSQL version change.** Recreating the database container on
another major version is a migration with its own dump and restore, not an
update.

**An update from a stale checkout.** If the files that end up inside the image
differ from the declared reference, the image built here would be tagged with
the revisions it declares while containing something else, and that image
outlives the update: it is what a rollback starts again and what every backup
manifest records. Somebody watching the terminal does not make it true, so the
refusal does not depend on who is running the update. `--allow-stale-deployment`
says it deliberately.

## The point of no return

It is the `migrate` service of step 9, which runs `db:migrate`,
`redmine:load_default_data` and the plugin migration runner against the live
database. The runner migrates cosmoSys and Requirements first, then the other
registered plugins, so Architecture can safely use the Requirements schema.
After successful plugin migration it invokes the standard `db:schema:dump`
task, as `redmine:plugins:migrate` does, to include those changes in the schema.
Plugin migrations are not reversible in general: the validation of
the 0.1.0 to 0.1.1 upgrade asserts precisely that columns of the old schema are
gone afterwards.

Before that service completes, a failure costs nothing: the previous revisions
and plugin sets go back into the environment file and the previous image is
started again.
After it completes, the code can be put back but the schema cannot, and the
previous code may not understand the new schema.

## What can be lost

**Nothing is deleted by an update.** The risks are these four, in the order
they matter.

**A migration that stops halfway.** PostgreSQL runs each migration in its own
transaction, so a failing migration is rolled back, but the migrations that
already succeeded in the same run stay applied. The instance is then on an
intermediate schema, the script starts the previous image again, and that image
may not work against it. No data has been lost, but the instance can be
unusable until it is restored.

**A restore loses whatever was written after the backup.** `scripts/restore.sh`
puts the database and the file store back as the backup had them. During an
update that window is the few minutes between step 6 and the decision to go
back, and the instance is down for part of it, but it is a real loss and it is
a deliberate decision: the update never restores the database by itself.

**A jump across several releases** runs more migrations at once, and only the
0.1.0 to 0.1.1 path has a validation of its own. Updating in steps is safer
than updating across a year of releases in one go.

**The backup does not contain the instance environment file** nor the overlays
it lists. It holds the database, the file store and a manifest, but not the
secrets of the instance. Losing `REDMINE_SECRET_KEY_BASE` invalidates sessions
rather than data, and `POSTGRES_PASSWORD` can be set again on the database
server, but those files deserve their own backup.

Two things that are not data loss but are worth knowing: the instance is out of
service from the recreation until it is healthy again, and nothing is written
during that time because the application is down; and on a shared PostgreSQL
server an update only ever touches the database of its own instance, as does a
restore, which removes only the objects owned by that instance role.

## Going back

An update that fails after step 7 restores the previous revisions and plugin
sets and starts the previous image by its identity, which the script tagged
`cosmosys-rollback/<instance>:previous` before changing anything, and then says
what that does and does not undo. If the
migration had already run, the way back is the backup that the same update took
in step 6, and the script prints the exact `restore.sh` command for it. The
copy of the environment file it made in step 7 is kept as well, and the script
prints where.

Restore checks the backed-up local plugin pins against
`COSMOSYS_LOCAL_PLUGINS` and validates their checkouts before it stops
Redmine. Set the target environment to the recorded pins and keep the exact
checkouts from the host backup. Older backups without local pin metadata
restore with the configured pins and emit a warning.

## Several instances on one host

An instance is the unit of work: `update-instance.sh` takes one environment
file and knows nothing about the others. `update-instances.sh` runs it over
every `<name>.env` file of a directory, passing its options through unchanged,
so each instance still decides for itself whether it updates unattended.

```mermaid
flowchart TD
    A["Next instance environment file,<br>in name order"] --> B["update-instance.sh<br>(see The sequence above)"]
    B -->|"updated, up to date, available,<br>already running or refused"| C{"Any instance left?"}
    C -->|yes| A
    C -->|no| D["One line per instance,<br>exit with the most serious status"]
    B -->|"the update failed"| E["Stop:<br>the instances left are not attempted"]
    E --> D
```

They run one after another, never at once. Two builds at the same time fight
for the processor and for the build cache, whereas in sequence an instance that
declares the same versions as the previous one reuses the image that was just
built, in seconds. It also means two instances are never out of service at the
same time.

An update that fails after having started to change an instance stops the run.
That version is unlikely to be good for the next instance, so the ones left are
reported as not attempted rather than updated. Everything else continues: an
instance that is up to date, that only reports, that is locked, that is refused
or that could not read the declared version has changed nothing, and the next
instance is unaffected.

The exit status is the most serious one of the host, in this order: an update
failed after changing something, a usage or configuration error, a refusal, an
update already running, an update available, nothing to report.

The directory is the one the units use, so it holds one environment file per
instance and no other `.env` file. Other files, such as the overlays the
instances list or a directory holding them, are left alone. For scheduled
updates there is no need for this script: one timer per instance does the same
thing, spread over the hour by `RandomizedDelaySec`.

## One update at a time

Each instance is locked while it is being updated, through a directory named
after its Compose project under `TMPDIR` or `/tmp`, which
`COSMOSYS_UPDATE_LOCK_DIR` moves elsewhere. A second update of the same
instance stops with status 4 instead of running a second recreation against the
same project; instances on one host still update in parallel with each other.
Reporting with `--check` does not take the lock, because it changes nothing.

A lock left behind by a killed update has to be removed by hand, which is
deliberate: the file names the process that took it, and removing it while an
update is genuinely running is worse than waiting.
