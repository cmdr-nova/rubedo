#!/usr/bin/env python3
"""Generate a browsable reference from docs/openapi.yaml using Scalar."""

import argparse
import html
import json
from pathlib import Path
from string.templatelib import Template


def _render_html(template: Template) -> str:
    parts: list[str] = []
    for item in template:
        if isinstance(item, str):
            parts.append(item)
        elif item.format_spec == "json":
            # A schema description can contain HTML, including a closing script tag.
            parts.append(json.dumps(item.value).replace("<", "\\u003c"))
        else:
            parts.append(html.escape(str(item.value), quote=True))
    return "".join(parts)


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output", type=Path, default=root / "docs" / "api-reference.html"
    )
    output = parser.parse_args().output.resolve()
    configuration = {
        "content": (root / "docs" / "openapi.yaml").read_text(),
        "modelsSectionLabel": "Schemas",
        "hideClientButton": True,
        "hideTestRequestButton": True,
        "defaultHttpClient": {"targetKey": "shell", "clientKey": "curl"},
    }
    document = _render_html(
        t"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Albedo daemon API reference</title>
</head>
<body>
  <noscript>Enable JavaScript to read this API reference.</noscript>
  <div id="app"></div>
  <script type="module">
    import {{ createApiReference }} from
      'https://cdn.jsdelivr.net/npm/@scalar/api-reference@1.73.1/esm.js';
    createApiReference('#app', {configuration:json});
  </script>
</body>
</html>
"""
    )
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(document)
    print(output)


if __name__ == "__main__":
    main()
