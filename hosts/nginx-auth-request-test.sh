#!/usr/bin/env bash
# The nginx example in talaan-gateway's README and the docs' api-gateways.md: with auth_request, only a 403 carrying
# X-Talaan-Reason: password-change-required becomes a 303 to the change-password form; any other 403 stays a 403.
# The auth endpoint is a stub answering like talaan-gateway (no Talaan needed). Needs nginx and python3.
set -euo pipefail
w=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$w"' EXIT
mkdir -p "$w/logs"
cat > "$w/auth.py" <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        case = self.headers.get("X-Case", "")
        if case == "ok":
            self.send_response(200); self.send_header("X-Talaan-User", "alice")
        elif case == "pwreset":
            self.send_response(403); self.send_header("X-Talaan-Reason", "password-change-required")
        elif case == "group":
            self.send_response(403)
        else:
            self.send_response(401)
        self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 18081), H).serve_forever()
PY
python3 "$w/auth.py" &
cat > "$w/nginx.conf" <<EOF2
pid $w/nginx.pid;
error_log $w/logs/error.log;
events {}
http {
    access_log off;
    client_body_temp_path $w; proxy_temp_path $w; fastcgi_temp_path $w; uwsgi_temp_path $w; scgi_temp_path $w;
    server {
        listen 127.0.0.1:18080;
        # --- the documented example ---
        location / {
            auth_request /_auth;
            auth_request_set \$talaan_reason \$upstream_http_x_talaan_reason;
            error_page 403 = @talaan_denied;
            proxy_pass http://127.0.0.1:18082;
        }
        location @talaan_denied {
            if (\$talaan_reason = "password-change-required") { return 303 https://id.example.org/ui/change-password; }
            return 403;
        }
        # --- end of the example ---
        location = /_auth {
            internal;
            proxy_pass http://127.0.0.1:18081/auth;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
        }
    }
    # The protected app (a return in "location /" would run before auth_request).
    server { listen 127.0.0.1:18082; location / { return 200 "app\n"; } }
}
EOF2
nginx -t -p "$w" -e "$w/logs/error.log" -c "$w/nginx.conf"
nginx -p "$w" -e "$w/logs/error.log" -c "$w/nginx.conf" -g 'daemon off;' &
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:18080/ -H 'X-Case: ok' && break; sleep 0.1; done
fail=0
check() { # case, expected status, expected Location (or empty)
  local out code loc
  out=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H "X-Case: $1" http://127.0.0.1:18080/)
  code=${out%% *}; loc=${out#* }
  if [ "$code" = "$2" ] && [ "$loc" = "$3" ]; then echo "PASS $1: $code $loc"
  else echo "FAIL $1: got '$code' '$loc', want '$2' '$3'"; fail=1; fi
}
check ok 200 ""
check pwreset 303 "https://id.example.org/ui/change-password"
check group 403 ""
check none 401 ""
[ "$fail" = 0 ] && echo "ALL PASSED" || { cat "$w/logs/error.log"; exit 1; }
