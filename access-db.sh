#!/usr/bin/env sh

_load_config() {
    _config="${1}"

    while read -r _line || test -n "${_line}"; do
        if test -n "${_line}"; then
            # shellcheck disable=SC2163
            export "${_line}"
        fi
        # no else: ignore empty line
    done <"${_config}"
}

# Minimum supported STACKIT CLI version.
# Needs to be updated when new features are used or changes in the outputs require a newer version of the CLI.
MIN_STACKIT_CLI_VERSION="0.74.0"

_check_stackit_cli() {
    _version=$(stackit --version 2>/dev/null | awk '/^Version:/ {print $2}')
    if [ "$(printf '%s\n' "$MIN_STACKIT_CLI_VERSION" "$_version" | sort -V | head -n 1)" != "$MIN_STACKIT_CLI_VERSION" ] || [ -z "$_version" ]; then
        echo "Error: STACKIT CLI >= ${MIN_STACKIT_CLI_VERSION} required (found: ${_version:-none}). Please install/update the STACKIT CLI."
        exit 1
    fi
}

# generate random username
RANDOM_SUFFIX=$(hexdump -n 6 -e '6/1 "%02x"' /dev/urandom)
PGUSER="temp_$(whoami)_$RANDOM_SUFFIX"
# command line args
CFG=$1
# mode can be psql or background
MODE=${2}

if [ -z "$CFG" ] || [ -z "$MODE" ]; then
    echo "Usage: ./access-db.sh <config_file> [psql|bg]\nIf mode is 'psql', launches a psql shell. If mode is 'bg', runs in background mode (i.e. for use with other tools like IntelliJ)."
    exit 1
fi

_check_stackit_cli

# load config from file, will load unnecessary vars that are used by child script but it doesn't matter
_load_config "$CFG"

kubectl config use-context "${KUBE_CONTEXT}" >/dev/null || {
    exit 1
}
kubectl get namespace "$NAMESPACE" >/dev/null || {
    exit 1
}

if [ -z "$PROJECT_ID" ] || [ -z "$INSTANCE_NAME" ]; then
    echo "Config must define PROJECT_ID and INSTANCE_NAME."
    exit 1
fi

# extract instance id from stackit command line
INSTANCE_ID=$(stackit postgresflex instance list --project-id="$PROJECT_ID" -o json | jq -r --arg name "$INSTANCE_NAME" '.[] | select(.name == $name) | .id')
if [ -z "$INSTANCE_ID" ]; then
    echo "Error: Could not find STACKIT instance '${INSTANCE_NAME}' in project '${PROJECT_ID}'."
    exit 1
fi

if [ -n "$SECRET_NAME" ]; then
    PGUSER=$DB_USERNAME
    DB_PW_KEY="${SECRET_DB_PASSWORD_KEY:-${DB_USERNAME}_password}"
    PGPASSWORD=$(kubectl get secret "$SECRET_NAME" --namespace "$NAMESPACE" -o jsonpath="{.data.${DB_PW_KEY}}" | base64 --decode)
    # extract user id from stackit command line
    USER_ID=$(stackit postgresqlflex user list --project-id="$PROJECT_ID" --instance-id="$INSTANCE_ID" -o json | jq -r --arg name "$DB_USERNAME" '.[] | select(.username == $name) | .id')
else
    # create user
    USER_DETAILS=$(stackit postgresqlflex user create --username "$PGUSER" --project-id "$PROJECT_ID" --instance-id "$INSTANCE_ID" --output-format json -y)
    USER_ID=$(echo "$USER_DETAILS" | jq -r '.id')
    PGPASSWORD=$(echo "$USER_DETAILS" | jq -r '.password')
fi

# extract host and port from the instance
USER_BLOB=$(stackit postgresqlflex instance describe "$INSTANCE_ID" --project-id="$PROJECT_ID" -o json)
# export vars for child script
export DATABASE_HOST=$(echo $USER_BLOB | jq -r '.connectionInfo.write.host')
export DATABASE_PORT=$(echo $USER_BLOB | jq -r '.connectionInfo.write.port')
export SUFFIX="$RANDOM_SUFFIX" # matches temporary user if being used

# cleanup deletes the user and tears down the pod, runs on all exits with a trap
cleanup() {
    trap - EXIT INT TERM
    ./db-forward.sh "$CFG" down
    if [ -n "$USER_DETAILS" ]; then
        stackit postgresqlflex user delete --project-id $PROJECT_ID --instance-id $INSTANCE_ID -y $USER_ID
    fi
    echo "Teardown complete."
    exit
}

trap cleanup EXIT INT TERM

./db-forward.sh $CFG up

case "$(echo "$MODE" | tr '[:upper:]' '[:lower:]')" in
psql)
    # db-forward.sh starts the port forwarding in the background: wait up to 30s for the database to answer
    for _ in $(seq 1 60); do pg_isready -q -h localhost -p "$DATABASE_LOCAL_PORT" && break; sleep 0.5; done
    PGPASSWORD=$PGPASSWORD psql -h localhost -p $DATABASE_LOCAL_PORT -U "$PGUSER" -d $DATABASE_NAME
    ;;
bg)
    printf "Display credentials? [y/N] "
    read -r _confirm
    case "$_confirm" in
    [yY])
        _ulen=${#PGUSER}
        _plen=${#PGPASSWORD}
        if [ "$_ulen" -gt "$_plen" ]; then _mlen=$_ulen; else _mlen=$_plen; fi
        _border=$(printf '%*s' "$((_mlen + 14))" | tr ' ' '#')
        printf '%s\n' "$_border"
        printf "# username: %-*s #\n" "$_mlen" "$PGUSER"
        printf "# password: %-*s #\n" "$_mlen" "$PGPASSWORD"
        printf '%s\n' "$_border"
        printf "You can connect to the database on localhost:$DATABASE_LOCAL_PORT with the above credentials.\n"
        ;;
    esac
    echo "Running in background mode. Press Ctrl+C to stop and cleanup user and pod."
    while true; do sleep 1; done
    ;;
esac
