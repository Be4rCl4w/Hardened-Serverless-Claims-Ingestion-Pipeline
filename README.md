# Hardened Serverless Claims Ingestion Pipeline

**An event-driven, zero-trust document ingestion pipeline built on Azure Container Apps, Azure Durable Functions, Azure AI Document Intelligence, and Terraform.**

**This project demonstrates how to move beyond "default-allow" serverless tutorials and build a production-grade, auditable data ingestion system where identity replaces static keys, private networking isolates every data plane, and ephemeral CI/CD runners deploy infrastructure without exposing the workload to the public internet.**


## 2. The Business Problem

Insurance claims (and similar financial documents) arrive as unstructured PDFs. Before this pipeline, extracting a claim ID, policy number, and amount from each document was a manual, error-prone process: someone opens the PDF, reads it, types values into a system, and forwards it. That model doesn't scale, it introduces transcription errors on financial data, and it gives no audit trail of *what was extracted from what, and why something was rejected*.

This project solves that with an automated intake pipeline, but the harder requirement — the one that shapes the entire architecture — is that **these documents are sensitive financial records**. The system therefore had to prove three things simultaneously:

1. **Extraction accuracy** — reliably pull `claim_id`, `policy_number`, and `amount` from arbitrary claim-form layouts.
2. **Data integrity and traceability** — every output artifact is tied back to its source document and triggering event via correlation IDs and deterministic orchestration IDs.
3. **Zero trust posture** — no public endpoints anywhere in the data path; every authentication uses managed identity; the CI/CD pipeline itself operates under least privilege with guardrails, not subscription Owner.

A naive solution (public Function App with a storage account key, GitHub-hosted runner deploying with a client secret) would have solved problem #1 and failed #2 and #3. The design decisions below are all in service of those three requirements.

### Architecture
![Data flow](docs/architecture-data-flow.svg)


### Network Flow
![Network and deployment](docs/architecture-network.svg)

The workload is an **Azure Function (Durable Functions) running on Azure Container Apps** — chosen so the runtime scales to zero and scales out on queue depth via KEDA, inside a VNet with no external ingress.

## 3. End-to-End Data Flow

1. A claims PDF lands in the **quarantine** container of the private data storage account.
2. An **Event Grid system topic** fires on `BlobCreated`, filtered to `/containers/quarantine/` and subjects ending `.pdf`, and delivers the event to the **claims-blob-events** storage queue (system-assigned identity with `Storage Queue Data Message Sender`).
3. The Durable Functions client function (`fn_queue_starter`) picks up the queue message, defensively parses the Event Grid envelope (accepts both single-event and array payloads), validates the blob name (container match, path-traversal check, `.pdf` suffix, non-empty filename), and computes a **deterministic orchestration instance ID** from `container/blob` (SHA-256 digest + sanitized slug).
4. The orchestrator (`claims_ingestion_orchestrator`) runs three stages:

- **Parse** — downloads the blob bytes (managed identity), rejects anything without a `%PDF-` header *before* spending a Document Intelligence call, then extracts text via `prebuilt-layout` and parses lines matching `Claim ID: … | Policy: … | Amount: …` patterns into structured records.
- **Validate** — fans out one activity per record (`task_all`), so a single malformed record can be quarantined-in-place without failing the batch. Validation checks schema/field constraints; each record returns `{index, is_valid, errors, record}`.
- **Write outputs** — uploads `{base}-curated-{instanceId}.json` and `{base}-rejected-{instanceId}.json` with shared metadata (`correlation_id`, `orchestration_id`, `source_blob`) so every artifact is forensically traceable to its source document and triggering event.

5. Retries: exponential backoff (2s base, 2× coefficient, 3 attempts) on every activity; failed queue messages land in the **poison queue** (`claims-blob-events-poison`) rather than being lost.

---

## 4. Key Design Decisions & Trade-offs

### 4.1 Event Grid → Storage Queue, not a direct webhook to the Function

Because the Function has **no external ingress** (see §5), an Event Grid webhook delivery is impossible. More importantly, queue-mediated delivery was chosen deliberately: the queue is a durable buffer that decouples the event producer from the processor, provides a native dead-letter (poison) path, and smooths bursts of uploads. Trade-off: adds one hop of latency and requires managing queue semantics (we handle single-vs-array envelopes and dedup ourselves), which we judged cheap compared to the reliability and zero-ingress benefits.

### 4.2 Durable Functions orchestration instead of a single queue-triggered function

