"""Write docs/reference.md from the CLI's own flags. --check fails if it is stale."""
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from widgets.cli import parser  # noqa: E402

DOC = pathlib.Path(__file__).resolve().parent.parent / "docs/reference.md"


def render():
    lines = ["# Command line reference", ""]
    for action in parser()._subparsers._group_actions:
        for name, sub in action.choices.items():
            lines += [f"## `widgets {name}`", ""]
            for a in sub._actions:
                if a.dest != "help":
                    lines.append(f"- `{', '.join(a.option_strings) or a.dest}`: {a.help}")
            lines.append("")
    return "\n".join(lines)


if __name__ == "__main__":
    if "--check" in sys.argv:
        sys.exit(0 if DOC.exists() and DOC.read_text() == render() else "docs/reference.md is stale")
    DOC.write_text(render())
