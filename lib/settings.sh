#!/usr/bin/env bash
set -eEuo pipefail

umask 077

# Global environment settings have one persistence/default schema. Node credentials
# and generated state (for example clash_api_secret) belong to their owning module.
settings_schema() {
  jq -n '
    ["go_gc", "net_tune", "mem_high_mb", "mem_max_mb", "server_ip", "direct_host",
     "reality_private", "reality_public", "debug_flag", "socks5_wl_flag", "socks5_ips",
     "sn_version", "ip_version", "log_level", "tcp_fast_open", "tcp_keep_alive_interval",
     "clash_api", "clash_api_port", "net_tune_buffer_mb", "net_tune_mtu",
     "net_tune_fq_quantum", "net_tune_fq_initial_quantum", "net_tune_tcp_limit_output_bytes",
     "bbr_profile", "sub_machine_id", "sub_allow_http_loopback", "sub_shared_write",
     "sub_debug_raw", "sub_debug_retention_hours", "tuic_zero_rtt"] | map({key: ., value: {default: ""}}) | from_entries
    | .dns_servers = {default: "https://1.1.1.1/dns-query,https://dns.google/dns-query"}
    | .ot_quic_window = {default: "auto"}'
}

settings_persisted_keys() {
  settings_schema | jq -r 'keys[]'
}

get_setting() {
  local key="$1" default="${2:-}" value=""
  if [ -r "${SETTING_FILE}" ]; then
    # A sentinel preserves trailing control bytes for strict DNS validation.
    value="$(jq -jr --arg key "$key" 'if .[$key] == null then empty else .[$key] | tostring end' "${SETTING_FILE}" 2>/dev/null && printf '.')" || value="."
    value="${value%.}"
  fi
  case "$key" in
  dns_servers | bbr_profile | ot_quic_window) settings_validate_value "$key" "${value:-${default}}" || return 1 ;;
  esac
  printf '%s' "${value:-${default}}"
}

env_var() {
  local __env_key="$1"
  local __env_value="${!__env_key:-}"
  __env_value="${__env_value//[[:cntrl:]]/}"
  while [[ "${__env_value}" == [[:space:]]* ]]; do __env_value="${__env_value#?}"; done
  while [[ "${__env_value}" == *[[:space:]] ]]; do __env_value="${__env_value%?}"; done
  printf '%s' "${__env_value}"
}

# Nonempty environment > persisted state > explicit or schema default. Reserved
# local prefixes prevent bash dynamic-scope shadowing of environment key names.
manager_env_or_setting() {
  local __setting_key="$1" __setting_default="${2:-}" __setting_value
  if [ "$#" -lt 2 ]; then
    __setting_default="$(settings_schema | jq -r --arg key "$__setting_key" '.[$key].default // ""')" || return 1
  fi
  case "$__setting_key" in
  dns_servers | bbr_profile | ot_quic_window)
    # Never sanitize malformed bytes into a valid setting.
    __setting_value="${!__setting_key:-}"
    if [ -n "$__setting_value" ]; then
      settings_validate_value "$__setting_key" "$__setting_value" || return 1
    fi
    ;;
  *) __setting_value="$(env_var "$__setting_key")" ;;
  esac
  if [ -n "$__setting_value" ]; then
    printf '%s' "$__setting_value"
  else
    get_setting "$__setting_key" "$__setting_default"
  fi
}

