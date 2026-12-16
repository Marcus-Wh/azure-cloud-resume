# Azure Cloud Resume Portfolio

![Azure](https://img.shields.io/badge/Azure-Cloud-blue)
![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-CI/CD-green)
![Bicep](https://img.shields.io/badge/IaC-Bicep-orange)

My resume site, built as a small cloud application: a static front end on Azure Storage, a serverless visitor counter on Azure Functions and Table Storage, availability alerting and a KQL workbook in Azure Monitor, Azure Policy guardrails on the resource group, the whole stack defined in Bicep, and two GitHub Actions pipelines that deploy it without a single stored credential. It runs for $0 a month.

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
                        ┌───────────────────────────┐   availability   ┌──────────────────────┐
                        │ App Insights              │─── metric ──────▶│ Alert rule → email   │
                        │ → Log Analytics (0.1GB/d) │                  └──────────────────────┘
                        └─────────────▲─────────────┘   KQL ──▶ Workbook: visits, latency, errors
                                      │ AvailabilityData
                        ┌─────────────┴─────────────┐
                        │ availabilityProbe (timer) │  GET site + GET API every 5 min
                        └───────────────────────────┘

                         Guardrails
 Azure Policy on cloud-labs: allowed locations (Deny), storage/HTTPS/TLS baselines (Audit),
 required tag (report only), one documented waiver.  Defender for Cloud: free CSPM tier.

                         Deploy path
 git push main ──▶ GitHub Actions ──OIDC token──▶ Entra ID ──▶ short-lived access token
                     ├─ deploy.yml      site/**  → upload to $web      (Blob Data Contributor, site account only)
                     └─ deploy-api.yml  api/**   → test, publish code  (Website Contributor, function app only)
```

The site account and the API account are separate on purpose. The Functions host needs Blob Data Owner on its own storage, and giving that to the account that serves the public site would let the API overwrite the site. Split, a bug or compromise in the Function can touch its own package and one table, nothing else.

## How the visitor counter works

`site/script.js` calls the Function once per page load. The first load in a browser session sends `POST`, which adds one and returns the new total. Later loads in that session send `GET`, which only reads it, so refreshing doesn't inflate the number. If the API is slow or down the counter stays hidden rather than printing an error to every visitor.

The count is one entity in one table. Incrementing it is a read-modify-write, and two visitors arriving together could both read 41 and both write 42. Table Storage returns an ETag with each read and rejects an update carrying a stale one (HTTP 412), so the Function retries with a short random backoff until its write lands. Tested against the Azurite emulator with 40 simultaneous increments: 40 counted, none lost.

## Monitoring

Three questions I want answered without logging in: is the site up, is the counter up, and how is it being used.

**Availability.** A timer-triggered function (`api/src/functions/availabilityProbe.js`) runs every 5 minutes. It fetches the site and checks for the `visitor-api` meta tag (so a 200 from some other page doesn't count as up), then calls `GET /api/visitors` and checks the body is a count. GET only, so the probe never adds visits. Each result is sent to Application Insights as `AvailabilityData`, the same telemetry type the built-in availability tests write, so the Availability blade, the `availabilityResults` table and the `availabilityResults/availabilityPercentage` metric all work as normal.

**Alerting.** One metric alert on that metric, split by test name, so the site and the API alert independently and the email says which one broke. Window 15 minutes, threshold 50%: two of the last three checks have to fail. One dropped packet doesn't page anyone; a real outage pages within about 15 minutes. It goes to an action group, which emails the address in `RESUME_ALERT_EMAIL` when one is set (common alert schema).

**Workbook.** "Cloud resume: traffic and health" in the App Insights resource, defined in `infra/modules/workbook.json`. Summary tiles, visits per day, API latency (p50/p95/max per hour), calls vs failures, availability per check, and a table of recent failures that unions probe failures, failed requests and exceptions. Visits come from a `Visitor counted` trace written on each counted visit rather than from request counts, so the probe's traffic doesn't inflate them.

### Why a function instead of a Standard availability test

This is the decision I'd defend in a design review, because the obvious answer costs money.

| Option | Coverage | Cost at this design |
|---|---|---|
| Standard availability test, 2 URLs × 5 regions × every 5 min | Multi-region, Microsoft-run | ~86,000 runs/month × $0.0005 = **~$43/month** |
| Standard test, 2 URLs × 1 region × every 15 min | Single region | ~5,800 runs/month = ~$2.90/month |
| URL ping test (classic) | Multi-region | Free, but deprecated and removed in Sept 2028 |
| **Timer function in the existing app (chosen)** | Single region (West US 2) | ~8,600 executions/month, inside the Flex Consumption free grant: **$0** |

The trade-offs I accepted:

- **One vantage point.** The probe runs in West US 2, so it can't tell "down everywhere" from "unreachable from one region". For a resume site that's fine. For a customer-facing service I'd pay for Standard tests from at least five regions, which is also Microsoft's recommendation.
- **Shared fate with the API.** If the whole Function app is down, the probe doesn't run, and a metric alert with no data doesn't fire. The site check still covers the static site independently of the API's code, but not of the app's hosting. A Standard test is outside your blast radius; this isn't. Next step if that matters: a GitHub Actions schedule as a second, independent probe.
- **Custom code to maintain.** About 100 lines, unit tested (`api/test/availability.test.js`), using the identity and SDK the app already has. No new dependencies.

Telemetry is sent with the app's managed identity (it already holds Monitoring Metrics Publisher on App Insights), because local auth is disabled and the connection string alone can't write.

## Governance

Built-in Azure Policy definitions, assigned at the `cloud-labs` resource group in `infra/modules/governance.bicep`. Each effect was chosen for a reason:

| Policy | Effect | Why that effect |
|---|---|---|
| Allowed locations (`westus2`) | **Deny** | Residency is cheap to enforce and expensive to fix after the fact. Nothing legitimate here lives anywhere else. Global resources (action groups, alert rules) are exempt by the definition itself. |
| Storage: secure transfer only | Audit | Both accounts already comply. Audit reports drift without blocking a deploy. |
| Storage: no anonymous blob access | Audit | Same. The static website endpoint doesn't use this setting, so the site is unaffected. |
| Storage: minimum TLS 1.2 | Audit | Same. |
| Storage: Entra ID only, no shared keys | Audit, plus a **Waiver** | The API account complies. The site account can't: it also hosts my Cloud Shell file share, which Azure Files mounts with the account key. The exemption records the reason on the resource instead of leaving a red X everyone learns to ignore. |
| Function apps: HTTPS only | Audit | Complies. |
| Require a `project` tag | Report only (`DoNotEnforce`) | That built-in can only Deny, and the site account keeps the tags Cloud Shell gave it. Enforcing would block every redeploy of `main.bicep`. `DoNotEnforce` still evaluates, so the gap shows in the compliance view. |

None of the assignments modify resources, so none need a managed identity. Policy has no charge.

**Defender for Cloud** (`infra/defender.bicep`, subscription scope) pins the Cloud Security Posture Management plan to the Free tier and sets the security contact. Free gives secure score, recommendations against the Microsoft cloud security benchmark, and asset inventory. It doesn't give threat detection, which comes from the paid per-resource plans; those stay off. Declaring the free tier in code means a portal click that starts a paid trial shows up as drift in what-if.

### What I'd change at a larger scale (AZ-305 notes)

- Assign at a **management group**, not a resource group, and group the definitions into one **initiative** so they're versioned and assigned together.
- Promote the Audit policies to Deny once compliance has been clean for a while; start with Audit so you learn what you'd break first.
- Use Modify or DeployIfNotExists for things that can be remediated automatically (diagnostic settings, tags), with a user-assigned identity shared across those assignments.
- Route alerts through alert processing rules so maintenance windows can suppress them centrally.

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

The design target is $0 a month, and nothing here bills a fixed fee. Every line below was checked against the Azure retail price list (West US 2, Dec 2026).

- **Flex Consumption, on demand, 512 MB.** Billed per execution and GB-second after a monthly free grant that a personal site won't come close to. Max instances is pinned at 40, the plan minimum, to cap a traffic spike.
- **Table and blob storage.** A few KB. Fractions of a cent.
- **Log Analytics.** 0.1 GB/day ingestion cap, well inside the free allowance. The probe adds roughly 50 MB a month.
- **Availability probe.** About 8,600 timer runs a month, inside the Flex Consumption free grant. See the table under Monitoring for what the managed alternative would cost.
- **Alert rule.** Watches 2 metric time series; the first 10 are free.
- **Action group.** First 1,000 emails a month are free.
- **Workbook, Azure Policy, Defender for Cloud Free tier.** No charge.
- **Budget alert.** Optional, emails at 80% of a $5 monthly budget on the resource group. Set `budgetContactEmails` in `infra/main.bicepparam`.

Check current rates on the [Azure Functions pricing page](https://azure.microsoft.com/pricing/details/functions/) before deploying.

## Deploying the infrastructure

Bicep is deployed by hand rather than from CI, so nothing gets created without a person running it.

```powershell
az login --tenant <CloudLab tenant id>

# Where alerts and Defender notifications go. Read by the .bicepparam files,
# so the address is never committed.
$env:RESUME_ALERT_EMAIL = 'you@example.com'

# Object ID of the pipeline's service principal
# → put it in deployPrincipalId in infra/main.bicepparam
az ad sp list --display-name gh-azure-cloud-resume --query "[0].id" -o tsv

# Preview. Read this before going further: it shows exactly what changes on
# the existing site account as well as what gets created.
az deployment group what-if -g cloud-labs -f infra/main.bicep -p infra/main.bicepparam

# Deploy
az deployment group create -g cloud-labs -f infra/main.bicep -p infra/main.bicepparam `
  --query properties.outputs

# Defender for Cloud (subscription scope), same pattern
az deployment sub what-if -l westus2 -f infra/defender.bicep -p infra/defender.bicepparam
az deployment sub create  -l westus2 -f infra/defender.bicep -p infra/defender.bicepparam
```

Before the first deploy with governance on, check `allowedLocations` in `main.bicepparam` covers every region already in the group, or redeploys of those resources will be denied:

```powershell
az resource list -g cloud-labs --query "[].location" -o tsv | sort -u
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
│   ├── src/functions/availabilityProbe.js  timer: checks site + API every 5 min
│   ├── src/counter.js              ETag-checked increment with retry
│   ├── src/availability.js         probe checks and AvailabilityData telemetry
│   └── test/                       node:test unit tests
├── infra/
│   ├── main.bicep              the whole stack (resource group scope)
│   ├── main.bicepparam
│   ├── modules/
│   │   ├── monitoring.bicep    action group, availability alert, workbook
│   │   ├── workbook.json       the workbook's KQL and layout
│   │   └── governance.bicep    policy assignments and the Cloud Shell waiver
│   ├── defender.bicep          Defender for Cloud free tier (subscription scope)
│   └── defender.bicepparam
└── .github/workflows/
    ├── deploy.yml              site/ → $web on push to main
    └── deploy-api.yml          test on PRs, publish api/ on push to main
```

## Future improvements

- Custom domain with managed TLS
- Infrastructure what-if as a PR check (needs a read-only federated credential for pull requests)
- A second, independent availability probe from GitHub Actions, so an outage of the Function app itself still alerts
- Policy as an initiative at management group scope

---

## Author

**Marcus White**
Cloud & Network Engineering student, Western Governors University

GitHub: https://github.com/Marcus-Wh
LinkedIn: https://www.linkedin.com/in/marcus-white-8b2030335

## License

Open source, available for educational purposes.
