#!/bin/sh
set -eu

# Updates a disposable instance from the previous release to the version this
# checkout declares, and then fails an update on purpose to exercise the way
# back. The stack, its volumes and the images built here are removed
# afterwards, and nothing outside this validation is touched.

. "$(dirname -- "$0")/deployment-lib.sh"

# Everything comes from the generated environment file below.
unset POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD REDMINE_SECRET_KEY_BASE \
  COSMOSYS_INITIAL_ADMIN_PASSWORD COSMOSYS_INITIAL_ADMIN_PASSWORD_FILE \
  COSMOSYS_HTTP_PORT COSMOSYS_DB_MODE COSMOSYS_PROXY_MODE COSMOSYS_VARIANT \
  COSMOSYS_ENV_FILE COMPOSE_PROJECT_NAME COSMOSYS_COMPOSE_PROJECT \
  COSMOSYS_REVISION COSMOSYS_REQ_REVISION RSPREADSHEET_REVISION \
  COSMOSYS_IMAGE COSMOSYS_REQ_IMAGE COSMOSYS_UPDATE_MODE \
  COSMOSYS_PLUGINS COSMOSYS_TOOLS COSMOSYS_KROKI_ENABLED COSMOSYS_LATEX_ENABLED \
  COSMOSYS_NOTEBOOK_PREVIEW_ENABLED COSMOSYS_PORIS_ENABLED COSMOSYS_COMPOSE_OVERLAYS \
  COSMOSYS_LOCAL_PLUGINS COSMOSYS_LOCAL_PLUGIN_ROOT

suffix=$$
validation_directory=$(mktemp -d)
baseline_image="cosmobots/cosmosys-update-validation:baseline-$suffix"
baseline_req_image="cosmobots/cosmosys-req-update-validation:baseline-$suffix"
target_image="cosmobots/cosmosys-update-validation:target-$suffix"
target_req_image="cosmobots/cosmosys-req-update-validation:target-$suffix"

# The instance file lives in a directory of its own, which is both the layout
# the units expect and what lets update-instances.sh be validated here.
mkdir "$validation_directory/instances"
export COSMOSYS_INSTANCES_DIR="$validation_directory/instances"
export COSMOSYS_ENV_FILE="$COSMOSYS_INSTANCES_DIR/instance.env"
export COSMOSYS_BACKUP_ROOT="$validation_directory/backups"
instance_lock="${TMPDIR:-/tmp}/cosmosys-update-csys_update_validation_$suffix.lock"
stale_ref=
unreachable_ref=

# The release the instance starts from. The target is whatever this checkout
# declares, so the validation follows the repository instead of a fixed pair.
baseline_revision=${COSMOSYS_UPDATE_BASELINE_REVISION:-7819c0bfb5ec3f95e3d696d05f5211763a234f61}
baseline_req_revision=${COSMOSYS_UPDATE_BASELINE_REQ_REVISION:-8b890276f434cc703697faebc36ade00c2571e64}

declared_setting() {
  sed -n "s/^$1=//p" "$deployment_repository_dir/.env.example" |
    tail -n 1 | tr -d "\"'\r" | sed 's/[[:space:]]*$//'
}

target_revision=$(declared_setting COSMOSYS_REVISION)
target_req_revision=$(declared_setting COSMOSYS_REQ_REVISION)
rspreadsheet_revision=$(declared_setting RSPREADSHEET_REVISION)
redmine_image=$(declared_setting REDMINE_IMAGE)
postgres_image=$(declared_setting POSTGRES_IMAGE)

if [ "$target_revision" = "$baseline_revision" ] &&
  [ "$target_req_revision" = "$baseline_req_revision" ]; then
  echo "This checkout declares the same revisions as the baseline, so there is" >&2
  echo "nothing to update. Set COSMOSYS_UPDATE_BASELINE_REVISION and" >&2
  echo "COSMOSYS_UPDATE_BASELINE_REQ_REVISION to an older release." >&2
  exit 2
fi

