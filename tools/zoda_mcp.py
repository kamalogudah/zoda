#!/usr/bin/env python3
"""Read-only stdio MCP server for the Zoda source tree; uses only Python stdlib."""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOCS = {
    "README.md": "Main guide and usage reference",
    "Getting_started_with_zoda.md": "Step-by-step application tutorial",
    "SUPPORTED_API.md": "Supported public API contract",
    "PLUGINS.md": "Built-in plugin documentation",
    "PLATFORM.md": "Platform and runtime requirements",
    "adding_plugins.md": "Guide to writing plugins",
    "CHANGELOG.md": "Release history",
}
PROTOCOL_VERSION = "2024-11-05"


def text_result(text):
    return {"content": [{"type": "text", "text": text}]}


def document(name):
    if name not in DOCS:
        raise ValueError(f"Unknown document: {name}. Available: {', '.join(DOCS)}")
    path = (ROOT / name).resolve()
    if path.parent != ROOT or not path.is_file():
        raise ValueError(f"Document is not available: {name}")
    return path.read_text(encoding="utf-8")


def handle(method, params):
    if method == "initialize":
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {}, "resources": {}},
            "serverInfo": {"name": "zoda-docs", "version": "1.0.0"},
        }
    if method == "ping":
        return {}
    if method == "resources/list":
        return {"resources": [
            {"uri": f"zoda://docs/{name}", "name": name, "description": description,
             "mimeType": "text/markdown"}
            for name, description in DOCS.items()
        ]}
    if method == "resources/read":
        uri = params.get("uri", "")
        prefix = "zoda://docs/"
        if not uri.startswith(prefix):
            raise ValueError("Resource URI must start with zoda://docs/")
        name = uri[len(prefix):]
        return {"contents": [{"uri": uri, "mimeType": "text/markdown", "text": document(name)}]}
    if method == "tools/list":
        return {"tools": [
            {"name": "list_zoda_docs", "description": "List available Zoda documentation documents.",
             "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False}},
            {"name": "read_zoda_doc", "description": "Read a complete Zoda documentation document.",
             "inputSchema": {"type": "object", "properties": {"name": {"type": "string", "enum": list(DOCS)}}, "required": ["name"], "additionalProperties": False}},
            {"name": "search_zoda", "description": "Search Zoda documentation and source files for a phrase.",
             "inputSchema": {"type": "object", "properties": {"query": {"type": "string"}, "limit": {"type": "integer", "minimum": 1, "maximum": 30}}, "required": ["query"], "additionalProperties": False}},
        ]}
    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        if name == "list_zoda_docs":
            return text_result("\n".join(f"{doc}: {desc}" for doc, desc in DOCS.items()))
        if name == "read_zoda_doc":
            return text_result(document(args.get("name", "")))
        if name == "search_zoda":
            query = args.get("query", "").strip()
            if not query:
                raise ValueError("query must not be empty")
            limit = max(1, min(int(args.get("limit", 10)), 30))
            roots = [ROOT / "src", ROOT / "examples"]
            files = [ROOT / name for name in DOCS]
            for root in roots:
                if root.is_dir():
                    files.extend(p for p in root.rglob("*") if p.is_file() and p.suffix in {".zig", ".md"})
            results = []
            needle = query.casefold()
            for path in files:
                try:
                    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                        if needle in line.casefold():
                            results.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
                            if len(results) >= limit:
                                break
                except (UnicodeDecodeError, OSError):
                    continue
                if len(results) >= limit:
                    break
            return text_result("\n".join(results) if results else "No matches found.")
        raise ValueError(f"Unknown tool: {name}")
    return None


def serve():
    for line in sys.stdin:
        request = None
        try:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            result = handle(method, request.get("params") or {})
            if request_id is not None and result is not None:
                response = {"jsonrpc": "2.0", "id": request_id, "result": result}
                sys.stdout.write(json.dumps(response, separators=(",", ":")) + "\n")
                sys.stdout.flush()
            elif method == "notifications/initialized":
                continue
        except Exception as exc:
            if request is not None and request.get("id") is not None:
                response = {"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32603, "message": str(exc)}}
                sys.stdout.write(json.dumps(response, separators=(",", ":")) + "\n")
                sys.stdout.flush()


if __name__ == "__main__":
    serve()
