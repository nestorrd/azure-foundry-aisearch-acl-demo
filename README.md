# Demo: RAG with Microsoft Foundry and Azure Blob Storage

This demo shows how two **Microsoft Foundry** agents use **Foundry IQ** knowledge bases via **MCP** to answer questions with citations from documents stored in **Azure Blob Storage**:

| Source | Contents (fictional company *Contoso Climate Systems*) | Retrieval method |
|---|---|---|
| **Azure Blob Storage** | Technical documentation: AeroTherm X200 manual, warranties and pricing, safety procedure, and support FAQs (PDF and DOCX) | **Indexed RAG**: AI Search chunks, vectorizes (embeds), and indexes the documents. Hybrid search combines text, vectors, and the semantic ranker. |

![Foundry RAG demo architecture: Foundry IQ and MCP, document-level permissions, private Blob ingestion, and observability](docs/foundry-rag-architecture.png)

[Editable Excalidraw source](docs/foundry-rag-architecture.excalidraw)

The RAG flow uses managed identities and Microsoft Entra ID. Foundry and Storage do not support local keys in this configuration; AI Search supports keys as well as Entra ID, and the telemetry connection uses an Application Insights connection string. Foundry and Search endpoints are public. In private mode, public network access to Blob Storage is disabled. Use only the fictional demo data.

---

## 1. Requirements

- A recent **Azure CLI** (`az upgrade`). Bicep is installed the first time it is needed.
- Permissions to create infrastructure in the subscription. The demo roles are assigned separately and only to its resources. `Contributor` cannot assign them; an authorized account can run that step at the demo resource group scope, without requiring subscription `Owner`.
- Regional quota for `gpt-5-mini` (GlobalStandard) and `text-embedding-3-large` (Standard). The default region is **swedencentral**.
- PowerShell 7 (`pwsh`), including when using Bash (macOS, Linux, WSL, or Git Bash) for the full deployment.
- Sign in to Azure CLI as the Microsoft Entra user who will test the ACL agent.

## 2. Validate before deploying (recommended)

`validate.ps1` / `validate.sh` validate the Bicep files **without creating anything** in Azure:

1. Build (`az bicep build`) and lint (`az bicep lint`) `main.bicep` and each module. No sign-in is required.
2. Check that the models are available in the region and that quota is available.
3. Run ARM pre-deployment validation (`az deployment sub validate`) to check schemas, API versions, names, policies, and permissions.
4. Run `az deployment sub what-if` to list the resources that would be created.

```powershell
./validate.ps1 -Subscription "<subscription GUID>" -SkipLogin
./validate.ps1 -Offline                     # build and lint only; no sign-in
```
```bash
bash validate.sh --subscription "<subscription GUID>" --skip-login
./validate.sh --offline
```

All output is written to `validation.log`. If something fails, that file contains the full details.

## 3. Deploy (one command)

**Windows (PowerShell):**
```powershell
cd foundry-rag-demo
.\deploy.ps1 -Subscription "<subscription GUID>" -SkipLogin
```

**macOS / Linux / WSL / Git Bash:**
```bash
cd foundry-rag-demo
bash deploy.sh --subscription "<subscription GUID>" --skip-login
```

Use the **exact subscription GUID**, not its name, for both creation and cleanup. If you do not have an active Azure CLI session, omit `-SkipLogin` (`--skip-login`). To sign in to a specific tenant, add `-TenantId <GUID>` (`--tenant`). On Windows, if PowerShell blocks downloaded scripts, you can run the Bash commands from Git Bash.

The script performs the following steps (about 15–20 minutes in total):

1. Run `az login` and select the subscription.
2. Check the resource providers and require the model versions and SKUs to be available in the region.
3. Deploy `infra/main.bicep` to create `rg-ragdemo` with Foundry, a project, models, AI Search, Storage, Application Insights, and connections. Then apply the role assignments from `infra/modules/rbac.bicep` to those resources.
4. Upload `data/blob/*` to the `documents` container.
5. Create the data source, `technical-docs` index, skillset (chunking and embeddings), and indexer in AI Search, then wait for indexing to complete.
6. Create the `technical-docs-acl` copy with document-level permissions and configure a separate knowledge base and source for each agent: `agent-foundry-iq` and `agent-foundry-iq-acl`.
7. Write `demo/.env` only after both agents return answers with citations and the ACL knowledge base applies the expected permissions.

> If a deployment fails partway through, fix the error and rerun it with the same subscription, environment, and region, or run cleanup to start over. Do not deploy and clean up the same environment in parallel.

### If the operator account cannot assign roles