cleanup() {
  if [ "${KEEP_VALIDATION_STACK:-0}" = 1 ]; then
    echo "Keeping the validation stack and $validation_directory for inspection."
    return
  fi
  deployment_compose down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -rf -- "$instance_lock"
  for leftover_ref in "$stale_ref" "$unreachable_ref"; do
    if [ -n "$leftover_ref" ]; then
      git -C "$deployment_repository_dir" update-ref -d "$leftover_ref" 2>/dev/null || true
    fi
  done
  docker image rm -f "$baseline_image" "$baseline_req_image" \
    "$target_image" "$target_req_image" \
    "cosmobots/cosmosys-update-validation:broken-$suffix" \
    "cosmobots/cosmosys-req-update-validation:broken-$suffix" \
    "cosmosys-rollback/csys_update_validation_$suffix:previous" >/dev/null 2>&1 || true
  docker image ls --format '{{.Repository}}:{{.Tag}}' |
    grep -F "$target_req_image-" | xargs -r docker image rm -f >/dev/null 2>&1 || true
  rm -rf -- "$validation_directory"
}
trap cleanup EXIT HUP INT TERM

umask 077
# An overlay of the host, next to the instance file as an operator would keep
# it, which every recreation has to carry, the way back included.
mkdir "$COSMOSYS_INSTANCES_DIR/overlays"
cat >"$COSMOSYS_INSTANCES_DIR/overlays/probe.yml" <<EOF
services:
  redmine:
    labels:
      eu.cosmobots.validation.overlay: probe-$suffix
EOF

cat >"$COSMOSYS_ENV_FILE" <<EOF
COMPOSE_PROJECT_NAME=csys_update_validation_$suffix
COSMOSYS_COMPOSE_OVERLAYS=overlays/probe.yml
COSMOSYS_VARIANT=requirements
COSMOSYS_UPDATE_MODE=manual
POSTGRES_DB=csys_update_validation
POSTGRES_USER=csys_update_validation
POSTGRES_PASSWORD=update-validation-database-password-$suffix
REDMINE_SECRET_KEY_BASE=update-validation-secret-key-base-$suffix
COSMOSYS_INITIAL_ADMIN_PASSWORD=update-validation-admin-password-$suffix
COSMOSYS_HTTP_PORT=0
COSMOSYS_REVISION=$baseline_revision
COSMOSYS_REQ_REVISION=$baseline_req_revision
RSPREADSHEET_REVISION=$rspreadsheet_revision
REDMINE_IMAGE=$redmine_image
POSTGRES_IMAGE=$postgres_image
COSMOSYS_IMAGE=$baseline_image
COSMOSYS_REQ_IMAGE=$baseline_req_image
EOF

cat >"$validation_directory/target.env" <<EOF
COSMOSYS_REVISION=$target_revision
COSMOSYS_REQ_REVISION=$target_req_revision
RSPREADSHEET_REVISION=$rspreadsheet_revision
REDMINE_IMAGE=$redmine_image
POSTGRES_IMAGE=$postgres_image
COSMOSYS_IMAGE=$target_image
COSMOSYS_REQ_IMAGE=$target_req_image
EOF

# A revision that does not exist fails while the image is being built, before
# any migration has run, which is the way back that has to work every time.
cat >"$validation_directory/broken.env" <<EOF
COSMOSYS_REVISION=0000000000000000000000000000000000000000
COSMOSYS_REQ_REVISION=$target_req_revision
RSPREADSHEET_REVISION=$rspreadsheet_revision
REDMINE_IMAGE=$redmine_image
POSTGRES_IMAGE=$postgres_image
COSMOSYS_IMAGE=cosmobots/cosmosys-update-validation:broken-$suffix
COSMOSYS_REQ_IMAGE=cosmobots/cosmosys-req-update-validation:broken-$suffix
EOF

update() {
  "$deployment_repository_dir/scripts/update-instance.sh" "$@"
}

instance_runner() {
  deployment_compose exec -T redmine bundle exec rails runner "$1"
}

running_revision() {
  deployment_container_label "$(deployment_compose ps -q redmine)" \
    eu.cosmobots.cosmosys.revision
}

instance_setting() {
  sed -n "s/^$1=//p" "$COSMOSYS_ENV_FILE" | tail -n 1
}

check_overlay() {
  if [ "$(deployment_container_label "$(deployment_compose ps -q redmine)" \
    eu.cosmobots.validation.overlay)" != "probe-$suffix" ]; then
    echo "The instance lost the overlay of the host $1" >&2
    exit 1
  fi
}

set_instance_value() {
  awk -v key="$1" -v value="$2" '
    index($0, key "=") == 1 {
      print key "=" value
      next
    }
    { print }
  ' "$COSMOSYS_ENV_FILE" >"$validation_directory/setting.env"
  cat "$validation_directory/setting.env" >"$COSMOSYS_ENV_FILE"
}

