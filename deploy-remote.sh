#!/usr/bin/env bash
# deploy-remote.sh — 把這個 Django 專案部署到「另一台 Linux 伺服器」（SSH + rsync）。
#
# 用法：
#   ./deploy-remote.sh --host live@10.10.10.108 \
#                      --path /home/live/Software/Antigravity_MES \
#                      --service uwsgi-mes \
#                      --health http://10.10.10.108/
#
#   ./deploy-remote.sh --host user@box --path ~/app --bootstrap   # 第一次：建 venv、裝依賴、migrate
#   ./deploy-remote.sh --host ... --dry-run        # 只顯示會同步什麼，不改任何東西
#   ./deploy-remote.sh --host ... --skip-restart   # 同步 + 檢查，但不重啟服務
#
# 環境變數（可代替旗標）：MES_REMOTE_HOST / MES_REMOTE_PATH / MES_SERVICE / MES_HEALTH_URL
#
# 行為：
#   * 本機工作區必須乾淨（--allow-dirty 可略過），並可選擇先 git pull
#   * 部署前在遠端 tar 備份程式碼（不含 media / db / env）
#   * rsync --delete，但排除 伺服器自有資料：db.sqlite3、media/、log/*.log*、.env、
#     nginx.conf、uwsgi.ini、static_collect/、.git、.venv|env、__pycache__
#   * 遠端跑 manage.py check、migrate --run-syncdb、collectstatic
#   * 重啟服務（系統或使用者 scope）→ 從本機打健康檢查
#   * 健康檢查失敗 → 用「上一個 commit」的內容自動回滾到遠端並重啟
set -uo pipefail

HOST="${MES_REMOTE_HOST:-}"
RPATH="${MES_REMOTE_PATH:-}"
SERVICE="${MES_SERVICE:-uwsgi-mes}"
HEALTH_URL="${MES_HEALTH_URL:-}"
SCOPE="system"          # system | user
BRANCH="main"
BOOTSTRAP=0
DRYRUN=0
SKIP_RESTART=0
SKIP_TESTS=0
ALLOW_DIRTY=0
DO_PULL=0

ok()   { echo "[ OK ] $*"; }
info() { echo "[ .. ] $*"; }
fail() { echo "[FAIL] $*"; }
warn() { echo "[WARN] $*"; }

usage() { sed -n '2,24p' "$0"; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --host) HOST="$2"; shift 2 ;;
        --path) RPATH="$2"; shift 2 ;;
        --service) SERVICE="$2"; shift 2 ;;
        --health) HEALTH_URL="$2"; shift 2 ;;
        --branch) BRANCH="$2"; shift 2 ;;
        --scope) SCOPE="$2"; shift 2 ;;
        --bootstrap) BOOTSTRAP=1; shift ;;
        --dry-run) DRYRUN=1; shift ;;
        --skip-restart) SKIP_RESTART=1; shift ;;
        --skip-tests) SKIP_TESTS=1; shift ;;
        --allow-dirty) ALLOW_DIRTY=1; shift ;;
        --pull) DO_PULL=1; shift ;;
        -h|--help) usage ;;
        *) fail "未知參數：$1"; exit 2 ;;
    esac
done

[ -n "$HOST" ] || { fail "缺少 --host（例：--host live@10.10.10.108）"; exit 2; }
[ -n "$RPATH" ] || { fail "缺少 --path（遠端專案路徑，例：--path /home/live/Software/Antigravity_MES）"; exit 2; }
case "$SCOPE" in system|user) ;; *) fail "--scope 只能是 system 或 user"; exit 2 ;; esac

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
cd "$SCRIPT_DIR" || exit 1
START_TS=$(date +%s)

# ---------- 遠端指令包裝 ----------
rsh() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" "$@"; }
if [ "$SCOPE" = "system" ]; then
    RSVC="sudo -n systemctl"
else
    RSVC="systemctl --user"
fi

echo "=== MES remote deploy: $HOST:$RPATH ==="

# ---------- 1. 本機檢查 ----------
git rev-parse --git-dir >/dev/null 2>&1 || { fail "本機不是 git repo"; exit 1; }
if [ -n "$(git status --porcelain)" ] && [ "$ALLOW_DIRTY" -eq 0 ]; then
    fail "本機工作區不乾淨，先 commit 或 stash（或用 --allow-dirty）："
    git status --short | sed 's/^/       /'
    exit 1
fi

