#!/usr/bin/env bash
# Same tests as the course's Lab 7, plus nikto. Only for your OWN site.
# Usage: bash scripts/attacks.sh iac.cloudcourseaast221004061.dpdns.org before     (no rules yet)
#        bash scripts/attacks.sh iac.cloudcourseaast221004061.dpdns.org after      (rules on)
B=${1:?usage: attacks.sh app.example.com before|after}; LABEL=${2:-run}
case $B in http*) ;; *) B=https://$B ;; esac; B=${B%/}
mkdir -p "$HOME/evidence"; exec > >(tee "$HOME/evidence/attacks-$LABEL.txt")
t() { printf '%-28s %s\n' "$1" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${@:2}")"; }
echo "=== $LABEL: $B, $(date)"
t "baseline GET /"         "$B/"
t "SQL injection: union"   "$B/search?q=1%27%20UNION%20SELECT%20username,password%20FROM%20users--"
t "SQL injection: or 1=1"  "$B/search?q=%27%20or%201%3D1--"
t "XSS"                    "$B/search?q=%3Cscript%3Ealert(1)%3C/script%3E"
t "path traversal"         "$B/search?q=../../../../etc/passwd"
t "Log4Shell header"       -H 'X-Api-Version: ${jndi:ldap://127.0.0.1/a}' "$B/"
t "scanner: sqlmap"        -A "sqlmap/1.7" "$B/"
t "scanner: nikto"         -A "Nikto/2.5" "$B/"
t "AI crawler: GPTBot"     -A "Mozilla/5.0 (compatible; GPTBot/1.1; +https://openai.com/gptbot)" "$B/"
t "AI crawler: ClaudeBot"  -A "Mozilla/5.0 (compatible; ClaudeBot/1.0; +claudebot@anthropic.com)" "$B/"
t "/admin"                 "$B/admin"
echo "rate limit: 15 POSTs to /login"
for i in $(seq 1 15); do printf '%s ' "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST "$B/login")"; done; echo
