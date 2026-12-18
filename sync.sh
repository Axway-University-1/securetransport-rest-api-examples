#!/usr/bin/env bash
# MFT PM Playground - per-repository sync script (identical in every repo, do not edit per project).
#
#   ./sync.sh              deploy: copy changes to the server, restart the app, register the tile
#   ./sync.sh start|stop|restart|status|logs
#   ./sync.sh register     only (re)publish portal.json to the portal
#   (the portal's own ./deploy.sh also has: install-boot | remove-boot | boot-status)
#   ./sync.sh unregister   remove the tile from the portal (app and files stay)
#
# Per-project settings come from portal.json (id, port, optional start_command).
# Server settings (host, user, key, folders) come from ~/.mft-playground.env.
# Needs on this PC: bash, git, ssh, tar, python3.   On the server: bash, tar, python3.
set -euo pipefail

SRC_DIR="${SYNC_SRC_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
ENV_FILE="${PLAYGROUND_ENV:-$HOME/.mft-playground.env}"

REMOTE_HOST=""; REMOTE_USER=""; SSH_KEY=""; WEB_ROOT="/var/www"
PORTAL_ID="mft-pm-playground"; PORTAL_PORT="8080"
# shellcheck disable=SC1090
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

GREEN='\033[0;32m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
ok()   { echo -e "${GREEN}  ✔${NC}  $*"; }
info() { echo -e "${CYAN}  ›${NC}  $*"; }
fail() { echo -e "${RED}  ✘${NC}  $*" >&2; exit 1; }

[[ -n "$REMOTE_HOST" && -n "$REMOTE_USER" ]] || fail "REMOTE_HOST / REMOTE_USER missing. Create $ENV_FILE (see mft-playground.env.example in the portal repo)."
command -v git >/dev/null || fail "git not found"
command -v python3 >/dev/null || fail "python3 not found"

# ── Project identity ─────────────────────────────────────────────────────────
REGISTER=1
if [[ "${SYNC_ROLE:-}" == "portal" ]]; then          # used by the portal's own deploy.sh
  PROJECT_ID="$PORTAL_ID"; APP_PORT="$PORTAL_PORT"; START_CMD=""; REGISTER=0
else
  META="$SRC_DIR/portal.json"
  [[ -f "$META" ]] || fail "portal.json not found in $SRC_DIR"
  meta() { python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2],""); print(v)' "$META" "$1" 2>/dev/null \
           || fail "portal.json is not valid JSON"; }
  PROJECT_ID="$(meta id)"; APP_PORT="$(meta port)"; START_CMD="$(meta start_command)"