if [ "$DO_PULL" -eq 1 ]; then
    info "git pull --ff-only origin $BRANCH"
    git pull --ff-only origin "$BRANCH" 2>&1 | sed 's/^/       /' || { fail "git pull 失敗"; exit 1; }
fi

PREV=$(git rev-parse --short HEAD)
STAMP=$(date +%Y%m%d-%H%M%S)
ok "本機版本 $PREV（$STAMP）"

if [ "$SKIP_TESTS" -eq 0 ] && [ -x .venv/bin/python ]; then
    TESTS="${MES_TESTS:-miniMES FileLibrary Orgnization Production}"
    info "本機把關：manage.py check + tests ($TESTS)"
    if ! .venv/bin/python manage.py check 2>&1 | grep -q "no issues"; then
        fail "本機 check 失敗，中止（未動遠端）"; exit 1
    fi
    T=$(.venv/bin/python manage.py test $TESTS 2>&1)
    echo "$T" | grep -E "^(Ran|OK|FAILED)" | sed 's/^/       /'
    echo "$T" | grep -qE "^OK" || { fail "本機測試失敗，中止（未動遠端）"; exit 1; }
    ok "本機檢查通過"
fi

# ---------- 2. 遠端連線與環境檢查 ----------
info "SSH $HOST"
rsh true || { fail "SSH 連不上 $HOST（檢查金鑰/BatchMode）"; exit 1; }

PY=""
for cand in "$RPATH/.venv/bin/python" "$RPATH/env/bin/python" "$RPATH/venv/bin/python"; do
    if rsh "test -x $cand" 2>/dev/null; then PY="$cand"; break; fi
done

if [ -z "$PY" ]; then
    if [ "$BOOTSTRAP" -eq 1 ] || [ "$DRYRUN" -eq 1 ]; then
        PY="$RPATH/.venv/bin/python"
        warn "遠端尚無 venv（將使用 $PY）$( [ "$BOOTSTRAP" -eq 1 ] && echo '，--bootstrap 會建立')"
    else
        fail "遠端找不到 venv（$RPATH/.venv|env|venv）。第一次部署請加 --bootstrap"
        exit 1
    fi
else
    ok "遠端 python：$PY"
fi

SVC_STATE=$(rsh "$RSVC is-active $SERVICE" 2>/dev/null || echo "unknown")
ok "遠端服務 $SERVICE 狀態：${SVC_STATE:-unknown}"

if [ "$DRYRUN" -eq 1 ]; then
    info "--dry-run：只列出 rsync 會做的變動"
    rsync -azn --delete --itemize-changes \
        --exclude '.git/' --exclude '.venv/' --exclude 'env/' --exclude 'venv/' \
        --exclude '__pycache__/' --exclude '*.pyc' \
        --exclude 'db.sqlite3' --exclude 'media/' --exclude 'static_collect/' \
        --exclude '.env' --exclude 'nginx.conf' --exclude 'uwsgi.ini' \
        --exclude 'log/*.log*' \
        --filter 'P */migrations/***' \
        -e "ssh -o BatchMode=yes -o ConnectTimeout=15" \
        ./ "$HOST:$RPATH/" 2>&1 | head -40 | sed 's/^/       /'
    ok "dry-run 結束，未做任何變更"
    exit 0
fi

# ---------- 3. 遠端備份 ----------
if rsh "test -d $RPATH" 2>/dev/null; then
    BACKUP="$RPATH/../backups/$(basename "$RPATH")-$STAMP.tar.gz"
    info "遠端備份 → $BACKUP"
    rsh "mkdir -p \"$RPATH/../backups\" && tar czf \"$BACKUP\" -C \"$RPATH\" \
         --exclude='media' --exclude='static_collect' --exclude='db.sqlite3' \
         --exclude='env' --exclude='.venv' --exclude='log' --exclude='__pycache__' ." \
        || { fail "遠端備份失敗，中止"; exit 1; }
    ok "備份完成（$(rsh "du -h \"$BACKUP\" | cut -f1")）"
else
    warn "遠端 $RPATH 不存在，將建立（視同首次部署）"
    BOOTSTRAP=1
    rsh "mkdir -p $RPATH" || exit 1
fi