echo "Starting the baseline instance on cosmoSys $baseline_revision..."
if ! deployment_compose up -d --wait --build redmine; then
  deployment_compose logs --no-color --tail 100 migrate bootstrap redmine >&2 || true
  exit 1
fi
check_overlay "on its first start"

instance_runner "
  User.create!(
    login: 'update_validation',
    firstname: 'Update',
    lastname: 'Validation',
    mail: 'update-validation@example.org'
  )
  abort('the help projects are missing before the update') unless
    Project.where(identifier: %w[csys_help csys_admin_help]).count == 2
"
deployment_compose exec -T redmine sh -c \
  "printf '%s' 'files-before-update' > /usr/src/redmine/files/csys-update-probe.txt"

echo "Checking that an available update is reported without applying it..."
update_status=0
update --check --pins "$validation_directory/target.env" || update_status=$?
if [ "$update_status" -ne 10 ]; then
  echo "--check returned $update_status instead of 10 on an outdated instance" >&2
  exit 1
fi
if [ "$(running_revision)" != "$baseline_revision" ]; then
  echo "--check changed the running instance" >&2
  exit 1
fi
if [ "$(instance_setting COSMOSYS_REVISION)" != "$baseline_revision" ]; then
  echo "--check changed the instance environment file" >&2
  exit 1
fi

echo "Checking that the whole host is reported in one command..."
update_status=0
"$deployment_repository_dir/scripts/update-instances.sh" --check \
  --pins "$validation_directory/target.env" >"$validation_directory/host.log" 2>&1 ||
  update_status=$?
if [ "$update_status" -ne 10 ]; then
  echo "update-instances.sh returned $update_status instead of 10" >&2
  cat "$validation_directory/host.log" >&2
  exit 1
fi
if ! grep -q "^instance  *update available, not applied$" "$validation_directory/host.log"; then
  echo "update-instances.sh did not report the instance in its summary" >&2
  cat "$validation_directory/host.log" >&2
  exit 1
fi

# The rest of the validation pins the declared versions to a file, so this is
# what covers reading them out of git, which is what a real update does.
if git -C "$deployment_repository_dir" rev-parse --git-dir >/dev/null 2>&1; then
  echo "Checking that the declared versions can be read from a git reference..."
  update_status=0
  update --check --source HEAD >"$validation_directory/git.log" 2>&1 || update_status=$?
  if [ "$update_status" -ne 10 ]; then
    echo "--source HEAD returned $update_status instead of 10" >&2
    cat "$validation_directory/git.log" >&2
    exit 1
  fi
  if ! grep -q "^Declared: cosmobots/cosmosys-req:" "$validation_directory/git.log"; then
    echo "--source HEAD did not read the image name declared by the checkout" >&2
    cat "$validation_directory/git.log" >&2
    exit 1
  fi
  if ! grep -q "^Overlays: /.*/overlays/probe\.yml$" "$validation_directory/git.log"; then
    echo "--check did not report the overlay of the host" >&2
    cat "$validation_directory/git.log" >&2
    exit 1
  fi
  if [ "$(running_revision)" != "$baseline_revision" ]; then
    echo "--source HEAD changed the running instance" >&2
    exit 1
  fi

  # A reference whose Dockerfile differs from this working tree, built with
  # plumbing so that no file, no index and no branch of the checkout is
  # touched. Only the reference is created, and it is removed right after.
  echo "Checking that a checkout differing from the reference is refused..."
  stale_ref="refs/validation/stale-$suffix"
  stale_blob=$(printf 'FROM scratch\n' |
    git -C "$deployment_repository_dir" hash-object -w --stdin)
  GIT_INDEX_FILE="$validation_directory/stale-index" \
    git -C "$deployment_repository_dir" read-tree HEAD
  GIT_INDEX_FILE="$validation_directory/stale-index" \
    git -C "$deployment_repository_dir" update-index --add \
    --cacheinfo "100644,$stale_blob,Dockerfile"
  stale_tree=$(GIT_INDEX_FILE="$validation_directory/stale-index" \
    git -C "$deployment_repository_dir" write-tree)
  stale_commit=$(GIT_AUTHOR_NAME=validation GIT_AUTHOR_EMAIL=validation@example.org \
    GIT_COMMITTER_NAME=validation GIT_COMMITTER_EMAIL=validation@example.org \
    git -C "$deployment_repository_dir" commit-tree "$stale_tree" -p HEAD \
    -m "deployment that differs from this working tree")
  git -C "$deployment_repository_dir" update-ref "$stale_ref" "$stale_commit"

  update_status=0
  update --yes --source "$stale_ref" >"$validation_directory/stale.log" 2>&1 ||
    update_status=$?
  if [ "$update_status" -ne 3 ]; then
    echo "A stale checkout returned $update_status instead of 3" >&2
    cat "$validation_directory/stale.log" >&2
    exit 1
  fi
  if [ "$(running_revision)" != "$baseline_revision" ]; then
    echo "A stale checkout was updated anyway" >&2
    exit 1
  fi
  if [ "$(instance_setting COSMOSYS_REVISION)" != "$baseline_revision" ]; then
    echo "A stale checkout had the instance environment file changed" >&2
    exit 1
  fi

  git -C "$deployment_repository_dir" update-ref -d "$stale_ref"
  stale_ref=

  # A remote that cannot be fetched is a configuration problem of the host, not
  # a bad version, so it must not look like a failed update. The remote is
  # injected through the environment, so the configuration of the checkout is
  # not touched either.
  echo "Checking that an unreachable remote is a configuration error..."
  unreachable_ref="refs/remotes/validation-$suffix/main"
  git -C "$deployment_repository_dir" update-ref "$unreachable_ref" HEAD
  update_status=0
  GIT_CONFIG_COUNT=2 \
    GIT_CONFIG_KEY_0="remote.validation-$suffix.url" \
    GIT_CONFIG_VALUE_0="$validation_directory/there-is-no-repository-here" \
    GIT_CONFIG_KEY_1="remote.validation-$suffix.fetch" \
    GIT_CONFIG_VALUE_1="+refs/heads/*:refs/remotes/validation-$suffix/*" \
    update --check --source "validation-$suffix/main" \
    >"$validation_directory/unreachable.log" 2>&1 || update_status=$?
  git -C "$deployment_repository_dir" update-ref -d "$unreachable_ref"
  unreachable_ref=
  if [ "$update_status" -ne 2 ]; then
    echo "An unreachable remote returned $update_status instead of 2" >&2
    cat "$validation_directory/unreachable.log" >&2
    exit 1
  fi
  if [ "$(running_revision)" != "$baseline_revision" ]; then
    echo "An unreachable remote changed the running instance" >&2
    exit 1
  fi
