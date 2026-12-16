#!/usr/bin/env bash
# ForeverCore (WoW Forever, TrinityCore based) under AMP — one script for the whole lifecycle.
#
#   forever-amp.sh update          fetch the source, apply local patches, compile, create configs,
#                                  set up the databases (first time: imports the world release)
#   forever-amp.sh run             start MySQL + bnetserver + helpers, run worldserver in the
#                                  foreground (its console is this script's stdin/stdout)
#   forever-amp.sh dump            dump the player databases to backups/ (safe while running)
#   forever-amp.sh import <dir>    load *.sql.gz dumps (one per database) from <dir>
#   forever-amp.sh extract         extract map data from a client copy in client/ into server/data
#
# Everything lives beside this script (AMP's App.RootDir). Settings arrive as FOREVER_*
# environment variables; unset or empty means "leave the default alone".
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=$ROOT/source
BUILD=$ROOT/build
SERVER=$ROOT/server
BIN=$SERVER/bin
ETC=$SERVER/etc
DATA=$SERVER/data
LOCAL=$ROOT/local
LOGS=$ROOT/logs
BACKUPS=$ROOT/backups
DBDIR=$ROOT/mysql
DBDATA=$DBDIR/data
DBCNF=$DBDIR/my.cnf
DBPID=$DBDIR/mysqld.pid
LOCK=$ROOT/.lock
CLIENT=$ROOT/client
# The databases worth saving. world and hotfixes come from the release plus the
# source's update files; set FOREVER_DUMP_ALL=1 to dump them too (much larger).
SAVED_DBS=(playerbot characters auth)
ALL_DBS=(auth characters world hotfixes playerbot)
KEEP_DUMPS=${FOREVER_KEEP_DUMPS:-14}
DB_USER=trinity
DB_PASS=trinity   # MySQL has no network port here (socket only), so this is not a secret

