#!/usr/bin/env python3
"""Localhost GitHub stand-in on a unix socket, backed by a real bare git repo.

The real gh CLI talks to it through gh's http_unix_socket setting. A squash
merge is performed with git on the bare repository, so "merged" means the
repository's main branch really moved. Knobs are read from knobs.json on each
request: check_conclusion, draft, base_protected_checks, queue_method,
merge_status (error returned AFTER the merge is applied: apply_then_fail, or
fail_without_merge), outcome_unreadable.
"""
import json, os, re, socketserver, subprocess, sys
from http.server import BaseHTTPRequestHandler

SOCK, REPO, DIR = sys.argv[1], sys.argv[2], sys.argv[3]

def git(*a):
    return subprocess.run(["git", "-C", REPO, *a], check=True, capture_output=True, text=True).stdout.strip()

def load(name, default):
    try:
        with open(os.path.join(DIR, name)) as f:
            return json.load(f)
    except FileNotFoundError:
        return default

def save(name, value):
    with open(os.path.join(DIR, name), "w") as f:
        json.dump(value, f)

def log(line):
    with open(os.path.join(DIR, "requests.log"), "a") as f:
        f.write(line + "\n")

def pr_object(number):
    k = load("knobs.json", {})
    merged = load("merged.json", {}).get(str(number))
    head = git("rev-parse", f"refs/heads/instr-gate/u{number}")
    run = {"__typename": "CheckRun", "name": "ci", "status": "COMPLETED",
           "conclusion": k.get("check_conclusion", "SUCCESS"),
           "startedAt": "2026-01-01T00:00:00Z", "completedAt": "2026-01-01T00:01:00Z",
           "detailsUrl": "https://example.invalid/run", "checkSuite": {"workflowRun": {"workflow": {"name": "ci"}}}}
    state = "MERGED" if merged else k.get("state", "OPEN")
    return {
        "id": f"PR_{number}", "number": number, "title": f"instr-gate: rule change u{number}",
        "body": "", "url": f"https://github.com/acme/agentic-setup/pull/{number}",
        "state": state, "merged": bool(merged), "mergedAt": "2026-01-02T00:00:00Z" if merged else None, "isDraft": k.get("draft", False),
        "mergeable": "UNKNOWN" if merged else "MERGEABLE",
        "mergeStateStatus": k.get("merge_state", "CLEAN"),
        "headRefOid": head, "headRefName": f"instr-gate/u{number}", "baseRefName": "main",
        "isInMergeQueue": False, "isMergeQueueEnabled": False, "isCrossRepository": False,
        "headRepositoryOwner": {"login": "acme"},
        "statusCheckRollup": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {
            "nodes": [run], "pageInfo": {"hasNextPage": False, "endCursor": ""}}}}}]},
    }

def squash_merge(number, expected):
    head = git("rev-parse", f"refs/heads/instr-gate/u{number}")
    if expected and expected != head:
        return "Head branch was modified. Review and try the merge again."
    base = git("rev-parse", "refs/heads/main")
    tree = git("merge-tree", "--write-tree", base, head).splitlines()[0]
    commit = git("-c", "user.name=emu", "-c", "user.email=emu@example.invalid",
                 "commit-tree", tree, "-p", base, "-m", f"instr-gate: rule change u{number} (#{number})")
    git("update-ref", "refs/heads/main", commit, base)
    merged = load("merged.json", {})
    merged[str(number)] = commit
    save("merged.json", merged)
    return None

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def address_string(self):
        return "unix"
    def log_message(self, *a):
        pass
    def send(self, code, value):
        body = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        query, v = req.get("query", ""), req.get("variables", {}) or {}
        k = load("knobs.json", {})
        if "mergePullRequest" in query:
            inp = v.get("input", {})
            number = int(inp["pullRequestId"].split("_")[1])
            log(f"POST /graphql mutation mergePullRequest pr={number} method={inp.get('mergeMethod')} expectedHeadOid={inp.get('expectedHeadOid')}")
            if k.get("merge_status") == "fail_without_merge":
                return self.send(200, {"data": None, "errors": [{"message": "Something went wrong while executing your query."}]})
            err = squash_merge(number, inp.get("expectedHeadOid"))
            if err:
                return self.send(200, {"data": None, "errors": [{"message": err}]})
            if k.get("merge_status") == "apply_then_fail":
                return self.send(502, {"message": "Server Error (merge applied, response lost)"})
            return self.send(200, {"data": {"mergePullRequest": {"clientMutationId": ""}}})
        if "__type(" in query:
            log("POST /graphql schema introspection")
            names = re.findall(r'(\w+): __type\(name', query)
            return self.send(200, {"data": {n: {"fields": [{"name": f} for f in ("isInMergeQueue", "isMergeQueueEnabled", "mergeStateStatus", "event")]} for n in names}})
        number = v.get("pr_number", v.get("number"))
        if number is not None and "pullRequest" in query:
            number = int(number)
            outcome = "isInMergeQueue baseRefName}" in query.replace("\n", "")
            log(f"POST /graphql query pr={number}{' (post-merge outcome read)' if outcome else ''}")
            if k.get("all_reads_fail_after_merge") and load("merged.json", {}).get(str(number)):
                return self.send(502, {"message": "Server Error"})
            if outcome and k.get("outcome_unreadable"):
                return self.send(502, {"message": "Server Error"})
            return self.send(200, {"data": {"repository": {"pullRequest": pr_object(number)}}})
        log("POST /graphql UNHANDLED " + query.replace("\n", " ")[:300])
        self.send(200, {"data": None, "errors": [{"message": "unhandled by emulator"}]})

    def do_GET(self):
        k = load("knobs.json", {})
        path = self.path.split("?")[0].lstrip("/")
        log("GET /" + self.path.lstrip("/"))
        m = re.match(r"repos/acme/agentic-setup/pulls/(\d+)$", path)
        if re.match(r"repos/acme/agentic-setup/branches/main$", path):
            checks = k.get("required_checks")
            if not checks:
                return self.send(200, {"name": "main", "protected": False})
            return self.send(200, {"name": "main", "protected": True, "protection": {"required_status_checks": {"contexts": checks, "checks": []}}})
        if re.match(r"repos/acme/agentic-setup/rules/branches/main$", path):
            q = k.get("queue_method")
            return self.send(200, [{"type": "merge_queue", "parameters": {"merge_method": q}}] if q else [])
        self.send(404, {"message": "Not Found"})

class S(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

S(SOCK, H).serve_forever()
