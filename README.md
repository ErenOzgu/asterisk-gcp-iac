<p align="center">
  <img src="docs/banner.svg" alt="asterisk-gcp-iac: a hardened Asterisk PBX on Google Cloud, built from code" width="100%">
</p>

<p align="center">
  <a href="https://github.com/ErenOzgu/asterisk-gcp-iac/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/ErenOzgu/asterisk-gcp-iac/actions/workflows/ci.yml/badge.svg"></a>
  <img alt="Terraform 1.5+" src="https://img.shields.io/badge/Terraform-1.5%2B-7B42BC?logo=terraform&logoColor=white">
  <img alt="Ansible" src="https://img.shields.io/badge/Ansible-roles-EE0000?logo=ansible&logoColor=white">
  <img alt="Asterisk 18 and 20" src="https://img.shields.io/badge/Asterisk-18%20%C2%B7%2020-F68F1E">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

Terraform builds the Google Cloud side of a small Asterisk PBX: a locked-down network, one shielded VM and a static address. Ansible then configures the machine: Asterisk with PJSIP, a host firewall, fail2ban watching Asterisk's security log, and Prometheus metrics through [asterisk-exporter](https://github.com/ErenOzgu/asterisk-exporter).

It is meant as a sound starting point, not a turnkey call centre. The interesting part is what is *not* open: nothing answers on the internet except SIP from the addresses you list, and nobody logs in with a key file.

<p align="center">
  <img src="docs/architecture.svg" alt="Architecture: a SIP trunk, an administrator and Prometheus reach one VM through VPC firewall rules; nftables protects Asterisk, fail2ban bans through nftables, two exporters publish metrics" width="100%">
</p>

## What you get

| Layer | What it does |
|---|---|
| **VPC and firewall** | A custom network with its own subnet (flow logs on). Every rule is scoped to the PBX's network tag and logs. SIP `udp/5060` and RTP `udp/10000-20000` are open only to ranges you list, SSH only to Google's IAP range, metrics only to your Prometheus. A logging deny-all rule closes the rest. |
| **VM** | Shielded VM (secure boot, vTPM, integrity monitoring), OS Login, project-wide SSH keys blocked, serial console off, no IP forwarding, deletion protection on. Boot disk snapshotted daily, kept for a week; the disk and its snapshots outlive the VM. |
| **Identity** | The VM runs as its own service account **with no roles at all**, so nothing on it can call a Google API. Admins get OS Login, an IAP tunnel and the right to act as that account, as IAM grants. |
| **Host firewall** | `nftables`, default drop, the same source lists as the VPC rules. A second layer: a mistake in one is not an open port. |
| **Asterisk** | PJSIP only (legacy `chan_sip`, IAX, Skinny, MGCP and UniStim are not loaded), strict RTP, AMI on `127.0.0.1`, the security log switched on, extensions generated from variables. |
| **fail2ban** | Reads Asterisk's security log and bans through `nftables`. The SSH jail is off on purpose: every admin login arrives from IAP's addresses, so a few typos would ban everyone. |
| **Monitoring** | `node_exporter` and `asterisk-exporter` (pinned release, checksum verified, systemd-hardened) behind a read-only AMI user. |

## Quick start

You need Terraform 1.5+, `ansible-core` 2.18+, `jq`, and `gcloud` logged in as an owner of the project.

```bash
gcloud services enable compute.googleapis.com iap.googleapis.com oslogin.googleapis.com

# 1. The cloud side
cd terraform
cp terraform.tfvars.example terraform.tfvars   # project_id, sip_source_ranges, admin_members
terraform init
terraform apply

# 2. Let Ansible find the VM (through an IAP tunnel, with your OS Login user)
cd ..
$(cd terraform && terraform output -raw ssh_command)    # first login: creates and registers your key
make inventory

# 3. Passwords for the extensions and the exporter, then configure the machine
cp ansible/group_vars/asterisk/vault.yml.example ansible/group_vars/asterisk/vault.yml
$EDITOR ansible/group_vars/asterisk/vault.yml            # openssl rand -base64 24 for each value
ansible-vault encrypt ansible/group_vars/asterisk/vault.yml
$EDITOR ansible/group_vars/asterisk/main.yml             # firewall_sip_sources, extensions
make deploy

# 4. Optional: run the checks CI runs, on the VM itself
gcloud compute scp --recurse tests <instance>:/tmp/ --zone <zone> --project <project> --tunnel-through-iap
$(cd terraform && terraform output -raw ssh_command) -- "EP101_PASSWORD='<101 password>' sudo -E bash /tmp/tests/verify.sh"
```

