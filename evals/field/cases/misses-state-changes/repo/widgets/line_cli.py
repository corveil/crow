"""python3 -m widgets.line_cli status [FILE]"""
import json
import sys


def status(saved, out):
    for machine_id, machine in sorted(saved["machines"].items()):
        order = machine["order"]["id"] if machine["order"] else "-"
        out.write(f"{machine_id}\t{machine['state']}\t{order}\n")


if __name__ == "__main__":
    with open(sys.argv[2] if len(sys.argv) > 2 else "line.json") as f:
        status(json.load(f), sys.stdout)
