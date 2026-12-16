using './main.bicep'

// Matches what's live today. Change only if you know the account differs.
param siteStorageAccountName = 'marcuscloudresume'
param siteStorageSku = 'Standard_LRS'

// Object ID (not the app/client ID) of the gh-azure-cloud-resume service principal:
//   az ad sp list --display-name gh-azure-cloud-resume --query "[0].id" -o tsv
param deployPrincipalId = ''

// Add your address to get an email at 80% of the monthly budget.
param budgetContactEmails = []
param monthlyBudget = 5

// Availability alerts and Defender notifications go here. Read from the
// environment so the address never lands in the repo:
//   $env:RESUME_ALERT_EMAIL = 'you@example.com'
param alertEmail = readEnvironmentVariable('RESUME_ALERT_EMAIL', '')

// Every region a resource in cloud-labs lives in today. The allowed-locations
// policy denies anything else, including updates to a resource outside it.
param allowedLocations = ['westus2']
