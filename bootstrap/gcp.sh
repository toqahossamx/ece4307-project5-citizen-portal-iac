#!/usr/bin/env bash
# Run once in Google Cloud Shell, with your project selected.
set -euo pipefail; cd "$(dirname "$0")"; . ./subject.sh
PROJECT=$(gcloud config get-value project 2>/dev/null); [ -n "$PROJECT" ] || { echo "STOP: gcloud config set project YOUR_PROJECT_ID"; exit 1; }
NUMBER=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
gcloud services enable run.googleapis.com sqladmin.googleapis.com artifactregistry.googleapis.com secretmanager.googleapis.com \
  iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com cloudresourcemanager.googleapis.com
SA=p5iac-github@$PROJECT.iam.gserviceaccount.com
gcloud iam service-accounts describe "$SA" >/dev/null 2>&1 || gcloud iam service-accounts create p5iac-github
gcloud iam workload-identity-pools describe p5iac --location=global >/dev/null 2>&1 || gcloud iam workload-identity-pools create p5iac --location=global
gcloud iam workload-identity-pools providers describe github --location=global --workload-identity-pool=p5iac >/dev/null 2>&1 || \
  gcloud iam workload-identity-pools providers create-oidc github --location=global --workload-identity-pool=p5iac \
    --issuer-uri=https://token.actions.githubusercontent.com --attribute-mapping=google.subject=assertion.sub,attribute.repository_id=assertion.repository_id \
    --attribute-condition="assertion.repository_id == '$REPO_ID' && assertion.ref == 'refs/heads/main'"
sleep 15
gcloud iam service-accounts add-iam-policy-binding "$SA" --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/projects/$NUMBER/locations/global/workloadIdentityPools/p5iac/attribute.repository_id/$REPO_ID" >/dev/null
for r in run.admin cloudsql.admin artifactregistry.admin secretmanager.admin iam.serviceAccountAdmin iam.serviceAccountUser resourcemanager.projectIamAdmin; do
  gcloud projects add-iam-policy-binding "$PROJECT" --member="serviceAccount:$SA" --role="roles/$r" --condition=None >/dev/null; echo "granted $r"; done
echo; echo "Add these GitHub Actions variables:"
echo "  GCP_PROJECT_ID      = $PROJECT"
echo "  GCP_SERVICE_ACCOUNT = $SA"
echo "  GCP_WIF_PROVIDER    = projects/$NUMBER/locations/global/workloadIdentityPools/p5iac/providers/github"