A naive design chains parse→validate→write in one function invocation. That couples failure domains: a validation bug re-parses the PDF (billed Document Intelligence call), a partial failure loses prior work, and there's no per-record isolation. Durable Functions gives us:

- **Deterministic idempotency** — the instance ID is derived from the blob path, so a redelivered event finds a Running/Pending/Completed orchestration and is skipped instead of double-processing (and double-billing).
- **Fan-out/fan-in validation** with per-record results.
- **Built-in retry policy** with backoff on each stage.

Trade-off: Durable Functions adds infrastructure surface (host storage with queue/table/blob, task hub) — which is why the host storage account needs three private endpoints and five KEDA scale rules — and cold-start orchestration latency. For a batch pipeline, that complexity buys correctness.

### 4.3 Azure Functions on Container Apps, not a Consumption/ Premium plan Function

This gives VNet-only ingress, KEDA scaling on the Durable task-hub queues (not just HTTP), container-image supply chain through our own ACR, and scale-to-zero. It also forces us to solve real problems — seeding the Functions host keys (`host.json` blob) and the Event Grid extension system key — which a managed plan would hide. Trade-off: we own more host lifecycle (custom container, secrets in blob storage); acceptable because it keeps the entire workload inside one networking and identity model.

### 4.4 Self-hosted runners on ACA Jobs, not GitHub-hosted runners

The workload has **no public endpoints**. GitHub-hosted runners cannot reach the private ACR (to build/push images), the PE-only state storage (for `terraform plan/apply`), or the internal Container Apps environment. So the pipeline runs on **Container Apps Jobs scaled by KEDA's `github-runner` trigger** (0→N runners, PAT pulled from Key Vault at runtime by the job's user-assigned identity). The runner VNet is peered with the workload VNet, with NSGs restricting the runner to **443 against the private-endpoint subnet only** — the runner can deploy the workload but cannot reach the application subnet.

Trade-off: we now operate runner infrastructure (image, PAT rotation, KEDA scaler tuning). Justified: without it, nothing in this architecture is deployable from GitHub Actions at all.

### 4.5 OIDC federation, not stored client secrets

GitHub authenticates to Azure via a **federated identity credential locked to the `production` environment** — no client secret exists anywhere in GitHub. The deployer service principal receives a **custom role** (`Enterprise IaC Deployment Role`) that grants broad resource management but explicitly excludes `Microsoft.Authorization/roleAssignments/write` and locks.

### 4.6 Delegated, condition-constrained RBAC — not Owner/Contributor for the pipeline

The pipeline *does* need to create role assignments (Terraform creates `azurerm_role_assignment` resources). Instead of granting the pipeline Owner, we assign **Role Based Access Control Administrator with a condition**: role assignments may only be created for a **whitelist of data-plane roles** (Storage Blob/Queue/Table data roles, Key Vault Secrets User, ACR repository reader/writer, Cognitive Services User) and only **onto Service Principals**. The pipeline can wire up workload identities but cannot elevate humans, create custom roles, or grant admin roles — a stolen token yields data-plane chaos, not tenant-wide privilege escalation.

### 4.7 ABAC repository permissions on ACR, not blanket AcrPull/AcrPush

Each identity gets `Repository Reader`/`Repository Writer` **scoped to a single repository name** via ABAC conditions — the deployer SP can push only `claims-ingestion-pipeline`, the runner identity can pull only `gh-runner`. A compromised identity cannot push a malicious image into (or pull from) the other repository.

### 4.8 Managed identity everywhere; local auth disabled

- Storage accounts: `shared_access_key_enabled = false`, `default_to_oauth_authentication = true`, public access disabled — connection strings and account keys simply don't exist.
- Document Intelligence: `local_auth_enabled = false` — no API keys.
- Key Vault: RBAC authorization mode.
- The Function App's storage connection uses the `AzureWebJobsStorage__accountName/credential=managedidentity/clientId` identity convention with the app’s own user-assigned identity.

Trade-off: every access path must be explicitly granted via RBAC (more Terraform), and troubleshooting requires knowing which identity lacks which role — we consider that a feature: auth failures are loud and specific.

### 4.9 Separate runner VNet from workload VNet

A single-VNet design would let a CI compromise touch the app subnet directly. Peering with **deny-by-default NSGs on both sides** means Terraform traffic only flows runner-subnet → PE-subnet:443, and an explicit `DenyVNetInbound` rule on the ACA subnet blocks anything from the peered network. Blast radius of a compromised runner is limited to deploying infrastructure, not reaching running workloads.

### 4.10 Quarantine-first data layout, and rejection instead of failure

