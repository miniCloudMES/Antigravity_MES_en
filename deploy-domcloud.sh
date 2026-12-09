#!/usr/bin/env bash
# deploy-domcloud.sh — 把本機修改部署到 DOM Cloud（minimes.osk.dom.my.id）
#
# 流程：本機檢查 → 跑測試 → push GitHub → SSH 進伺服器 git pull → 裝依賴 →
#       migrate --run-syncdb → collectstatic → 重啟 gunicorn → 公開網址健康檢查
#       失敗會自動 git reset --hard 回上一版並重啟（與 deploy.sh 同樣的回滾策略）
#
# 不需要在 DomCloud 面板按 Deploy：直接走 SSH（金鑰 ~/.ssh/domcloud_ed25519）。
#
# 用法：
#   ./deploy-domcloud.sh                 # 完整流程（含本機測試）
#   ./deploy-domcloud.sh --skip-tests    # 跳過本機測試
#   ./deploy-domcloud.sh --no-push       # 只部署目前 HEAD（不 push）
#   ./deploy-domcloud.sh --dry-run       # 只顯示會做什麼
#
# 可用環境變數覆寫：
#   MES_PROJECT=/home/karo/Software/Antigravity_MES
#   MES_REMOTE=minimes@140.83.51.241
#   MES_REMOTE_KEY=~/.ssh/domcloud_ed25519
#   MES_REMOTE_PATH=~/public_html
#   MES_DOMCLOUD_URL=https://minimes.osk.dom.my.id
#   MES_TESTS="miniMES FileLibrary Orgnization Production"

set -uo pipefail

PROJECT="${MES_PROJECT:-/home/karo/Software/Antigravity_MES}"
REMOTE="${MES_REMOTE:-minimes@140.83.51.241}"
KEY="${MES_REMOTE_KEY:-$HOME/.ssh/domcloud_ed25519}"
RPATH="${MES_REMOTE_PATH:-public_html}"
URL="${MES_DOMCLOUD_URL:-https://minimes.osk.dom.my.id}"
TESTS="${MES_TESTS:-miniMES FileLibrary Orgnization Production}"
BRANCH="${MES_BRANCH:-main}"

SKIP_TESTS=0; NO_PUSH=0; DRY=0
for arg in "$@"; do
    case "$arg" in
        --skip-tests) SKIP_TESTS=1 ;;
        --no-push)    NO_PUSH=1 ;;
        --dry-run)    DRY=1 ;;
        -h|--help)    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown flag: $arg" >&2; exit 2 ;;
    esac
done

