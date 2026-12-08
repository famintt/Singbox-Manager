#!/usr/bin/env bash
# Linux-only, isolated subscription/security regressions. All credentials and backends are synthetic.
# Indirectly consumed environment settings and mock functions are intentional.
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
# shellcheck source=../lib/sub.sh
source "$ROOT_DIR/lib/sub.sh"
# shellcheck source=../lib/sub-report.sh
source "$ROOT_DIR/lib/sub-report.sh"

fail() { printf 'ASSERT: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3"; }
reject() { if "$@" >/dev/null 2>&1; then fail "unexpected success: $1"; fi; }
command_exists() {
  if [ "$1" = flock ] && [ "${FORCE_NO_FLOCK:-0}" = 1 ]; then return 1; fi
  command -v "$1" >/dev/null 2>&1
}
ensure_dir_mode() { mkdir -p -- "$1" && chmod "$2" "$1"; }
generate_hex() { od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'; }
url_encode() { jq -rn --arg text "$1" '$text | @uri'; }
get_setting() {
  if [ -f "$SETTINGS_DIR/$1" ]; then cat -- "$SETTINGS_DIR/$1"; else printf '%s' "${2:-}"; fi
}
set_setting() {
  local temporary
  temporary="$(mktemp "$SETTINGS_DIR/.setting.XXXXXX")" || return 1
  printf '%s' "$2" >"$temporary" && mv -f -- "$temporary" "$SETTINGS_DIR/$1"
}
manager_env_or_setting() {
  local key="$1" value
  value="${!key:-}"
  if [ -n "$value" ]; then printf '%s' "$value"; else get_setting "$key" "${2:-}"; fi
}
print_err() { printf 'ERROR: %s\n' "$*" >&2; }
print_warn() { printf 'WARN: %s\n' "$*" >&2; }
print_ok() { printf 'OK: %s\n' "$*" >&2; }
fresh() {
  BASE_DIR="$(mktemp -d "$TEST_ROOT/machine.XXXXXX")"; SETTINGS_DIR="$BASE_DIR/settings"
  mkdir -p "$SETTINGS_DIR" "$(sub_dir)"; chmod 700 "$BASE_DIR" "$SETTINGS_DIR" "$(sub_dir)"
  sub_domain=https://backend.invalid; sub_api=official; sub_machine=route; sub_shared=''; sub_shared_name=group
  sub_allow_http_loopback=''; sub_debug_raw=''; sub_debug_retention_hours=''; sub_shared_write=''
  sub_request_timeout=''; sub_connect_timeout=''; FORCE_NO_FLOCK=0; SUB_REPORT_LOCK_TIMEOUT=0
  unset SUB_REPORT_LOCK_HELD SUB_REPORT_LOCK_FD SUB_REPORT_LOCK_OWNER_PID SUB_REPORT_LOCK_OWNER
  MOCK_CALLS="$BASE_DIR/calls"; : >"$MOCK_CALLS"
}
assert_private() { eq "$2" "$(stat -c %a "$1")" 'private file/directory permissions'; }
assert_no_secrets() {
  local value
  for value in UUID-SECRET PASSWORD-SECRET NAME-SECRET sensitive.example.invalid SNI-SECRET PRIVATE-SECRET; do
    if grep -Fq "$value" "$1"; then fail 'default diagnostic exposed a synthetic secret'; fi
  done
}

case_https() {
  eq https://backend.invalid "$(sub_worker_base)" 'HTTPS accepted'
  sub_domain=backend.invalid/root/; eq https://backend.invalid/root "$(substore_base)" 'HTTPS inferred'
  local invalid
  for invalid in http://backend.invalid http://127.0.0.1:8080 https://user:pass@backend.invalid https://backend.invalid/?token=secret https://backend.invalid/#secret https://backend.invalid:0 https://backend.invalid:65536 'https://bad host' $'https://backend.invalid/\rX:header' 'https://backend.invalid\evil'; do
    sub_domain="$invalid"; reject sub_worker_base
  done
  sub_allow_http_loopback=1
  for sub_domain in http://127.0.0.1:8080 http://localhost:8080 'http://[::1]:8080'; do eq "$sub_domain" "$(substore_base)" 'explicit loopback HTTP'; done
  for sub_domain in http://127.0.0.2 http://127.1 http://localhost.evil http://2130706433 http://example.invalid; do reject substore_base; done
}
case_machine_identity() {
  local first second original="$BASE_DIR"
  sub_machine=''; first="$(sub_machine)"; second="$(sub_machine)"
  [[ "$first" =~ ^sbm-[0-9a-f]{32}$ ]] || fail 'stable ID format'
  eq "$first" "$second" 'stable ID survives repeated calls'; eq "$first" "$(get_setting sub_machine_id)" 'ID persisted'
  assert_private "$(sub_dir)/machine-id" 600
  sub_machine='My-Node'; eq my-node "$(sub_machine)" 'explicit ASCII alias normalizes lowercase'
  sub_machine='My Node!'; reject sub_machine
  sub_machine=''; set_setting sub_machine 'My Node!'
  eq my-node "$(sub_machine)" 'saved legacy alias remains compatible'
  eq "$first" "$(sub_machine_id)" 'alias does not alter stable ID'
  local label
  for label in 'My Node!' 'my-node' '同名节点' "$(printf '%070d' 0)-suffix"; do
    fresh; sub_machine=''; second="$(sub_machine)"; [ "$first" != "$second" ] || fail "machine identity collision for $label"
  done
  BASE_DIR="$original"; SETTINGS_DIR="$BASE_DIR/settings"; set_setting sub_machine_id 'bad/id'
  reject sub_machine_id
}
case_machine_identity_concurrent() {
  sub_machine=''
  local n pids=() ids=()
  for n in 1 2 3 4 5 6 7 8; do (sub_machine_id >"$BASE_DIR/id.$n") & pids+=("$!"); done
  for n in "${pids[@]}"; do wait "$n" || fail 'concurrent identity initialization failed'; done
  for n in 1 2 3 4 5 6 7 8; do ids+=("$(cat "$BASE_DIR/id.$n")"); done
  for n in "${ids[@]}"; do eq "${ids[0]}" "$n" 'concurrent machine IDs diverged'; done
}
case_merge_ownership() {
  local old='vless://old@203.0.113.1:443#host-vless' other='vless://other@203.0.113.1:443#host-vless'
  local cdn='trojan://other@cdn.invalid:443?type=ws#host-vless' current='vless://new@203.0.113.1:443#host-vless'
  printf '%s\r\n%s\n%s\n%s\n' "$old" "$other" "$cdn" "$other" >"$BASE_DIR/remote"
  printf '%s\n%s\n' "$current" "$current" >"$BASE_DIR/local"; printf '%s\n' "$old" >"$BASE_DIR/previous"
  sub_merge_lines "$BASE_DIR/remote" "$BASE_DIR/local" "$BASE_DIR/previous" >"$BASE_DIR/merged"
  eq "$(printf '%s\n%s\n%s\n%s' "$other" "$cdn" "$other" "$current")" "$(cat "$BASE_DIR/merged")" 'only exact owned previous row removed'
  sub_merge_lines "$BASE_DIR/remote" "$BASE_DIR/local" "$BASE_DIR/absent" >"$BASE_DIR/merged"
  grep -Fxq "$old" "$BASE_DIR/merged" || fail 'unknown prior row deleted'
  : >"$BASE_DIR/local"; reject sub_merge_lines "$BASE_DIR/remote" "$BASE_DIR/local" "$BASE_DIR/previous"
}
case_scoped_snapshot() {
  local first
  first="$(substore_last_uploaded_file group)"; eq "$first" "$(substore_last_uploaded_file group)" 'snapshot stable'
  [ "$first" != "$(substore_last_uploaded_file other)" ] || fail 'different targets shared ownership history'
  sub_domain=https://other.invalid; [ "$first" != "$(substore_last_uploaded_file group)" ] || fail 'different backends shared ownership history'
  sub_domain=https://backend.invalid; sub_api=native; [ "$first" != "$(substore_last_uploaded_file group)" ] || fail 'different APIs shared ownership history'
  sub_api=official; set_setting sub_machine_id sbm-11111111111111111111111111111111
  [ "$first" != "$(substore_last_uploaded_file group)" ] || fail 'different machine IDs shared ownership history'
}
case_schema() {
  local file="$BASE_DIR/response" invalid
  printf '%s' '{"status":"success","data":{"name":"route","source":"local","content":""}}' >"$file"
  sub_remote_content "$file" route >/dev/null || fail 'empty local content rejected'
  for invalid in '{"name":"other","source":"local","content":"x"}' '{"name":"route","source":"remote","content":"x"}' '{"name":"route","source":"local","content":null}' '{"status":"error","data":{"name":"route","source":"local","content":"x"}}' '{"name":"route","source":"local","content":"x\u0000y"}' '{} {}' '<html>secret</html>'; do
    printf '%s' "$invalid" >"$file"; reject sub_remote_content "$file" route
  done
  printf '%s' '{"status":"success","data":{"id":"route","type":"local","content":"a\r\nb"}}' >"$file"
  eq $'a\nb' "$(sub_remote_native_content "$file" route)" 'native content normalized'
  for invalid in '{"status":"success","data":{"id":"other","type":"local","content":"x"}}' '{"status":"success","data":{"id":"route","type":"remote","content":"x"}}' '{"status":"success","error":{},"data":{"id":"route","type":"local","content":"x"}}' '{"status":"success","data":{"id":"route","type":"local"}}' '{} {}'; do
    printf '%s' "$invalid" >"$file"; reject sub_remote_native_content "$file" route
  done
}
case_redaction() {
  local node='vless://UUID-SECRET@sensitive.example.invalid:443?sni=SNI-SECRET&pbk=PRIVATE-SECRET#NAME-SECRET'
  printf '%s\n' "$node" >"$BASE_DIR/expected"
  jq -n --arg content 'trojan://PASSWORD-SECRET@sensitive.example.invalid:443#NAME-SECRET' '{status:"success",data:{name:"route",source:"local",content:$content}}' >"$BASE_DIR/response"
  print_verify_diff "$BASE_DIR/response" "$BASE_DIR/expected" route >"$BASE_DIR/log" 2>&1
  assert_no_secrets "$BASE_DIR/log"; grep -q 'sha256=' "$BASE_DIR/log" || fail 'missing hash summary'
  printf '<html>PASSWORD-SECRET NAME-SECRET sensitive.example.invalid</html>' >"$BASE_DIR/response"
  print_verify_diff "$BASE_DIR/response" "$BASE_DIR/expected" route >"$BASE_DIR/log" 2>&1
  assert_no_secrets "$BASE_DIR/log"
  sub_debug_capture "$BASE_DIR/expected" "$BASE_DIR/response"
  [ ! -e "$(sub_dir)/debug" ] || fail 'raw diagnostic saved without opt-in'
}
case_debug_permissions_retention() {
  printf 'UUID-SECRET\n' >"$BASE_DIR/expected"; printf 'PASSWORD-SECRET\n' >"$BASE_DIR/response"
  sub_debug_raw=1; sub_debug_capture "$BASE_DIR/expected" "$BASE_DIR/response"
  local debug=() entry
  shopt -s nullglob; debug=("$(sub_dir)"/debug/verify.*); shopt -u nullglob
  eq 1 "${#debug[@]}" 'one raw capture'; assert_private "$(sub_dir)/debug" 700; assert_private "${debug[0]}" 700
  assert_private "${debug[0]}/expected.txt" 600; assert_private "${debug[0]}/actual.json" 600
  for entry in "${debug[0]}" "${debug[0]}/expected.txt" "${debug[0]}/actual.json"; do touch -d '3 days ago' "$entry"; done
  printf old >"$(sub_dir)/verify-expected.txt"; printf old >"$(sub_dir)/verify-actual.json"
  touch -d '3 days ago' "$(sub_dir)/verify-expected.txt" "$(sub_dir)/verify-actual.json"
  mkdir -p "$(sub_dir)/debug/keep"; printf preserve >"$(sub_dir)/debug/keep/other"
  sub_debug_raw=''; sub_debug_cleanup
  [ ! -d "${debug[0]}" ] && [ ! -e "$(sub_dir)/verify-expected.txt" ] && [ ! -e "$(sub_dir)/verify-actual.json" ] || fail 'expired raw diagnostics retained'
  eq preserve "$(cat "$(sub_dir)/debug/keep/other")" 'unrelated debug directory removed'
}

case_fallback_live_old() {
  FORCE_NO_FLOCK=1; local dir owner pid
  pid="$BASHPID"
  dir="$(sub_report_lock_dir)"; mkdir "$dir"
  owner="$pid $(sub_report_process_start "$pid") $(cat /proc/sys/kernel/random/boot_id)"
  printf '%s\n' "$owner" >"$dir/owner"; touch -d '1 hour ago' "$dir" "$dir/owner"
  reject sub_report_lock_acquire; eq "$owner" "$(cat "$dir/owner")" 'old active lock was reclaimed'
  printf malformed >"$dir/owner"; touch -d '1 hour ago' "$dir" "$dir/owner"
  reject sub_report_lock_acquire; eq malformed "$(cat "$dir/owner")" 'unknown owner was reclaimed'
}
case_fallback_dead_and_reused() {
  FORCE_NO_FLOCK=1; local dir boot
  dir="$(sub_report_lock_dir)"; boot="$(cat /proc/sys/kernel/random/boot_id)"; mkdir "$dir"
  printf '2147483647 1 %s\n' "$boot" >"$dir/owner"
  sub_report_lock_acquire || fail 'dead owner not reclaimed'; eq "$BASHPID" "$SUB_REPORT_LOCK_OWNER_PID" 'wrong lock owner PID'
  sub_report_lock_release; [ ! -d "$dir" ] || fail 'fallback release leaked directory'
  mkdir "$dir"; printf '%s 0 %s\n' "$BASHPID" "$boot" >"$dir/owner"
  sub_report_lock_acquire || fail 'PID reuse not reclaimed'; sub_report_lock_release
  mkdir "$dir"; printf '%s 1 00000000-0000-0000-0000-000000000000\n' "$BASHPID" >"$dir/owner"
  sub_report_lock_acquire || fail 'previous boot lock not reclaimed'; sub_report_lock_release
}
lock_contenders() {
  local child n
  (sub_report_lock_acquire || exit 1; trap 'sub_report_lock_release' EXIT; : >"$BASE_DIR/ready"; sleep 1) & child=$!
  for n in {1..200}; do [ ! -e "$BASE_DIR/ready" ] || break; sleep .01; done
  if [ ! -e "$BASE_DIR/ready" ]; then kill "$child" 2>/dev/null || true; wait "$child" || true; fail 'lock holder did not start'; fi
  if sub_report_lock_acquire >/dev/null 2>&1; then kill "$child" 2>/dev/null || true; wait "$child" || true; fail 'parallel process entered an owned lock'; fi
  wait "$child" || fail 'holder failed'
  sub_report_lock_acquire || fail 'lock not reusable after holder exit'; sub_report_lock_release
}
case_fallback_contenders() { FORCE_NO_FLOCK=1; lock_contenders; }
case_flock_contenders() { command_exists flock || fail 'flock required for Linux regression'; lock_contenders; }
case_lock_failure_cleanup() {
  FORCE_NO_FLOCK=1
  sub_report_substore_upload() { return 42; }
  local before rc=0; before="$(trap -p EXIT)"
  sub_report_substore >/dev/null 2>&1 || rc=$?
  eq 42 "$rc" 'transaction failure exit code'; [ ! -d "$(sub_report_lock_dir)" ] || fail 'failed upload retained lock'
  eq "$before" "$(trap -p EXIT)" 'wrapper clobbered caller EXIT trap'
}
case_lock_signal_cleanup() {
  FORCE_NO_FLOCK=1
  sub_report_substore_upload() { : >"$BASE_DIR/ready"; while :; do sleep .05; done; }
  local child owner n rc=0
  sub_report_substore >"$BASE_DIR/output" 2>&1 & child=$!
  for n in {1..200}; do [ ! -e "$BASE_DIR/ready" ] || break; sleep .01; done
  if [ ! -e "$BASE_DIR/ready" ]; then kill "$child" 2>/dev/null || true; wait "$child" || true; fail 'signal fixture did not start'; fi
  # Bash may add an outer asynchronous function runner. Signal the recorded lock owner.
  read -r owner _ <"$(sub_report_lock_dir)/owner"
  kill -TERM "$owner"; wait "$child" || rc=$?
  eq 143 "$rc" 'TERM exit status'; [ ! -d "$(sub_report_lock_dir)" ] || fail 'TERM retained lock'
}
case_shared_default_concurrent() {
  sub_http() { printf '%s\n' "$1" >>"$MOCK_CALLS"; return 99; }
  local a b rc=0
  (BASE_DIR="$BASE_DIR/a"; mkdir -p "$BASE_DIR/sub"; sub_report_substore_upload group 1) >"$BASE_DIR/a.log" 2>&1 & a=$!
  (BASE_DIR="$BASE_DIR/b"; mkdir -p "$BASE_DIR/sub"; sub_report_substore_native_upload group 1) >"$BASE_DIR/b.log" 2>&1 & b=$!
  wait "$a" || rc=$?; [ "$rc" != 0 ] || fail 'official shared default allowed'
  rc=0; wait "$b" || rc=$?; [ "$rc" != 0 ] || fail 'native shared default allowed'
  [ ! -s "$MOCK_CALLS" ] || fail 'default shared request reached backend'
  sub_shared_write=best-effort; sub_shared_write_guard 1 >"$BASE_DIR/warn" 2>&1
  grep -q '跨机器原子性' "$BASE_DIR/warn" || fail 'best-effort race warning missing'
}

mock_emit() {
  local response="$1"
  if [ "$sub_api" = official ]; then
    jq -n --arg name route --rawfile content "$MOCK_REMOTE" '{status:"success",data:{name:$name,source:"local",content:$content}}' >"$response"
  else
    jq -n --arg name route --rawfile content "$MOCK_REMOTE" '{status:"success",data:{id:$name,name:$name,type:"local",content:$content}}' >"$response"
  fi
}
mock_backend() {
  local method="$1" url="$2" response="$4" payload="${5:-}" n
  printf '%s %s\n' "$method" "$url" >>"$MOCK_CALLS"
  n="$(wc -l <"$MOCK_CALLS")"
  if [[ "$url" == */api/link/source/* ]]; then
    if [ "$MOCK_SCENARIO" = bad_link ]; then printf '%s' '{"status":"success","data":{"url":"http://attacker.invalid/steal"}}' >"$response"
    else printf '%s' '{"status":"success","data":{"url":"https://backend.invalid/download/route?token=read-only"}}' >"$response"; fi
    printf 200; return
  fi
  if [ "$method" = GET ]; then
    if [ "$MOCK_SCENARIO" = unreadable ]; then printf 'PASSWORD-SECRET NAME-SECRET' >"$response"; printf 401; return; fi
    if [ "$MOCK_SCENARIO" = invalid_schema ]; then printf '%s' '{"status":"success","data":{"name":"route","id":"route","source":"remote","type":"remote","content":"PASSWORD-SECRET"}}' >"$response"; printf 200; return; fi
    if [ "$MOCK_SCENARIO" = duplicate ] && [ "$n" = 1 ]; then printf '%s' '{"status":"error","error":{"code":"SUBSCRIPTION_NOT_FOUND"}}' >"$response"; printf 404; return; fi
    mock_emit "$response"; printf 200; return
  fi
  if [ "$method" = POST ] && [ "$MOCK_SCENARIO" = duplicate ]; then
    printf 'trojan://fresh-other@other.invalid:443#other\n' >>"$MOCK_REMOTE"
    printf '%s' '{"status":"error","error":{"code":"DUPLICATE_KEY"}}' >"$response"; printf 409; return
  fi
  jq -er '.content | select(type == "string")' "$payload" >"$MOCK_REMOTE" || return 1
  mock_emit "$response"
  if [ "$MOCK_SCENARIO" = conflict ]; then printf 'trojan://PASSWORD-SECRET@sensitive.example.invalid:443#NAME-SECRET\n' >"$MOCK_REMOTE"; fi
  if [ "$MOCK_SCENARIO" = timeout ]; then printf 000; return 28; fi
  printf 200
}
prepare_backend() {
  MOCK_SCENARIO="$1"; MOCK_REMOTE="$BASE_DIR/remote"
  printf 'vless://old@203.0.113.2:443#route-vless\ntrojan://other@203.0.113.2:443#route-vless\n' >"$MOCK_REMOTE"
  printf 'vless://new@203.0.113.2:443#route-vless\n' >"$(substore_links_file)"
  printf 'vless://old@203.0.113.2:443#route-vless\n' >"$(substore_last_uploaded_file route)"
  set_setting sub_hash sentinel-hash; set_setting sub_links_hash sentinel-links; set_setting sub_url sentinel-url
  printf sentinel-url >"$(sub_url_file)"
  sub_http() { mock_backend "$@"; }
}
assert_success_state() {
  local local_file; local_file="$(substore_links_file)"
  eq "$(sub_content_hash "$local_file")" "$(get_setting sub_hash)" 'success hash not committed'
  eq "$(cat "$local_file")" "$(cat "$(substore_last_uploaded_file route)")" 'success snapshot not committed'
  grep -Fxq 'trojan://other@203.0.113.2:443#route-vless' "$MOCK_REMOTE" || fail 'same-name/same-endpoint third-party row lost'
  if grep -Fq 'vless://old@' "$MOCK_REMOTE"; then fail 'exact prior own row not replaced'; fi
  assert_private "$(sub_url_file)" 600; assert_private "$(substore_last_uploaded_file route)" 600
}
assert_failure_state() {
  eq sentinel-hash "$(get_setting sub_hash)" 'failed transaction committed hash'
  eq sentinel-links "$(get_setting sub_links_hash)" 'failed transaction committed links hash'
  eq sentinel-url "$(get_setting sub_url)" 'failed transaction committed setting URL'
  eq sentinel-url "$(cat "$(sub_url_file)")" 'failed transaction replaced URL file'
  eq 'vless://old@203.0.113.2:443#route-vless' "$(cat "$(substore_last_uploaded_file route)")" 'failed transaction replaced owned snapshot'
}
case_official_success() { prepare_backend ok; sub_report_substore_upload route 0; assert_success_state; }
case_native_success() { sub_api=native; prepare_backend ok; sub_report_substore_native_upload route 0; assert_success_state; }
case_official_duplicate() {
  prepare_backend duplicate; sub_report_substore_upload route 0; assert_success_state
  grep -Fxq 'trojan://fresh-other@other.invalid:443#other' "$MOCK_REMOTE" || fail 'POST collision remerge lost new row'
  eq 1 "$(grep -c '^POST ' "$MOCK_CALLS")" 'duplicate POST retry count'; eq 1 "$(grep -c '^PATCH ' "$MOCK_CALLS")" 'duplicate PATCH count'
}
case_timeout_no_replay() {
  prepare_backend timeout; sub_report_substore_upload route 0; assert_success_state
  eq 1 "$(grep -c '^PATCH ' "$MOCK_CALLS")" 'ambiguous timed-out write was replayed'
}
case_failures_keep_state() {
  local api scenario
  sleep() { :; }
  for api in official native; do
    for scenario in unreadable invalid_schema conflict; do
      fresh; sub_api="$api"; prepare_backend "$scenario"
      if [ "$api" = official ]; then reject sub_report_substore_upload route 0; else reject sub_report_substore_native_upload route 0; fi
      assert_failure_state
      [ ! -d "$(sub_dir)/debug" ] || fail 'failed transaction persisted raw diagnostics by default'
      if [ "$scenario" != conflict ] && grep -Eq '^(PATCH|POST) ' "$MOCK_CALLS"; then fail 'write sent after unreadable/invalid baseline'; fi
    done
  done
}
case_transaction_redaction() {
  prepare_backend conflict; sleep() { :; }
  sub_report_substore_upload route 0 >"$BASE_DIR/output" 2>&1 && fail 'conflicting readback accepted'
  assert_no_secrets "$BASE_DIR/output"; assert_failure_state
}
case_native_bad_link() {
  sub_api=native; prepare_backend bad_link; reject sub_report_substore_native_upload route 0; assert_failure_state
}
case_worker_redaction() {
  sub_token=PASSWORD-SECRET; sub_report_token=''; sub_read_token=''
  printf 'UUID-SECRET\n' >"$BASE_DIR/local"
  sub_file() { printf '%s/local' "$BASE_DIR"; }
  curl() {
    local response='' previous='' arg
    for arg in "$@"; do [ "$previous" != -o ] || response="$arg"; previous="$arg"; done
    printf 'PASSWORD-SECRET sensitive.example.invalid NAME-SECRET' >"$response"; printf 503
  }
  sub_report >"$BASE_DIR/output" 2>&1 && fail 'worker error accepted'
  assert_no_secrets "$BASE_DIR/output"; [ ! -d "$(sub_dir)/debug" ] || fail 'worker saved raw response by default'
}

# Legacy route migration: synthetic cache, current backend and historical success must agree.
migration_cache() {
  set_setting sub_url "$1"; printf '%s\n' "$1" >"$(sub_url_file)"; chmod 600 "$(sub_url_file)"
}
prepare_legacy_worker() {
  sub_mode=worker; sub_machine=''; sub_report_token=write-only; sub_read_token=read-only; sub_token=''
  printf 'old-payload\n' >"$BASE_DIR/old-payload"; set_setting sub_hash "$(sub_content_hash "$BASE_DIR/old-payload")"
  printf 'old-links\n' >"$BASE_DIR/old-links"; set_setting sub_links_hash "$(sub_content_hash "$BASE_DIR/old-links")"
  printf 'new-payload\n' >"$BASE_DIR/payload"; printf 'new-links\n' >"$(substore_links_file)"
  migration_cache 'https://backend.invalid/sub/legacy-node/read-only'
  sub_file() { printf '%s/payload' "$BASE_DIR"; }
  sub_links_file() { substore_links_file; }
  curl() {
    local response='' previous='' arg
    for arg in "$@"; do [ "$previous" != -o ] || response="$arg"; previous="$arg"; done
    printf '%s\n' "${!#}" >>"$MOCK_CALLS"
    jq -n --arg hash "$(tr -d '[:space:]' <"$(sub_file)" | sha256sum | awk '{print $1}')" '{ok:true,changed:false,hash:$hash,manual:false}' >"$response"; printf 200
  }
}
assert_worker_legacy_route() {
  eq legacy-node "$(get_setting sub_machine)" 'worker legacy alias not persisted'
  eq 'https://backend.invalid/sub/legacy-node/read-only' "$(cat "$(sub_url_file)")" 'worker legacy URL changed'
  eq 1 "$(grep -c '/api/v1/report/legacy-node$' "$MOCK_CALLS")" 'worker write changed route'
  if grep -q '/api/v1/report/sbm-' "$MOCK_CALLS"; then fail 'worker silently opened ID route'; fi
}
case_worker_cached_manual() {
  prepare_legacy_worker
  local id; id="$(sub_machine_id)"  # Prior status may already have allocated an independent ID.
  sub_report; assert_worker_legacy_route; eq "$id" "$(sub_machine_id)" 'migration replaced stable ID'
}
case_worker_manual_receipt() {
  prepare_legacy_worker
  curl() {
    local response='' previous='' arg
    for arg in "$@"; do [ "$previous" != -o ] || response="$arg"; previous="$arg"; done
    jq -n --arg hash "$(tr -d '[:space:]' <"$(sub_file)" | sha256sum | awk '{print $1}')" '{ok:true,changed:true,hash:$hash,nodes:2,manual:true,private:"PASSWORD-SECRET"}' >"$response"; printf 200
  }
  sub_report >"$BASE_DIR/output" 2>&1
  eq true "$(get_setting sub_report_manual)" 'manual outcome not persisted'
  eq true "$(jq -r .manual "$(sub_dir)/report-receipt.json")" 'manual receipt missing'
  assert_private "$(sub_dir)/report-receipt.json" 600
  assert_no_secrets "$(sub_dir)/report-receipt.json"
  grep -q '人工覆盖' "$BASE_DIR/output" || fail 'manual coverage warning missing'
  grep -q '?format=links' "$BASE_DIR/output" || fail 'exact links output missing'
  grep -q '?format=clash&snell=all' "$BASE_DIR/output" || fail 'extended Clash output missing'
  if grep -qi 'otter' "$BASE_DIR/output"; then fail 'retired protocol advertised'; fi
}
case_worker_rejected_receipt() {
  prepare_legacy_worker
  curl() {
    local response='' previous='' arg
    for arg in "$@"; do [ "$previous" != -o ] || response="$arg"; previous="$arg"; done
    printf '%s' '{"ok":false,"manual":false}' >"$response"; printf 200
  }
  reject sub_report
  eq 'old-links' "$(cat "$BASE_DIR/old-links")" 'rejection changed source'
  eq 'https://backend.invalid/sub/legacy-node/read-only' "$(cat "$(sub_url_file)")" 'rejection changed URL'
}
case_worker_invalid_receipts() {
  local variant
  for variant in html empty multiple wrong-hash manual-string missing-changed changed-without-nodes fractional-nodes; do
    prepare_legacy_worker
    curl() {
      local response='' previous='' arg
      for arg in "$@"; do [ "$previous" != -o ] || response="$arg"; previous="$arg"; done
      case "$variant" in
        html) printf '<html>success</html>' >"$response" ;;
        empty) printf '{}' >"$response" ;;
        multiple) printf '{} {}' >"$response" ;;
        *) jq -n --arg hash "$(tr -d '[:space:]' <"$(sub_file)" | sha256sum | awk '{print $1}')" --arg variant "$variant" '
          {ok:true,changed:false,hash:$hash,manual:false} |
          if $variant == "wrong-hash" then .hash="bad"
          elif $variant == "manual-string" then .manual="false"
          elif $variant == "missing-changed" then del(.changed)
          elif $variant == "changed-without-nodes" then .changed=true
          elif $variant == "fractional-nodes" then .changed=true | .nodes=1.5 else . end' >"$response" ;;
      esac
      printf 200
    }
    reject sub_report
    eq 'https://backend.invalid/sub/legacy-node/read-only' "$(cat "$(sub_url_file)")" 'invalid receipt changed URL'
    eq '' "$(get_setting sub_report_manual '')" 'invalid receipt persisted outcome'
  done
}
case_worker_cached_changed() {
  prepare_legacy_worker; sub_enabled() { return 0; }; sub_build_file() { return 0; }
  ensure_sub; assert_worker_legacy_route
}
prepare_legacy_official() {
  sub_mode=substore; sub_api=official; sub_machine=''; sub_target=SingBox
  prepare_backend ok
  local previous; previous="$(substore_last_uploaded_file route)"
  cp -- "$previous" "$(substore_last_uploaded_file)"; chmod 600 "$(substore_last_uploaded_file)"
  set_setting sub_links_hash "$(sub_content_hash "$(substore_last_uploaded_file)")"
  set_setting sub_hash "$(get_setting sub_links_hash)"
  rm -f -- "$previous"
  migration_cache 'https://backend.invalid/download/route?target=SingBox'
}
assert_official_legacy_route() {
  assert_success_state; eq route "$(get_setting sub_machine)" 'official legacy alias not persisted'
  eq 'https://backend.invalid/download/route?target=sing-box' "$(cat "$(sub_url_file)")" 'official legacy URL must normalise target to sing-box'
  eq 1 "$(grep -c '^PATCH https://backend.invalid/api/sub/route$' "$MOCK_CALLS")" 'official write changed route'
  if grep -q '/api/sub/sbm-' "$MOCK_CALLS"; then fail 'official silently opened ID route'; fi
}
case_official_cached_manual() { prepare_legacy_official; sub_report_substore; assert_official_legacy_route; }
case_official_cached_changed() {
  prepare_legacy_official; sub_enabled() { return 0; }; sub_build_file() { return 0; }
  ensure_sub; assert_official_legacy_route
}
case_migration_unsafe_urls() {
  local cached
  for cached in 'https://other.invalid/sub/legacy-node/read-only' 'https://backend.invalid.evil/sub/legacy-node/read-only' 'https://backend.invalid/sub/../read-only' 'https://backend.invalid/sub/legacy-node/wrong-token' 'https://user:pass@backend.invalid/sub/legacy-node/read-only' $'https://backend.invalid/sub/legacy-node/NAME-SECRET\ninjected'; do
    fresh; prepare_legacy_worker; migration_cache "$cached"
    sub_report >"$BASE_DIR/output" 2>&1 && fail 'unverified worker cache migrated'
    eq "$cached" "$(cat "$(sub_url_file)")" 'unsafe worker cache overwritten'
    eq '' "$(get_setting sub_machine '')" 'unsafe worker alias persisted'
    [ ! -s "$MOCK_CALLS" ] || fail 'unsafe worker migration sent request'; assert_no_secrets "$BASE_DIR/output"
  done
  for cached in 'https://other.invalid/download/route?target=SingBox' 'https://backend.invalid.evil/download/route?target=SingBox' 'https://backend.invalid/download/route%2Fother?target=SingBox' 'https://backend.invalid/download/route?target=Clash' 'https://backend.invalid/download/route?target=SingBox&url=NAME-SECRET' 'https://backend.invalid/download/route?target=SingBox#NAME-SECRET'; do
    fresh; prepare_legacy_official; migration_cache "$cached"; sub_build_file() { return 0; }
    sub_start >"$BASE_DIR/output" 2>&1 && fail 'unverified official cache migrated'
    eq "$cached" "$(cat "$(sub_url_file)")" 'unsafe official cache removed/overwritten'
    eq "$cached" "$(get_setting sub_url)" 'unsafe official URL setting changed'
    eq '' "$(get_setting sub_machine '')" 'unsafe official alias persisted'
    [ ! -s "$MOCK_CALLS" ] || fail 'unsafe official migration sent request'; assert_no_secrets "$BASE_DIR/output"
    [ ! -d "$(sub_report_lock_dir)" ] || fail 'migration refusal retained lock'
  done
}
case_migration_cache_conflict() {
  prepare_legacy_official
  local original='https://backend.invalid/download/route?target=SingBox'
  set_setting sub_url 'https://backend.invalid/download/other?target=SingBox'
  reject sub_machine; eq "$original" "$(cat "$(sub_url_file)")" 'conflicting cache rewritten'
  set_setting sub_url "$original"; chmod 644 "$(sub_url_file)"
  reject sub_machine; chmod 600 "$(sub_url_file)"
  mv -- "$(sub_url_file)" "$BASE_DIR/saved-url"; ln -s "$BASE_DIR/saved-url" "$(sub_url_file)"
  reject sub_machine; [ -L "$(sub_url_file)" ] || fail 'migration modified unsafe symlink'
  eq '' "$(get_setting sub_machine '')" 'untrusted cache persisted alias'
}
case_migration_native_opaque() {
  prepare_legacy_official; sub_api=native
  local cached='https://backend.invalid/api/subscription/opaque-NAME-SECRET'
  migration_cache "$cached"
  sub_report_substore >"$BASE_DIR/output" 2>&1 && fail 'native opaque URL guessed an alias'
  eq "$cached" "$(cat "$(sub_url_file)")" 'native opaque cache changed'
  [ ! -s "$MOCK_CALLS" ] || fail 'native ambiguous migration sent request'; assert_no_secrets "$BASE_DIR/output"
  grep -q sub_machine "$BASE_DIR/output" || fail 'native migration does not explain explicit alias requirement'
  sub_machine=route; eq route "$(sub_machine)" 'explicit alias did not take priority'
}
case_migration_snapshot_proof() {
  local variant previous before
  for variant in missing mismatch conflict missing-url copy-race; do
    fresh; prepare_legacy_official; sub_build_file() { return 0; }
    before="$(cat "$(sub_url_file)")"; previous="$(substore_last_uploaded_file route)"
    case "$variant" in
      missing) rm -f -- "$(substore_last_uploaded_file)" ;;
      mismatch) set_setting sub_links_hash 1111111111111111111111111111111111111111111111111111111111111111 ;;
      conflict) printf 'other-owned-snapshot\n' >"$previous"; chmod 600 "$previous" ;;
      missing-url) rm -f -- "$(sub_url_file)"; set_setting sub_url '' ;;
      copy-race) cp() { command cp "$@" || return 1; printf 'unverified-copy\n' >"${!#}"; } ;;
    esac
    reject sub_start
    if [ "$variant" != missing-url ]; then eq "$before" "$(cat "$(sub_url_file)")" 'proof refusal changed old URL'; fi
    eq '' "$(get_setting sub_machine '')" 'unproven old snapshot persisted alias'
    [ ! -s "$MOCK_CALLS" ] || fail 'unproven old snapshot sent request'
    if [ "$variant" = conflict ]; then eq other-owned-snapshot "$(cat "$previous")" 'migration overwrote existing snapshot'; fi
    if [ "$variant" = copy-race ]; then [ ! -e "$previous" ] || fail 'unverified staged snapshot published'; fi
  done
}

case_official_target_mapping() {
  eq 'sing-box' "$(unset -v sub_target; substore_official_target)" 'default target maps to sing-box'
  eq 'mihomo' "$(sub_target=ClashMeta; substore_official_target)" 'ClashMeta maps to mihomo'
  eq '' "$(sub_target=auto; substore_official_target)" 'auto omits target'
  eq 'v2ray' "$(sub_target=v2ray; substore_official_target)" 'lowercase v2ray kept'
  eq 'Weird' "$(sub_target=Weird; substore_official_target)" 'unknown target passes through'
}
CASES=(worker_invalid_receipts worker_manual_receipt worker_rejected_receipt official_target_mapping worker_cached_manual worker_cached_changed official_cached_manual official_cached_changed migration_unsafe_urls migration_cache_conflict migration_native_opaque migration_snapshot_proof https machine_identity machine_identity_concurrent merge_ownership scoped_snapshot schema redaction debug_permissions_retention fallback_live_old fallback_dead_and_reused fallback_contenders flock_contenders lock_failure_cleanup lock_signal_cleanup shared_default_concurrent official_success native_success official_duplicate timeout_no_replay failures_keep_state transaction_redaction native_bad_link worker_redaction)
passed=0; failed=0
for name in "${CASES[@]}"; do
  set +e
  (set -Eeuo pipefail; fresh; "case_$name") >"$TEST_ROOT/$name.log" 2>&1
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then passed=$((passed + 1)); printf 'PASS %s\n' "$name"
  else failed=$((failed + 1)); printf 'FAIL %s (exit %s)\n' "$name" "$rc"; cat "$TEST_ROOT/$name.log"; fi
done
printf '%s cases passed; %s failed\n' "$passed" "$failed"
[ "$failed" = 0 ]