# The pinned core treats path as a decoded URL path, not a request URI. Query
# strings and escaped slashes would change meaning, so reject them explicitly.
# Credentials, fragments, empty list entries and whitespace also fail.
settings_dns_servers_json() {
  jq -cen --arg value "$1" '
    def ipv4:
      test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$") and
      (split(".") | all(.[]; (tonumber <= 255) and (test("^0[0-9]") | not)));
    def ipv6:
      split("::") as $halves |
      (test("^[0-9A-Fa-f:]+$") and contains(":")) and
      ($halves | length <= 2) and
      (if ($halves | length) == 1 then
         (split(":") | length == 8 and all(.[]; test("^[0-9A-Fa-f]{1,4}$")))
       else
         ($halves | map(if . == "" then [] else split(":") end) | add) as $parts |
         ($parts | all(.[]; test("^[0-9A-Fa-f]{1,4}$"))) and ($parts | length < 8)
       end);
    def dns_host:
      length <= 253 and
      (rtrimstr(".") | split(".") | all(.[]; length <= 63 and test("^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$"))) and
      (test("^[0-9.]+$") | not);
    def parse:
      if test("[\\x00-\\x20\\x7f]") or (test("^(https|h3|tls|quic|tcp|udp)://[^/?#]+[^#]*$") | not)
      then error("invalid DNS transport URL") else . end |
      capture("^(?<type>https|h3|tls|quic|tcp|udp)://(?<authority>[^/?#]+)(?<suffix>[^#]*)$") as $url |
      ($url.authority |
        if startswith("[") then
          if test("^\\[[^\\]]+\\](?::[0-9]+)?$") then
            capture("^\\[(?<host>[^\\]]+)\\](?::(?<port>[0-9]+))?$") |
            if (.host | ipv6) then . else error("invalid IPv6 DNS host") end
          else error("invalid bracketed DNS authority") end
        else
          if test("^[A-Za-z0-9.-]+(?::[0-9]+)?$") then
            capture("^(?<host>[^:]+)(?::(?<port>[0-9]+))?$") |
            if (.host | ipv4 or dns_host) then . else error("invalid DNS host") end
          else error("invalid DNS authority") end
        end) as $address |
      (if $address.port == null then null else ($address.port | tonumber) end) as $port |
      if $port != null and ($port < 1 or $port > 65535) then error("invalid DNS port") else . end |
      if ($url.suffix | contains("?")) then error("DNS URL query is unsupported by sing-box 1.14.0") else . end |
      if ($url.suffix | test("%2[fF]")) then error("escaped DNS path slash is unsupported by sing-box 1.14.0") else . end |
      if ($url.suffix | test("%(?![0-9A-Fa-f]{2})")) then error("invalid URL escape") else . end |
      if ($url.type != "https" and $url.type != "h3") and $url.suffix != "" then error("path/query is only supported for HTTPS/H3 DNS") else . end |
      {type: $url.type, server: $address.host}
      + (if $port == null then {} else {server_port: $port} end)
      + (if $url.type == "https" or $url.type == "h3" then
           {path: (if $url.suffix == "" then "/dns-query" else $url.suffix end)}
         else {} end)
      + (if ($address.host | ipv4 or ipv6) then {} else {domain_resolver: "bootstrap"} end);
    $value | split(",") | map(parse)'
}

settings_validate_value() {
  case "$1" in
  dns_servers)
    case "${2,,}" in off | none | 0 | false | disabled) return 0 ;; esac
    settings_dns_servers_json "$2" >/dev/null 2>&1 || {
      print_err "dns_servers 无效：仅支持合法 HTTPS/H3/TLS/QUIC/TCP/UDP URL（禁止凭据、query、fragment、%2F 和空项）。"
      return 1
    }
    ;;
  bbr_profile)
    case "$2" in "" | aggressive | standard | conservative) return 0 ;; esac
    print_err "bbr_profile 无效：应为 aggressive、standard 或 conservative。"
    return 1
    ;;
  ot_quic_window)
    case "$2" in "" | auto | default | high) return 0 ;; esac
    print_err "ot_quic_window 无效：应为 auto、default 或 high。"
    return 1
    ;;
  esac
}

# Validate the complete change set before one atomic write. Empty env keeps stored
# state; explicit off/none disables DNS. Passing keys limits a render-only save.
settings_persist_environment() {
  local __persist_key __persist_value __persist_patch='{}'
  local -a __persist_keys=()
  if [ "$#" -gt 0 ]; then
    __persist_keys=("$@")
  else
    mapfile -t __persist_keys < <(settings_persisted_keys)
  fi
  for __persist_key in "${__persist_keys[@]}"; do
    case "$__persist_key" in
    dns_servers | bbr_profile | ot_quic_window) __persist_value="${!__persist_key:-}" ;;
    *) __persist_value="$(env_var "$__persist_key")" ;;
    esac
    [ -n "$__persist_value" ] || continue
    settings_validate_value "$__persist_key" "$__persist_value" || return 1
    __persist_patch="$(jq -cn --argjson patch "$__persist_patch" --arg key "$__persist_key" --arg value "$__persist_value" '$patch + {($key): $value}')" || return 1
  done
  [ "$__persist_patch" != '{}' ] || return 0
  init_storage
  # shellcheck disable=SC2016
  json_update "${SETTING_FILE}" --argjson patch "$__persist_patch" '. + $patch'
}

set_setting() {
  local key="$1" value="$2"
  settings_validate_value "$key" "$value" || return 1
  init_storage
  # shellcheck disable=SC2016
  json_update "${SETTING_FILE}" --arg key "$key" --arg value "$value" '.[$key] = $value'
}
