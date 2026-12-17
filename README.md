# Cloud Native Coverity Helm chart, patched until the vendor's own works as is

Black Duck's Cloud Native Coverity chart (`cnc`) as published, with patches on top for defects the product hasn't fixed
yet. Each patch works around one vendor defect filed with the product team, and goes in the first release that fixes it.
The goal is to use the vendor's chart unchanged.

## Three levels per CNC version

| Level | Branch | What it adds |
|---|---|---|
| basic (a) | `cnc-<version>` | what makes the vendor's chart work in production (below) |
| secured (b) | `cnc-<version>-secured` | basic, plus security hardening: restricted Pod Security, scoped RBAC, generated secrets, NetworkPolicies, native sidecars, a digest per image, the TLS sidecar optional under a STRICT mesh |
| fixed (c) | `cnc-<version>-fixed` | secured, plus scans as on-demand Kubernetes Jobs on the cluster's normal nodes (COVERITY-821) |

Every level takes the same values as the vendor's chart, and every key a lower level takes; a higher level only adds
keys, each documented. The chart's version is the vendor's at every level.

### Basic: the changes

| Change | Vendor defect | Versions |
|---|---|---|
| **The internal certificates renew.** Charts up to 2026.9.1 made the eight mTLS certificates between Connect and the scan services once, valid 365 days, and never renewed them. The chart renews them (built in, with cert-manager, or the customer's own), keeps a long-lived CA and rotates it with an overlap, restarts what uses a renewed certificate, and reports how long each has left. It takes over an older chart's certificates, already-ended ones included. See `cnc/CERTIFICATES.md`. | COVERITY-588 | 2026.9.0, 2026.9.1 |
| **Large downloads work for slow clients.** The TLS sidecar in front of Connect streams responses (`cim.cimweb.tlsSidecar.nginxConfig.proxy_buffering: "off"`); downloads over about 1.1 GB failed. | COVERITY-855 | 2026.9.0, 2026.9.1 |
| **Gateway API route timeouts and Tomcat's connection timeout are values** (`cim.gateway.timeouts`, `cim.cimweb.tomcat.connectionTimeout`). Envoy Gateway's 15-second default cut long downloads. | COVERITY-856 | 2026.9.0, 2026.9.1 |
| **nginx isn't pinned.** The TLS sidecar (and the certificate keeper, in the same image) follows nginx's `stable` tag, pulled with `Always`, and the keeper's scheduled run restarts the sidecar when a newer nginx is out (an upgrade doesn't). See `cnc/CERTIFICATES.md`, "nginx updates". | COVERITY-857 | 2026.9.0, 2026.9.1 |
| **The storage service stays up.** The 2026.9.1 image ships `/grpc_health_probe` as a 92-byte HTML page, so the liveness probe always failed and the pod restarted about every 9 minutes. Its liveness probe is a TCP check on the gRPC port (9999) instead, with the same timings. It goes once an image with the program ships under a new tag. | COVERITY-858 | 2026.9.1 |
| **An upgrade that changes nothing leaves the admin password alone.** The password-setup Job ran at every upgrade and set the admin password back to `cim.cimweb.adminPasswordSecret`'s, reverting one changed in the UI. It now runs at install, and at an upgrade only when that Secret's password changed (`cim.cimweb.adminPasswordReset: onChange`; `always` for the old behaviour). | COVERITY-861 | 2026.9.1 |
| **The scan and storage databases are created where `/bin/sh` isn't bash.** Their migrations tested `createDatabase` with `[[ ]]` under `/bin/sh`; the test is POSIX now. | COVERITY-859 | 2026.9.1 |
| **The cache service's `redis.secure` and `redis.verifyHostName` can be `false` when the global value is `true`.** Helm's `default` treated `false` as unset. | COVERITY-860 | 2026.9.1 |

### Secured: the changes

On top of basic's. A changed default keeps its key: set the vendor's value to get the vendor's behaviour back.

