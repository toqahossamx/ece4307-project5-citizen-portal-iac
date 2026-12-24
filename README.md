# ECE4307 Case Study 5: Citizen Portal, version 2 (Infrastructure as Code)

The same portal as version 1, but **every cloud resource is declared in Terraform** and deployed by GitHub Actions to three clouds. Mock data only.

| | AWS (`stacks/aws`) | Azure (`stacks/azure`) | GCP (`stacks/gcp`) |
| --- | --- | --- | --- |
| Region | eu-west-1 | chosen at setup | europe-west1 |
| App | ECS Fargate, 2 containers, load balancer | Container Apps, 2 replicas | Cloud Run |
| Database | RDS PostgreSQL, private subnets | PostgreSQL Flexible Server, private subnet | Cloud SQL, IAM-checked connector only |
| Secrets | SSM Parameter Store | Container Apps secrets | Secret Manager |
| Also | IAM roles, jump server, WORM ledger, Lambda alerts, dashboard, Cloudflare | managed identity, private DNS | dedicated service account |

## How a change goes live

Pull request: smoke tests, code scan, image scan, `terraform validate` for all three stacks. Merge to `main`: `terraform plan` and `apply` on each cloud that has been set up. Logins use OIDC, so no cloud access key is stored.

## One-time setup

1. AWS CloudShell: `bash bootstrap/aws.sh`
2. Azure Cloud Shell: `bash bootstrap/azure.sh` lists the regions, then `bash bootstrap/azure.sh REGION`
3. Google Cloud Shell: `bash bootstrap/gcp.sh`

Each prints the GitHub Actions variables to add. AWS also needs the variable `CLOUDFLARE_ZONE_ID` and the secrets `CLOUDFLARE_API_TOKEN` (permission Zone, DNS, Edit on one zone) and `ALERT_EMAIL`. A cloud without its variables is skipped.

Cloudflare: the firewall and rate-limit rules of version 1 cover the whole domain, so they protect this site too. Add one request header rule, `origin-secret-iac`, for hostname `iac.<domain>`, header `X-Origin-Secret`, value from SSM `/p5iac/origin_secret` in eu-west-1.

## Delete

Actions > destroy > Run workflow, once per cloud. Then delete the `p5iac-bootstrap` CloudFormation stack, the state bucket and the Azure `p5iac-bootstrap` resource group.

Destroy this version **before** running version 1's `99_teardown.sh`: that script removes the GitHub login provider that both versions share.
