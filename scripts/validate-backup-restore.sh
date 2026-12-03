#!/bin/sh
set -eu

. "$(dirname -- "$0")/deployment-lib.sh"

# The stack is configured only through an environment file with non-default
# database names, so backup and restore cannot rely on the shell or defaults.
unset POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD REDMINE_SECRET_KEY_BASE \
  COSMOSYS_INITIAL_ADMIN_PASSWORD COSMOSYS_INITIAL_ADMIN_PASSWORD_FILE \
  COSMOSYS_HTTP_PORT COSMOSYS_DB_MODE COSMOSYS_PROXY_MODE COSMOSYS_COMPOSE_OVERLAYS \
  COSMOSYS_LOCAL_PLUGINS COSMOSYS_LOCAL_PLUGIN_ROOT

validation_directory=$(mktemp -d)
validation_database=csys_validation_database
validation_user=csys_validation_user

export COSMOSYS_VARIANT=base
export COSMOSYS_COMPOSE_PROJECT="csys_backup_validation_$$"
export COSMOSYS_ENV_FILE="$validation_directory/validation.env"

cleanup() {
  sed -i '/^COSMOSYS_LOCAL_PLUGINS=/d' "$COSMOSYS_ENV_FILE"
  deployment_compose down --remove-orphans >/dev/null 2>&1 || true
  docker volume rm "${COSMOSYS_COMPOSE_PROJECT}_database" "${COSMOSYS_COMPOSE_PROJECT}_files" >/dev/null 2>&1 || true
  rm -rf -- "$validation_directory"
}

plugin_source="$validation_directory/plugin-source"
mkdir "$plugin_source"
git -C "$plugin_source" init -q
cat >"$plugin_source/init.rb" <<'RUBY'
Redmine::Plugin.register :backup_probe do
  name 'Backup restore probe'
  version '1.0.0'
end
RUBY
git -C "$plugin_source" add init.rb
git -C "$plugin_source" -c user.name=validation -c user.email=validation@example.org commit -qm 'Backup fixture'
plugin_revision=$(git -C "$plugin_source" rev-parse HEAD)
plugin_pin="backup_probe@$plugin_revision"
plugin_checkout="$validation_directory/local-plugins/backup_probe/$plugin_revision"
mkdir -p "$(dirname "$plugin_checkout")"
git clone -q --no-local "$plugin_source" "$plugin_checkout"

cat >"$COSMOSYS_ENV_FILE" <<EOF
POSTGRES_DB=$validation_database
POSTGRES_USER=$validation_user
POSTGRES_PASSWORD=validation-database-password-$$
REDMINE_SECRET_KEY_BASE=validation-secret-key-base-$$
COSMOSYS_INITIAL_ADMIN_PASSWORD=validation-admin-password-$$
COSMOSYS_HTTP_PORT=0
COSMOSYS_LOCAL_PLUGINS=$plugin_pin
EOF
trap cleanup EXIT HUP INT TERM

set_local_pin() {
  sed -i "s/^COSMOSYS_LOCAL_PLUGINS=.*/COSMOSYS_LOCAL_PLUGINS=$1/" "$COSMOSYS_ENV_FILE"
}

echo "Starting isolated backup/restore validation as $COSMOSYS_COMPOSE_PROJECT..."
deployment_compose up -d --wait --build redmine

expected_revision=$(deployment_compose config | sed -n 's/^ *COSMOSYS_REVISION: *//p' | head -n 1)
test -n "$expected_revision"

deployment_compose exec -T db psql --username "$validation_user" --dbname "$validation_database" \
  --command "CREATE TABLE csys_restore_probe (value text NOT NULL); INSERT INTO csys_restore_probe VALUES ('database-before-backup');" \
  >/dev/null
deployment_compose exec -T redmine sh -c \
  "printf '%s' 'files-before-backup' > /usr/src/redmine/files/csys-restore-probe.txt"

# A promoted revision that is not active yet must not leak into the manifest
# or require its checkout just to back up the running instance.
set_local_pin 'backup_probe@0000000000000000000000000000000000000000'
backup_directory=$(COSMOSYS_REVISION=0000000000000000000000000000000000000000 \
  "$deployment_repository_dir/scripts/backup.sh" "$validation_directory")

for manifest_line in \
  "compose_project=$COSMOSYS_COMPOSE_PROJECT" \
  "database=$validation_database" \
  "database_user=$validation_user" \
  "local_plugins=$plugin_pin" \
  "cosmosys_revision=$expected_revision"; do
  if ! grep -qxF "$manifest_line" "$backup_directory/manifest.env"; then
    echo "Backup manifest lacks $manifest_line" >&2
    exit 1
  fi
done
if grep -q '^cosmosys_req_revision=' "$backup_directory/manifest.env"; then
  echo "Base backup manifest names a cosmoSys Req revision" >&2
  exit 1
fi

deployment_db_client psql --username "$validation_user" --dbname "$validation_database" \
  --command "UPDATE csys_restore_probe SET value = 'database-after-backup';" \
  >/dev/null
deployment_compose --running-services exec -T redmine sh -c \
  "printf '%s' 'files-after-backup' > /usr/src/redmine/files/csys-restore-probe.txt"

restore_backup() {
  RESTORE_CONFIRMATION=ERASE_EXISTING_COSMOSYS_DATA \
    "$deployment_repository_dir/scripts/restore.sh" "$backup_directory"
}

check_probe() {
  database_value=$(deployment_db_client psql --username "$validation_user" --dbname "$validation_database" \
    --tuples-only --no-align --command 'SELECT value FROM csys_restore_probe')
  file_value=$(deployment_compose --running-services exec -T redmine \
    cat /usr/src/redmine/files/csys-restore-probe.txt)
  test "$database_value" = "database-$1-backup"
  test "$file_value" = "files-$1-backup"
}

container_before=$(deployment_compose --running-services ps -q redmine)
restore_status=0
restore_backup >"$validation_directory/wrong-pins.log" 2>&1 || restore_status=$?
test "$restore_status" -eq 2
grep -q 'Restore requires the local plugin pins recorded in the backup' "$validation_directory/wrong-pins.log"
test "$(deployment_compose --running-services ps -q redmine)" = "$container_before"
check_probe after

set_local_pin "$plugin_pin"
export COSMOSYS_LOCAL_PLUGIN_ROOT="$validation_directory/recovered-checkouts"
restore_status=0
restore_backup >"$validation_directory/missing-checkout.log" 2>&1 || restore_status=$?
test "$restore_status" -eq 2
grep -q 'needs a clean checkout' "$validation_directory/missing-checkout.log"
test "$(deployment_compose --running-services ps -q redmine)" = "$container_before"
check_probe after

# Restoring on another host can use a different local checkout root.
mkdir -p "$COSMOSYS_LOCAL_PLUGIN_ROOT/backup_probe"
git clone -q --no-local "$plugin_source" "$COSMOSYS_LOCAL_PLUGIN_ROOT/backup_probe/$plugin_revision"
restore_backup
check_probe before
deployment_compose exec -T --user redmine redmine bundle exec rails runner \
  "abort('local plugin missing after restore') unless Redmine::Plugin.find(:backup_probe).version == '1.0.0'"

echo "Backup and restore validation passed."
