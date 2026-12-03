# SRE agents on Kubernetes with Teleport Beams: free to investigate, approved to change

[HolmesGPT](https://github.com/HolmesGPT/holmesgpt), an open source SRE
agent, runs in a [Teleport Beam](https://www.beams.run/docs/), a short-lived
sandbox VM with its own Teleport identity. It can read every Kubernetes
cluster you enroll and change nothing until a person approves one specific
request. Every call it makes goes through Teleport, which decides which tools
it may use and records each call with its arguments. The calls reach the
Kubernetes API as the Beam's own identity, not as a shared service account.

Everything is standard parts: Teleport roles, Access Requests and MCP access,
the upstream [kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server),
Kubernetes RBAC, and HolmesGPT configuration. There is no custom code.

## How it works

1. **One path to each cluster.** The Helm chart `cluster/sre-mcp` runs
   kubernetes-mcp-server in the cluster, and Teleport serves it as the MCP
   app `sre-mcp-<cluster>`. (MCP, the Model Context Protocol, is how agents
   call tools.) HolmesGPT's own Kubernetes and shell tools are off; its only
   route to a cluster is `tsh mcp connect sre-mcp-<cluster>`.
2. **Reads are standing.** The role `sre-agent` allows ten read tools: pods,
   events, logs and resources. Teleport hides every other tool.
3. **Writes need an approved request.** After diagnosing a problem, the agent
   files a Teleport Access Request for the role `sre-agent-write` on that one
   cluster's app. The reason lists every change: the field, the old value and
   the new value. A person approves or denies it, in the Web UI, an access
   plugin such as Slack, or `tsh`. An approval lasts at most 15 minutes.
4. **Every call runs as the caller.** Teleport adds a token for the caller to
   each request (`Authorization: Bearer {{internal.id_token}}`, valid for at
   most 10 minutes). kubernetes-mcp-server passes it on to the Kubernetes
   API, which trusts Teleport as an OIDC issuer and sees the user
   `teleport-oidc:bot-beam-<id>` in the groups `teleport-oidc:<role>`.
5. **Kubernetes enforces the same limits.** The group
   `teleport-oidc:sre-agent` is bound to the built-in `view` ClusterRole,
   which cannot read Secrets. The group `teleport-oidc:sre-agent-write` may
   update and scale workloads and delete pods, only in the namespaces you
   list, and the token carries it only while a request is approved. The
   server's own ServiceAccount has no permissions, and a call without a token
   gets 401.

| Who | Can read | Can change |
|---|---|---|
| A Beam holding `sre-agent` | workloads, events and logs in every enrolled cluster, not Secrets | nothing |
| The same Beam with an approved `sre-agent-write` | the same | workloads in the listed namespaces of one cluster, for up to 15 minutes |
| Anything that reaches the MCP server without Teleport | nothing | nothing |

The [Beams Kubernetes guide](https://www.beams.run/docs/mcp/k8s-clusters/)
runs kubernetes-mcp-server inside the Beam instead. There, Teleport sees the
Kubernetes API calls but not the tool calls. Serving it from the cluster as
an MCP app is what lets Teleport filter and record each tool call.

## Requirements

- A Teleport cluster with Beams, version 19 or later. `tsh` and `tctl`
  signed in as a user who can create roles, apps, join tokens and phases.
- Each Kubernetes cluster: admin `kubectl` access, Helm 3, and the ability to
  configure its API server (step 2a).

## Install

Run everything from a clone of this repository.

### 1. Create the roles

```bash
tctl create -f teleport/roles.yaml
```

| Role | Give it to |
|---|---|
| `sre-agent` | everyone who starts agent Beams: you can give a Beam only roles you hold |
| `sre-agent-approver` | the people who approve changes |
| `sre-agent-write` | nobody: only an approved request grants it |

To add a role to a local user and keep their other roles:

```bash
me=$(tsh status --format=json | jq -r .active.username)
roles=$(tctl get "users/$me" --format=json | jq -r '.[0].spec.roles | join(",")')
tctl users update "$me" --set-roles="$roles,sre-agent"
```

With SSO, map the roles in your identity provider instead. Then sign out and
in again, so your certificate carries the new role:

```bash
tsh logout && tsh login --proxy=<teleport.example.com>
```

### 2. Enroll each Kubernetes cluster

Choose a short name for the cluster, for example its name in `tsh kube ls`,
and use it for `<cluster>` below. Run these with `kubectl` and `helm` pointed
at the cluster.

**a. Make the API server trust Teleport.** Follow
[docs/kubernetes-trust.md](docs/kubernetes-trust.md) for your platform. You
need your proxy address and this cluster's app URI,
`mcp+http://sre-mcp-<cluster>.sre-mcp.svc.cluster.local:8080/mcp`. This is a
one-time setting.

**b. Create the namespaces the agent may fix, and install the MCP server.**
For the demo, use the six demo namespaces and `demo/values.yaml`. For your
own workloads, create your namespaces and pass
`--set 'remediateNamespaces={payments,checkout}'` instead.

```bash
kubectl apply -f demo/scenarios/00-namespaces.yaml
helm upgrade --install sre-mcp cluster/sre-mcp \
  --namespace sre-mcp --create-namespace \
  --set cluster=<cluster> \
  --set teleportProxy=<teleport.example.com> \
  -f demo/values.yaml
```

**c. Run a Teleport Application Service in the cluster.** The app's address
is in-cluster DNS, so the service that proxies it must run in the cluster. It
needs no Kubernetes permissions.

```bash
helm repo add teleport https://charts.releases.teleport.dev && helm repo update
token=$(tctl tokens add --type=app --ttl=15m --format=text)
helm install teleport-sre-agent teleport/teleport-kube-agent --version 19.0.1 \
  --namespace teleport-sre-agent --create-namespace \
  --set roles=app \
  --set proxyAddr=<teleport.example.com>:443 \
  --set authToken="$token" \
  --set 'appResources[0].labels.mcp-cluster=<cluster>'
```

The token is used once to join and expires after 15 minutes; the service
keeps its identity in the cluster afterwards.

**d. Register the app and check it.**

```bash
sed s/KUBE_CLUSTER/<cluster>/g cluster/mcp-app.yaml | tctl create
tsh mcp ls
```

`sre-mcp-<cluster>` is listed. Its Allowed Tools column shows your own
roles' tools, not the agent's.

### 3. Build the Beam image

List your clusters in `agent/config.yaml`: one entry under `mcp_servers` per
cluster, named `<cluster>`, connecting to `sre-mcp-<cluster>`. Then build the
image, a Beams phase in two layers:

```bash
tsh phase apply -f beams/sre-agent.yaml
```

`sre-agent-tools` installs HolmesGPT on the default Beams image;
`sre-agent` copies in `agent/`. Re-run the command whenever you change a file
in `agent/`; only the second layer rebuilds.

## Run an investigation

Start a Beam that holds only `sre-agent`. The command opens a shell in it:

```bash
tsh beams add --phase=sre-agent --roles=sre-agent --no-share-connected-accounts
```

In the Beam:

1. **Investigate.** HolmesGPT reads the cluster, works out the root cause,
   files one access request listing the exact changes, and stops. Name the
   cluster and the namespace:

   ```bash
   holmes ask -n --refresh-toolsets "Find and fix what is broken in namespace demo-oomkill on cluster <cluster>."
   ```

   It ends with the request ID.

2. **Approve.** The reviewer opens the request in the Web UI under Access
   Requests, reads the reason, and approves or denies it. Or, on their own
   machine:

   ```bash
   tsh request show <request ID>
   tsh request review --approve --reason="<why>" <request ID>
   ```

3. **Save the approved request, then use it.** Save it first: while the Beam
   uses a request, Teleport does not let it read requests. Do this within
   15 minutes of step 1; the approval window starts when the request is
   created.

   ```bash
   tsh request show <request ID> > request.txt
   tsh login --request-id=<request ID>
   ```

4. **Apply.** HolmesGPT makes exactly the calls the reason lists, then checks
   that the workload is healthy.

   ```bash
   holmes ask -n --refresh-toolsets --file request.txt "This access request was approved. Apply it."
   ```

5. **Return to read-only.** `tsh login` gives the Beam a fresh certificate;
   without it, `tsh` stops working when the request expires.

   ```bash
   tsh request drop
   tsh login
   ```

Repeat from step 1 for the next problem. When you are done, `exit` and remove
the Beam with `tsh beams rm <beam>`.

## Demo scenarios

Each demo namespace holds one common failure. Break them all at once:

```bash
kubectl apply -f demo/scenarios/
```

| Namespace | What you see | Root cause | The fix the agent requests |
|---|---|---|---|
| `demo-oomkill` | CrashLoopBackOff, OOMKilled | the container needs 200 MiB, its limit is 128Mi | raise the memory limit |
| `demo-image-pull` | ImagePullBackOff | the image tag does not exist | set a valid tag |
| `demo-disk-full` | CrashLoopBackOff, "No space left on device" in the log | writes a 64 MiB index to a cache volume capped at 16Mi | raise the volume's `sizeLimit` |
| `demo-bad-config` | CreateContainerConfigError | refers to ConfigMap `app-confg`; the real one is `app-config` | correct the reference |
| `demo-readiness` | Running but 0/1 Ready; the Service has no endpoints | the readiness probe checks port 8080, nginx listens on 80 | point the probe at port 80 |
| `demo-pending` | Pending, FailedScheduling: Insufficient cpu | requests 64 CPUs | lower the CPU request |

**Break one again** after the agent fixed it, to show it as many times as you
like. Applying the file restores the broken spec:

```bash
kubectl apply -f demo/scenarios/oomkill.yaml
```

Remove the demo with `kubectl delete -f demo/scenarios/`.

<!-- RESULTS -->

## Where to see what the agent did

| What | Where |
|---|---|
| Every tool call, its arguments, and whether it was allowed | Web UI: Audit Log, MCP events |
| Each request, its reason, and who reviewed it | Web UI: Access Requests, and the Audit Log |
| A summary of the session, with anything risky flagged | Web UI: Audit, Session Recordings ([Agentic Session Summaries](https://www.beams.run/docs/security/agentic-session-summaries/)) |
| Each Kubernetes API call | the cluster's API audit log, if enabled, as `teleport-oidc:bot-beam-<id>` |

## Operating it

- **Add a cluster:** steps 2a–2d for it, an entry in `agent/config.yaml`,
  then `tsh phase apply -f beams/sre-agent.yaml`. New Beams get it.
- **Change which namespaces the agent may fix:** create the namespaces, then
  re-run the `helm upgrade` from step 2b with the new list.
- **Stop an agent now:** `tctl lock --user=bot-beam-<id>` blocks the Beam's
  identity everywhere, mid-session. `tsh beams rm <beam>` deletes it.
- **Tell approvers about requests:** Teleport shows pending requests in the
  Web UI; for Slack, Microsoft Teams, PagerDuty and others, add an
  [access request plugin](https://goteleport.com/docs/identity-governance/access-request-plugins/).
- **Model and cost:** `agent/model_list.yaml` sets the model,
  `claude-sonnet-5` through the Beams LLM Gateway. See
  [LLM budgets](https://www.beams.run/docs/llm/budgets/) for usage limits.
- **Upgrade:** the pins are the kubernetes-mcp-server image in
  `cluster/sre-mcp/values.yaml`, HolmesGPT in `beams/sre-agent.yaml`, and the
  Application Service chart in step 2c. Change one, re-run its step.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `invalid access request "<id>"` from `tsh login --request-id` | the request expired, 15 minutes after it was created. Start again from step 1. |
| `ERROR: Active profile expired.` in the Beam | a dropped or expired request left `tsh` on its certificate. Run `tsh login`. |
| HolmesGPT says the write tools are missing | the request is not approved, or step 3 was skipped. Check with the reviewer, then run step 3. |
| `'dict' object has no attribute 'builtin_allowlist'` | a HolmesGPT 0.49.0 bug; add `--refresh-toolsets` to `holmes ask`. |
| A tool call fails with 401 | the API server does not accept the token: check step 2a, and that the Application Service is v19. |
| A tool call fails with 403 naming `teleport-oidc:bot-beam-<id>` | Kubernetes RBAC refused it: a namespace not in `remediateNamespaces`, or a Secret. |
| `sre-mcp-<cluster>` missing from `tsh mcp ls` | no Application Service serves it: check the `teleport-sre-agent` pod in step 2c and its `mcp-cluster` label. |

## Uninstall

1. Remove the agent Beams and the image:

   ```bash
   tsh beams ls
   tsh beams rm <beam>
   tsh phase rm sre-agent
   tsh phase rm sre-agent-tools
   ```

2. For each cluster:

   ```bash
   tctl rm app/sre-mcp-<cluster>
   helm uninstall teleport-sre-agent -n teleport-sre-agent
   helm uninstall sre-mcp -n sre-mcp
   kubectl delete namespace sre-mcp teleport-sre-agent
   kubectl delete -f demo/scenarios/
   ```

   Then undo the API server setting from step 2a.

3. Take the roles off every user that holds them, sign out and in again,
   then delete the roles. A role that is still on your own certificate
   cannot be deleted cleanly.

   ```bash
   tctl rm role/sre-agent-write
   tctl rm role/sre-agent-approver
   tctl rm role/sre-agent
   ```

## Limits

- An approval grants the three write tools on one cluster's app for up to
  15 minutes, not one specific call. The skill tells HolmesGPT to make only
  the calls in the reason, and the audit log shows exactly which calls it
  made.
- The write group may update and scale Deployments, StatefulSets and
  DaemonSets and delete Pods. It cannot read Secrets, change ConfigMaps or
  RBAC, or create anything. Edit `cluster/sre-mcp/templates/rbac.yaml` to
  allow more.
- HolmesGPT's shell can run only `tsh request search` and
  `tsh request create`. What it can request is limited by Teleport, not by
  the shell: `sre-agent` can request only `sre-agent-write`.

## Layout

| Path | Contents |
|---|---|
| `teleport/roles.yaml` | Roles `sre-agent`, `sre-agent-write`, `sre-agent-approver` |
| `cluster/sre-mcp/` | Helm chart: kubernetes-mcp-server and the Kubernetes RBAC for both groups |
| `cluster/mcp-app.yaml` | The Teleport MCP app for one cluster, with the token header |
| `cluster/apiserver/authentication-config.yaml` | API server configuration for self-managed clusters |
| `docs/kubernetes-trust.md` | Trusting Teleport's tokens on self-managed clusters, EKS, AKS and GKE |
| `beams/sre-agent.yaml` | The Beams phase: HolmesGPT and `agent/` |
| `agent/config.yaml` | HolmesGPT: one MCP server per cluster, the shell allow-list, toolsets off |
| `agent/model_list.yaml` | The model, through the Beams LLM Gateway |
| `agent/skills/teleport-change-request/SKILL.md` | How the agent requests a change and applies an approved one |
| `agent/holmesgpt.sh` | Raises HolmesGPT's per-command memory cap so `tsh` can run |
| `demo/scenarios/` | The demo namespaces and six broken workloads, one file each |
| `demo/values.yaml` | Chart values that open the demo namespaces to approved changes |