CORE_REPO=${FOREVER_CORE_REPO:-https://github.com/Karrz1/ForeverCore.git}
CORE_BRANCH=${FOREVER_CORE_BRANCH:-forever-bots}
TDB_URL=${FOREVER_TDB_URL:-https://github.com/Karrz1/ForeverCore/releases/download/forever-tdb-2026-10-14/TDB_full_forever_2026_10_14.7z}

# A Unix socket path is limited to ~107 bytes; fall back to /tmp for deep installs.
SOCK=$DBDIR/mysqld.sock
if (( ${#SOCK} > 100 )); then
  SOCK=/tmp/forever-amp-$(printf '%s' "$ROOT" | cksum | cut -d' ' -f1)/mysqld.sock
fi
export LD_LIBRARY_PATH=$SERVER/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
# Some of TrinityCore's connections fall back to the client library's default socket; make that ours.
export MYSQL_UNIX_PORT=$SOCK

log()  { printf '[forever-amp] %s\n' "$*"; }
die()  { printf '[forever-amp] ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

MYSQLD=$(command -v mysqld || true)
[[ -n $MYSQLD || ! -x /usr/sbin/mysqld ]] || MYSQLD=/usr/sbin/mysqld

sql()      { mysql --no-defaults --protocol=socket -S "$SOCK" -uroot "$@"; }
db_alive() { mysqladmin --no-defaults --protocol=socket -S "$SOCK" -uroot ping >/dev/null 2>&1; }

# set_conf FILE KEY VALUE — set one "Key = value" line (appended if the key is
# missing); fail loudly if the key appears more than once.
set_conf() {
  local file=$1 key=$2 val=$3 pat count
  pat="^${key//./\\.}[[:space:]]*="
  count=$(grep -cE "$pat" "$file" || true)
  case $count in
    0) printf '\n%s = %s\n' "$key" "$val" >> "$file" ;;
    1) sed -i -E "s|${pat}.*|${key} = ${val//|/\\|}|" "$file" ;;
    *) die "$key: expected at most 1 line in $file, found $count" ;;
  esac
}

# ---------------------------------------------------------------- database --

take_lock() {
  have flock || die "flock not found (package util-linux)."
  exec 9>"$LOCK"
  flock -n 9 || die "$1"
}

db_init() {
  [[ -n $MYSQLD ]] || die "mysqld not found. Install mysql-server-core-8.0 (or newer) or run this instance in a container."
  have mysql && have mysqladmin && have mysqldump || die "mysql client tools not found (mysql-client-core-8.0)."
  [[ ${FOREVER_DB_BUFFER_MB:-2048} =~ ^[0-9]+$ ]] || die "Database Cache must be a whole number of MB."
  mkdir -p "$DBDIR" "$(dirname "$SOCK")"
  if [[ ! -f $DBCNF ]]; then
    cat > "$DBCNF" <<'EOF'
# MySQL settings for this instance. Edit freely; the socket, data directory,
# buffer pool size and networking are set on the command line by forever-amp.sh.
[mysqld]
skip-log-bin
max_allowed_packet     = 1G
innodb_io_capacity     = 500
innodb_io_capacity_max = 2500
max_connections        = 300
EOF
  fi
  [[ -f $DBDATA/mysql.ibd ]] && return 0
  if [[ -d $DBDATA && -n $(ls -A "$DBDATA" 2>/dev/null) ]]; then
    die "$DBDATA exists but is not a complete MySQL data directory. Move it away to start fresh, or restore it; nothing was changed."
  fi
  log "Creating a new MySQL data directory"
  rm -rf "$DBDATA.new"
  "$MYSQLD" --no-defaults --initialize-insecure --datadir="$DBDATA.new" \
    --log-error="$DBDIR/mysql-init.log" 9>&- || { cat "$DBDIR/mysql-init.log" >&2; die "MySQL initialisation failed."; }
  rmdir "$DBDATA" 2>/dev/null || true
  mv "$DBDATA.new" "$DBDATA"
}

DB_STARTED=0
DB_PID=""
DUMP_TMP=""
db_start() {
  db_init
  if db_alive; then return 0; fi
  rm -f "$SOCK" "$SOCK.lock"
  log "Starting MySQL (local socket only, no network port)"
  "$MYSQLD" --defaults-file="$DBCNF" --datadir="$DBDATA" --socket="$SOCK" \
    --pid-file="$DBPID" --skip-networking --mysqlx=OFF --secure-file-priv=NULL \
    --innodb-buffer-pool-size="${FOREVER_DB_BUFFER_MB:-2048}M" \
    --log-error="$DBDIR/mysql.log" </dev/null >/dev/null 2>&1 9>&- &
  DB_PID=$!
  DB_STARTED=1
  local i
  for ((i = 0; i < 180; i++)); do
    db_alive && return 0
    kill -0 "$DB_PID" 2>/dev/null || break
    sleep 1
  done
  tail -n 30 "$DBDIR/mysql.log" >&2 || true
  die "MySQL did not start (see $DBDIR/mysql.log)."
}

db_stop() {
  local i
  if db_alive; then
    log "Stopping MySQL"
    mysqladmin --no-defaults --protocol=socket -S "$SOCK" -uroot shutdown >/dev/null 2>&1 || true
  elif [[ -n $DB_PID ]] && kill -0 "$DB_PID" 2>/dev/null; then
    kill -TERM "$DB_PID" 2>/dev/null || true
  else
    return 0
  fi
  for ((i = 0; i < 180; i++)); do
    if [[ -n $DB_PID ]]; then
      kill -0 "$DB_PID" 2>/dev/null || { wait "$DB_PID" 2>/dev/null || true; DB_PID=""; return 0; }
    else
      db_alive || return 0
    fi
    sleep 1
  done
  log "MySQL is still running after 180 seconds"
}

db_setup() {
  local db
  {
    printf "CREATE USER IF NOT EXISTS '%s'@'localhost' IDENTIFIED BY '%s';\n" "$DB_USER" "$DB_PASS"
    for db in "${ALL_DBS[@]}"; do
      printf 'CREATE DATABASE IF NOT EXISTS `%s` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;\n' "$db"
    done
    # The world release has DEFINER clauses, so the server's user needs more than the five databases.
    printf "GRANT ALL PRIVILEGES ON *.* TO '%s'@'localhost' WITH GRANT OPTION;\nFLUSH PRIVILEGES;\n" "$DB_USER"
  } | sql
}

table_count() { sql -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$1'"; }

dump_complete() { gzip -t "$1" 2>/dev/null && zcat "$1" | tail -n 1 | grep -q '^-- Dump completed'; }

cmd_dump() {
  local out stamp db count n=1 wrote=0 i d
  local -a all=() dbs=("${SAVED_DBS[@]}")
  [[ ${FOREVER_DUMP_ALL:-0} == 1 ]] && dbs=("${ALL_DBS[@]}")
  [[ $KEEP_DUMPS =~ ^[1-9][0-9]*$ ]] || die "FOREVER_KEEP_DUMPS must be a whole number of at least 1."
  db_alive || die "The database is not running; start the server (or run update) first."
  mkdir -p "$BACKUPS"
  stamp=$(date -u +%Y-%m-%d_%H%M%S)
  out=$BACKUPS/$stamp
  while [[ -e $out ]]; do out=$BACKUPS/${stamp}_$((n++)); done
  rm -rf "$BACKUPS"/.partial-*
  DUMP_TMP=$BACKUPS/.partial-$$
  mkdir "$DUMP_TMP"
  for db in "${dbs[@]}"; do
    count=$(table_count "$db") || die "Could not read the table list of $db."
    [[ $count =~ ^[0-9]+$ ]] || die "Unexpected table count for $db: '$count'."
    (( count > 0 )) || continue
    mysqldump --no-defaults --protocol=socket -S "$SOCK" -uroot \
      --single-transaction --quick --routines --triggers "$db" | gzip > "$DUMP_TMP/$db.sql.gz" || true
    dump_complete "$DUMP_TMP/$db.sql.gz" || die "The dump of $db failed or is incomplete; no restore point was written."
    wrote=1
  done
  if (( ! wrote )); then rm -rf "$DUMP_TMP"; DUMP_TMP=""; log "Nothing to dump yet"; return 0; fi
  if [[ -d $ETC ]]; then tar -czf "$DUMP_TMP/conf.tar.gz" -C "$ETC" --exclude='*.dist' . ; fi
  mv "$DUMP_TMP" "$out"; DUMP_TMP=""
  log "Dump written to $out"
  for d in "$BACKUPS"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*/; do
    [[ -d $d ]] && all+=("${d%/}")
  done
  for ((i = 0; i < ${#all[@]} - KEEP_DUMPS; i++)); do rm -rf -- "${all[i]}"; done
  return 0
}

# Loads <db>.sql.gz files (names from ALL_DBS) into fresh databases of the same name.
# Databases with no file in <dir> are left alone. A restore point is written first.
cmd_import() {
  local dir=${1:-} f db found=0
  [[ -n $dir && -d $dir ]] || die "usage: forever-amp.sh import <folder with <db>.sql.gz files>"
  take_lock "The server is running; stop it before importing."
  for db in "${ALL_DBS[@]}"; do
    f=$dir/$db.sql.gz
    [[ -f $f ]] || continue
    dump_complete "$f" || die "$f is damaged or not a complete mysqldump file. Nothing was changed."
    found=1
  done
  (( found )) || die "No <db>.sql.gz files (${ALL_DBS[*]}) found in $dir."
  db_start
  db_setup
  ( FOREVER_DUMP_ALL=1 cmd_dump ) || log "WARNING: no restore point written before the import"
  for db in "${ALL_DBS[@]}"; do
    f=$dir/$db.sql.gz
    [[ -f $f ]] || continue
    log "Importing $db"
    sql -e "DROP DATABASE IF EXISTS \`$db\`; CREATE DATABASE \`$db\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
    zcat "$f" | sql "$db" || die "Import of $db failed; the restore point is in $BACKUPS."
  done
  db_stop; DB_STARTED=0
  log "Import finished"
}

# ------------------------------------------------------------------ update --

# Your own changes to the source live in local/patches/core.patch. Update puts the
# files back as upstream has them and applies the patch again, so a patch survives
# updates; a patch that no longer fits stops the Update with a clear message.
apply_local_patch() {
  local p=$LOCAL/patches/core.patch
  [[ -f $p && -d $SRC/.git ]] || return 0
  git -C "$SRC" apply "$p" \
    || die "core.patch no longer applies (upstream changed those lines). Fix or remove $p, then Update again."
  log "Applied local patch core.patch"
}

fetch_source() {
  # FOREVER_NO_FETCH=1 rebuilds the source as it is (plus core.patch) without fetching upstream.
  if [[ ${FOREVER_NO_FETCH:-0} == 1 && -d $SRC/.git ]]; then
    git -C "$SRC" checkout --quiet -- .
    log "source: kept at $(git -C "$SRC" rev-parse --short HEAD) (no fetch)"
    return 0
  fi
  if [[ -d $SRC/.git ]]; then
    git -C "$SRC" checkout --quiet -- .
    git -C "$SRC" remote set-url origin "$CORE_REPO"
    git -C "$SRC" fetch --quiet --depth 1 origin "$CORE_BRANCH"
    git -C "$SRC" checkout --quiet -B "$CORE_BRANCH" FETCH_HEAD
  else
    git clone --quiet --depth 1 --branch "$CORE_BRANCH" "$CORE_REPO" "$SRC"
  fi
  log "source: $CORE_BRANCH @ $(git -C "$SRC" rev-parse --short HEAD)"
}

build_jobs() {
  local jobs=${FOREVER_BUILD_JOBS:-0} cpus ram_gb
  if ! [[ $jobs =~ ^[0-9]+$ ]] || (( jobs < 1 )); then
    cpus=$(nproc)
    ram_gb=$(awk '/MemAvailable/ {printf "%d", $2/1024/1024}' /proc/meminfo)
    jobs=$(( cpus / 2 )); (( jobs >= 1 )) || jobs=1          # leave half the cores for running servers
    (( jobs <= ram_gb / 2 )) || jobs=$(( ram_gb / 2 ))        # about 2 GB of RAM per compile job
    (( jobs >= 1 )) || jobs=1
  fi
  echo "$jobs"
}

source_revision() {
  local rev
  rev=$(git -C "$SRC" rev-parse HEAD)
  [[ -f $LOCAL/patches/core.patch ]] && rev+=" patch=$(cksum < "$LOCAL/patches/core.patch" | cut -d' ' -f1)"
  echo "$rev"
}

compile() {
  local jobs
  jobs=$(build_jobs)
  log "Compiling with $jobs parallel jobs (a full build takes about 1-2 hours; later ones are much quicker)"
  export CCACHE_DIR=$ROOT/ccache CCACHE_MAXSIZE=${FOREVER_CCACHE_SIZE:-8G} CCACHE_BASEDIR=$ROOT
  cmake -GNinja -S "$SRC" -B "$BUILD" \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_INSTALL_PREFIX="$SERVER" \
    -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
    -DTOOLS=1 -DSCRIPTS=static -DSERVERS=1 -DBUILD_PLAYERBOT_V2=1 -DWITH_WARNINGS=0 \
    -DUSE_COREPCH=1 -DUSE_SCRIPTPCH=1 >"$LOGS/cmake.log" 2>&1 \
    || { tail -n 40 "$LOGS/cmake.log" >&2; die "CMake failed (see $LOGS/cmake.log)."; }
  nice -n 10 cmake --build "$BUILD" -j "$jobs"
  cmake --install "$BUILD" >"$LOGS/install.log" 2>&1 || die "Install failed (see $LOGS/install.log)."
  [[ -x $BIN/worldserver && -x $BIN/bnetserver ]] || die "Build finished but the server programs are missing in $BIN."
}

make_configs() {
  local f conf
  for f in "$ETC"/*.conf.dist; do
    [[ -f $f ]] || continue
    conf=${f%.dist}
    [[ -f $conf ]] && continue
    cp "$f" "$conf"
    log "Created $(basename "$conf")"
  done
  mkdir -p "$ETC/worldserver.conf.d"
  for f in "$SRC"/src/modules/PlayerbotV2/conf/playerbot.conf.dist "$SRC"/src/modules/PlayerbotV2/conf/zz-forever-bots.conf; do
    [[ -f $f ]] || continue
    conf=$ETC/worldserver.conf.d/$(basename "${f%.dist}")
    [[ -f $conf ]] || { cp "$f" "$conf"; log "Created worldserver.conf.d/$(basename "$conf")"; }
  done
}

# First setup only: the world and hotfixes databases come from ForeverCore's release.
# The world server imports the .sql files it finds in its folder on its first start.
fetch_world_release() {
  local n f
  n=$(table_count world)
  (( n == 0 )) || return 0
  compgen -G "$BIN/TDB_full_world_*.sql" >/dev/null && return 0
  have 7z || die "7z not found (package p7zip-full); needed to unpack the world database release."
  log "Downloading the world database release"
  f=$ROOT/$(basename "$TDB_URL")
  curl -fL --retry 3 -o "$f.part" "$TDB_URL" || die "Download of $TDB_URL failed."
  mv "$f.part" "$f"
  7z x -y -o"$BIN" "$f" >/dev/null || die "Could not unpack $f."
  rm -f "$f"
  compgen -G "$BIN/TDB_full_world_*.sql" >/dev/null || die "The release did not contain a TDB_full_world_*.sql file."
}

cmd_update() {
  local t missing=() rev built
  for t in git cmake ninja ccache curl; do have "$t" || missing+=("$t"); done
  (( ${#missing[@]} == 0 )) || die "Missing build tools: ${missing[*]}. Run this instance in a container."
  mkdir -p "$LOGS" "$BACKUPS" "$LOCAL/patches" "$LOCAL/run.d" "$LOCAL/certs"
  take_lock "The server is running; stop it before updating."

  fetch_source
  apply_local_patch
  rev=$(source_revision)
  built=$(cat "$ROOT/.built-revision" 2>/dev/null || true)
  if [[ $rev == "$built" && -x $BIN/worldserver && -x $BIN/bnetserver ]]; then
    log "Server is already built from this revision, skipping the compile"
  else
    compile
    echo "$rev" > "$ROOT/.built-revision"
  fi
  make_configs

  db_start
  db_setup
  fetch_world_release
  log "Databases: $(for d in "${ALL_DBS[@]}"; do printf '%s=%s tables ' "$d" "$(table_count "$d")"; done)"
  db_stop; DB_STARTED=0

  local missing_data=()
  for t in dbc maps vmaps mmaps; do [[ -d $DATA/$t ]] || missing_data+=("$t"); done
  if (( ${#missing_data[@]} )); then
    log "WARNING: map data missing in $DATA (${missing_data[*]}). Copy a WoW Forever client into $CLIENT and run: forever-amp.sh extract"
  fi
  [[ -f $LOCAL/certs/bnetserver.cert.pem && -f $LOCAL/certs/bnetserver.key.pem ]] \
    || log "NOTE: put the login server's TLS certificate in $LOCAL/certs (bnetserver.cert.pem + bnetserver.key.pem); see the README"
  log "Update finished"
}

cmd_extract() {
  [[ -d $CLIENT ]] || die "Copy a WoW Forever client (the folder holding Data and _forever_) to $CLIENT first."
  [[ -x $BIN/mapextractor ]] || die "Run Update first (the extractors are built with the server)."
  [[ -f $SRC/tools/extract_client_data.sh ]] || die "$SRC/tools/extract_client_data.sh not found."
  mkdir -p "$DATA"
  log "Extracting map data (several hours for movement maps)"
  (cd "$BIN" && nice -n 10 bash "$SRC/tools/extract_client_data.sh" --client-path "$CLIENT" --output-path "$DATA" --threads "$(build_jobs)")
}

# --------------------------------------------------------------------- run --

WORLD_PID=""
BNET_PID=""

# Helper programs (for example the bot chat bridge): every executable file in
# local/run.d is started next to the world server and stopped with it. Each gets
# FOREVER_ROOT, FOREVER_BIN and FOREVER_SRC in its environment and should "exec"
# its program so the stop signal reaches it. An Update never touches local/.
start_helpers() {
  local f n
  [[ -d $LOCAL/run.d ]] || return 0
  for f in "$LOCAL"/run.d/*; do
    [[ -f $f && -x $f ]] || continue
    n=$(basename "$f")
    log "Starting helper $n (log: $LOGS/helper-$n.log)"
    FOREVER_ROOT=$ROOT FOREVER_BIN=$BIN FOREVER_SRC=$SRC "$f" </dev/null >>"$LOGS/helper-$n.log" 2>&1 9>&- &
  done
}

on_exit() {
  local rc=$? p i
  trap '' INT TERM
  trap - EXIT
  for p in "$WORLD_PID" "$BNET_PID"; do
    [[ -n $p ]] && kill -0 "$p" 2>/dev/null || continue
    kill -TERM "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  # helpers: a polite stop, then a forced one after 10 seconds
  local -a helpers=()
  for p in $(jobs -p); do
    [[ $p == "$DB_PID" ]] && continue
    kill -TERM "$p" 2>/dev/null || true
    helpers+=("$p")
  done
  for ((i = 0; i < 10; i++)); do
    for p in "${helpers[@]}"; do kill -0 "$p" 2>/dev/null && break; p=""; done
    [[ -z ${p:-} ]] && break
    sleep 1
  done
  for p in "${helpers[@]}"; do kill -KILL "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  if (( DB_STARTED )); then db_stop || true; fi
  if [[ -n $DUMP_TMP && -d $DUMP_TMP ]]; then rm -rf "$DUMP_TMP"; fi
  exit "$rc"
}

# Settings every start writes into the configs: connection details, folders and ports.
write_runtime_conf() {
  local w=$ETC/worldserver.conf b=$ETC/bnetserver.conf f
  info() { printf '".;%s;%s;%s;%s"' "$SOCK" "$DB_USER" "$DB_PASS" "$1"; }
  set_conf "$w" LoginDatabaseInfo     "$(info auth)"
  set_conf "$w" WorldDatabaseInfo     "$(info world)"
  set_conf "$w" CharacterDatabaseInfo "$(info characters)"
  set_conf "$w" HotfixDatabaseInfo    "$(info hotfixes)"
  set_conf "$b" LoginDatabaseInfo     "$(info auth)"
  for f in "$w" "$b"; do
    set_conf "$f" LogsDir         "\"$LOGS\""
    set_conf "$f" SourceDirectory "\"$SRC\""
    set_conf "$f" MySQLExecutable "\"$(command -v mysql)\""
    set_conf "$f" PidFile         '""'
  done
  set_conf "$w" DataDir "\"$DATA\""
  set_conf "$w" ProcessPriority 0
  set_conf "$b" ProcessPriority 0
  [[ -n ${FOREVER_WORLD_PORT:-} ]]  && set_conf "$w" WorldServerPort "$FOREVER_WORLD_PORT"
  [[ -n ${FOREVER_BNET_PORT:-} ]]   && set_conf "$b" BattlenetPort "$FOREVER_BNET_PORT"
  [[ -n ${FOREVER_REST_PORT:-} ]]   && set_conf "$b" LoginREST.Port "$FOREVER_REST_PORT"
  [[ -n ${FOREVER_MAP_THREADS:-} ]] && set_conf "$w" MapUpdate.Threads "$FOREVER_MAP_THREADS"
  if [[ -n ${FOREVER_LOGIN_HOST:-} ]]; then
    set_conf "$b" LoginREST.ExternalAddress "$FOREVER_LOGIN_HOST"
    set_conf "$b" LoginREST.LocalAddress    "$FOREVER_LOGIN_HOST"
  fi
  if [[ -n ${FOREVER_ALSO_ACCEPT_BUILDS:-} ]]; then
    set_conf "$b" Realm.AlsoAcceptBuilds "\"$FOREVER_ALSO_ACCEPT_BUILDS\""
    mkdir -p "$ETC/worldserver.conf.d"
    printf '# Written by forever-amp.sh from the AMP setting "Also Accept Client Builds".\nRealm.AlsoAcceptBuilds = "%s"\n' \
      "$FOREVER_ALSO_ACCEPT_BUILDS" > "$ETC/worldserver.conf.d/zz-amp-builds.conf"
  fi
}

cmd_run() {
  [[ -x $BIN/worldserver && -x $BIN/bnetserver ]] || die "The server is not built yet. Run Update first."
  [[ -f $ETC/worldserver.conf && -f $ETC/bnetserver.conf ]] || die "Config files are missing. Run Update first."
  local i realm address=${FOREVER_REALM_ADDRESS:-} name=${FOREVER_REALM_NAME:-} port=${FOREVER_WORLD_PORT:-8085}
  [[ $port =~ ^[0-9]+$ ]] || die "World port '$port' is not a number."
  for i in dbc maps vmaps mmaps; do [[ -d $DATA/$i ]] || die "Map data $DATA/$i is missing (see: forever-amp.sh extract)."; done
  mkdir -p "$LOGS" "$BACKUPS"
  take_lock "This server is already running (or an update or import is in progress)."

  # bnetserver reads its certificate from its working folder.
  for i in cert key; do
    [[ -f $LOCAL/certs/bnetserver.$i.pem ]] || die "Missing $LOCAL/certs/bnetserver.$i.pem (the login server's TLS certificate; see the README)."
    install -m 600 "$LOCAL/certs/bnetserver.$i.pem" "$BIN/bnetserver.$i.pem"
  done
  write_runtime_conf
  set_conf "$ETC/bnetserver.conf" CertificatesFile '"./bnetserver.cert.pem"'
  set_conf "$ETC/bnetserver.conf" PrivateKeyFile   '"./bnetserver.key.pem"'

  db_start
  DB_STARTED=1
  db_setup
  if [[ $(table_count characters) -gt 0 ]]; then
    ( cmd_dump ) || log "WARNING: the restore point could not be written; starting anyway"
  fi

  # Realm row: where game clients find the world server.
  realm=$(sed -nE 's/^RealmID[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$ETC/worldserver.conf" | head -1)
  realm=${realm:-1}
  [[ -n $address ]] || address=$(hostname -I 2>/dev/null | awk '{print $1}')
  if [[ $(table_count auth) -gt 0 && $(sql -N -e "SELECT COUNT(*) FROM auth.realmlist WHERE id=$realm") == 1 ]]; then
    if [[ $address =~ ^[A-Za-z0-9.-]+$ ]]; then
      sql -e "UPDATE auth.realmlist SET address='$address', localAddress='$address', port=$port WHERE id=$realm"
      log "Realm $realm address: $address:$port"
    fi
    if [[ -n $name ]]; then
      name=${name//\\/\\\\}; name=${name//\'/\'\'}
      sql -e "UPDATE auth.realmlist SET name='$name' WHERE id=$realm"
    fi
  else
    log "NOTE: realm $realm is not in auth.realmlist yet; it is created on the first start, then restart once to apply the address"
  fi

  cd "$BIN"
  log "Starting bnetserver (log: $LOGS/bnetserver-console.log)"
  ./bnetserver -c "$ETC/bnetserver.conf" </dev/null >"$LOGS/bnetserver-console.log" 2>&1 9>&- &
  BNET_PID=$!
  sleep 2
  kill -0 "$BNET_PID" 2>/dev/null || { tail -n 30 "$LOGS/bnetserver-console.log" >&2; die "bnetserver exited during startup."; }

  start_helpers
  log "Starting worldserver"
  ./worldserver -c "$ETC/worldserver.conf" <&0 9>&- &
  WORLD_PID=$!
  local rc=0
  wait "$WORLD_PID" || rc=$?
  WORLD_PID=""
  log "worldserver exited with code $rc"
  exit "$rc"
}

trap on_exit EXIT
trap 'exit 143' INT TERM

case ${1:-} in
  update)  cmd_update ;;
  run)     cmd_run ;;
  dump)    cmd_dump ;;
  import)  shift; cmd_import "$@" ;;
  extract) cmd_extract ;;
  *)       die "usage: forever-amp.sh {update|run|dump|import <dir>|extract}" ;;
esac
