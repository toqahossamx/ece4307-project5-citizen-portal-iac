# Sets SUBJECT, OWNER_ID and REPO_ID for the GitHub repository in $GH_REPO (public repositories only).
GH_REPO=${GH_REPO:-toqahossamx/ece4307-project5-citizen-portal-iac}
json=$(curl -fsS "https://api.github.com/repos/$GH_REPO") || { echo "STOP: cannot read $GH_REPO. Is it public?"; exit 1; }
SUBJECT=$(echo "$json" | jq -r '"repo:\(.owner.login)@\(.owner.id)/\(.name)@\(.id):ref:refs/heads/main"')
REPO_ID=$(echo "$json" | jq -r .id)
echo "Only this may deploy: $SUBJECT"
