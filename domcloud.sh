# domcloud.sh — Antigravity_MES 部署到 DOM Cloud（nginx + Phusion Passenger / WSGI）
#
# 用途：把「已存在」的 Django 專案跑起來。官方 python-django.yml 樣板裡的
# `django-admin startproject app .` 是從零建新專案，不適用本專案；這裡是已在本站
# 實測過的版本。部署前必讀 docs/domcloud.md（環境變數、資料庫、media）。
#
# 與官方樣板的關鍵差異：
#   1. 專案 package 是 miniMES（不是 app）
#   2. 依賴走 requirements.txt
#   3. migrations/ 被 gitignore → 必須 migrate --run-syncdb，否則資料表不會建
#   4. FileLibrary 下載要 DJANGO_USE_X_ACCEL=0，改由 Django 串流
#      （DOM Cloud 的 nginx 沒有 /internal_media/ internal location，預設回空檔）
#   5. /media/ 在非 DEBUG 不經 Django → symlink 進 nginx root
#   6. Passenger 必須顯式指定 app_type / startup_file / app_root，否則 nginx 只當
#      靜態站處理（實測：只留 enabled+python 會 403 directory index forbidden）
#
# 敏感設定不放這裡：passenger_wsgi.py 會讀 ~/.mes.env（600，repo 外）。

features:
  - python stable          # Django 5.2 需要 Python >= 3.10

nginx:
  root: public_html/public
  passenger:
    enabled: "on"
    python: .pyenv/shims/python
    app_type: python                 # 少了這三行 Passenger 不會接手請求
    startup_file: passenger_wsgi.py
    app_root: public_html            # 相對 $HOME

commands:
  # 0) 載入 ~/.mes.env（SECRET_KEY / DEBUG / HOSTS / CSRF / USE_X_ACCEL / STATIC_ROOT）
  #    Passenger 端由 passenger_wsgi.py 負責；這裡是給 CLI 指令用的。
  - if [ -f "$HOME/.mes.env" ]; then set -a; . "$HOME/.mes.env"; set +a; fi

  # 1) 依賴
  - pip install -r requirements.txt

  # 2) 靜態檔輸出到 nginx root（DJANGO_STATIC_ROOT 由 ~/.mes.env 指定）
  - mkdir -p public/static
  - python manage.py collectstatic --noinput

  # 3) /media/ 由 nginx 從 root 出檔（equipment/product 圖片、FileLibrary 實體檔）
  - ln -sfn ../media public/media

  # 4) 資料庫：migrations/ 被 gitignore → run-syncdb 才會建立各 app 的資料表
  - python manage.py migrate --run-syncdb

  # 5) Passenger 進入點（會載入 ~/.mes.env 再交給 Django）
  - cp -f deploy/passenger_wsgi.py passenger_wsgi.py

  # 6) 第一次部署才需要的帳號建立（$PASSWORD 由 DOM Cloud 注入）
  #    登入欄位比對 Employee.emp_no，所以一定要 create_employee 綁定
  # - DJANGO_SUPERUSER_PASSWORD=$PASSWORD python manage.py createsuperuser --username=admin --email=admin@$DOMAIN --noinput
  # - python manage.py create_employee --username admin --emp-no EMP-001 --role admin --dept GM-001 --dept-name "GM Room" --position GMR-001 --position-name "General Manager"
