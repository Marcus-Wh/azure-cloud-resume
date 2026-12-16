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