Untrusted PDFs land in **quarantine** and only validated outputs appear in **curated**; invalid records go to **rejected** with their errors attached. We deliberately do *not* delete or move the source PDF — the raw document is preserved as the system of record. Trade-off: storage growth (mitigated by blob versioning on the data account, and lifecycle policies would be the next step).

---

## 5. Security Architecture Summary

| Layer | Control |
| --- | --- |
| **Network** | Zero external ingress: Function ingress `external_enabled = false`, all storage/AI public access disabled, everything via private endpoints with private DNS zones. NSGs default-deny with least-necessary allow rules; PE subnet locked to 443 from only the ACA and runner subnets. |
| **Identity** | No stored secrets in GitHub (OIDC federation); no storage keys or AI API keys anywhere (local auth disabled); all runtime auth via user-assigned managed identities. |
| **CI/CD privilege** | Custom IaC role excluding authorization writes; RBAC Administrator granted only via a condition whitelist of data-plane roles on Service Principals. |
| **Supply chain** | ACR with ABAC per-repository permissions; runner image built with pinned tool versions (Terraform 1.14.6, runner 2.335.0) via `az acr build` in the bootstrap, and the Container App's image field is pinned (`lifecycle ignore_changes` prevents drift, revisions are immutable). |
| **Data** | TLS 1.2 minimum, blob versioning, metadata correlation IDs on every artifact, Key Vault audit events streamed to Log Analytics. |
| **Resilience** | Event retry policy (10 attempts, 1h TTL), poison queue, exponential-backoff retries inside the orchestration, deterministic dedup. |

**Known, accepted gaps (documented honestly):**

- Key Vault currently allows public network access (`public_network_access_enabled = true`) — a deliberate bootstrap simplification for seeding the PAT; tightening to PE-only is the first hardening follow-up.
- Single region, LRS storage, `purge_protection` off and 7-day soft delete — cost-driven choices for a dev/demo estate; production requires zone redundancy, CMK, and longer retention.
- The PAT used by the KEDA scaler is a user PAT, not a GitHub App (App credentials were planned — see commented variables — but a PAT is materially simpler to wire into KEDA metadata). Accepted risk: PAT rotation is a manual operational step, and PAT-based auth has coarser audit than GitHub App installations.
- Bootstrap Terraform state is local to the operator's machine (only the workload uses the remote PE-only backend). A third-party state backend or a second bootstrap "bootstrap" would close this.
- The runner build uses `local-exec az acr build` from the operator session rather than a CI-native ACR task — reproducible enough for one image, but moving image builds into the GitHub workflow is planned.
- The deploying identity holds no blob role on claims data, but it deploys the application, so malicious code shipped through the pipeline could still read it. Required reviewers on the `production` environment are the control for this.

---
## 6. Observability

- All Container App environments stream to a **Log Analytics workspace** (`law-claims-dev`).
- **Application Insights** captures the Function telemetry; every log line carries `correlation_id` and/or `instance_id` end-to-end (trigger → orchestration → activities → output metadata).
- Key Vault **AuditEvent** logs and ACR repository/login events are also routed to Log Analytics.
- KEDA scale activity on the Durable task-hub queues plus the events queue gives a direct signal of pipeline backlog.

---
## 7. Why this design earns its complexity

Every control above answers a specific failure mode: a stolen PAT can't reach the workload network; a stolen pipeline token can't grant itself admin; a poisoned message is retained, not lost; a duplicate event doesn't double-bill Document Intelligence; a malformed claim doesn't sink the whole batch; a rejected PDF never touches the curated zone. The complexity is not decorative — it is the accumulated cost of refusing the easy versions (public endpoints, stored secrets, blanket Contributor, one-big-function) that fail under the project's actual requirements: sensitive financial documents, auditability, and fully automated, credential-free delivery.

---

## 8. Deployment Guide

### 8.1 Prerequisites

| Requirement | Notes |
| --- | --- |
| Azure subscription | Contributor + RBAC Administrator (or Owner) on the target subscription, to run the bootstrap once |
| Azure CLI | Logged in (`az login`), with `az account set --subscription <id>` |
| Terraform | `>= 1.7.0` (bootstrap pins tool versions; local CLI just needs to be compatible) |
| GitHub PAT | A fine-grained PAT with **Actions: read/write** and **Self-hosted runners: read/write** on this repo only, used by the KEDA scaler and runner registration |
| Quota | At least 1 ACA Consumption workload profile per environment, `Microsoft.App`, `Microsoft.CognitiveServices`, `Microsoft.EventGrid`, `Microsoft.ContainerRegistry` providers (registered automatically by `main.tf`) |

