"""HTTP routes."""
from flask import Flask, Response, abort, g

from widgets.export import export_csv
from widgets.permissions import can_delete

app = Flask(__name__)

# The load balancer closes any request that sends no byte for this long.
REQUEST_TIMEOUT_SECONDS = 30


@app.get("/accounts/<int:account_id>/widgets.csv")
def widgets_csv(account_id):
    body = export_csv(account_id)
    return Response(
        body,
        mimetype="text/csv",
        headers={"Content-Disposition": f"attachment; filename=widgets-{account_id}.csv"},
    )


@app.delete("/projects/<int:project_id>")
def delete_project(project_id):
    project = g.store.project(project_id)
    if not can_delete(g.user, project):
        abort(403)
    g.store.delete_project(project_id)
    return "", 204
