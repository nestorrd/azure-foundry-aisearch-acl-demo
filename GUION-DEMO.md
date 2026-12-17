# Foundry IQ demo guide

**Message for the customer:** "Both agents use Foundry IQ to retrieve evidence through MCP. The ACL agent sees only the documents the signed-in user is authorized to retrieve."

Start with the [architecture diagram](docs/foundry-rag-architecture.png) to show both MCP paths, private ingestion, and where document permissions are enforced.

## 1. Show the knowledge base

Open [Microsoft Foundry](https://ai.azure.com) with **New Foundry** enabled. In `proj-rag-demo`, go to **Build → Knowledge → `technical-documents-kb`**. Open `technical-documents-source` and point out that it references the existing `docs-tecnicos` search index. The indexer ingests the four documents from private Blob Storage; the knowledge base does not copy or reindex them.

The knowledge base uses `gpt-5-mini` for low-effort query planning and returns excerpts and references. The agent uses that evidence to write its answer. The same knowledge base can be used by multiple agents or include multiple knowledge sources. This demo uses one source.

## 2. Compare the agents

Open **Build → Agents → `agent-foundry-iq` → Playground**. Show the Foundry IQ knowledge base connection, which uses managed identity and calls `knowledge_base_retrieve` via MCP. Then run the same question in `agent-foundry-iq-acl`, which uses a separate knowledge base and a permission-filtered index.

| Prompt | What to highlight |
|---|---|
| What does error E07 mean on the AeroTherm X200? Answer in English and name the source document. | The high-pressure sensor fault and the manual citation. |
| What does E07 mean, and what are the extended warranty requirements for a five-year-old AeroTherm X200? Answer in English and cite the source for each part. | The knowledge base can plan separate searches for the error and the warranty. Look at which evidence was retrieved; do not infer coverage if the relevant terms are missing. |
| How much does the AeroTherm X500 cost? Answer only from the provided documents. | Neither agent should invent a price that it cannot find in the documentation. |

Use the execution trace to show the knowledge base call. The owner can also view the index and its indexed chunks in **Azure portal → Search service → Indexes → `docs-tecnicos` → Search explorer**.

## 3. Show the original documents

The original three PDFs and one Word file are under `data\blob` in the repository. The files are in Spanish; descriptions and demo prompts are in English. Use the local copies if you are not on an approved network with private connectivity to the live `documentos` container. Search result citations may point to a search result rather than an openable PDF.

The optional live-update example uploads `data\demo-en-vivo\Boletin_Tecnico_BT-2026-14.pdf` and reruns the indexer from a machine that can reach the private Blob endpoint. Ask about E07 for an X200 built in July 2026 before and after the update, using fresh chats. The point is that the knowledge base retrieves updated evidence without retraining the agent. Skip the upload if your demo machine cannot reach Blob Storage.

## 4. Show document-level permissions

Open **Build → Agents** in `proj-rag-demo` with the demo user's Entra account. These two agents have separate knowledge bases and knowledge sources:

| Agent | Knowledge base | Knowledge source | Index |
|---|---|---|---|
| `agent-foundry-iq` | `technical-documents-kb` | `technical-documents-source` | `docs-tecnicos` |
| `agent-foundry-iq-acl` | `technical-documents-acl-kb` | `technical-documents-acl-source` | `docs-tecnicos-acl` |

Ask both agents in fresh chats: **"According to Garantias_y_Tarifas_Servicio_2026.pdf, what are the 2026 service prices? Cite that exact file, and do not use other sources."** The standard agent can cite the warranty file. The ACL agent cannot retrieve it for the demo user. Ask the ACL agent **"According to the AeroTherm X200 technical manual, what does error E07 mean? Cite the manual and answer in English."** It should answer and cite the allowed manual.

The ACL index is a snapshot of the technical document chunks. The index, not the prompt, enforces document permissions using the signed-in user's delegated Entra identity. The two paths are intentionally kept side by side for the demo; the standard agent is not protected by the ACL.

Both agents and the ACL index are created automatically when the full deployment finishes. To list the chunks permitted for the current Azure CLI user without a title filter, run:

```powershell
.\scripts\demo-search-acl.ps1 -Subscription "<subscription GUID>"
```

To show the same result visually, open **Indexes → `docs-tecnicos` → Search explorer → JSON view** and compare the results with and without the following `filter` line. This is a query filter for illustration, not user authorization. The Search Explorer JSON editor does not supply the dedicated delegated-user header required for the native ACL demonstration.

```json
{
  "search": "*",
  "count": true,
  "select": "title,chunk_id",
  "filter": "title ne 'Garantias_y_Tarifas_Servicio_2026.pdf'"
}
```
