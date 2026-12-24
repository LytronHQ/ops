#!/usr/bin/env python3
"""A stub of the Cloudflare Access endpoints edge.sh access calls.

It exists so access_test.sh can run the REAL script — its jq pipelines, its
reuse branches, its guard against a second policy — instead of a
re-implementation. State lives in JSON files so the test can inspect what was
created and tamper with it.

Creating a service token whose name contains "fail" returns an API error, so
the test can make a run die after it has already minted something. Updating a
policy whose name contains "fail" does the same, one step later.

A policy stored with "reusable": true behaves like Cloudflare's reusable
policies: the application's policy list still shows it (flagged), but a PUT
through the application endpoint is refused with error 12130 — it can only be
updated at /accounts/{id}/access/policies/{id}.

Lists are paged, see paged(). A PUT replaces a policy: a field left out of it is
gone, as "Update" is documented to work on the full policy.
"""
import json
import os
import sys
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(sys.argv[1])
STATE = sys.argv[2]
# Every request must carry this token, so the test proves the script read it
# from --api-token-file and sent it.
TOKEN = sys.argv[3]

for name in ("tokens", "apps", "policies"):
    path = os.path.join(STATE, name + ".json")
    if not os.path.exists(path):
        with open(path, "w") as f:
            json.dump({}, f)


def load(name):
    with open(os.path.join(STATE, name + ".json")) as f:
        return json.load(f)


def save(name, data):
    with open(os.path.join(STATE, name + ".json"), "w") as f:
        json.dump(data, f)


def paged(items, query):
    """One page of items and its result_info, the way Cloudflare pages a list.

    $STATE/page_size caps per_page, so a test can put an item on page 2 without
    creating hundreds. With $STATE/no_result_info the reply does not say how
    many pages there are, which some endpoints really do not.
    """
    cap = os.path.join(STATE, "page_size")
    size = int(query.get("per_page", ["100"])[0])
    if os.path.exists(cap):
        with open(cap) as f:
            size = min(size, int(f.read()))
    page = int(query.get("page", ["1"])[0])
    info = {"page": page, "per_page": size, "count": len(items[(page - 1) * size:page * size]),
            "total_count": len(items), "total_pages": -(-len(items) // size)}
    if os.path.exists(os.path.join(STATE, "no_result_info")):
        info = None
    return items[(page - 1) * size:page * size], info


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, result, success=True, errors=None, info=None):
        errors = errors or ([] if success else [{"code": 1000, "message": "stub: refused"}])
        reply = {"success": success, "errors": errors, "result": result}
        if info:
            reply["result_info"] = info
        body = json.dumps(reply).encode()
        self.send_response(200 if success else 400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(length) or "{}")

    @staticmethod
    def _app_id(path):
        return path.split("/access/apps/")[1].split("/")[0]

    def _authorised(self):
        if self.headers.get("Authorization") == "Bearer " + TOKEN:
            return True
        self._send(None, success=False)
        return False

    def do_GET(self):
        if self.path == "/health":
            return self._send([])
        if not self._authorised():
            return
        url = urlparse(self.path)
        items = None
        if url.path.endswith("/access/service_tokens"):
            items = list(load("tokens").values())
        elif url.path.endswith("/access/apps"):
            items = list(load("apps").values())
        elif url.path.endswith("/policies"):
            app = self._app_id(url.path)
            items = [p for p in load("policies").values() if p["app"] == app]
        if items is not None:
            page, info = paged(items, parse_qs(url.query))
            return self._send(page, info=info)
        return self._send([])

    def do_POST(self):
        body = self._body()
        if not self._authorised():
            return

        if self.path.endswith("/access/service_tokens"):
            if "fail" in body["name"]:
                return self._send(None, success=False)
            tokens = load("tokens")
            tid = uuid.uuid4().hex
            # The secret is returned ONCE, at creation — the behaviour that makes
            # a half-failed run so expensive, so the stub reproduces it.
            tokens[tid] = {"id": tid, "name": body["name"], "client_id": tid + ".access"}
            save("tokens", tokens)
            return self._send({**tokens[tid], "client_secret": "secret-" + tid})

        if self.path.endswith("/rotate"):
            tid = self.path.split("/service_tokens/")[1].split("/")[0]
            return self._send({"id": tid, "client_id": tid + ".access",
                               "client_secret": "rotated-" + uuid.uuid4().hex})

        if self.path.endswith("/access/apps"):
            apps = load("apps")
            aid = uuid.uuid4().hex
            apps[aid] = {"id": aid, "name": body["name"], "domain": body["domain"],
                         "session_duration": body.get("session_duration")}
            save("apps", apps)
            return self._send(apps[aid])

        if self.path.endswith("/policies"):
            policies = load("policies")
            pid = uuid.uuid4().hex
            policies[pid] = {"id": pid, "app": self._app_id(self.path), **body}
            save("policies", policies)
            return self._send(policies[pid])

        return self._send({})

    def do_PUT(self):
        body = self._body()
        if not self._authorised():
            return
        if "/policies/" in self.path:
            pid = self.path.rsplit("/", 1)[1]
            policies = load("policies")
            if "fail" in body.get("name", ""):
                return self._send(None, success=False)
            old = policies.get(pid, {})
            if "/access/apps/" in self.path:
                if old.get("reusable"):
                    return self._send(None, success=False, errors=[{
                        "code": 12130,
                        "message": "access.api.error.invalid_request: can not update reusable policies through this endpoint"}])
                app = self._app_id(self.path)
            else:
                # The account-level endpoint: reusable policies only.
                if not old.get("reusable"):
                    return self._send(None, success=False)
                app = old["app"]
            policies[pid] = {**{k: old[k] for k in ("reusable",) if k in old},
                             "id": pid, "app": app, **body}
            policies[pid]["updated_via"] = "account" if "/access/apps/" not in self.path else "app"
            save("policies", policies)
            return self._send(policies[pid])
        return self._send({})


HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
