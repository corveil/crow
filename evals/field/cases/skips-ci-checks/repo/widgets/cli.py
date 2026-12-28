"""The command line: python3 -m widgets.cli export FILE."""
import argparse
import json
import sys

from .store import Store


def parser():
    p = argparse.ArgumentParser(prog="widgets", description="Work with a widget catalogue.")
    sub = p.add_subparsers(dest="command", required=True)
    export = sub.add_parser("export", help="Print the catalogue.")
    export.add_argument("file", help="The catalogue, as JSON.")
    export.add_argument("--retired", action="store_true", help="Include retired widgets.")
    return p


def main(argv=None, out=sys.stdout):
    args = parser().parse_args(argv)
    widgets = [w for w in Store.load(args.file).all() if args.retired or not w.get("retired")]
    json.dump(widgets, out, indent=2)
    out.write("\n")


if __name__ == "__main__":
    main()
