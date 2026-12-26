"""Runs each minute: frees a machine whose order takes far too long."""

LIMIT_SECONDS = 3600


def tick(line):
    """Returns the machines it freed."""
    freed = []
    for machine_id, machine in line.machines.items():
        if machine["state"] == "busy" and line.now() - machine["since"] > LIMIT_SECONDS:
            line.log.append({"order": machine["order"]["id"], "how": "timed out", "at": line.now()})
            machine.update(state="idle", order=None, since=None)
            freed.append(machine_id)
    if freed:
        line.save()
    return freed
