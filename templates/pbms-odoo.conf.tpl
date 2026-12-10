[options]
admin_passwd = admin
db_host = {{POSTGRES_HOST}}
db_port = {{POSTGRES_PORT}}
db_user = pbmsuser
db_password = pbmspass
db_name = pbmsdb
server_wide_modules = web,queue_job
# Built by generate-config.sh from the directories that actually exist.
# Odoo's http.statics does os.listdir() over EVERY addons_path entry the first
# time any static file is served, so ONE missing directory raises
# FileNotFoundError and turns every .woff/.css/.png request into a 500 -- the
# web client still works (call_kw and action/load are unaffected) but renders
# with no icons or fonts. Listing a path that may not be cloned is therefore
# never safe; pbms/odoo/extensions in particular does not exist in current
# PBMS trees, where the adapters live in pbms-connectors instead.
addons_path = {{PBMS_ADDONS_PATH}}
default_productivity_apps = True
http_port = {{PBMS_HTTP_PORT}}
gevent_port = 8072
log_level = info

[queue_job]
channels = root:4