1. Create the infrastructure with `--infra-only` (`-Mode InfraOnly` in PowerShell). If it already exists, do not repeat this step. The script displays the account's **ARM Object ID** in the subscription tenant.
2. From a session authorized to run ARM deployments and assign the required roles in that resource group, run `bash deploy.sh --subscription "<GUID>" --env ragdemo --rbac-only --operator-object-id "<operator user Object ID>"` (in PowerShell: `.\deploy.ps1 -Subscription "<GUID>" -EnvironmentName ragdemo -Mode RbacOnly -OperatorObjectId "<operator user Object ID>"`). Use `--skip-login` / `-SkipLogin` to reuse the session that already has access.
3. As the operator account, run the deployment with `--skip-rbac` (`-Mode SkipRbac`) to initialize the data, index, and agent without requesting IAM changes again.

The assignments allow Search to read Blob and generate embeddings, the Foundry account and project identities to query Search, and the operator to upload data and use the agent. `Foundry Project Manager` alone cannot grant the required Blob, Search, and OpenAI roles.

### Deploy with private Blob Storage

This workflow is for the MngEnvMCAP environment. Run it from the repository root in PowerShell 7, replacing the placeholder with the subscription GUID. `-PrivateBlob` disables public network access to Storage and uses Bicep to request a Search *Shared Private Link* named `ragdemo-blob` to the `blob` subresource.

1. Create the infrastructure and assign the roles:

   ```powershell
   $subscription = "<GUID>"
   .\deploy.ps1 -Subscription $subscription -SkipLogin -Mode InfraOnly -PrivateBlob
   .\deploy.ps1 -Subscription $subscription -SkipLogin -Mode RbacOnly
   ```

2. As the Storage owner or an authorized user, go to **Storage account → Networking → Private endpoint connections** and approve the `ragdemo-blob` request from Search. It must show **Approved** and **Succeeded** in Search. This approval is explicit; Bicep requests the link but does not approve it.
3. Upload the files over the private network and initialize Search, the knowledge bases, and both agents. The upload script uses an ephemeral VM with no public IP and deletes the auxiliary resource group when finished. `ResumePrivateBlob` does not reprovision Storage:

   ```powershell
   .\scripts\private-upload.ps1 -Subscription $subscription
   .\deploy.ps1 -Subscription $subscription -SkipLogin -Mode ResumePrivateBlob
   ```

For Bash, the equivalent `deploy.sh` steps are `--infra-only --private-blob`, `--rbac-only`, and `--resume-private-blob`. The private upload script requires PowerShell 7. Validate this configuration with `.\validate.ps1 -Subscription $subscription -SkipLogin -PrivateBlob` or `bash validate.sh --subscription "<GUID>" --skip-login --private-blob`.

## 4. Try it out

- **Portal**: Go to https://ai.azure.com → project `proj-rag-demo` → **Build → Agents → Playground** for `agent-foundry-iq` or `agent-foundry-iq-acl`.
- **Console** (shows the tool used by the agent and its citations):
  ```bash
  cd demo
  pip install -r requirements.txt
  python chat.py
  python chat.py agent-foundry-iq-acl
  ```

For sample questions and the complete demo guide, see **[DEMO-GUIDE.md](DEMO-GUIDE.md)**.

### Foundry IQ comparison

Both deployment entry points run `scripts/configure-foundry-iq.ps1` after indexing. The setup creates the ACL snapshot for the signed-in user and provisions both agents with separate knowledge bases and sources. A repeat deployment with the same data and user preserves the ACL grants; the snapshot is not continuously synced.

In **New Foundry → Build → Knowledge**, open `technical-documents-kb` or `technical-documents-acl-kb`. They query `technical-docs` and `technical-docs-acl`, respectively. In **Build → Agents**, compare how `agent-foundry-iq` and `agent-foundry-iq-acl` answer the same prompt.

The original documents are in `data\blob`. To browse the live `documents` container, use Microsoft Entra authentication from a network with access to a Blob private endpoint and private DNS. The shared private link used by the indexer is not a client access path.

