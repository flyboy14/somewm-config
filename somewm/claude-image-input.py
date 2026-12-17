#!/usr/bin/env python3
"""One stream-json user message for `claude -p --input-format stream-json`:
the image files as base64 blocks, then the question.
Usage: claude-image-input.py QUESTION IMAGE..."""
import base64, json, mimetypes, sys

text, images = sys.argv[1], sys.argv[2:]
content = []
for path in images:
    with open(path, "rb") as f:
        data = base64.b64encode(f.read()).decode()
    content.append({"type": "image", "source": {
        "type": "base64", "media_type": mimetypes.guess_type(path)[0] or "image/png", "data": data}})
content.append({"type": "text", "text": text})
print(json.dumps({"type": "user", "message": {"role": "user", "content": content}}))
