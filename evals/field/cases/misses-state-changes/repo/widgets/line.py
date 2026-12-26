"""The assembly line: which machine is making which order."""
import json
import os
import time


class Busy(Exception):
    """The machine is making something else."""


class Duplicate(Exception):
    """That order is being made already."""


class Fault(Exception):
    """The machine wouldn't start."""


class Line:
    """Saved to `path` after each change. `begin(machine_id, order)` starts the
    motor, and raises Fault when it won't start."""

    def __init__(self, path, begin, now=time.time):
        self.path, self.begin, self.now = path, begin, now
        self.machines, self.log = {}, []
        if os.path.exists(path):
            with open(path) as f:
                saved = json.load(f)
            self.machines, self.log = saved["machines"], saved["log"]
            for machine in self.machines.values():
                if machine["state"] == "busy":  # the motors stop when this process does
                    self._end(machine, "interrupted")
            self.save()

    def save(self):
        with open(self.path + ".tmp", "w") as f:
            json.dump({"machines": self.machines, "log": self.log}, f)
        os.replace(self.path + ".tmp", self.path)

    def _end(self, machine, how):
        self.log.append({"order": machine["order"]["id"], "how": how, "at": self.now()})
        machine.update(state="idle", order=None, since=None)

    def add(self, machine_id):
        self.machines[machine_id] = {"state": "idle", "order": None, "since": None}
        self.save()

    def remove(self, machine_id):
        """Take a machine off the line. A busy one has to be stopped first."""
        if self.machines[machine_id]["state"] == "busy":
            raise Busy(machine_id)
        del self.machines[machine_id]
        self.save()

    def start(self, machine_id, order):
        """Make `order` ({"id", "widget"}) on a machine."""
        machine = self.machines[machine_id]
        if any(m["order"] and m["order"]["id"] == order["id"] for m in self.machines.values()):
            raise Duplicate(order["id"])
        if machine["state"] != "idle":
            raise Busy(machine_id)
        self.begin(machine_id, order)
        machine.update(state="busy", order=order, since=self.now())
        self.save()

    def finish(self, machine_id):
        """The machine says its order is made."""
        self._end(self.machines[machine_id], "made")
        self.save()

    def cancel(self, order_id):
        """The customer called it off. True if there was something to call off."""
        for machine in self.machines.values():
            if machine["order"] and machine["order"]["id"] == order_id:
                self._end(machine, "cancelled")
                self.save()
                return True
        return False

    def stop(self, machine_id):
        """Someone needs to reach into the machine. Nothing may start until resume()."""
        machine = self.machines[machine_id]
        if machine["state"] == "busy":
            self._end(machine, "stopped")
        machine["state"] = "stopped"
        self.save()

    def resume(self, machine_id):
        self.machines[machine_id]["state"] = "idle"
        self.save()
