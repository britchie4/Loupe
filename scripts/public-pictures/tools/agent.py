#!/usr/bin/env python3
"""agent.py <path to Loupe binary> <tool> '<json arguments>' [<tool> '<json>'...]

Talks to Loupe the way a coding agent does (Loupe --mcp, JSON-RPC over stdio), so an agent's
answer in a picture is a real one that went through Agent Link.
"""
import json, subprocess, sys
binary, calls = sys.argv[1], sys.argv[2:]
p = subprocess.Popen([binary, "--mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
def send(o): p.stdin.write(json.dumps(o) + "\n"); p.stdin.flush()
def ask(i, method, params):
    send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
    while True:
        line = p.stdout.readline()
        if not line: sys.exit("Loupe closed the connection")
        m = json.loads(line)
        if m.get("id") == i: return m
ask(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "sample-agent", "version": "1"}})
send({"jsonrpc": "2.0", "method": "notifications/initialized"})
for n, (tool, args) in enumerate(zip(calls[::2], calls[1::2]), start=2):
    r = ask(n, "tools/call", {"name": tool, "arguments": json.loads(args)})
    result = r.get("result", r)
    text = "".join(c.get("text", "") for c in result.get("content", [])) if isinstance(result, dict) else str(result)
    print(tool, "->", "ERROR " if result.get("isError") else "", text[:int(__import__('os').environ.get('SHOW', '200'))])
p.stdin.close(); p.terminate()