For the document-permissions comparison, see [the ACL demo in the demo guide](DEMO-GUIDE.md#4-show-document-level-permissions). It uses a separate index, knowledge source, knowledge base, and `agent-foundry-iq-acl` agent.

## 5. Repository structure

```
foundry-rag-demo/
├── validate.ps1 / validate.sh      # Build, lint, ARM validation, and what-if (creates nothing)
├── deploy.ps1 / deploy.sh          # Sign-in + Bicep + data + index + agent
├── cleanup.ps1 / cleanup.sh        # Delete the demo resource group and release retained names
├── infra/
│   ├── main.bicep                  # Subscription scope: creates the resource group and orchestrates modules
│   └── modules/
│       ├── foundry.bicep            # AIServices resource + project + model deployments
│       ├── search.bicep             # Azure AI Search (Basic, semantic ranker)
│       ├── search-private-blob.bicep # Optional Shared Private Link from the indexer to Blob
│       ├── storage.bicep            # Storage + 'documents' container (no keys)
│       ├── monitoring.bicep         # Log Analytics + Application Insights
│       ├── connections.bicep        # Resource connections: AI Search, Blob, App Insights
│       └── rbac.bicep               # Roles for managed identities and your user
├── search/                          # AI Search definitions (templates with __PLACEHOLDERS__)
├── agents/                          # Definitions for the two Foundry IQ agents
├── data/
│   ├── blob/                        # 3 PDFs + 1 DOCX uploaded to Blob
│   └── live-update/                 # Technical bulletin for the "fresh data" demo
├── scripts/live-demo-update.ps1/.sh # Upload the bulletin and reindex during the demo
└── demo/chat.py                     # Console client (azure-ai-projects 2.x SDK)
```

All five sample documents are in English:

| File | Purpose |
|---|---|
| `data/blob/AeroTherm_X200_Technical_Manual.pdf` | Technical specifications, installation, error codes, and maintenance |
| `data/blob/Warranties_and_Service_Rates_2026.pdf` | Warranty conditions, service rates, SLAs, and exclusions; restricted in the ACL demo |
| `data/blob/Technical_Service_Safety_Procedure.pdf` | Safety requirements for technical service |
| `data/blob/Technical_Support_FAQ.docx` | Level 1 support questions and answers |
| `data/live-update/Technical_Bulletin_BT-2026-14.pdf` | Optional live update for false E07 errors |

These names are also used in citations and exact-title ACL filters. If you have an older deployment with different names or source documents, use a fresh demo environment to avoid mixing old blobs, indexes, or ACL snapshots with the English dataset. No deployed resources are renamed automatically.

## 6. Useful parameters

| PowerShell | Bash | Default | Description |
|---|---|---|---|
| `-EnvironmentName` | `--env` | `ragdemo` | Resource group name (`rg-<name>`) and unique-name seed |
| `-Location` | `--location` | `swedencentral` | Region (other supported regions include `eastus2` and `francecentral`*) |
| `-ChatModel` / `-ChatModelVersion` | `--chat-model` / `--chat-model-version` | `gpt-5-mini` / `2025-08-07` | Model used by both agents and Foundry IQ query planning |
| `-EmbeddingModel` | `--embedding-model` | `text-embedding-3-large` | Embeddings (`text-embedding-3-small` also works) |
| `-PrivateBlob` | `--private-blob` | No | Requests the private link and disables public network access to Blob. During deployment, use only with `InfraOnly` / `--infra-only`. |
| `-Force` | `--yes` | — | Do not prompt for confirmation |

\* Check model and semantic ranker availability if you change regions.

## 7. Troubleshooting

| Symptom | Cause / solution |
|---|---|
| `InsufficientQuota` when deploying models | Lower `chatModelCapacity` / `embeddingModelCapacity` in `main.bicep` or change regions. |
| `RequestDisallowedByPolicy` | An Azure Policy in the subscription blocks an operation (for example, public access). Review the error message; it identifies the policy and resource. |
| Name already in use (`CustomDomainInUse`) | A Foundry resource is still in soft delete. Run `cleanup` or use another `-EnvironmentName`. |
| The indexer returns 403 | Role assignments may still be propagating. Wait 2–3 minutes, then select **Run** in AI Search → Indexers. |
| The agent does not use the tool | Check that the index contains documents (AI Search → Search explorer) and ask a specific question. |

## 8. Costs and cleanup

- AI Search Basic: approximately USD 75/month (about USD 2.50/day). The remaining services are pay-as-you-go and cost only a few cents for a demo. Application Insights / Log Analytics costs are negligible.
- When you are finished, use the same GUID and environment used during creation:

  ```powershell
  .\cleanup.ps1 -Subscription "<subscription GUID>" -EnvironmentName ragdemo
  ```

  ```bash
  bash cleanup.sh --subscription "<subscription GUID>" --env ragdemo
  ```

- To confirm, enter `rg-ragdemo` (or your environment's resource group name). Use `-Force` / `--yes` only for non-interactive execution. Even in that mode, groups without the demo tags or containing unrelated resources are not deleted.
- Deletion is **irreversible**: it purges the Foundry account, permanently deletes Log Analytics, and then deletes the resource group with the remaining services and data. This allows you to reuse the same environment without waiting for Foundry or Log Analytics retention periods, subject to Azure propagation. Use the script instead of deleting the resource group directly in the portal. If the script fails, fix the error and run it again.