### 8.2 Step 0 — Fork and prepare the repo

```bash
git clone https://github.com/<you>/Hardened-Serverless-Claims-Ingestion-Pipeline.git
cd Hardened-Serverless-Claims-Ingestion-Pipeline
```
 Adjust `variable.tf` to your repo owner/name values:

```hcl
variable "github_owner" { default = "<your-github-owner>" }
variable "github_repo"  { default = "<your-repo-name>" }
variable "gh_url"       { default = "https://github.com/<owner>/<repo>" }
variable "reg_token_url" { default = "https://api.github.com/repos/<owner>/<repo>/actions/runners/registration-token" }
```
> **Important:** the federated credential in `bootstrap.tf` binds to `repo:<owner>/<repo>@<environment:production>`. If you change owner/repo, update `azuread_application_federated_identity_credential.github_branch.subject` before applying.

### 8.3 Step 1 — Bootstrap the platform (run once, locally)

The bootstrap creates everything the CI/CD pipeline needs to exist *before* CI can run: resource groups, the OIDC-deployer identity with guardrails, the PE-only state backend, the ACR, and the self-hosted runner.

```bash
# From the repo root
terraform init
terraform plan -var="github_pat_token=<your-fine-grained-PAT>" -out bootstrap.tfplan
terraform apply bootstrap.tfplan
```

What this does, in order:

