# Azure Cloud Resume Portfolio

![Azure](https://img.shields.io/badge/Azure-Cloud-blue)
![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-CI/CD-green)
![Bicep](https://img.shields.io/badge/IaC-Bicep-orange)

My resume site, built as a small cloud application: a static front end on Azure Storage, a serverless visitor counter on Azure Functions and Table Storage, the whole stack defined in Bicep, and two GitHub Actions pipelines that deploy it without a single stored credential.

**Live site:** https://marcuscloudresume.z5.web.core.windows.net

---

## Architecture

```
                         Request path
 ┌──────────┐  GET /    ┌───────────────────────────┐
 │ Browser  │──────────▶│ Storage static website    │  marcuscloudresume / $web
 │          │           └───────────────────────────┘
 │          │  POST /api/visitors (CORS: site origin only)
 │          │──────────▶┌───────────────────────────┐  managed identity  ┌──────────────────┐
 └──────────┘           │ Function App (Flex Cons.) │───────────────────▶│ Table: visitors  │
                        │ Node 22, HTTP trigger     │  Table Data        │ (api storage)    │
                        └─────────────┬─────────────┘  Contributor on    └──────────────────┘
                                      │ telemetry      this table only
                                      ▼
                        ┌───────────────────────────┐
                        │ App Insights → Log Analytics (0.1 GB/day cap)
                        └───────────────────────────┘

                         Deploy path
 git push main ──▶ GitHub Actions ──OIDC token──▶ Entra ID ──▶ short-lived access token
                     ├─ deploy.yml      site/**  → upload to $web      (Blob Data Contributor, site account only)
                     └─ deploy-api.yml  api/**   → test, publish code  (Website Contributor, function app only)
```

The site account and the API account are separate on purpose. The Functions host needs Blob Data Owner on its own storage, and giving that to the account that serves the public site would let the API overwrite the site. Split, a bug or compromise in the Function can touch its own package and one table, nothing else.

## How the visitor counter works

`site/script.js` calls the Function once per page load. The first load in a browser session sends `POST`, which adds one and returns the new total. Later loads in that session send `GET`, which only reads it, so refreshing doesn't inflate the number. If the API is slow or down the counter stays hidden rather than printing an error to every visitor.

The count is one entity in one table. Incrementing it is a read-modify-write, and two visitors arriving together could both read 41 and both write 42. Table Storage returns an ETag with each read and rejects an update carrying a stale one (HTTP 412), so the Function retries with a short random backoff until its write lands. Tested against the Azurite emulator with 40 simultaneous increments: 40 counted, none lost.

## Security decisions

| Decision | Why |
|---|---|
| OIDC federation for both pipelines | No client secret exists to leak or rotate. Entra trusts only `repo:Marcus-Wh/azure-cloud-resume:ref:refs/heads/main`. |
| One role per identity, narrowest scope | Pipeline: blob write on the site account, publish on the function app. Function: Table Data Contributor on the `visitors` table itself, not the account. |
| `allowSharedKeyAccess: false` on the API storage account | The Function and the pipeline use Entra ID only. The site account keeps keys on because it also hosts the Cloud Shell file share, which mounts with the key. |
| App Insights `DisableLocalAuth` | Telemetry needs the app's Entra token, so a leaked connection string can't write junk into it. |
| CORS limited to the site origin | Browsers on other sites can't call the API. |
| Only `site/` is published | The repo's `.git/`, workflows and README never reach the public container. |

## Cost

The design target is $0 a month, and nothing here bills a fixed fee.

- **Flex Consumption, on demand, 512 MB.** Billed per execution and GB-second after a monthly free grant that a personal site won't come close to. Max instances is pinned at 40, the plan minimum, to cap a traffic spike.
- **Table and blob storage.** A few KB. Fractions of a cent.
- **Log Analytics.** 0.1 GB/day ingestion cap, well inside the free allowance.
- **Budget alert.** Optional, emails at 80% of a $5 monthly budget on the resource group. Set `budgetContactEmails` in `infra/main.bicepparam`.

Check current rates on the [Azure Functions pricing page](https://azure.microsoft.com/pricing/details/functions/) before deploying.

## Deploying the infrastructure

Bicep is deployed by hand rather than from CI, so nothing gets created without a person running it.

```powershell
az login --tenant <CloudLab tenant id>

# Object ID of the pipeline's service principal
# → put it in deployPrincipalId in infra/main.bicepparam
az ad sp list --display-name gh-azure-cloud-resume --query "[0].id" -o tsv

# Preview. Read this before going further: it shows exactly what changes on
# the existing site account as well as what gets created.
az deployment group what-if -g cloud-labs -f infra/main.bicep -p infra/main.bicepparam

# Deploy
az deployment group create -g cloud-labs -f infra/main.bicep -p infra/main.bicepparam `
  --query properties.outputs
```

Then, from the outputs:

1. Set the repository variable the API pipeline looks for:
   `gh variable set FUNCTION_APP_NAME --body <functionAppName> --repo Marcus-Wh/azure-cloud-resume`
2. Run **Test and deploy visitor API** from the Actions tab (or push a change under `api/`).
3. Paste `visitorApiUrl` into the `visitor-api` meta tag in `site/index.html` and push. The counter appears.

The static website setting itself is a data-plane switch Bicep can't flip. It's already on for `marcuscloudresume`; on a fresh rebuild the one-time command is in a comment at the top of `infra/main.bicep`.

## Running the API locally

Needs [Azure Functions Core Tools](https://learn.microsoft.com/azure/azure-functions/functions-run-local) and [Azurite](https://learn.microsoft.com/azure/storage/common/storage-use-azurite).

```bash
cd api
cp local.settings.example.json local.settings.json
npm install
npm test          # unit tests, no emulator needed
azurite-table &   # then:
func start        # http://localhost:7071/api/visitors
```

## Project structure

```
.
├── site/                       published to $web, nothing else is
│   ├── index.html
│   ├── style.css
│   ├── script.js               visitor counter client
│   ├── assets/                 CV, favicon, social preview image
│   └── certs/                  certification PDFs
├── api/                        Azure Function (Node 22, v4 programming model)
│   ├── src/functions/visitors.js   HTTP trigger: GET reads, POST increments
│   ├── src/counter.js              ETag-checked increment with retry
│   └── test/                       node:test unit tests
├── infra/
│   ├── main.bicep              the whole stack
│   └── main.bicepparam
└── .github/workflows/
    ├── deploy.yml              site/ → $web on push to main
    └── deploy-api.yml          test on PRs, publish api/ on push to main
```

## Future improvements

- Custom domain with managed TLS
- Infrastructure what-if as a PR check (needs a read-only federated credential for pull requests)

---

## Author

**Marcus White**
Cloud & Network Engineering student, Western Governors University

GitHub: https://github.com/Marcus-Wh
LinkedIn: https://www.linkedin.com/in/marcus-white-8b2030335

## License

Open source, available for educational purposes.
