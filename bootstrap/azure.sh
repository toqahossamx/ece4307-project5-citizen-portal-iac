#!/usr/bin/env bash
# Run once in Azure Cloud Shell (Bash).  Usage: bash bootstrap/azure.sh swedencentral
set -euo pipefail; cd "$(dirname "$0")"; . ./subject.sh
LOCATION=${1:-}
SUB=$(az account show --query id -o tsv); TENANT=$(az account show --query tenantId -o tsv)
if [ -z "$LOCATION" ]; then
  echo "Student subscriptions only allow some regions. Allowed here (empty = no limit):"
  az policy assignment list --query "[].parameters.listOfAllowedLocations.value[]" -o tsv
  echo "Run again with one of them: bash bootstrap/azure.sh REGION"; exit 0
fi
for p in Microsoft.App Microsoft.ContainerRegistry Microsoft.DBforPostgreSQL Microsoft.ManagedIdentity Microsoft.Network Microsoft.OperationalInsights; do
  echo "registering $p"; az provider register --namespace $p --wait; done
az group create -n p5iac-bootstrap -l "$LOCATION" -o none
az identity create -g p5iac-bootstrap -n p5iac-github -o none
CLIENT=$(az identity show -g p5iac-bootstrap -n p5iac-github --query clientId -o tsv)
PRINCIPAL=$(az identity show -g p5iac-bootstrap -n p5iac-github --query principalId -o tsv)
az identity federated-credential create -g p5iac-bootstrap --identity-name p5iac-github -n github-main \
  --issuer https://token.actions.githubusercontent.com --audiences api://AzureADTokenExchange --subject "$SUBJECT" -o none
sleep 20
for role in "Contributor" "Role Based Access Control Administrator"; do
  az role assignment create --assignee-object-id "$PRINCIPAL" --assignee-principal-type ServicePrincipal --role "$role" --scope "/subscriptions/$SUB" -o none; done
echo; echo "Add these GitHub Actions variables:"
printf '  %-21s = %s\n' AZURE_CLIENT_ID "$CLIENT" AZURE_TENANT_ID "$TENANT" AZURE_SUBSCRIPTION_ID "$SUB" AZURE_LOCATION "$LOCATION"
