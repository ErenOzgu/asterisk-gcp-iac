#!/usr/bin/env bash
# Plans that must be refused. Run from the terraform directory after `terraform init`:
#
#   tests/negative.sh
#
# Every case supplies a bad input on top of tests/ci.tfvars and expects the plan
# to fail with the module's own error message, not with something unrelated.
set -uo pipefail

tf="${TERRAFORM:-terraform}"
failed=0

plan() { # plan [terraform plan arguments]
  GOOGLE_OAUTH_ACCESS_TOKEN=plan-only-token "$tf" plan -input=false -lock=false -no-color -var-file=tests/ci.tfvars "$@" 2>&1
}

expect_refused() { # expect_refused "description" "message fragment" [plan arguments]
  local desc="$1" fragment="$2" out
  shift 2
  if out="$(plan "$@")"; then
    echo "[FAIL] $desc: the plan was accepted"
    failed=1
  elif tr -d '│' <<<"$out" | tr '\n' ' ' | tr -s ' ' | grep -qF -- "$fragment"; then # error text wraps across lines
    echo "[PASS] $desc"
  else
    echo "[FAIL] $desc: refused, but not with the expected message"
    echo "$out" | tail -15
    failed=1
  fi
}

expect_accepted() { # expect_accepted "description" [plan arguments]
  local desc="$1" out
  shift
  if out="$(plan "$@")"; then
    echo "[PASS] $desc"
  else
    echo "[FAIL] $desc"
    echo "$out" | tail -15
    failed=1
  fi
}

expect_accepted_without_rule() { # expect_accepted_without_rule "description" "rule name suffix" [plan arguments]
  local desc="$1" suffix="$2" out tfplan
  shift 2
  tfplan="$(mktemp)"
  if ! out="$(plan -out="$tfplan" "$@")"; then
    echo "[FAIL] $desc"
    echo "$out" | tail -15
    failed=1
  # The SIP rule must still be there, so a plan with no rules at all cannot pass by accident.
  elif "$tf" show -json "$tfplan" | jq -e --arg s "$suffix" '
      [.resource_changes[] | select(.type == "google_compute_firewall") | .change.after.name] as $names
      | ($names | map(select(endswith("-allow-sip"))) | length == 1)
        and ($names | map(select(endswith($s))) | length == 0)' >/dev/null; then
    echo "[PASS] $desc"
  else
    echo "[FAIL] $desc: the plan was accepted, but it still has a rule ending in $suffix"
    failed=1
  fi
  rm -f "$tfplan"
}

expect_with_rule() { # expect_with_rule "description" "rule name suffix" "protocol/port" [plan arguments]
  local desc="$1" suffix="$2" want="$3" out tfplan
  shift 3
  tfplan="$(mktemp)"
  if ! out="$(plan -out="$tfplan" "$@")"; then
    echo "[FAIL] $desc"
    echo "$out" | tail -15
    failed=1
  elif "$tf" show -json "$tfplan" | jq -e --arg s "$suffix" --arg want "$want" '
      [.resource_changes[] | select(.type == "google_compute_firewall") | .change.after
        | select(.name | endswith($s))] as $r
      | ($r | length == 1)
        and ($r[0].allow | map(.protocol + "/" + (.ports | join(","))) == [$want])
        and ($r[0].source_ranges | sort) == ["198.51.100.0/24", "203.0.113.10/32"]' >/dev/null; then
    echo "[PASS] $desc"
  else
    echo "[FAIL] $desc: the plan has no single $suffix rule for $want from the SIP ranges"
    failed=1
  fi
  rm -f "$tfplan"
}

expect_standby() { # expect_standby "description" [plan arguments]: a stopped, address-less VM in another zone
  local desc="$1" out tfplan
  shift
  tfplan="$(mktemp)"
  if ! out="$(plan -out="$tfplan" "$@")"; then
    echo "[FAIL] $desc"
    echo "$out" | tail -15
    failed=1
  elif "$tf" show -json "$tfplan" | jq -e '
      [.resource_changes[] | select(.type == "google_compute_instance") | .change.after] as $vms
      | [$vms[] | select(.name | endswith("-standby"))] as $s
      | [$vms[] | select(.name | endswith("-standby") | not)] as $p
      | ($s | length == 1) and ($p | length == 1)
        and ($s[0].desired_status == "TERMINATED")
        and ($s[0].zone != $p[0].zone)
        and (($s[0].network_interface[0].access_config // []) | length == 0)
        and ([.resource_changes[] | select(.type == "google_compute_address")] | length == 1)' >/dev/null; then
    echo "[PASS] $desc"
  else
    echo "[FAIL] $desc: the plan has no single stopped standby VM without a public address in another zone"
    failed=1
  fi
  rm -f "$tfplan"
}

expect_refused "SIP open to the internet" "exposes SIP to the whole internet" -var 'sip_source_ranges=["0.0.0.0/0"]'
expect_accepted "SIP open to the internet when acknowledged" -var 'sip_source_ranges=["0.0.0.0/0"]' -var allow_open_sip=true
expect_refused "RTP open to the internet" "exposes the media ports to the whole internet" -var 'rtp_source_ranges=["0.0.0.0/0"]'
expect_refused "SSH open to the internet" "SSH is meant to be reached through IAP" -var 'ssh_source_ranges=["0.0.0.0/0"]'
expect_refused "no SIP sources at all" "sip_source_ranges needs at least one" -var 'sip_source_ranges=[]'
expect_refused "a malformed CIDR range" "sip_source_ranges needs at least one valid" -var 'sip_source_ranges=["198.51.100.300/24"]'
expect_refused "an admin without a member prefix" "must start with user:, group: or serviceAccount:" -var 'admin_members=["admin@example.com"]'
expect_refused "a bad project ID" "valid GCP project ID" -var 'project_id=My_Project'
expect_accepted_without_rule "the monitoring rule disappears when no ranges are given" "-allow-metrics" -var 'monitoring_source_ranges=[]'
expect_with_rule "SIP over TLS opens tcp/5061 to the SIP ranges when asked" "-allow-sip-tls" "tcp/5061" -var sip_tls_enabled=true
expect_refused "SIP over TLS open to the internet" "exposes SIP over TLS to the whole internet" -var sip_tls_enabled=true -var 'sip_source_ranges=["0.0.0.0/0"]'
expect_standby "standby_zone adds a stopped VM without a public address in that zone" -var standby_zone=europe-west3-c
expect_refused "standby in the same zone as the PBX" "standby_zone must be a different zone" -var standby_zone=europe-west3-b
expect_refused "standby in another region" "standby_zone must be a different zone" -var standby_zone=europe-west1-b
expect_refused "a malformed standby zone" "standby_zone must be empty or look like" -var standby_zone=somewhere

exit "$failed"