1. Creates `rg-tfstate` (holds the remote state storage) and `rg-claims-pipeline-demo` (holds everything else).
2. Creates the `gh-deploy` app registration + service principal, the custom `Enterprise IaC Deployment Role`, and the condition-constrained RBAC Administrator assignment (the pipeline's guardrails — see §4.5–4.6).
3. Creates `sttfstate1unique123` with **public access disabled**, and a private endpoint + private DNS so only the runner VNet can reach it.
4. Creates the ACR with ABAC repository permissions, builds the runner image (`gh-runner:v1.1.0`) via `az acr build`, and grants push/pull rights scoped per repository.
5. Stores your PAT in Key Vault (`github-pat-token`) and grants the runner's user-assigned identity `Key Vault Secrets User` so it can fetch the token at runtime — the PAT never appears in GitHub.
6. Deploys the runner VNet, NSGs, and the Container Apps environment + **Container App Job** with the KEDA `github-runner` scale rule.

> **Note:** bootstrap state stays local (known gap, §5). Keep `terraform.tfstate` from this step safe — it controls the pipeline identity.


### 8.4 Step 2 — Configure the GitHub side

1. **Create the `production` environment** (the federated credential requires it): repo → **Settings → Environments → New environment** → name it exactly `production`.
2. **Add OIDC variables** to the `production` environment (these come from the bootstrap outputs — read them with Azure CLI):

```bash
az ad sp show --id $(az ad app list --display-name gh-deploy --query "[0].appId" -o tsv) `
  --query appId -o tsv                                   # → AZURE_CLIENT_ID

az account show --query tenantId -o tsv                  # → AZURE_TENANT_ID
az account show --query id -o tsv                        # → AZURE_SUBSCRIPTION_ID
```

In GitHub: **Settings → Environments → production → Environment secrets**:

| Secret | Value |
| --- | --- |
| `AZURE_CLIENT_ID` | appId of `gh-deploy` |
| `AZURE_TENANT_ID` | your tenant ID |
| `AZURE_SUBSCRIPTION_ID` | target subscription ID |


### 8.5 Step 3 — The workload deployment workflow
ommit and push:

```bash
git add .
git commit -m "Bootstrap workload pipeline"
git push origin main
```

Watch it run: **Actions** tab → the job should pick up on your self-hosted runner (`self-hosted` label). First apply takes ~35–40 minutes (Cognitive service account and app environment takes time).

> The runner has `Container Registry Repository Writer` **only** for `claims-ingestion-pipeline`, and the app identity has `Repository Reader` for the same repo — the build/push/pull chain works without ever exposing ACR credentials (both use managed identity).

### 8.6 Step 4 — End-to-end validation

With the apply complete, confirm the pipeline works with a sample claim PDF:

```bash
# Format the test document to match the parser's expected lines:
#   Claim ID: CLM-101 | Policy: POL-500 | Amount: 450.00

# The make-test-pdf.ps1 was used to generate the test-claims.pdf file
.\make-test-pdf.ps1

# Temporary allow public access to your local machine (You can use the portal as well)
$MY_IP = (Invoke-RestMethod https://api.ipify.org)
az storage account update -n stdataclaimsdev -g rg-claims-pipeline-demo --public-network-access Enabled --default-action Deny
az storage account network-rule add --account-name stdataclaimsdev -g rg-claims-pipeline-demo --ip-address $MY_IP

#Assign yourself blob contributor role
$MY_ID = az ad signed-in-user show --query id -o tsv  
$SA_ID = az storage account show -n stdataclaimsdev -g rg-claims-pipeline-demo --query id -o tsv 
az role assignment create `
  --assignee-object-id $MY_ID `
  --assignee-principal-type User `
  --role "Storage Blob Data Contributor" `
  --scope $SA_ID

# Upload test PDF file
az storage blob upload `
  --account-name stdataclaimsdev `
  --container-name quarantine `
  --name "test-claim-001.pdf" `
  --file ./test-claims.pdf `
  --auth-mode login `
  --overwrite

```
Expected outcome within 30 - 60s :

1. Orchestration completes; logs carry `correlation_id` end-to-end.
2. `curated/` contains `{stem}-curated-{instanceId}.json` with valid claims; metadata includes `correlation_id`, `orchestration_id`, `source_blob`.
3. A malformed record produces a companion `rejected/` artifact with per-record `errors` — the batch still processes.
4. Re-uploading the same PDF produces a `Skipping duplicate ingestion trigger` log line and **no** second Document Intelligence call.

```bash
# Follow processing in Log Analytics
$env:AZURE_EXTENSION_DIR = "$env:TEMP\azext"
az extension add --name log-analytics

$WS = az monitor log-analytics workspace show -g rg-claims-pipeline-demo -n law-claims-dev --query customerId -o tsv

az monitor log-analytics query --workspace $WS --analytics-query "ContainerAppConsoleLogs_CL | order by TimeGenerated desc | take 50 | project TimeGenerated, ContainerGroupName_s, Log_s" -o table
```
```kusto
# Reupload PDF file, and check log for duplicate detection
AppTraces
| where TimeGenerated > ago(30m)
| where Message has_any ("Skipping duplicate ingestion trigger", "Parsed quarantine PDF")
| project TimeGenerated, Message
| order by TimeGenerated desc
```
```bash

# Check pipeline output
az storage blob list `
  --account-name stdataclaimsdev `
  --container-name curated `
  --auth-mode login `
  -o table   

az storage blob list `
  --account-name stdataclaimsdev `
  --container-name rejected `
  --auth-mode login `
  -o table

# Reads your pipeline's run history and shows what each run produced. (Open network access, and grant yourself Table Contributor role on the storage account)
az storage entity query `
  --account-name sthostclaimsdev `
  --table-name ClaimsIngestionHubInstances `
  --auth-mode login `
  --query "items[].{Instance:PartitionKey, Status:RuntimeStatus, Created:CreatedTime, Completed:CompletedTime, Updated:LastUpdatedTime, Orchestrator:Name, ExecutionId:ExecutionId, Input:Input, Output:Output}" `
  -o json
```

### 8.7 Teardown

```bash

terraform destroy -var="github_pat_token=<PAT>"   # bootstrap, from local shell
```

> `prevent_deletion_if_contains_resources = false` and KV purge-on-destroy are set intentionally so demo teardown is clean — **do not carry those settings into production**.

### 8.8 Troubleshooting quick reference

| Symptom | Likely cause / fix |
| --- | --- |
| Runner never appears in GitHub | PAT lacks runner scope, or `github_owner`/`github_repo`/`reg_token_url` in `variable.tf` don't match the actual repo. Check job execution logs: `az containerapp job execution list ... --query "[].{name:name,status:properties.status}"` |
| `terraform init` fails with 403 on state blob | RBAC not propagated yet — the bootstrap grants `Storage Blob Data Contributor` on `rg-tfstate`; wait a minute and retry. Confirm you're on the self-hosted runner (PE-only storage) |
| OIDC login fails | Environment is not named exactly `production`, or the repo name in the federated credential subject doesn't match (case-sensitive) |
| Function never scales / queue backs up | Check the five KEDA rules reference existing queues; `AzureWebJobsStorage__*` env vars must use the host account's PE endpoints (they do in `local.app_env`) |
| `host.json` blob 403 during apply | `time_sleep.rbac` shortened or removed — RBAC needs ~30s to propagate before the deployer can write secrets to host storage |
| Document Intelligence 401/403 from the app | Runtime identity missing `Cognitive Services User` — verify `azurerm_role_assignment.all["app_cogsvc"]`; note `local_auth_enabled = false` means API keys will never work, only Entra ID |