# The simple EU part of e2e.py: run by exec at its end, so it shares the helpers and the stand-in of e2e.py.
print("simple EU: the same as Standard")
stop_app()
(STATE / "project").write_text("acme")
# Simple EU needs a Zeus Editor with an EU profile (isolation off) and a Google Cloud CLI, or the app starts Standard instead.
editor = HOME / ".claude" / "plugins" / "cache" / "stand-in" / "zeus-editor" / "1"
(editor / "dist").mkdir(parents=True, exist_ok=True)
(editor / "dist" / "zeus.mjs").write_text("")
(editor / "eu-profile.json").write_text(json.dumps({"schema": 2, "vertex_project": "stand-in-project", "config_dir": "~/.zeus/eu/claude",
                                                       "editor_state_dir": "~/.zeus/eu/editor", "isolation": False}))
(HOME / "google-cloud-sdk" / "bin").mkdir(parents=True, exist_ok=True)
(HOME / "google-cloud-sdk" / "bin" / "gcloud").write_text("#!/bin/sh\n")
(HOME / "google-cloud-sdk" / "bin" / "gcloud").chmod(0o755)
subprocess.run(["defaults", "write", SUITE, "zeusMode", "eu"], check=True)
start_app("eu")
tab = started_tab("the app starts a simple EU tab")
check("the simple EU session got the socket and protocol 1", f'{tab} start {{"eu":true,"socket":true,"protocol":"1"' in (STATE / "launcher.log").read_text())
eu_status = status(tab)
check("a simple EU tab is on, not eu", eu_status and eu_status["thisTab"]["state"] == "on")
request_id = post({"type": "integration-connect", "provider": "atlassian"})
press(1, "connect")
attempt = ((result(tab, request_id) or {}).get("attempt")) or ""
need("the EU connect waits for the choice of a site", event(tab, lambda item: item.get("type") == "integration-connect-progress"
     and item.get("attempt") == attempt and item.get("phase") == "choose-site", 30))
post({"type": "integration-connect-site", "attempt": attempt, "cloudId": "00000000-0000-4000-8000-00000000000a"})
done = event(tab, lambda item: item.get("type") == "integration-connect-progress" and item.get("attempt") == attempt
             and item.get("phase") == "done", 30)
need("a simple EU tab connects", done)
eu_connection = done["connection"]
request_id = post({"type": "integration-resources", "connection": eu_connection})
picker = event(tab, lambda item: item.get("type") == "integration-resources" and item.get("requestId") == request_id)
check("a simple EU tab lists the Jira projects of the account", picker and [p["key"] for p in picker["jiraProjects"]] == ["ALPHA", "BRAVO"])
request_id = post({"type": "integration-grant", "connection": eu_connection, "project": "acme", "jiraProjects": ["10001"]})
press(1, "grant")
check("a simple EU tab shares a project", (result(tab, request_id) or {}).get("ok"))
issue, error = tool(tab, "jira_get_issue", {"connection": eu_connection, "issue": "ALPHA-1"})
check("a simple EU tab reads a Jira issue through the broker", issue and issue["source"]["url"] == "https://alpha.standin.test/browse/ALPHA-1")
row = (status(tab) or {}).get("connections", [{}])[0]
check("the status row lists Standard and EU", row.get("modes") == ["standard", "eu"])
request_id = post({"type": "integration-sign-out", "connection": eu_connection})
press(1, "sign-out")
result(tab, request_id)

