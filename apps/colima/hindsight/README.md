# Run the Hindsight pilot on Colima

This overlay runs one authenticated Hindsight slim API with its internal worker.
It uses the shared PostgreSQL service. It does not expose a public endpoint or
install a UI, another database, or local models.

## Before merging

- Confirm `colima` still resolves to the loopback Kubernetes API. Check free
  space on the Mac and the VM data disk, node `DiskPressure`, and the health of
  shared PostgreSQL and Phoenix. Reserve 3 GiB for the new image, transient
  image layers, and synthetic pilot data. Leave at least 10 GiB free on the Mac
  after that reservation. Do not count the shared PVC's nominal 8 GiB as a quota.
- Verify an off-host recovery copy of Phoenix, the shared roles, and the
  runtime Secrets. Use the [shared PostgreSQL recovery procedure](../shared-postgres/README.md)
  and verify a restore on an isolated target. Do not copy the live volume to
  the Mac or change Phoenix retention to make room.
- Confirm which provider may receive pilot text and queries. Create the three
  Secrets below in `default` through the operator's secret workflow. Do not
  paste values into Git, shell arguments, terminal output, or PR comments.

- `hindsight-db`: `postgres-password`, a new URL-safe random DB password.
- `hindsight-auth`: `api-key`, an independent random bearer token.
- `hindsight-provider`: `HINDSIGHT_API_LLM_PROVIDER`, `HINDSIGHT_API_LLM_MODEL`,
  `HINDSIGHT_API_LLM_API_KEY`, `HINDSIGHT_API_EMBEDDINGS_PROVIDER`, and
  `HINDSIGHT_API_RERANKER_PROVIDER`.

Put only approved Hindsight provider settings in `hindsight-provider`. One
candidate is OpenAI `gpt-4.1-mini` for structured extraction and OpenAI
`text-embedding-3-small` for embeddings, with a dedicated project key and
`rrf` for reranking. RRF preserves the fused retrieval order and skips neural
reranking. It needs no reranker credentials or extra text transfer, but result
quality can be lower. Check the model settings and data policy before choosing
this option. Allow synthetic text only for the pilot. The network policy permits
public IPv4 HTTPS because Kubernetes NetworkPolicy cannot filter by hostname.

## Prepare the dedicated database

After the recovery and capacity checks pass, run the existing shared PostgreSQL
bootstrap for `hindsight` only. The following pipeline uses the bootstrap
ConfigMap already in the cluster and creates one Job. It does not upgrade the
shared release or rerun the Phoenix Job. Run it from the repository root.

```sh
set -o pipefail
helm template shared-postgres charts/shared-postgres -n default \
  -f apps/colima/shared-postgres/values.yaml \
  --set-json 'databases=[{
    "name":"hindsight", "owner":"hindsight", "connectionLimit":8,
    "existingSecret":"hindsight-db", "passwordKey":"postgres-password"
  }]' --show-only templates/bootstrap.yaml |
  yq 'select(.kind == "Job") | del(.metadata.annotations)' |
  kubectl --context colima -n default create -f -
kubectl --context colima -n default wait --for=condition=complete \
  job/shared-postgres-bootstrap-hindsight --timeout=300s
```

Install the v1.4.0 migration prerequisites in `hindsight` only:

```sh
kubectl --context colima -n default exec shared-postgres-0 -- \
  psql -X -U postgres -d hindsight -v ON_ERROR_STOP=1 -c \
  'CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public;
   CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;
   CREATE EXTENSION IF NOT EXISTS btree_gin WITH SCHEMA public;'
```

Verify that `hindsight` owns its database, can create tables there, and cannot
connect to Phoenix or the administrative database. Delete only the completed
`job/shared-postgres-bootstrap-hindsight` after verification. The API runs migrations as
`hindsight`, not as the administrator. The role limit of eight allows five
pool connections and room for startup or migration connections. Do not print the
connection string during the check.

## Verify the rollout

Confirm the Flux source and the `infrastructure` and `apps` Kustomizations apply
the merged Git revision. Wait for `default/hindsight` and its single API Pod to
be Ready. Bind the port-forward to loopback only:

```sh
kubectl --context colima -n default port-forward --address 127.0.0.1 \
  service/hindsight-api 8888:8888
```

Use a client that reads the token privately. Confirm that memory operations
reject missing and invalid tokens. Retain one invented fact in a dedicated test
bank and recall it with a valid token. Confirm the API sessions use only the
`hindsight` database and role. Recheck Phoenix readiness and restarts, PostgreSQL
connections and memory, and free space on both the Mac and VM data disk.

To stop the pilot, suspend `default/hindsight` and scale `hindsight-api` to zero.
Suspension by itself leaves the API running. Revert the Hindsight overlay if the
stop must persist in Git. Do not uninstall shared PostgreSQL or remove the
`hindsight` database, role, Secrets, or shared PVC.