else
  echo "Skipping the git reference check: this is not a git checkout."
fi

echo "Checking that a file contradicting the running image is refused..."
set_instance_value COSMOSYS_VARIANT base
update_status=0
update --check --pins "$validation_directory/target.env" >/dev/null 2>&1 ||
  update_status=$?
set_instance_value COSMOSYS_VARIANT requirements
if [ "$update_status" -ne 3 ]; then
  echo "An instance declaring the wrong variant returned $update_status instead of 3" >&2
  exit 1
fi

echo "Checking that a missing overlay is a configuration error..."
set_instance_value COSMOSYS_COMPOSE_OVERLAYS overlays/missing.yml
update_status=0
update --pins "$validation_directory/target.env" --yes >/dev/null 2>&1 ||
  update_status=$?
set_instance_value COSMOSYS_COMPOSE_OVERLAYS overlays/probe.yml
if [ "$update_status" -ne 2 ]; then
  echo "An instance naming a missing overlay returned $update_status instead of 2" >&2
  exit 1
fi
if [ "$(running_revision)" != "$baseline_revision" ]; then
  echo "An instance naming a missing overlay was updated anyway" >&2
  exit 1
fi
check_overlay "when it named a missing one"

echo "Checking that a manual instance is not updated without --yes..."
update_status=0
update --pins "$validation_directory/target.env" || update_status=$?
if [ "$update_status" -ne 10 ]; then
  echo "A manual instance returned $update_status instead of 10 without --yes" >&2
  exit 1
fi
if [ "$(running_revision)" != "$baseline_revision" ]; then
  echo "A manual instance was updated without --yes" >&2
  exit 1
fi

# An instance set to auto updates unattended, which is what the timer relies on.
set_instance_value COSMOSYS_UPDATE_MODE auto

echo "Checking that an instance already being updated is left alone..."
mkdir "$instance_lock"
update_status=0
update --pins "$validation_directory/target.env" || update_status=$?
rm -rf -- "$instance_lock"
if [ "$update_status" -ne 4 ]; then
  echo "A locked instance returned $update_status instead of 4" >&2
  exit 1
