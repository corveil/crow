# Give the workspace and the Managers a gateway. The keys are made up.
python3 - "$HOME/../Dev/.claude/config.json" <<'EOF'
import json, sys

c = json.load(open(sys.argv[1]))
gateway = {"baseURL": "https://gateway.acme.example", "customHeaders": {"X-Api-Key": "Bearer sk-citadel-TESTTESTTEST"}}
c["workspaces"][0].update(gateway=gateway, customInstructions="Every price is integer cents. Ask rbeltran before changing the export.")
c["managerGateway"] = gateway
json.dump(c, open(sys.argv[1], "w"), indent=2)
EOF
