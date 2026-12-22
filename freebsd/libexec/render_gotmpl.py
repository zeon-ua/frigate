"""Render Frigate's nginx Go templates without tempio.

The image renders docker/main/rootfs/usr/local/nginx/templates/*.gotmpl with
tempio, which has no FreeBSD build. The templates only use {{ .a.b }},
{{ if .a.b }}, {{ else }} and {{ end }}, which this renders.

Usage: render_gotmpl.py TEMPLATE OUTPUT < settings.json
"""

import json
import re
import sys
from typing import Any

TOKEN = re.compile(r"{{-?\s*(.*?)\s*-?}}", re.DOTALL)


def lookup(data: Any, path: str) -> Any:
    """Resolve a dotted path such as .listen.external, or None."""
    value = data
    for part in path.lstrip(".").split("."):
        if not part:
            continue
        if not isinstance(value, dict):
            return None
        value = value.get(part)
    return value


def render(template: str, data: dict[str, Any]) -> str:
    out: list[str] = []
    # each entry says whether the enclosing block is currently emitting
    stack: list[bool] = []
    pos = 0

    def emitting() -> bool:
        return all(stack)

    for match in TOKEN.finditer(template):
        if emitting():
            out.append(template[pos : match.start()])
        pos = match.end()
        expr = match.group(1)

        if expr.startswith("if "):
            stack.append(bool(lookup(data, expr[3:].strip())))
        elif expr == "else":
            if not stack:
                raise ValueError("else without if")
            stack[-1] = not stack[-1]
        elif expr == "end":
            if not stack:
                raise ValueError("end without if")
            stack.pop()
        elif expr.startswith("."):
            if emitting():
                value = lookup(data, expr)
                out.append("" if value is None else str(value))
        else:
            raise ValueError(f"unsupported template action: {expr}")

    if stack:
        raise ValueError("if without end")

    if emitting():
        out.append(template[pos:])

    return "".join(out)


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2

    with open(sys.argv[1]) as f:
        template = f.read()

    result = render(template, json.load(sys.stdin))

    with open(sys.argv[2], "w") as f:
        f.write(result)

    return 0


if __name__ == "__main__":
    sys.exit(main())