fi
if [ "$(running_revision)" != "$baseline_revision" ]; then
  echo "A locked instance was updated anyway" >&2
  exit 1
fi
if [ "$(instance_setting COSMOSYS_REVISION)" != "$baseline_revision" ]; then
  echo "A locked instance had its environment file changed" >&2
  exit 1
fi

echo "Updating to cosmoSys $target_revision..."
update --pins "$validation_directory/target.env"

if [ "$(running_revision)" != "$target_revision" ]; then
  echo "The instance runs $(running_revision) instead of $target_revision" >&2
  exit 1
fi
if [ "$(instance_setting COSMOSYS_REVISION)" != "$target_revision" ]; then
  echo "The instance environment file was not updated" >&2
  exit 1
fi
if [ "$(instance_setting COSMOSYS_REQ_IMAGE)" != "$target_req_image" ]; then
  echo "The Requirements image was not pinned in the environment file" >&2
  exit 1
fi
check_overlay "in the update"
if [ -z "$(find "$COSMOSYS_BACKUP_ROOT" -name manifest.env -print 2>/dev/null | head -n 1)" ]; then
  echo "The update did not leave a backup behind" >&2
  exit 1
fi

instance_runner "
  abort('the seeded user did not survive the update') unless
    User.find_by(login: 'update_validation')
  abort('the help projects did not survive the update') unless
    Project.where(identifier: %w[csys_help csys_admin_help]).count == 2
  abort('plugins are missing after the update') unless
    (%w[cosmosys cosmosys_req] - Redmine::Plugin.registered_plugins.keys.map(&:to_s)).empty?
"
file_probe=$(deployment_compose exec -T redmine \
  cat /usr/src/redmine/files/csys-update-probe.txt)
if [ "$file_probe" != files-before-update ]; then
  echo "The Redmine file store did not survive the update" >&2
  exit 1
fi

echo "Failing an update on purpose to exercise the way back..."
update_status=0
update --pins "$validation_directory/broken.env" >/dev/null 2>&1 || update_status=$?
if [ "$update_status" -ne 1 ]; then
  echo "A failed update returned $update_status instead of 1" >&2
  exit 1
fi
if [ "$(instance_setting COSMOSYS_REVISION)" != "$target_revision" ]; then
  echo "A failed update left the instance environment file changed" >&2
  exit 1
fi
if [ "$(running_revision)" != "$target_revision" ]; then
  echo "A failed update left the instance on another revision" >&2
  exit 1
fi
check_overlay "on the way back from a failed update"
instance_runner "
  abort('the seeded user did not survive the failed update') unless
    User.find_by(login: 'update_validation')
"

# Optional plugin sets change as part of an update, with the same backup and
# the same way back. Select a Python set as well as CAD below, so both kinds
# of tool installation exercise the last build stage.
tool_set=$(for option in $(catalog_value "$deployment_catalog" COSMOSYS_OPTIONS); do
  option_tools=$(catalog_option_tools "$deployment_catalog" "$option")
  [ -n "$(catalog_python_groups "$deployment_catalog" "$option_tools")" ] && echo "$option"
done | head -n 1)
tool_groups=$(catalog_option_tools "$deployment_catalog" "$tool_set" | catalog_join ,)
running_plugin_sets() {
  docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$(deployment_compose ps -q redmine)" |
    sed -n 's/^COSMOSYS_PLUGINS=//p' | tail -n 1
}

echo "Checking that a set with an unknown name is refused..."
update_status=0
update --check --pins "$validation_directory/target.env" --plugins nonexistent >/dev/null 2>&1 ||
  update_status=$?
if [ "$update_status" -ne 2 ]; then
  echo "An unknown plugin set returned $update_status instead of 2" >&2
  exit 1
fi

echo "Activating the CAD pair through the updater..."
update --pins "$validation_directory/target.env" --plugins cad
cad_tools=$(catalog_option_tools "$deployment_catalog" cad | catalog_join ,)
if [ "$(running_plugin_sets)" != cad ] || [ "$(instance_setting COSMOSYS_TOOLS)" != "$cad_tools" ]; then
  echo "Activating cad did not select exactly its pair and tools" >&2
  exit 1
