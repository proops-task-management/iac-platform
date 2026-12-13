# module: compute-k3s

2× amd64 (x86_64) EC2 (`k3s-server` t3.large + `k3s-agent` t3.medium, ADR-021), the node **IAM instance profile**, and the
**nightly auto-stop** scheduler. Management is **SSM-only — no SSH, no key pairs**. k3s is
installed by **Ansible (D10)**; `user_data` only installs python3, enables `amazon-ssm-agent`,
and sets the hostname (IRD-014/IRD-016).

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name_prefix` | string | — | e.g. `proops-taskmgmt-dev`. |
| `region_code` | string | `apse1` | Region segment of the 6-part name. |
| `subnet_id` | string | — | Both nodes, same AZ (flannel). |
| `security_group_id` | string | — | From the network module. |
| `server_instance_type` | string | `t3.large` | Server node, amd64 (x86_64), 2 vCPU / 8 GiB. The control plane alone holds ~2 GiB (ADR-021, TSG-041). Validated: Graviton types are rejected (ADR-011/ADR-015). |
| `agent_instance_type` | string | `t3.medium` | Agent node, amd64 (x86_64), 2 vCPU / 4 GiB (ADR-021). Same validation. |
| `ami_id` | string | `null` | `null` → latest AL2023 x86_64 (`al2023-ami-2023.*`). |
| `root_volume_gb` | number | `20` | gp3, encrypted. |
| `ssm_param_arn_prefix` | string | `null` | `null` → `/proops/*` this account/region. |
| `imds_hop_limit` | number | `1` | IMDSv2 PUT hop limit; 1 so no pod-network pod reaches the node role. The ESO controller runs on the host network (ADR-018 amendment, MIN-86). Do not raise to 2 (TSG-040). |
| `ssm_transfer_bucket_arn` | string | — | Plan-artifacts bucket ARN; node role gets scoped `s3:*` for the `aws_ssm` Ansible file transfer (P0-5). |
| `enable_auto_stop` | bool | `true` | Nightly EC2 stop scheduler. |
| `stop_cron_expression` | string | `cron(0 16 * * ? *)` | 16:00 UTC = 23:00 ICT. |
| `stop_timezone` | string | `UTC` | Timezone for the cron. |

## Outputs

`server_instance_id`, `agent_instance_id`, `server_public_ip`, `server_private_ip`,
`agent_public_ip`, `node_role_arn`, `node_role_name`, `ami_id`.

## Node IAM (ESO node-IAM auth, IRD-019)

- `AmazonSSMManagedInstanceCore` (Session Manager, agent).
- Inline: `ssm:GetParameter*` on `/proops/*` + `kms:Decrypt` — so ESO reads secrets using the
  node role, no stored credentials.

## Security notes

- **IMDSv2 required** (`http_tokens = "required"`) — blocks SSRF-to-credentials.
- **IMDS hop limit 1** (`imds_hop_limit`, default 1; ADR-018 amendment, MIN-86).
  - **Why 1:** a pod is one CNI hop further from IMDS than the node. With hop limit 1, the
    IMDSv2 token reply never reaches any pod network namespace, from the pod's first packet.
  - **How ESO still works:** ESO authenticates with the node role (IRD-019), so its
    **controller** runs on the host network (`deploy` `infra/external-secrets`), 0 hops away.
  - **Why not 2:** the earlier design was hop limit 2 plus a `deny-imds` NetworkPolicy, and it
    lost a race. kube-router programs NetworkPolicy *after* a pod starts, so a brand-new pod in
    `dev` read the node role at t=0 (TSG-040). `deny-imds` stays as defence in depth.
  - **Not yet solved:** the D15 backup CronJob (IRD-018) also needs AWS credentials from a pod.
    That design is open in MIN-19.
- **No SSH ingress** (see network module) and no key pair set.
- Nightly auto-stop role can only `ec2:StopInstances` on **these two instances** (ARN-scoped).