fi
[[ "$PROJECT_ID" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || fail "portal.json: id must be kebab-case (a-z, 0-9, -), got '$PROJECT_ID'"
[[ "$APP_PORT" =~ ^[0-9]+$ && "$APP_PORT" -ge 1024 && "$APP_PORT" -le 65535 ]] || fail "portal.json: port must be 1024-65535, got '$APP_PORT'"

REMOTE_PATH="$WEB_ROOT/$PROJECT_ID"
PORTAL_DIR="$WEB_ROOT/$PORTAL_ID"
REG_DIR="$PORTAL_DIR/projects"

# ── SSH plumbing (one connection is reused, so you type a password at most once) ─
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPersist=60
          -o "ControlPath=$HOME/.ssh/mftpg-%C")
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")
rssh() { ssh "${SSH_OPTS[@]}" "$REMOTE_USER@$REMOTE_HOST" "$@"; }
# Run a bash script (stdin) on the server with safely quoted positional arguments.
rscript() { rssh "bash -s -- $(printf '%q ' "$@")"; }
q() { printf '%q' "$1"; }

# ── Actions ──────────────────────────────────────────────────────────────────
do_upload() {
  local list; list="$(mktemp)"; trap 'rm -f "$list"' RETURN
  (cd "$SRC_DIR" && git rev-parse --is-inside-work-tree >/dev/null 2>&1) || fail "$SRC_DIR is not a git repository"
  # Tracked + untracked-but-not-ignored files: .gitignore decides what is deployed.
  (cd "$SRC_DIR" && git -c core.quotepath=off ls-files -co --exclude-standard | sort -u \
     | while IFS= read -r f; do [[ -f "$f" ]] && printf '%s\n' "$f"; done) > "$list"
  local n; n="$(wc -l < "$list" | tr -d ' ')"
  [[ "$n" -gt 0 ]] || fail "nothing to deploy"
  info "Copying $n files to $REMOTE_USER@$REMOTE_HOST:$REMOTE_PATH"
  rssh "mkdir -p $(q "$REMOTE_PATH")"
  rssh "cat > $(q "$REMOTE_PATH/.sync-manifest.new")" < "$list"
  (cd "$SRC_DIR" && COPYFILE_DISABLE=1 tar --no-xattrs -cf - -T "$list") | rssh "tar -xf - -C $(q "$REMOTE_PATH")"
  # Remove files that were deployed last time but no longer exist locally.
  rscript "$REMOTE_PATH" <<'REMOTE'
cd "$1"
if [ -f .sync-manifest ]; then
  grep -vxFf .sync-manifest.new .sync-manifest | while IFS= read -r f; do
    case "$f" in /*|*..*|"") continue ;; esac
    rm -f -- "$f" && echo "  removed $f"
  done
fi
mv .sync-manifest.new .sync-manifest
REMOTE
  ok "Files synced"
}

do_ctl() {   # start | stop | restart | status   (logic lives in appctl.sh, deployed with the portal)
  rssh "test -f $(q "$PORTAL_DIR/appctl.sh")" \
    || fail "appctl.sh not found on the server. Deploy the portal first: (cd mft-pm-playground && ./deploy.sh)"
  rssh "bash $(q "$PORTAL_DIR/appctl.sh") $1 $(q "$REMOTE_PATH") $(q "$APP_PORT") $(q "$START_CMD")"
}

do_install_boot() {   # portal only: start all apps automatically when the server boots (cron @reboot, no root needed)
  rscript "$PORTAL_DIR" <<'REMOTE' || fail "could not install the reboot hook"
dir=$1
command -v crontab >/dev/null || { echo "  ✘  crontab not found on the server (install cron, or use a systemd unit that runs: bash $dir/appctl.sh boot)" >&2; exit 1; }
mkdir -p "$HOME/.cache"   # cronie 1.7+ (RHEL 10) keeps a crontab backup there
line="@reboot PATH=/usr/local/bin:/usr/bin:/bin bash $dir/appctl.sh boot >> $dir/boot.log 2>&1 # mft-pm-playground"
( crontab -l 2>/dev/null | grep -v '# mft-pm-playground$' || true; echo "$line" ) | crontab -
REMOTE
  ok "Reboot hook installed: all apps start automatically after a server reboot"
}

do_remove_boot() {
  rssh "crontab -l 2>/dev/null | grep -v '# mft-pm-playground\$' | crontab - || true"
  ok "Reboot hook removed"
}

do_boot_status() {
  info "Reboot hook on the server:"
  rssh "crontab -l 2>/dev/null | grep '# mft-pm-playground\$' || echo '  ⚠  not installed (run ./deploy.sh install-boot)'"
}

do_register() {
  [[ "$REGISTER" == 1 ]] || return 0
  python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$META" 2>/dev/null || fail "portal.json is not valid JSON"
  rscript "$REG_DIR" "$PROJECT_ID" "$APP_PORT" "$PORTAL_PORT" <<'REMOTE' || fail "registration refused (see message above)"
reg=$1; id=$2; port=$3; portal=$4
mkdir -p "$reg"
python3 -c '
import json, glob, os, sys
reg, me, port, portal = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
if port == portal:
    sys.exit("  ✘  port %d is reserved for the portal itself" % port)
for f in glob.glob(os.path.join(reg, "*.json")):
    other = os.path.basename(f)[:-5]
    if other == me or other.startswith("_"):
        continue
    try:
        p = json.load(open(f)).get("port")
    except Exception:
        continue
    if p == port:
        sys.exit("  ✘  port %d is already used by project %s" % (port, other))
' "$reg" "$id" "$port" "$portal"
REMOTE
  rssh "cat > $(q "$REG_DIR/$PROJECT_ID.json.tmp") && mv $(q "$REG_DIR/$PROJECT_ID.json.tmp") $(q "$REG_DIR/$PROJECT_ID.json")" < "$META"
  ok "Registered '$PROJECT_ID' in the portal"
}

do_unregister() {
  [[ "$REGISTER" == 1 ]] || fail "the portal itself cannot be unregistered"
  rssh "rm -f $(q "$REG_DIR/$PROJECT_ID.json")"
  ok "Removed '$PROJECT_ID' from the portal (application and files untouched)"
}

summary() {
  ok "Application:  http://$REMOTE_HOST:$APP_PORT"
  [[ "$REGISTER" == 1 ]] && ok "Portal:       http://$REMOTE_HOST:$PORTAL_PORT"
  return 0
}

case "${1:-deploy}" in
  deploy)     info "Deploying '$PROJECT_ID'"
              [[ "$REGISTER" == 1 ]] && { python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$META" || fail "portal.json invalid"; }
              do_register   # first, so a port clash stops us before anything is copied
              do_upload; do_ctl restart; summary
              [[ "$REGISTER" == 0 ]] && do_install_boot ;;
  start|stop|restart|status) do_ctl "$1" ;;
  logs)       rssh "tail -n 100 $(q "$REMOTE_PATH/app.log")" ;;
  install-boot|remove-boot|boot-status)
              [[ "$REGISTER" == 0 ]] || fail "run this from the portal repo: ./deploy.sh $1"
              case "$1" in install-boot) do_install_boot ;; remove-boot) do_remove_boot ;; *) do_boot_status ;; esac ;;
  register)   do_register ;;
  unregister) do_unregister ;;
  *) echo "Usage: $0 {deploy|start|stop|restart|status|logs|register|unregister|install-boot|remove-boot|boot-status}"; exit 1 ;;
esac