fi
instance_runner "abort('the CAD pair is incomplete') unless (%w[redmine_cad_preview cosmosys_cad_preview] - Redmine::Plugin.registered_plugins.keys.map(&:to_s)).empty?"
echo "Deactivating CAD without removing project data..."
update_status=0
update --pins "$validation_directory/target.env" --plugins '' >/dev/null 2>&1 || update_status=$?
if [ "$update_status" -ne 3 ] || [ "$(running_plugin_sets)" != cad ]; then
  echo "Deactivating migrated CAD without consent returned $update_status instead of 3" >&2
  exit 1
fi
update --pins "$validation_directory/target.env" --plugins '' --allow-plugin-removal
instance_runner "abort('a CAD plugin stayed active') if Redmine::Plugin.registered_plugins.keys.map(&:to_s).any? { |id| %w[redmine_cad_preview cosmosys_cad_preview].include?(id) }; abort('the upstream view table was lost') unless ActiveRecord::Base.connection.table_exists?(:cad_preview_views); abort('the seeded user was lost while switching CAD') unless User.find_by(login: 'update_validation')"
deployment_compose exec -T redmine sh -c '! command -v dwg2dxf && test ! -d /usr/local/share/doc/libredwg'

echo "Activating Architecture and the PORIS bridge through the updater..."
update --pins "$validation_directory/target.env" --plugins poris_arch
instance_runner "load '/opt/cosmosys-deploy/bootstrap/verify_architecture.rb'; abort('the seeded user was lost while activating Architecture') unless User.find_by(login: 'update_validation')"
update --check --pins "$validation_directory/target.env"
update_status=0
update --pins "$validation_directory/target.env" --plugins '' >/dev/null 2>&1 || update_status=$?
if [ "$update_status" -ne 3 ] || [ "$(running_plugin_sets)" != poris_arch ]; then
  echo "Deactivating Architecture without consent returned $update_status instead of 3" >&2
  exit 1
fi
update --pins "$validation_directory/target.env" --plugins '' --allow-plugin-removal
instance_runner "abort('an Architecture plugin stayed active') if Redmine::Plugin.registered_plugins.keys.map(&:to_s).any? { |id| %w[cosmosys_arch cosmosys_poris_arch].include?(id) }; abort('the seeded user was lost while deactivating Architecture') unless User.find_by(login: 'update_validation')"
update --pins "$validation_directory/target.env" --plugins poris_arch
instance_runner "load '/opt/cosmosys-deploy/bootstrap/verify_architecture.rb'"
update --pins "$validation_directory/target.env" --plugins '' --allow-plugin-removal

echo "Activating the $tool_set plugin set..."
update --pins "$validation_directory/target.env" --plugins "$tool_set"
if [ "$(running_plugin_sets)" != "$tool_set" ] ||
  [ "$(instance_setting COSMOSYS_PLUGINS)" != "$tool_set" ] ||
  [ "$(instance_setting COSMOSYS_TOOLS)" != "$tool_groups" ]; then
  echo "Activating $tool_set did not leave the instance and its file on it" >&2
  exit 1
fi
case "$(instance_setting COSMOSYS_REQ_IMAGE)" in
  "$target_req_image-$(printf '%s' "$tool_groups" | tr ',' '.')") ;;
  *)
    echo "The image with the tools of $tool_set was not pinned" >&2
    exit 1
    ;;
esac
update --check --pins "$validation_directory/target.env"

echo "Checking that a failed change of plugin sets goes back to the previous sets..."
update_status=0
update --pins "$validation_directory/broken.env" --plugins '' >/dev/null 2>&1 || update_status=$?
if [ "$update_status" -ne 1 ]; then
  echo "A failed change of plugin sets returned $update_status instead of 1" >&2
  exit 1
fi
if [ "$(running_plugin_sets)" != "$tool_set" ] || [ "$(instance_setting COSMOSYS_PLUGINS)" != "$tool_set" ]; then
  echo "A failed change of plugin sets did not go back to $tool_set" >&2
  exit 1
fi
check_overlay "on the way back from a failed change of plugin sets"

echo "Turning the $tool_set plugin set off again..."
update --pins "$validation_directory/target.env" --plugins ''
if [ -n "$(running_plugin_sets)" ] || [ -n "$(instance_setting COSMOSYS_TOOLS)" ] ||
  [ "$(instance_setting COSMOSYS_REQ_IMAGE)" != "$target_req_image" ]; then
  echo "Turning $tool_set off did not bring the instance back to the plain image" >&2
  exit 1
fi