info() { printf '[ .. ] %s\n' "$*"; }
ok()   { printf '[ OK ] %s\n' "$*"; }
warn() { printf '[ !! ] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*"; }

SSH=(ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=20 "$REMOTE")
START=$(date +%s)
cd "$PROJECT" || { fail "找不到 $PROJECT"; exit 1; }

printf '=== MES deploy → DOM Cloud (%s) ===\n' "$REMOTE"
[ "$DRY" -eq 1 ] && info "--dry-run：只顯示，不會真的改動"

# ── 1. 本機狀態 ─────────────────────────────────────────────
if [ -n "$(git status --porcelain)" ]; then
    fail "工作區有未 commit 的變更，先 commit 再部署"; git status --short | head -10; exit 1
fi
HEAD_LOCAL=$(git rev-parse --short HEAD)
ok "工作區乾淨（$HEAD_LOCAL）"

# ── 2. 本機測試 ─────────────────────────────────────────────
if [ "$SKIP_TESTS" -eq 0 ]; then
    info "manage.py check + tests ($TESTS)"
    [ "$DRY" -eq 1 ] && info "（dry-run 跳過）" || {
        .venv/bin/python manage.py check 2>&1 | grep -q "no issues" || { fail "check 失敗"; exit 1; }
        OUT=$(.venv/bin/python manage.py test $TESTS 2>&1)
        echo "$OUT" | grep -E "^(Ran|OK|FAILED)" | sed 's/^/       /'
        echo "$OUT" | grep -qE "^OK" || { fail "測試失敗，中止（伺服器未動）"; exit 1; }
        ok "測試通過"
    }
fi

# ── 3. push GitHub（伺服器是從 GitHub 拉的）──────────────────
if [ "$NO_PUSH" -eq 0 ]; then
    info "git push origin $BRANCH"
    if [ "$DRY" -eq 1 ]; then
        info "（dry-run 跳過）"
    else
        git push -q origin "$BRANCH" && ok "已推送 / 或已是最新" || { fail "push 失敗"; exit 1; }
    fi
fi

# ── 4. 遠端部署 ─────────────────────────────────────────────
REMOTE_SCRIPT=$(cat <<'EOS'
set -uo pipefail
cd "$HOME/@@RPATH@@"
export PATH="$HOME/.pyenv/shims:$PATH"
PREV=$(git rev-parse --short HEAD)
echo "[ .. ] 遠端目前 $PREV"
git pull -q --ff-only || { echo "[FAIL] git pull 失敗"; exit 1; }
AFTER=$(git rev-parse --short HEAD)
echo "[ .. ] git pull → $AFTER"

[ -f "$HOME/.mes.env" ] && { set -a; . "$HOME/.mes.env"; set +a; }

echo "[ .. ] pip install"
pip install -q -r requirements.txt gunicorn 2>&1 | tail -2

echo "[ .. ] migrate --run-syncdb"
python manage.py migrate --run-syncdb 2>&1 | tail -3

echo "[ .. ] collectstatic"
python manage.py collectstatic --noinput 2>&1 | tail -1

# ffmpeg 絕對路徑（systemd 看不到 pip binaries 目錄）
P=$(python -c "import imageio_ffmpeg;print(imageio_ffmpeg.get_ffmpeg_exe())" 2>/dev/null || true)
if [ -n "$P" ]; then
    grep -v "^DJANGO_FFMPEG_BIN=" "$HOME/.mes.env" > "$HOME/.mes.env.tmp"
    echo "DJANGO_FFMPEG_BIN=$P" >> "$HOME/.mes.env.tmp"
    mv "$HOME/.mes.env.tmp" "$HOME/.mes.env"; chmod 600 "$HOME/.mes.env"
fi

echo "[ .. ] 重啟 gunicorn"
systemctl --user restart mes-gunicorn
sleep 4
systemctl --user is-active mes-gunicorn | sed 's/^/       服務: /'
echo "PREV=$PREV AFTER=$AFTER"
EOS
)
REMOTE_SCRIPT=${REMOTE_SCRIPT//@@RPATH@@/$RPATH}

if [ "$DRY" -eq 1 ]; then
    info "（dry-run）SSH $REMOTE 執行：git pull / pip / migrate / collectstatic / restart"
else
    info "SSH $REMOTE 部署中"
    OUT=$("${SSH[@]}" "$REMOTE_SCRIPT" 2>&1)
    echo "$OUT" | sed 's/^/       /'
    echo "$OUT" | grep -q "PREV=" || { fail "遠端部署失敗"; exit 1; }
    PREV=$(echo "$OUT" | sed -n 's/.*PREV=\([^ ]*\) AFTER=.*/\1/p' | tail -1)
    AFTER=$(echo "$OUT" | sed -n 's/.*AFTER=\(.*\)$/\1/p' | tail -1)
    ok "遠端 $PREV → $AFTER"
fi

# ── 5. 公開網址健康檢查 ─────────────────────────────────────
if [ "$DRY" -eq 1 ]; then
    info "（dry-run）健康檢查 $URL"; exit 0
fi

info "健康檢查 $URL"
HEALTHY=0
for i in 1 2 3 4 5 6 7 8; do
    A=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$URL/")
    B=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$URL/accounts/login/")
    if [ "$A" = "200" ] && [ "$B" = "200" ]; then HEALTHY=1; ok "第 $i 次：/ = $A，/accounts/login/ = $B"; break; fi
    info "第 $i 次：/ = $A，login = $B（等 3 秒）"; sleep 3
done

if [ "$HEALTHY" -ne 1 ]; then
    fail "健康檢查失敗 → 回滾到 $PREV"
    "${SSH[@]}" "cd ~/$RPATH && export PATH=~/.pyenv/shims:\$PATH && git reset --hard $PREV && systemctl --user restart mes-gunicorn" >/dev/null 2>&1
    fail "已回滾並重啟，請檢查 ~/logs/gunicorn_error.log"
    exit 1
fi

ELAPSED=$(( $(date +%s) - START ))
printf '\n[ OK ] 部署完成：%s → %s（%ss）\n       網址：%s\n' "$PREV" "${AFTER:-?}" "$ELAPSED" "$URL"
