# Make the Kubernetes API server trust Teleport's tokens

Every call the agent makes through `sre-mcp` reaches the Kubernetes API as the
caller, not as a shared ServiceAccount. Teleport puts a short-lived token in
the request (`Authorization: Bearer {{internal.id_token}}` in
`cluster/mcp-app.yaml`), and the API server accepts it because it trusts
Teleport's OIDC issuer. The Kubernetes audit log then names the caller, and
the RoleBinding for `sre-agent-write` only matches while an approved request is
active, because that is the only time the token carries the role.

## The token

| Claim | Value |
|---|---|
| `iss` | `https://<your proxy>`. Discovery is at `/.well-known/openid-configuration`, keys at `/.well-known/jwks-oidc`, signed RS256 |
| `aud` | the app URI, `mcp+http://sre-mcp-<cluster>.sre-mcp.svc.cluster.local:8080/mcp`, unique per cluster |
| `sub` | the Teleport user |
| `roles` | the Teleport roles on the caller's certificate, including requested roles while approved |
| `exp` | at most 10 minutes |

The Teleport Application Service that serves the app must be v19 or later.

## The same five settings everywhere

Whatever the platform calls them, the API server needs:

1. **Issuer:** `https://<your proxy>`
2. **Audience (client ID):** this cluster's app URI. One audience per cluster
   means a token minted for one cluster is refused by every other.
3. **Username:** claim `sub`, prefix `teleport-oidc:`
4. **Groups:** claim `roles`, prefix `teleport-oidc:`
5. **Reachability:** the API server must reach the proxy over HTTPS to fetch
   the signing keys.

The prefix is required, not cosmetic: without it a Teleport role named
`system:masters` would become that Kubernetes group. Pick a prefix no existing
binding uses, and check before you enable it:

```bash
kubectl get clusterrolebindings,rolebindings -A -o json | jq -r \
  '.items[] | select(any(.subjects[]?; .name | startswith("teleport-oidc:"))) | .metadata.name'
```

Avoid `teleport:`: clusters enrolled with other Teleport integrations may
already bind groups with that prefix, and such a binding can carry
impersonation rights.

If you use a prefix other than `teleport-oidc:`, set the chart's `readGroup`
and `writeGroup` to the prefixed names of `sre-agent` and `sre-agent-write`.

## Self-managed clusters (kubeadm, k3s, RKE2, Talos)

Either form works. Use one, not both: the API server exits if it gets both.

**Configuration file** (`cluster/apiserver/authentication-config.yaml`): pass
`--authentication-config=<path>`. The API server reloads the file when it
changes, so adding a cluster's audience later needs no restart. Kubernetes
1.30-1.33 need `apiVersion: apiserver.config.k8s.io/v1beta1`.

k3s: `--kube-apiserver-arg=authentication-config=<path>`. Mount the directory,
not the file, so edits reach the running server.

**Flags**, when writing a file onto the control plane is awkward:

```
--oidc-issuer-url=https://<your proxy>
--oidc-client-id=mcp+http://sre-mcp-<cluster>.sre-mcp.svc.cluster.local:8080/mcp
--oidc-username-claim=sub
--oidc-username-prefix=teleport-oidc:
--oidc-groups-claim=roles
--oidc-groups-prefix=teleport-oidc:
```

Talos: put the flags in `cluster.apiServer.extraArgs` on the control planes.
They apply without a reboot (`talosctl patch mc --mode=no-reboot`, one
control plane at a time). A file in `machine.files` would need a reboot for
every change.

## Amazon EKS

Associate Teleport as an OIDC identity provider. EKS takes the same five
settings; prefixes must not contain `system:`.

```bash
aws eks associate-identity-provider-config --cluster-name <cluster> --oidc \
  'identityProviderConfigName=teleport,issuerUrl=https://<your proxy>,clientId=<app URI>,usernameClaim=sub,usernamePrefix=teleport-oidc:,groupsClaim=roles,groupsPrefix=teleport-oidc:'
```

- Up to 10 providers per cluster on Kubernetes 1.32+, one before that.
- The association is a cluster update: the cluster is `UPDATING` for several
  minutes.
- The issuer must be publicly reachable with a publicly trusted certificate.
- EKS does not say whether the groups claim may be an array; upstream
  Kubernetes accepts one.

Source: https://docs.aws.amazon.com/eks/latest/userguide/authenticate-oidc-identity-provider.html

## Azure AKS (preview)

AKS structured authentication takes the same issuer and audience, with claim
mappings written in CEL, and requires every mapped name to start with
`aks:jwt:`:

```bash
az feature register --namespace Microsoft.ContainerService --name JWTAuthenticatorPreview
az extension add --name aks-preview      # 18.0.0b41 or later
az aks jwtauthenticator add --resource-group <rg> --cluster-name <cluster> \
  --name teleport --config-file jwt-config.json
```

```json
{
  "issuer": {"url": "https://<your proxy>", "audiences": ["<app URI>"]},
  "claimMappings": {
    "username": {"expression": "'aks:jwt:' + claims.sub"},
    "groups": {"expression": "claims.roles.map(r, 'aks:jwt:' + r)"}
  }
}
```

Set `readGroup: "aks:jwt:sre-agent"` and `writeGroup: "aks:jwt:sre-agent-write"`.

- Preview: no SLA, not meant for production. Kubernetes 1.30+.
- Does not work on clusters with API Server VNet Integration (Microsoft,
  https://github.com/Azure/AKS/issues/6037); the authenticator shows
  `Succeeded` and every token gets 401.

Source: https://learn.microsoft.com/en-us/azure/aks/external-identity-provider-authentication-configure

## Google GKE (unvalidated route)

GKE has no way to trust an external issuer directly. Identity Service for GKE
is deprecated and unsupported from GKE 1.37. The likely route is a token
exchange in kubernetes-mcp-server, with no extra components:

1. A Workload Identity Federation pool with Teleport as an OIDC provider:
   allowed audience = the app URI, `google.subject = assertion.sub`,
   `google.groups = assertion.roles`.
2. In the chart's server config, a `[token_exchange]` block:
   `strategy = "rfc8693"`, `token_url = "https://sts.googleapis.com/v1/token"`,
   `audience = "//iam.googleapis.com/projects/<n>/locations/global/workloadIdentityPools/<pool>/providers/<provider>"`,
   `scopes = ["https://www.googleapis.com/auth/cloud-platform"]`,
   `subject_token_type = "urn:ietf:params:oauth:token-type:jwt"`.
3. RoleBinding subject:
   `principalSet://iam.googleapis.com/projects/<n>/locations/global/workloadIdentityPools/<pool>/group/sre-agent-write`.

Open until tested: whether GKE accepts the federated token without
impersonating a Google service account, the exact username and groups it
produces, and whether Google STS accepts the form-encoded body
kubernetes-mcp-server sends (Google documents JSON). The documented
alternative, impersonating a Google service account, needs a second exchange
the server can't do and gives every caller the same identity.

Sources: https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-providers,
https://docs.cloud.google.com/iam/docs/reference/sts/rest/v1/TopLevel/token,
https://docs.cloud.google.com/kubernetes-engine/docs/how-to/oidc