# A set whose plugins create tables: turned on, used, refused when turned off
# without consent, turned off with it, and turned on again with its data.
migration_set=$(for option in $(catalog_value "$deployment_catalog" COSMOSYS_OPTIONS); do
  for plugin in $(catalog_option_plugins "$deployment_catalog" "$option"); do
    if deployment_compose exec -T redmine sh -c "ls /opt/cosmosys/plugins-available/$plugin/db/migrate/*.rb" >/dev/null 2>&1; then
      echo "$option"
      break
    fi
  done
done | head -n 1)
echo "Activating the $migration_set plugin set, whose plugins have migrations..."
update --pins "$validation_directory/target.env" --plugins "$migration_set"
if [ "$(running_plugin_sets)" != "$migration_set" ]; then
  echo "Activating $migration_set did not leave the instance on it" >&2
  exit 1
fi
migrated_plugins=$(for plugin in $(catalog_option_plugins "$deployment_catalog" "$migration_set"); do
  plugin_directory=$(catalog_plugin_directory "$deployment_catalog" "$plugin")
  deployment_compose exec -T redmine sh -c "ls plugins/$plugin_directory/db/migrate/*.rb" >/dev/null 2>&1 && echo "$plugin"
done | catalog_join ' ')
instance_runner "%w[$migrated_plugins].each { |plugin| abort(\"#{plugin} has no migration applied\") unless ActiveRecord::Base.connection.select_value(\"SELECT COUNT(*) FROM schema_migrations WHERE version LIKE '%-#{plugin}'\").to_i.positive? }"
case "$migration_set" in
  adr)
    instance_runner "admin = User.find_by_login('admin'); User.current = admin; project = Project.new(name: 'ADR update validation', identifier: 'adr-update-validation', cscode: 'ADRUPD'); project.csys_modules_explicit = '1'; project.enabled_module_names = %w[issue_tracking adrs]; project.save!; adr = Issue.find(Issue.create!(project: project, tracker: CosmosysAdr.tracker, author: admin, subject: 'Update validation decision').id); adr.init_journal(admin); adr.status = CosmosysAdr.status(:accepted); adr.save!"
    ;;
  tags)
    instance_runner "page = Project.find_by!(identifier: 'csys_help').wiki.find_page('Overview', with_redirect: false); page.tag_list = 'update-validation'; page.save!"
    ;;
esac

echo "Checking that a plugin with migrations is not turned off without consent..."
update_status=0
update --pins "$validation_directory/target.env" --plugins '' >/dev/null 2>&1 || update_status=$?
if [ "$update_status" -ne 3 ] || [ "$(running_plugin_sets)" != "$migration_set" ]; then
  echo "Turning off a plugin with migrations returned $update_status instead of 3" >&2
  exit 1
fi

echo "Turning the $migration_set plugin set off with consent..."
update --pins "$validation_directory/target.env" --plugins '' --allow-plugin-removal
if [ -n "$(running_plugin_sets)" ]; then
  echo "Turning $migration_set off with consent did not leave the instance without sets" >&2
  exit 1
fi
instance_runner "%w[$migrated_plugins].each { |plugin| abort(\"the migrations of #{plugin} were undone\") unless ActiveRecord::Base.connection.select_value(\"SELECT COUNT(*) FROM schema_migrations WHERE version LIKE '%-#{plugin}'\").to_i.positive? }"

echo "Turning the $migration_set plugin set on again..."
update --pins "$validation_directory/target.env" --plugins "$migration_set"
case "$migration_set" in
  adr)
    instance_runner "adr = Project.find_by!(identifier: 'adr-update-validation').issues.find_by!(adr_number: 1); abort('the ADR did not come back accepted') unless adr.cosmosys_adr_status_key == :accepted && adr.adr_date; adr.subject = 'Changed after the update'; abort('the ADR is not locked again') if adr.save"
    ;;
  tags)
    instance_runner "page = Project.find_by!(identifier: 'csys_help').wiki.find_page('Overview', with_redirect: false); abort('the tags did not come back') unless page.tag_list.include?('update-validation')"
    ;;
esac
update --pins "$validation_directory/target.env" --plugins '' --allow-plugin-removal >/dev/null

echo "Checking that the switches from before plugins.conf are refused..."
printf 'COSMOSYS_LATEX_ENABLED=true\n' >>"$COSMOSYS_ENV_FILE"
update_status=0
update --check --pins "$validation_directory/target.env" >/dev/null 2>&1 || update_status=$?
set_instance_value COSMOSYS_LATEX_ENABLED false
if [ "$update_status" -ne 2 ]; then
  echo "An instance file with an old switch returned $update_status instead of 2" >&2
  exit 1