Point a softphone at `<external_ip>:5060` with extension `101` and its password, and dial `600` to hear the echo test, or dial `102` once a second phone is registered.

To tear everything down: `terraform apply -var deletion_protection=false`, then `terraform destroy`.

### Settings you will touch

| Where | Variable | Meaning |
|---|---|---|
| `terraform.tfvars` | `sip_source_ranges` | **Required.** Who may reach SIP: your trunk provider's addresses and your own. No default; `0.0.0.0/0` is refused unless `allow_open_sip = true`. |
| | `rtp_source_ranges` | Media sources, if they differ from the SIP ones. |
| | `sip_tls_enabled` | Also open `tcp/5061` to the SIP ranges. Default `false`. |
| | `standby_zone`, `standby_restore_snapshot` | Optional cold standby VM in another zone of the same region. Empty by default. See [Cold standby](#cold-standby). |
| | `monitoring_source_ranges` | Your Prometheus. Empty keeps the metrics ports closed. |
| | `admin_members` | Who may SSH in (`user:you@example.com`). |
| | `machine_type`, `region`, `zone` | Defaults: `e2-small` in `europe-west3`. |
| `group_vars/asterisk/main.yml` | `firewall_sip_sources` | Same list as above, for the host firewall. |
| | `asterisk_tls_enabled`, `asterisk_tls_cert_file`, `asterisk_tls_key_file` | SIP over TLS. Off by default; the certificate and key must already be on the VM. |
| | `asterisk_endpoints` | Extensions: name, password (from the vault) and an optional caller ID. |
| | `monitoring_exporter_version` | Release of asterisk-exporter to install. |

## How it is tested

Everything below runs on every push.

| Job | What it proves |
|---|---|
| **Terraform** | `fmt`, `validate`, then a real `terraform plan` without credentials, which creates nothing. The plan is turned into JSON and checked against **21 promises** ([`check_plan.sh`](terraform/tests/check_plan.sh)): every firewall rule says why it exists, no allow rule open to the world, SSH from the IAP range only, shielded VM, OS Login, no project roles for the service account, snapshots that outlive the VM, and so on. **Fifteen bad or borderline inputs** ([`negative.sh`](terraform/tests/negative.sh)): eleven must be refused with the module's own messages, four acknowledged or harmless ones must still be accepted (one checks that the TLS rule appears with the right port and ranges, one that the standby VM is stopped, in another zone and without a public address). Then `tflint` and Checkov. |
| **Ansible lint** | `ansible-lint` on the *production* profile, `yamllint`, `shellcheck`, a syntax check. |
| **Converge** on Ubuntu 22.04 and 24.04 | The playbook runs against a real Ubuntu VM with systemd (the GitHub runner): real `apt`, real units, real `nftables` and fail2ban. Then [`verify.sh`](tests/verify.sh) checks the result, **and the playbook runs a second time and must report `changed=0`**. |

[`verify.sh`](tests/verify.sh) does not just look at config files. It registers extension 101 with a SIP digest login, checks that a wrong password and an unknown extension are refused, that those refusals show up in Asterisk's security log and match fail2ban's filter, that a ban reaches the packet filter, that the AMI port is bound to localhost only, that the firewall's default is drop, and that the exporter sees the registered phone as up.

**What CI cannot do:** `terraform apply` against a real project (that needs billing and credentials), and run the playbook on a Compute Engine VM. The runner is an Ubuntu VM, not a GCE instance, so GCE-specific behaviour (OS Login, the IAP tunnel itself) is covered by the design and the documentation, not by a test.

## Things the tests caught

These are real bugs the checks found while the roles were written, and why `verify.sh` looks at behaviour instead of config files:

- **fail2ban on Ubuntu 24.04 watched nothing.** Debian's defaults put every jail on the systemd journal, so a jail with a `logpath` was quietly ignoring its log file. The jail looked healthy and even banned addresses by hand. Only a check that the jail lists the security log as its source caught it; the jail now sets `backend = auto`.
- **`sshd -t` needs `/run/sshd`.** On a host where sshd is socket-activated and idle, validating the hardening snippet failed until the directory existed.
- **A resource that does not exist.** `google_compute_disk` has no way to attach a snapshot schedule; it takes its own attachment resource. `terraform validate` said so within a minute.

## Layout

```text
terraform/                 VPC, firewall, VM, service account, snapshots, IAM
  tests/                   plan policy checks, refused-input checks, CI variables
ansible/
  site.yml                 common, firewall, asterisk, fail2ban, monitoring
  roles/                   one role per concern, templates next to the tasks
  group_vars/              your settings (secrets go in vault.yml, never committed)
scripts/make-inventory.sh  Terraform outputs to an IAP-ready Ansible inventory
tests/verify.sh            end-to-end checks on a converged host
```

## Cold standby

Off by default. Set `standby_zone` (another zone of the same region, for example `europe-west3-c`) and `terraform apply`
creates `<name>-standby`: same machine type, its own boot disk, **stopped** (`desired_status = "TERMINATED"`), no public
address, same network tag and service account. While it is stopped you pay for its disk, not for compute. Terraform
refuses a zone equal to `zone` or outside `region`.

By default the disk is a blank Ubuntu image, so after starting it you run the Ansible playbook against it. To start from
your real PBX instead, pick a snapshot (`gcloud compute snapshots list --filter="sourceDisk~<name>-boot"`) and apply
with `-var standby_restore_snapshot=<snapshot-name>`; that replaces the standby disk, so do it when you need it and not
before. Moving over is manual: stop the primary, move the static address to the standby
(`gcloud compute instances delete-access-config` / `add-access-config --access-config-name=external-nat --address=<external_ip>`),
then start the standby. It is a way to get a PBX back in another zone in minutes, not failover; calls in progress are lost.

## Limits

- **One VM, and the standby is cold.** No high availability and no failover address. A snapshot restores the disk; it does not keep calls up. `standby_zone` adds a second VM that stays stopped (see [Cold standby](#cold-standby)); moving to it is a manual, minutes-long step.
- **SIP over UDP by default; TLS is opt-in and you bring the certificate.** Extensions authenticate with digest passwords over UDP, as most trunks do. Set `sip_tls_enabled = true` in Terraform and `asterisk_tls_enabled: true` with `asterisk_tls_cert_file` / `asterisk_tls_key_file` in Ansible to add a `transport-tls` on `tcp/5061` (TLS 1.2 minimum, same source ranges as SIP). The files must already exist on the VM, and the key must be readable by group `asterisk`; nothing here issues or renews certificates, and the client certificate is not verified.
- **Only IP-authenticated trunks, inbound only.** `asterisk_trunks: [{name: provider, match: ["198.51.100.0/24"]}]` adds an endpoint recognised by source address alone (`identify_by = ip`, so a `From` header naming the trunk gets nobody in), whose calls land in `[from-trunk]` and can only ring an extension. Ranges that cover the whole internet are refused, and the addresses must also be in `firewall_sip_sources` and `firewall_rtp_sources`. There is no registration with a provider, no outbound dialling and no number routing: those depend on your provider.
- **Local Terraform state.** For a team, copy [`terraform/backend.tf.example`](terraform/backend.tf.example) to `backend.tf`; it explains how to create the bucket first. CI checks that the example is valid once copied.
- **Debian-family only.** The roles use `apt`, `nftables` and systemd; they are written and tested for Ubuntu 22.04 and 24.04.

## More

[Design notes](docs/design-notes.md) (why it is built this way, what the tests can and cannot prove),
[CHANGELOG](CHANGELOG.md) and [ROADMAP](ROADMAP.md).

## License

MIT, see [LICENSE](LICENSE).