| Change | Vendor defect |
|---|---|
| **The commit server's Ingress only when an Ingress is asked for.** With more than one Connect replica or pgpool on, the chart made a commit-server Ingress even with `cim.ingress.enabled` and `global.ingress.enabled` false. It now follows the same switch as Connect's own Ingress. | COVERITY-878 |
| **Each install has its own LDAP encryption key.** The vendor's chart had one literal key, the same everywhere, for the LDAP bind credentials Connect stores in its database. The chart now keeps the key its Secret already holds and makes 32 random bytes only when there is none. So an existing install keeps the vendor's key, which its stored credentials need, and a new install gets its own. `helm template` can't look the Secret up: set `cim.ldap.keySecret.existingSecret` there. | COVERITY-876 |
| **The LDAP bind password isn't in the setup Job's spec.** It comes from `cim.ldap.existingSecret` (key `password`) or, from `cim.ldap.bindPassword`, a hook Secret deleted once the Job succeeds. Prefer the Secret: a value stays in Helm's release history. | COVERITY-883 |
| Not changed: the keystore and truststore password. Connect's image builds both stores itself, at start, from the mounted certificate, and the chart passes it no password, so the properties must keep the image's. Anyone who can read the keystore can read the same TLS key, unencrypted, from its mounted Secret. | COVERITY-883 |
| **A longer impersonation token, and a way to rotate it.** With this token Connect mints a sign-in token for any user, for the scan service. The vendor's chart made it once, 16 characters, and never again. New installs now get 48. Changing `scan-services.impersonationToken.rotation` (any text) makes a new token at the next upgrade and restarts Connect and the scan service; an upgrade that leaves it alone keeps the token. `scan-services.impersonationToken.existingSecret` (key `token`) uses a Secret you manage instead; use it when the chart is applied with `helm template`, which can't see the existing token. The generated `<release>-impersonation-token` isn't owned by the release: switching to `existingSecret`, or `helm uninstall`, leaves it in the namespace, still a valid credential, so delete it then. | COVERITY-888 |
| Not changed: secrets as environment variables. Connect, the scan, storage and cache services, pgpool and the triage service take their database, MinIO, RabbitMQ and Connect secrets as environment variables. Their images read them there, and none is known to read them from a file, so moving them to files needs the vendor. A process's environment can be read only by the same user in that container, by root on the node, or by someone allowed to exec into the pod; every container now runs as non-root with no privilege escalation. At the fixed level, the scan proxy reads the impersonation token from a mounted file. | COVERITY-888 |
| **Redis needs a password by default.** `global.redis.authEnabled` was false, so any pod could read or poison the analysis cache. It is now true. With the bundled Redis (`onPrem.redis`) and no `passwordSecret`, the chart makes the password (Secret `<release>-redis-password`, kept across upgrades) and gives it to both Redis and the cache service. With another Redis, name its Secret in `global.redis.passwordSecret`, or the install stops and says so. `scan-services.cache-service.redis.authEnabled: false` now wins over the global value, as `secure` already did. | COVERITY-886 |
| **Database and Redis TLS check the server's name.** `global.postgres.sslmode` was `verify-ca` and `global.redis.verifyHostName` false, so any certificate from the CA was accepted for any host. They are now `verify-full` and true: the host you set must be a name in the server's certificate. Not changed: the bundled Redis still has no TLS unless you turn it on. To turn it on: `redis.tls.enabled` and `redis.tls.autoGenerated` true, `global.redis.secure: true`, `global.redis.cacertSecret: <release>-redis-crt` (Bitnami's Secret with `ca.crt`), and as host the name Bitnami's certificate carries, `<release>-redis-master.<namespace>.svc.cluster.local`, in `global.redis.host` and `scan-services.cache-service.redis.host`; the install stops naming any of these it misses. `redis.tls.authClients` is now false: the cache service has no client certificate, so mutual TLS isn't possible. | COVERITY-887, COVERITY-886 |
| **The scan and storage services can run without owning their databases.** One login created the databases, ran the migrations and served the services, so it needed CREATEDB and owned every table. `scan-services.scan-service.postgres.migrationSecret` and `scan-services.storage-service.postgres.migrationSecret` (keys `username`, `password`) give each migration Job a login of its own; the Job then grants the service's login only read and write on the tables and sequences in `public`. Not changed: Connect, its setup Jobs and pgpool keep one login. Set `cim.setupJob.createDatabases: false` and create Connect's database yourself so that login needs no CREATEDB. | COVERITY-887 |
| **The TLS sidecar is a native sidecar.** Connect's and commit-server's nginx was an ordinary container, so it could start after Connect and stop before it, dropping requests. It now runs as an init container with `restartPolicy: Always`: up before Connect, down after it. `cim.cimweb.tlsSidecar.native: false` puts it back among the containers. The certificate keeper still finds its image. | COVERITY-890 |
| **No plain 8080 on Connect's Services while the sidecar runs.** Connect's and commit-server's Services exposed 8080 beside the sidecar's 8443, so the sidecar could be bypassed. They now expose only 8443, unless the Gateway (`cim.gateway.enabled`) or an OpenShift Route on 8080 still sends traffic there. Not changed: the Gateway's HTTPRoutes still go to 8080 (re-encrypting needs a BackendTLSPolicy and the internal CA as a ConfigMap); a Route can use `cim.route.targetPort: 8443` with `reencrypt`, but the chart doesn't give it the CA; the scan and storage services still talk plain HTTP on 9998; and 8080 is still reachable on the pod's own address until the NetworkPolicies (F08). | COVERITY-881 |
| **The sidecar can go where a mesh encrypts.** Connect has no HTTPS connector of its own, so the vendor's chart always ran nginx with the scan services. `cim.cimweb.tlsSidecar.mesh: true` removes it and sends the Ingress, commit traffic and the scan services to plain 8080. Use it only under a STRICT mesh (Istio ambient, or sidecars with PeerAuthentication STRICT) that covers the ingress controller too; anywhere else it sends tokens and sessions in cleartext. | COVERITY-891 |
| **NetworkPolicies.** The vendor's chart had none for Connect or the scan services, so any pod in the cluster reached Connect's 8080, scan and storage on 9998, pgpool, JGroups and the metrics ports. `networkPolicy.enabled` (true) now limits what each takes in: Connect and commit-server only their entry port (8443; 8080 where it is still used) from `networkPolicy.entryFrom` (empty: any source), JGroups (7800) between themselves; the scan, storage and cache services, pgpool and triage only from this release's pods and the analysis Jobs (`scanfarm.coverity.com/type=scanfarm-job`, in `scan-service.jobNamespace` when set); metrics only from `networkPolicy.metricsFrom` (empty: no one, so set it for Prometheus). `networkPolicy.mesh: true` adds Istio's HBONE port (15008) and ambient's probe address; between meshed pods, ports are then limited only by Istio AuthorizationPolicies. The bundled Redis, whose Bitnami policy admitted any pod, now admits only the cache service (`redis.networkPolicy.allowExternal: false`), and the MinIO console no pod (`minio.console.networkPolicy.allowExternal: false`; use `kubectl port-forward`); `true` gives either back. Not changed: outbound traffic; MinIO's 9000 stays open to any source (the presigned-upload endpoint behind the Ingress or Gateway, protected by MinIO's credentials); the bundled PostgreSQL and RabbitMQ keep their own policies. | COVERITY-880 |
| **The MinIO Gateway route: the upload bucket only, over HTTPS.** `minioGateway.gateway` sent every MinIO path, S3 and admin, to MinIO, on the Gateway's http listener as well as https. It now takes only `<path>/<bucket>/...` (the bucket from `scan-services.storage-service.minio.bucket`), and only the https listener when the Gateway has one. `bucketOnly: false` and `httpListener: true` give the vendor's route back. Not changed: the storage and cache services still use MinIO's root credentials (users scoped to their buckets need MinIO's own provisioning), and a MinIO Ingress is the installer's (`minio.ingress`): limit its path to the bucket too. | COVERITY-885 |
| **The triage service's bundled Vault.** With triage on, the vendor's chart runs a dev-mode Vault for the customers' LLM keys, with the root token `triage-dev-root-token` written in its values, reachable from any pod, from the vendor's sandbox registry. The root token is now random per install (`triage-suggestion-service.triage-vault.server.dev.devRootToken`, empty), kept in the `<release>-triage-suggestion-service-triage-vault-llm-keys` Secret across upgrades, which Vault and triage both read; only the triage pods reach Vault's 8200 (with `networkPolicy.enabled`); the image is `docker.io/hashicorp/vault`. An install that had the literal token keeps it until that Secret is deleted. Vault's StatefulSet updates only when its pod is deleted (HashiCorp's `OnDelete`), so an upgrade doesn't restart it: the new spec (image, token from the Secret) takes effect at the pod's next restart, with the same token, and a dev-mode Vault loses the LLM keys it holds whenever it restarts. To rotate the token: delete the Secret, upgrade, delete `triage-suggestion-service-vault-0`, restart the triage pods, enter the LLM keys again. Not changed: dev mode itself (memory only, plain HTTP inside the cluster); for a real store set `triage-vault.enabled: false` and `externalVault` (address, Kubernetes auth role). | COVERITY-877 |
| **The internal CA.** The vendor's chart keeps the internal CA's key in a namespace Secret, and makes the scan-service certificate a CA that signs the `admin` client certificate, so whoever has scan-service's key can mint client certificates. `global.certificates.mode` already offers `certManager` and `external` (your CA: its key never enters the cluster). New: `global.certificates.scanServiceCA: false` gives scan-service a plain certificate and has the CA sign `admin` (both are re-issued, their services restarted). Not changed yet: the default stays `true`, as the vendor's, until a scan has been shown to work with `false` (the scan service may sign certificates for its analysis Jobs). | COVERITY-882 |
| **Images by digest.** The vendor's chart names every image by tag only, so a re-pushed tag changes what runs. `global.imageDigests` (empty) maps an image's name, without registry and tag (`cim-web`, `scan-service`, `job-runner`, `library/nginx`, ...), to its `sha256:` digest; each image the chart itself names (Connect, cim-tools, cim-downloads, the scan services and their migrations, the analysis Jobs' job-runner, triage, pgpool, nginx and the certificate keeper) is then `<registry>/<name>:<tag>@<digest>`. A malformed digest stops the install. Not changed: the bundled Bitnami charts (PostgreSQL, Redis, MinIO, RabbitMQ) take their own `image.digest`, and Vault `server.image.tag: <tag>@<digest>`; Bitnami's own defaults are `latest` tags, and its `bitnamilegacy` images still need `global.security.allowInsecureImages: true` (Bitnami no longer publishes versioned free images); images the scan service names for the analysis tools from `CONTAINERREGISTRY` and the version are outside the chart. | CNC-4686, CNC-4623 |
| **Own service accounts, health checks, disruption budgets, limits.** Connect, commit-server, pgpool, cim-tools and cnc-db-admin run as `<release>-cim`, and the setup Jobs as `<release>-cim-setup`, instead of the namespace's `default` account; neither has a Role or a token. The TLS sidecars answer readiness and liveness checks on `/tls-sidecar-ready` themselves. The triage worker is ready once its metrics port answers. pgpool takes `cim.pgpool.readinessProbe` and `livenessProbe` (empty: its image's tools aren't known). All checks are HTTP or exec, never a TCP connect, so they work under Istio ambient. Connect, commit-server and pgpool get a PodDisruptionBudget (`maxUnavailable: 1`) when they run more than one replica. cnc-db-admin gets resources. The bundled MinIO's metrics need a token (`minio.metrics.prometheusAuthType: jwt`). Connect's and the scan services' metrics and actuator ports still take no authentication: the NetworkPolicies limit who reaches them. | COVERITY-889 |
| **Scan Jobs and their Secrets can live apart from Connect's.** The scan service's Role reads and writes every Secret in its namespace (the CA key, database credentials, the licence), and the cleanup job's deletes any. Kubernetes can't narrow either by name or label, since each scan's Secret has a new name. Set `scan-services.scan-service.jobNamespace` to a namespace of its own: the analysis Jobs, their Secrets and both Roles go there, the Jobs reach the services by full name, and neither account has rights in the release's namespace. The installer creates that namespace, the image pull secret in it, and sets `automountServiceAccountToken: false` on its `default` service account. Empty (the default) keeps the vendor's layout. Also: the analysis Jobs are pointed at a new `<release>-scan-job` service account with no rights and no token instead of scan-service's (scan-service 2026.9.1 ignores this and uses `default`, hence that setting), and the certificate hooks' ServiceAccount, Role and RoleBinding are deleted once each hook succeeds. | COVERITY-875, COVERITY-892 |
| **Every pod meets Pod Security "restricted".** Most containers lacked `capabilities.drop: [ALL]` and a seccomp profile, and the triage service's set no container context at all, so a namespace enforcing `restricted` refused them. The defaults now add `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false` and `drop: [ALL]`: Connect and its Jobs, the scan services and their analysis Jobs, the certificate keeper, pgpool, `wait-for-postgres`, the triage API and worker, and Vault (at container level, so `global.openshift` still leaves its IDs to OpenShift). A pod or container security context set in values still replaces the default. `tools/patch-dir.sh` checks every rendered pod. The exceptions are Vault's `helm test` pod and the containers puppet's values add. | COVERITY-874 |
| **The migrations don't print the database password.** The scan and storage services' database step ran under `set -x`, so its log showed `PGPASSWORD`. It no longer traces. | CNC-4624 |
| **No database tool pods unless asked for.** `cnc-db-admin.enabled` and `cim.cimtools.enabled` were true, so a Deployment and a StatefulSet holding the database credentials sat in every install at 0 replicas, a scale away from running. Both now default to false. The setup and password Jobs still use the cim-tools image. A PersistentVolumeClaim the StatefulSet made stays. | COVERITY-884 |
| **Not changed, but should be: proxy trust.** `cim.cimweb.loadBalancer.trustedRegex` stays `.*`, so Connect trusts forwarded headers from any client. Set it to the addresses of the TLS sidecar (loopback), the ingress controller or Gateway pods, and every load balancer whose forwarded headers Connect builds its URLs from. The default can't narrow it without breaking URLs behind a load balancer it doesn't list. | COVERITY-879 |

## Patch directories

What gets installed is the vendor's published tgz plus one level's patches, applied in order. `tools/patch-dir.sh`
makes that directory and checks it:

```bash
tools/patch-dir.sh 2026.9.1 basic out/      # out/cnc-2026.9.1/: vendor.sha256 and 0001-...patch
tools/patch-dir.sh 2026.9.1 secured out/    # out/cnc-2026.9.1-secured/
```

Each directory is complete against the vendor's tgz (not stacked on the level below). It's made only if:
- the published tgz has the sha256 that the vendor commit names, and holds exactly that commit's tree;
- the level's branch is linear from the vendor commit;
- every patch names its vendor defect (`CNC-<n>`, the vendor's project, or `COVERITY-<n>`, which is moving there), in its message or, for commits published before that rule, in
  a git note (`refs/notes/commits`, carried by `format-patch --notes`);
- the patches applied to the tgz give exactly the branch's tree;
- the chart's version is the vendor's;
- `helm template` renders (it lists the images).

`--draft` makes one with warnings instead, never for delivery.

## Branches

- `vendor`: the vendor's chart, one commit per published version, exactly as downloaded
  (`https://repo.blackduck.com/cloudnative/cnc-<version>.tgz`; the commit message gives its sha256), tagged
  `vendor/cnc-<version>`.
- `cnc-<version>`, `cnc-<version>-secured`, `cnc-<version>-fixed`: one per level, each made from the one below (basic
  from `vendor/cnc-<version>`), one commit per change. Each is linear: a new commit on a lower level is cherry-picked
  onto the levels above it, never merged. `git diff cnc-<version> cnc-<version>-secured -- cnc` is exactly what
  secured adds.
- `master`: the latest version's basic branch, merged in. `git diff vendor master -- cnc` is basic's whole change.
- Every branch only moves forward. A new vendor version: its commit on `vendor`; then each level rebased onto it into
  the new version's branches (`git rebase --onto vendor/cnc-<new> vendor/cnc-<old>` for basic,
  `git rebase --onto cnc-<new> cnc-<old>` for secured, and the same for fixed), each patch checked and dropped where
  the vendor fixed its defect; then on a detached `cnc-<new>`, `git merge -s ours master` pushed as `master`.
- Tags: `basic/cnc-<version>`, `secured/cnc-<version>`, `fixed/cnc-<version>` where a level's patches were first
  delivered (`patched/cnc-<version>` marks basic's first publication).

## Installing

```bash
tools/patch-dir.sh 2026.9.1 basic /tmp/out/
cd "$(mktemp -d)"                       # outside any git checkout: see below
curl -fsSLO https://repo.blackduck.com/cloudnative/cnc-2026.9.1.tgz
cp /tmp/out/cnc-2026.9.1/vendor.sha256 . && sha256sum -c vendor.sha256
tar -xzf cnc-2026.9.1.tgz && git apply -v /tmp/out/cnc-2026.9.1/*.patch
helm upgrade --install cnc ./cnc -n coverity -f your-values.yaml --wait --timeout 25m
```

Apply the patches outside any git checkout. Inside one, `git apply` takes paths relative to that repository and
skips, without an error, every file outside the current directory, so the chart installs unpatched. `-v` lists each
file it changes; with `GIT_CEILING_DIRECTORIES` set to the parent directory it's safe anywhere.

`cim.cimweb.adminPasswordSecret`'s password must meet Connect's password policy (a symbol among others). Otherwise
the password-setup Job, a pre-install and pre-upgrade hook, fails and the install or upgrade stops.

On OpenShift, set `global.openshift: true` with the admin guide's OpenShift values (the guide doesn't mention it).
Without it, when AI triage is enabled, the vendor's Vault subchart asks for fixed user and group IDs, which
restricted-v2 refuses (COVERITY-900). The certificate keeper leaves its user to OpenShift by itself.

Or from a checkout of the level's branch: `helm package cnc`, then install the tgz. The same values as the vendor's
chart work unchanged; the new ones have working defaults. An upgrade from the vendor's chart of the same version takes
over the existing certificates: Connect restarts once (about two minutes), the scan services roll without a gap.

## Known behaviour

- **Tool sync runs at start and then hourly** (`scan-services.scan-service.tools.sync.enabled`). On a fresh install
  the first run can fail while the storage service is still starting, and a download can fail too. The next hourly
  run compares against what storage holds and fills the gap, so a fresh install can be without its thin client for
  up to an hour.

## Problems

Report a problem with these charts as an issue on this GitHub repository.