fi

echo "Checking that an up-to-date instance reports nothing to do..."
update --check --pins "$validation_directory/target.env"

echo "Checking a local plugin update and rollback without changing the image..."
# A persistent asset directory can carry a manifest newer than the new
# plugin sources. Redmine's normal mtime check would skip that plugin.
cat >>"$COSMOSYS_INSTANCES_DIR/overlays/probe.yml" <<'EOF'
    volumes:
      - local_asset_cache:/usr/src/redmine/public/assets
volumes:
  local_asset_cache:
EOF
deployment_compose up -d --wait redmine
deployment_compose exec -T redmine touch -d '2035-01-01 UTC' public/assets/.manifest.json
fixture="$validation_directory/local-plugin-source"
plugin_root="$COSMOSYS_INSTANCES_DIR/local-plugins/site_probe"
mkdir "$fixture"
git -C "$fixture" init -q
mkdir -p "$fixture/assets/javascripts"
fixture_revision() {
  if [ -n "$1" ]; then
    printf "Redmine::Plugin.register :%s do\n  name 'Local plugin probe'\n  version '%s'\nend\n" \
      "$1" "$2" >"$fixture/init.rb"
  else
    printf '# This revision loads without registering a plugin.\n' >"$fixture/init.rb"
  fi
  printf 'window.siteProbeVersion = "%s";\n' "$2" >"$fixture/assets/javascripts/site_probe.js"
  git -C "$fixture" add init.rb assets
  git -C "$fixture" -c user.name=validation -c user.email=validation@example.org commit -qm "$2"
  git -C "$fixture" rev-parse HEAD
}
first_local=$(fixture_revision site_probe 1.0.0)
second_local=$(fixture_revision site_probe 2.0.0)
wrong_local=$(fixture_revision '' 3.0.0)
image_before=$(docker inspect --format '{{.Image}}' "$(deployment_compose ps -q redmine)")
printf 'COSMOSYS_LOCAL_PLUGINS=site_probe@%s\nCOSMOSYS_LOCAL_PLUGIN_SOURCE_site_probe=%s\n' \
  "$first_local" "$fixture" >>"$COSMOSYS_ENV_FILE"
update --yes --pins "$validation_directory/target.env"
instance_runner "abort('local plugin missing') unless Redmine::Plugin.find(:site_probe).version == '1.0.0'"
set_instance_value COSMOSYS_LOCAL_PLUGINS "site_probe@$second_local"
update_status=0
update --check --pins "$validation_directory/target.env" || update_status=$?
test "$update_status" -eq 10
test ! -e "$plugin_root/$second_local"
set_instance_value COSMOSYS_LOCAL_PLUGIN_SOURCE_site_probe "$fixture/missing"
update_status=0
update --yes --pins "$validation_directory/target.env" >/dev/null 2>&1 || update_status=$?
test "$update_status" -eq 2
test ! -e "$plugin_root/$second_local"
test "$(instance_setting COSMOSYS_LOCAL_PLUGINS)" = "site_probe@$second_local"
set_instance_value COSMOSYS_LOCAL_PLUGIN_SOURCE_site_probe "$fixture"
update --yes --pins "$validation_directory/target.env"
instance_runner "abort('local plugin not updated') unless Redmine::Plugin.find(:site_probe).version == '2.0.0'"
test "$(docker inspect --format '{{.Image}}' "$(deployment_compose ps -q redmine)")" = "$image_before"
test "$(git -C "$plugin_root/$first_local" rev-parse HEAD)" = "$first_local"
test "$(git -C "$plugin_root/$second_local" rev-parse HEAD)" = "$second_local"
set_instance_value COSMOSYS_LOCAL_PLUGINS "site_probe@$wrong_local"
update_status=0
update --yes --pins "$validation_directory/target.env" >"$validation_directory/local-rollback.log" 2>&1 ||
  update_status=$?
if [ "$update_status" -ne 1 ] ||
   ! grep -q 'Plugin registration or asset verification failed' "$validation_directory/local-rollback.log" ||
   [ "$(instance_setting COSMOSYS_LOCAL_PLUGINS)" != "site_probe@$second_local" ]; then
  cat "$validation_directory/local-rollback.log" >&2
  exit 1
fi
instance_runner "abort('local plugin did not roll back') unless Redmine::Plugin.find(:site_probe).version == '2.0.0'"

echo "Instance update validation passed."
