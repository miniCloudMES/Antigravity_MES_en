#!/usr/bin/env bash
# deploy.sh — pull + verify + restart the local MES stack (Tailscale Funnel front end).
#
#   ./deploy.sh                # 有新版才部署
#   ./deploy.sh --force        # 沒新版也重新部署（重新 collectstatic + 重啟 + 驗證）
#   ./deploy.sh --skip-tests   # 跳過測試（不建議）
#
# 行為重點：
#   * 工作區不乾淨就中止（不會蓋掉手改的東西）
#   * pull 用 --ff-only（不產生 merge commit）
#   * check / 測試失敗 → 還原到上一個 commit，且「不重啟」，線上維持舊版
#   * 只有 model/migrations 有變才跑 migrate --run-syncdb
#   * 只有 static 有變（或 --force）才跑 collectstatic
#   * 重啟後做 funnel 健康檢查，失敗自動回滾 + 重啟
set -uo pipefail

PROJECT="${MES_PROJECT:-/home/karo/Software/Antigravity_MES}"
SERVICE="${MES_SERVICE:-mes-local}"
URL_BIN="$HOME/.local/bin/mes-url"
FALLBACK_URL="https://mes.taile4acb3.ts.net"
# 測試範圍（可用 MES_TESTS 覆寫，例如 MES_TESTS=miniMES.tests 只跑 logging 測試）
TESTS="${MES_TESTS:-miniMES FileLibrary Orgnization Production}"

FORCE=0
SKIP_TESTS=0
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        --skip-tests) SKIP_TESTS=1 ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "[FAIL] 未知參數：$arg"; exit 2 ;;
    esac
done

ok()   { echo "[ OK ] $*"; }
info() { echo "[ .. ] $*"; }
fail() { echo "[FAIL] $*"; }

START_TS=$(date +%s)
cd "$PROJECT" 2>/dev/null || { fail "找不到專案目錄 $PROJECT"; exit 1; }
PY="$PROJECT/.venv/bin/python"
[ -x "$PY" ] || { fail "找不到 venv python：$PY"; exit 1; }

git rev-parse --git-dir >/dev/null 2>&1 || { fail "$PROJECT 不是 git repo"; exit 1; }
PREV=$(git rev-parse --short HEAD)

echo "=== MES deploy: $PROJECT ==="

# ---------- 1. 工作區必須乾淨 ----------
if [ -n "$(git status --porcelain)" ]; then
    fail "工作區有未提交的變更，先 commit 或 stash 再部署："
    git status --short | sed 's/^/       /'
    exit 1
fi
ok "工作區乾淨（目前 $PREV）"

# ---------- 2. 拉取 ----------
info "git pull --ff-only"
if ! git pull --ff-only 2>&1 | sed 's/^/       /'; then
    fail "git pull 失敗（網路或遠端問題），未重啟服務"
    exit 1
fi
NEW=$(git rev-parse --short HEAD)
CHANGED=$(git diff --name-only "$PREV" "$NEW")

if [ "$PREV" = "$NEW" ] && [ "$FORCE" -eq 0 ]; then
    ok "已是最新版本 $NEW，沒有東西要部署"
    exit 0
fi
if [ "$PREV" = "$NEW" ]; then
    info "--force：重新部署同一版本 $NEW"
else
    ok "版本 $PREV → $NEW"
    [ -n "$CHANGED" ] && echo "$CHANGED" | sed 's/^/       · /'
fi

# ---------- 3. check + 測試（失敗不重啟）----------
info "manage.py check"
CHECK_OUT=$("$PY" manage.py check 2>&1)
if ! echo "$CHECK_OUT" | grep -q "no issues"; then
    fail "manage.py check 失敗 → 還原到 $PREV，線上維持舊版"
    echo "$CHECK_OUT" | tail -5 | sed 's/^/       /'
    git reset --hard "$PREV" >/dev/null
    exit 1
fi
ok "check 無問題"

if [ "$SKIP_TESTS" -eq 0 ]; then
    info "manage.py test $TESTS"
    TEST_OUT=$("$PY" manage.py test $TESTS 2>&1)
    echo "$TEST_OUT" | grep -E "^(Ran|OK|FAILED)" | sed 's/^/       /'
    if ! echo "$TEST_OUT" | grep -qE "^OK"; then
        fail "測試失敗 → 還原到 $PREV，線上維持舊版"
        git reset --hard "$PREV" >/dev/null
        exit 1
    fi
    ok "測試通過"
else
    info "已指定 --skip-tests，跳過測試"
fi

# ---------- 4. migrate（只有 model 變動才需要）----------
if echo "$CHANGED" | grep -qE '(^|/)models\.py$|(^|/)migrations/'; then
    info "偵測到 model 變動 → migrate --run-syncdb"
    "$PY" manage.py migrate --run-syncdb 2>&1 | tail -3 | sed 's/^/       /'
    ok "migrate 完成"
else
    info "無 model 變動，跳過 migrate"
fi

# ---------- 5. collectstatic（只有 static 變動或 --force）----------
if echo "$CHANGED" | grep -qE '(^|/)static/|^static/' || [ "$FORCE" -eq 1 ]; then
    info "collectstatic --noinput"
    "$PY" manage.py collectstatic --noinput 2>&1 | tail -1 | sed 's/^/       /'
fi

# ---------- 6. 重啟 ----------
ERRLOG="$PROJECT/log/miniMES_error.log"
ERR_BEFORE=$(grep -c 'Internal Server Error' "$ERRLOG" 2>/dev/null || echo 0)
info "systemctl --user restart $SERVICE"
if ! systemctl --user restart "$SERVICE"; then
    fail "重啟失敗 → 還原到 $PREV 並重啟"
    git reset --hard "$PREV" >/dev/null
    systemctl --user restart "$SERVICE"
    exit 1
fi
ok "服務已重啟"

# ---------- 7. 對外健康檢查（失敗自動回滾）----------
URL=$("$URL_BIN" 2>/dev/null || true)
[ -z "${URL:-}" ] && URL="$FALLBACK_URL"
health() { curl -s -o /dev/null -w '%{http_code}' --max-time 45 "$1"; }

info "健康檢查：$URL"
HEALTHY=0
for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 3
    C1=$(health "$URL/")
    C2=$(health "$URL/accounts/login/")
    echo "       嘗試 $i：/ = $C1，/accounts/login/ = $C2"
    if [ "$C1" = "200" ] && [ "$C2" = "200" ]; then HEALTHY=1; break; fi
done

if [ "$HEALTHY" -ne 1 ]; then
    fail "健康檢查失敗 → 回滾到 $PREV 並重啟"
    git reset --hard "$PREV" >/dev/null
    systemctl --user restart "$SERVICE"
    sleep 8
    echo "       回滾後 / = $(health "$URL/")"
    exit 1
fi
ok "線上回應正常"

ERR_AFTER=$(grep -c 'Internal Server Error' "$ERRLOG" 2>/dev/null || echo 0)
ELAPSED=$(( $(date +%s) - START_TS ))
echo
ok "部署完成：$PREV → $NEW（${ELAPSED}s），error log 新增 500：$((ERR_AFTER - ERR_BEFORE))"
echo "     網址：$URL"
