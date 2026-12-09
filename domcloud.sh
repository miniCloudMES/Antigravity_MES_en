# domcloud.sh — Antigravity_MES 部署到 DOM Cloud（nginx + Phusion Passenger / WSGI）
#
# 用途：把「已存在」的 Django 專案跑起來。官方 python-django.yml 樣板裡的
# `django-admin startproject app .` 是從零建新專案，不適用本專案；這裡已改成
# 針對 miniMES 的正確版本。部署前必讀 docs/domcloud.md（環境變數、資料庫、
# media 與檔案持久化）。
#
# 與官方樣板的 5 個關鍵差異：
#   1. 專案 package 是 miniMES（不是 app）→ passenger_wsgi.py 要指 miniMES.wsgi
#   2. 依賴走 requirements.txt（不是只 pip install django）
#   3. migrations/ 被 gitignore → 必須 migrate --run-syncdb，否則資料表不會建
#   4. FileLibrary 下載要用 DJANGO_USE_X_ACCEL=0，改由 Django 串流
#      （DOM Cloud 的 nginx 沒有 /internal_media/ internal location，
#        預設的 X-Accel-Redirect 會回空檔）
#   5. /media/ 在非 DEBUG 不經 Django → 需 symlink 進 nginx root

features:
  - python stable          # Django 5.2 需要 Python >= 3.10

nginx:
  root: public_html/public
  passenger:
    enabled: "on"
    python: .pyenv/shims/python

commands:
  # 1) 依賴
  - pip install -r requirements.txt

  # 2) 靜態檔輸出到 nginx root（/static/ 由 nginx 直接出）
  - mkdir -p public/static
  - grep -q "^STATIC_ROOT" miniMES/settings.py || echo "STATIC_ROOT = 'public/static/'" >> miniMES/settings.py

  # 3) /media/ 由 nginx 從 root 出檔（equipment/product 圖片、FileLibrary 實體檔）
  - ln -sfn ../media public/media

  # 4) 資料庫：migrations/ 被 gitignore → run-syncdb 才會建立各 app 的資料表
  - python manage.py migrate --run-syncdb
  - python manage.py collectstatic --noinput

  # 5) 第一次部署才需要的帳號建立（$PASSWORD 由 DOM Cloud 注入）
  #    登入欄位比對 Employee.emp_no，所以一定要 create_employee 綁定
  # - DJANGO_SUPERUSER_PASSWORD=$PASSWORD python manage.py createsuperuser --username=admin --email=admin@$DOMAIN --noinput
  # - python manage.py create_employee --username admin --emp-no EMP-001 --role admin --dept GM-001 --dept-name "GM Room" --position GMR-001 --position-name "General Manager"

  # 6) Passenger 進入點（注意是 miniMES，不是 app）
  - content: from miniMES.wsgi import application
    filename: passenger_wsgi.py
