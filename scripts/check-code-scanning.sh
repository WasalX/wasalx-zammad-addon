#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

read_paginated_github_api() (
  local endpoint=$1 diagnostics response attempt status
  local http_error='^gh: (.* \()?HTTP'
  local network_error='deadline exceeded|timed out|connection (reset|refused|aborted|closed)|no such host|network (error|is unreachable)|temporary failure|: EOF$|unexpected EOF|broken pipe|server misbehaving|GOAWAY|TLS handshake'
  diagnostics=$(mktemp) || return
  trap 'rm -f -- "$diagnostics"' EXIT

  for attempt in 1 2 3; do
    if response=$(timeout --kill-after=1s 20s gh api --paginate --slurp "$endpoint" 2>"$diagnostics"); then
      printf '%s\n' "$response"
      return
    else
      status=$?
    fi
    if ((attempt == 3)); then break; fi
    if grep -Eq "$http_error 4[0-9]{2}\)?$" "$diagnostics"; then break; fi
    if ((status != 124 && status != 137)) &&
      ! grep -Eiq "$http_error 5[0-9]{2}\)?$|$network_error" "$diagnostics"; then
      break
    fi
    sleep "$attempt" || return
  done
  return 1
)

require_clean_code_scanning() {
  local response blockers count
  if [[ -z "${GITHUB_REPOSITORY:-}" ]]; then
    echo '::error::GITHUB_REPOSITORY is required to read code-scanning alerts' >&2
    return 1
  fi
  local endpoint="repos/$GITHUB_REPOSITORY/code-scanning/alerts?state=open&per_page=100"
  response=$(read_paginated_github_api "$endpoint") || {
    echo '::error::Could not read open code-scanning alerts' >&2
    return 1
  }

  blockers=$(jq -ces '
    def valid_alert:
      (.number | type == "number" and isfinite and . > 0 and . == floor)
      and (.rule.id | type == "string" and length > 0)
      and (.rule.security_severity_level | . == null or type == "string")
      and (.rule.severity | . == null or type == "string");
    if length != 1 or (.[0] | type != "array" or length == 0 or any(.[]; type != "array"))
      then error("Invalid alert pages") else .[0] | add end
    | if all(.[]; valid_alert) then . else error("Invalid alert metadata") end
    | map({number, rule: .rule.id, severity: [
          (.rule.security_severity_level // "" | ascii_downcase | select(IN("high", "critical"))),
          (.rule.severity // "" | ascii_downcase | select(. == "error"))
        ]} | select(.severity | length > 0))
  ' <<<"$response" 2>/dev/null) || {
    echo '::error::Invalid code-scanning alert response' >&2
    return 1
  }
  count=$(jq -er 'length' <<<"$blockers") || return
  printf '%s open blocking code-scanning alerts.\n' "$count"
  if ((count > 0)); then
    jq -c '.[]' <<<"$blockers"
    return 1
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  require_clean_code_scanning
fi
