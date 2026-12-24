# Cloudflare adds X-Origin-Secret to every request for this site.
# A cloudflare_ruleset resource would take over ALL header rules of the domain, including version 1's.
# So this adds, and later removes, exactly one rule through Cloudflare's API.
resource "terraform_data" "origin_header" {
  input            = { zone = var.cloudflare_zone_id, rule = "origin-secret-iac" }
  triggers_replace = [local.host, sha256(random_password.origin.result)]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    environment = {
      ZONE   = var.cloudflare_zone_id
      RULE   = "origin-secret-iac"
      HOST   = local.host
      SECRET = random_password.origin.result
    }
    command = <<-EOT
      set -euo pipefail
      api="https://api.cloudflare.com/client/v4/zones/$ZONE/rulesets"
      auth="Authorization: Bearer $CLOUDFLARE_API_TOKEN"
      current=$(curl -fsS -H "$auth" "$api/phases/http_request_late_transform/entrypoint")
      set_id=$(echo "$current" | jq -r .result.id)
      for id in $(echo "$current" | jq -r --arg r "$RULE" '.result.rules[]? | select(.description == $r) | .id'); do
        curl -fsS -X DELETE -H "$auth" "$api/$set_id/rules/$id" > /dev/null
      done
      jq -n '{description: env.RULE, action: "rewrite", expression: ("(http.host eq \"" + env.HOST + "\")"),
              action_parameters: {headers: {"X-Origin-Secret": {operation: "set", value: env.SECRET}}}}' \
        | curl -fsS -X POST -H "$auth" -H "Content-Type: application/json" --data @- "$api/$set_id/rules" > /dev/null
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      ZONE = self.output.zone
      RULE = self.output.rule
    }
    command = <<-EOT
      set -euo pipefail
      api="https://api.cloudflare.com/client/v4/zones/$ZONE/rulesets"
      auth="Authorization: Bearer $CLOUDFLARE_API_TOKEN"
      current=$(curl -fsS -H "$auth" "$api/phases/http_request_late_transform/entrypoint")
      set_id=$(echo "$current" | jq -r .result.id)
      for id in $(echo "$current" | jq -r --arg r "$RULE" '.result.rules[]? | select(.description == $r) | .id'); do
        curl -fsS -X DELETE -H "$auth" "$api/$set_id/rules/$id" > /dev/null
      done
    EOT
  }
}