# ---------- 4. 同步程式碼 ----------
info "rsync 同步程式碼"
rsync -az --delete --itemize-changes \
    --exclude '.git/' --exclude '.venv/' --exclude 'env/' --exclude 'venv/' \
    --exclude '__pycache__/' --exclude '*.pyc' \
    --exclude 'db.sqlite3' --exclude 'media/' --exclude 'static_collect/' \
    --exclude '.env' --exclude 'nginx.conf' --exclude 'uwsgi.ini' \
    --exclude 'log/*.log*' \
    --filter 'P */migrations/***' \
    -e "ssh -o BatchMode=yes -o ConnectTimeout=15" \
    ./ "$HOST:$RPATH/" | sed 's/^/       /' || { fail "rsync 失敗"; exit 1; }
ok "程式碼已同步"

# ---------- 5. bootstrap（首次）----------
if [ "$BOOTSTRAP" -eq 1 ]; then
    info "--bootstrap：建立 venv 並安裝依賴（需要幾分鐘）"
    rsh "cd $RPATH && python3 -m venv .venv && .venv/bin/pip install -q -U pip && .venv/bin/pip install -q -r requirements.txt" \
        || { fail "bootstrap 安裝依賴失敗"; exit 1; }
    PY="$RPATH/.venv/bin/python"
    ok "venv 與依賴就緒"
fi

# ---------- 6. 遠端檢查 / migrate / collectstatic ----------
info "遠端 manage.py check"
rsh "cd $RPATH && $PY manage.py check" 2>&1 | tail -3 | sed 's/^/       /' \
    || { fail "遠端 check 失敗（未重啟，線上仍是舊版）"; exit 1; }

info "遠端 migrate --run-syncdb"
rsh "cd $RPATH && $PY manage.py migrate --run-syncdb" 2>&1 | tail -3 | sed 's/^/       /' \
    || { fail "遠端 migrate 失敗（未重啟）"; exit 1; }

info "遠端 collectstatic"
rsh "cd $RPATH && $PY manage.py collectstatic --noinput" 2>&1 | tail -1 | sed 's/^/       /'

# ---------- 7. 重啟 ----------
if [ "$SKIP_RESTART" -eq 1 ]; then
    warn "--skip-restart：不重啟服務，略過健康檢查"
else
    info "重啟 $SERVICE（$SCOPE scope）"
    rsh "$RSVC reset-failed $SERVICE" 2>/dev/null || true
    rsh "$RSVC restart $SERVICE" || { fail "重啟失敗"; exit 1; }
    sleep 5
    ok "服務狀態：$(rsh "$RSVC is-active $SERVICE" 2>/dev/null || echo unknown)"

    # ---------- 8. 健康檢查（失敗自動回滾）----------
    if [ -n "$HEALTH_URL" ]; then
        info "健康檢查 $HEALTH_URL"
        HEALTHY=0
        for i in 1 2 3 4 5 6 7 8; do
            sleep 3
            CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$HEALTH_URL" || echo 000)
            echo "       嘗試 $i：$CODE"
            [ "$CODE" = "200" ] && { HEALTHY=1; break; }
        done
        if [ "$HEALTHY" -ne 1 ]; then
            fail "健康檢查失敗 → 用 $PREV 的內容回滾"
            TMP=$(mktemp -d)
            git archive "$PREV" | tar -x -C "$TMP"
            rsync -az --delete \
                --exclude '.git/' --exclude '.venv/' --exclude 'env/' --exclude 'venv/' \
                --exclude '__pycache__/' --exclude '*.pyc' \
                --exclude 'db.sqlite3' --exclude 'media/' --exclude 'static_collect/' \
                --exclude '.env' --exclude 'nginx.conf' --exclude 'uwsgi.ini' \
                --exclude 'log/*.log*' \
                --filter 'P */migrations/***' \
                -e "ssh -o BatchMode=yes -o ConnectTimeout=15" \
                "$TMP/" "$HOST:$RPATH/" 2>&1 | tail -5 | sed 's/^/       /'
            rm -rf "$TMP"
            rsh "$RSVC restart $SERVICE"
            sleep 5
            echo "       回滾後狀態：$(rsh "$RSVC is-active $SERVICE" 2>/dev/null || echo unknown)"
            fail "已回滾到 $PREV（備份仍在 $BACKUP）"
            exit 1
        fi
        ok "線上回應正常"
    else
        warn "未提供 --health，略過健康檢查"
    fi
fi

ELAPSED=$(( $(date +%s) - START_TS ))
echo
ok "遠端部署完成：$PREV（${ELAPSED}s）→ $HOST:$RPATH"
[ -n "${BACKUP:-}" ] && echo "     備份：$BACKUP"
