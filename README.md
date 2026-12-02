# SRE agents on Kubernetes with Teleport: free to investigate, approved to change

An SRE agent (HolmesGPT, OpenSRE, or any agent that speaks the Model Context
Protocol) can read every cluster it is pointed at, but can change nothing
until a human approves a specific request. The approved change then reaches
the Kubernetes API as the agent itself, not as a shared service account, so
both Teleport's audit log and the Kubernetes audit log name who made it.

Everything here is standard components: Teleport roles and Access Requests,
the upstream [kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server),
and Kubernetes RBAC. There is no custom code.

## How it works

1. **Reads go through Teleport Kubernetes access.** The role `sre-agent` gives
   `get`, `list` and `watch` on every resource in every cluster labelled
   `sre-agent: enabled`, through the built-in `view` ClusterRole. Each call is
   recorded as a `kube.request` event.
2. **Writes go through one MCP server per cluster.** The chart in
   `cluster/sre-mcp` runs kubernetes-mcp-server with four tools:
   `resources_get`, `resources_create_or_update`, `resources_scale` and
   `pods_delete`. Teleport serves it as the MCP app `sre-mcp-<cluster>`.
3. **The agent holds no write tools.** It requests the role `sre-agent-write`
   for one cluster's app, with a reason. A human approves the request, or it
   expires. Approved access lasts at most 15 minutes.
4. **Every call runs as the caller.** Teleport adds a token for the caller to
   each request (`Authorization: Bearer {{internal.id_token}}`, valid for at
   most 10 minutes). The MCP server passes it to the Kubernetes API, which
   trusts Teleport's OIDC issuer and sees the user `teleport-oidc:<user>` with
   the groups `teleport-oidc:<role>`.
5. **Kubernetes enforces the approval as well.** The only RoleBinding the
   server's tools can use is for the group `teleport-oidc:sre-agent-write`, in
   the namespaces you list. That group is in the token only while an approved
   request is active. The server's own ServiceAccount has no permissions, and a
   request without a token gets 401.
6. **Every tool call is audited with its arguments.** Teleport records an
   `mcp.session.request` event per call; a call to a tool the role does not
   allow is blocked and recorded too.

| Who | Can read | Can change |
|---|---|---|
| Agent with `sre-agent` | everything in enrolled clusters, except Secrets | nothing |
| Agent with an approved `sre-agent-write` | the same | workloads in the listed namespaces of one cluster, for up to 15 minutes |
| Anything else reaching the MCP server | nothing | nothing |

## Requirements

- Teleport 19 or later, for the cluster and for the Application Service that
  serves the MCP apps.
- Each Kubernetes API server must trust Teleport's OIDC issuer. How to do that
  on self-managed clusters, EKS, AKS and GKE is in
  [docs/kubernetes-trust.md](docs/kubernetes-trust.md).
- Helm 3, and `tctl` with rights to create roles and apps.

## Set up

1. **Create the roles.**

   ```bash
   tctl create -f teleport/roles.yaml
   ```

   Give `sre-agent` to the agent's identity, and `sre-agent-approver` to the
   people who approve changes. `sre-agent` also allows the Beams LLM Gateway,
   so an agent running in a Teleport Beam can reach its model.

2. **Label the clusters the agent may read** with `sre-agent: enabled` in your
   Teleport Kubernetes Service configuration.

3. **Make each API server trust Teleport**:
   [docs/kubernetes-trust.md](docs/kubernetes-trust.md).

4. **Install the MCP server in each cluster.** `remediateNamespaces` is the
   list of namespaces the agent may change once approved; keep it in a values
   file and re-run the upgrade to change it.

   ```bash
   helm upgrade --install sre-mcp cluster/sre-mcp \
     --namespace sre-mcp --create-namespace \
     --set kubeCluster=<cluster name in Teleport> \
     --set teleportProxy=<teleport.example.com> \
     --set 'remediateNamespaces={payments,checkout}'
   ```

   The output prints the app URI for this cluster. It is also the token
   audience your API server must accept.

5. **Register the app**, and make sure a Teleport Application Service running
   in that cluster serves it (for example with a resource selector on
   `mcp-cluster: <cluster>`):

   ```bash
   sed s/KUBE_CLUSTER/<cluster>/g cluster/mcp-app.yaml | tctl create -f
   ```

6. **Check the chain end to end.** As any user with MCP access to the app,
   call `resources_get` on a namespace you have no RBAC for. The error should
   name you: `User "teleport-oidc:<you>" cannot get resource "namespaces"`.
   That proves the token reached the API server and was accepted.

## Making a change

The agent, or the script around it, files the request with the diagnosis and
the exact tool call it intends to make:

```bash
tsh request create --roles sre-agent-write \
  --resource /<teleport cluster>/app/sre-mcp-<cluster> \
  --reason "web is OOMKilled at 128Mi; resources_create_or_update Deployment payments/web memory limit 256Mi"
```

An approver reviews it in the Web UI, in any Teleport access plugin such as
Slack, or with `tsh request review --approve <request-id>`. The agent then
picks up the approved access and connects its MCP client to the app:

```bash
tsh login --request-id=<request-id>
tsh mcp config sre-mcp-<cluster>        # prints the MCP client entry
```

When it is done, `tsh request drop` returns it to read-only.

## Limits

- Approval grants the four write tools on one cluster's app for up to 15
  minutes, not one specific call. The audit log shows exactly which calls were
  made; compare them with the reason on the request.
- A namespace in `remediateNamespaces` that does not exist yet is skipped.
  Create it, then re-run `helm upgrade`.
- The chart's ClusterRole lets an approved change update and scale
  Deployments, StatefulSets and DaemonSets and delete Pods. It cannot read
  Secrets or ConfigMaps, or change RBAC.

## Layout

| Path | Contents |
|---|---|
| `teleport/roles.yaml` | Roles `sre-agent`, `sre-agent-write`, `sre-agent-approver` |
| `cluster/sre-mcp/` | Helm chart: kubernetes-mcp-server, its ClusterRole, the per-namespace RoleBindings, the `view` binding for reads |
| `cluster/mcp-app.yaml` | The Teleport MCP app for one cluster, with the token header |
| `cluster/apiserver/authentication-config.yaml` | API server configuration for self-managed clusters |
| `docs/kubernetes-trust.md` | Trusting Teleport's tokens on self-managed clusters, EKS, AKS and GKE |
