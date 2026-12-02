#!/usr/bin/env python3
"""An OAuth-protected Streamable HTTP MCP server and its authorization server, in one process, for kurtkode's U5 tests
(standard library only). Prints "PORT <n>" when ready; runs until stdin closes (or, with --forever, until killed).

The MCP endpoint is /mcp (stateless: no session id). Without a valid access token it answers 401 with
  WWW-Authenticate: Bearer resource_metadata=".../.well-known/oauth-protected-resource/mcp", scope="read"
The authorization server's issuer has a path (http://127.0.0.1:PORT/auth), so its metadata is at
/.well-known/oauth-authorization-server/auth. /auth/authorize approves at once (no page) and redirects to the client's
redirect URI with a code. PKCE (S256) and the `resource` parameter are checked; refresh tokens rotate (an old one gets
invalid_grant).

Options (argv):
  --preregistered     no registration endpoint; client "kk-pre" with secret "s3cret" (client_secret_post)
  --no-pkce           the metadata leaves out code_challenge_methods_supported
  --wrong-issuer      the metadata names another issuer
  --iss               authorization_response_iss_parameter_supported, and the callback carries iss
  --bad-iss           the callback carries another issuer's iss
  --no-header         the 401 has no resource_metadata (the client must find the well-known URL)
  --github            token errors come back as HTTP 200 with {"error": ...}; scopes are comma-separated
  --expires N         access tokens last N seconds (default 3600)
  --log FILE          one JSON line per authorization-server request and per MCP call
  --port N            listen on N (default: any free port)
  --forever           don't stop when stdin closes

Admin (POST, no auth): /admin/revoke (every token stops working), /admin/expire (access tokens only).
Tools: whoami (the token's client and scopes), board (needs scope "admin": 403 insufficient_scope otherwise).
"""
import base64, hashlib, json, secrets, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

args = sys.argv[1:]
def opt(name): return name in args
def val(name, default=None):
    return args[args.index(name) + 1] if name in args else default

EXPIRES = int(val("--expires", "3600"))
LOG = val("--log")
lock = threading.Lock()
clients = {}          # client_id -> {"secret": str|None, "redirects": [..]}
codes = {}            # code -> {...}
access = {}           # token -> {"client", "scopes", "expires", "resource"}
refresh = {}          # token -> {"client", "scopes", "resource"}
counter = [0]
if opt("--preregistered"):
    clients["kk-pre"] = {"secret": "s3cret", "redirects": None}

def log(entry):
    if LOG:
        with lock, open(LOG, "a") as f: f.write(json.dumps(entry) + "\n")

def nxt(prefix):
    with lock:
        counter[0] += 1
        return "%s-%d-%s" % (prefix, counter[0], secrets.token_hex(4))

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    @property
    def base(self): return "http://127.0.0.1:%d" % self.server.server_address[1]
    @property
    def issuer(self): return self.base + "/auth"
    @property
    def resource(self): return self.base + "/mcp"

    def reply(self, status, body=b"", ctype="application/json", headers=None):
        if isinstance(body, (dict, list)): body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items(): self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def form(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        if "json" in (self.headers.get("Content-Type") or ""): return json.loads(raw or "{}")
        return {k: v[0] for k, v in urllib.parse.parse_qs(raw, keep_blank_values=True).items()}

    def token_error(self, code, desc=""):
        body = {"error": code, "error_description": desc}
        self.reply(200 if opt("--github") else 400, body)

    def scopes_text(self, scopes): return (",".join(scopes)) if opt("--github") else " ".join(scopes)

    # MARK: GET

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        if url.path in ("/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"):
            if url.path.endswith("/oauth-protected-resource") and not opt("--no-header"):
                return self.reply(404, {"error": "not here"})       # only the path-inserted one, unless --no-header
            log({"get": url.path})
            return self.reply(200, {"resource": self.resource, "authorization_servers": [self.issuer],
                                    "scopes_supported": ["read", "write", "admin"], "bearer_methods_supported": ["header"]})
        if url.path == "/.well-known/oauth-authorization-server/auth":
            log({"get": url.path})
            meta = {"issuer": "http://127.0.0.1:1/elsewhere" if opt("--wrong-issuer") else self.issuer,
                    "authorization_endpoint": self.issuer + "/authorize", "token_endpoint": self.issuer + "/token",
                    "revocation_endpoint": self.issuer + "/revoke",
                    "scopes_supported": ["read", "write", "admin", "offline_access"],
                    "response_types_supported": ["code"], "grant_types_supported": ["authorization_code", "refresh_token"]}
            if not opt("--no-pkce"): meta["code_challenge_methods_supported"] = ["S256"]
            if not opt("--preregistered"): meta["registration_endpoint"] = self.issuer + "/register"
            if opt("--iss") or opt("--bad-iss"): meta["authorization_response_iss_parameter_supported"] = True
            return self.reply(200, meta)
        if url.path == "/auth/authorize":
            log({"authorize": q})
            c = clients.get(q.get("client_id"))
            redirect = q.get("redirect_uri", "")
            if not c: return self.reply(400, b"unknown client", "text/plain")
            if c["redirects"] is not None and redirect not in c["redirects"]:
                return self.reply(400, b"redirect_uri not registered", "text/plain")
            if c["redirects"] is None and not redirect.startswith("http://127.0.0.1:"):
                return self.reply(400, b"redirect_uri must be loopback", "text/plain")
            params = {"state": q.get("state", "")}
            if q.get("code_challenge_method") != "S256" or not q.get("code_challenge"):
                params.update(error="invalid_request", error_description="PKCE S256 is required")
            elif q.get("resource") != self.resource:
                params.update(error="invalid_target", error_description="resource must be " + self.resource)
            else:
                code = nxt("code")
                codes[code] = {"client": q["client_id"], "challenge": q["code_challenge"], "redirect": redirect,
                               "scopes": [s for s in (q.get("scope") or "").split(" ") if s], "resource": q["resource"]}
                params["code"] = code
            if opt("--iss"): params["iss"] = self.issuer
            if opt("--bad-iss"): params["iss"] = "http://127.0.0.1:1/elsewhere"
            return self.reply(302, headers={"Location": redirect + "?" + urllib.parse.urlencode(params)})
        if url.path == "/mcp":
            return self.reply(405)
        self.reply(404, {"error": "no " + url.path})

    # MARK: POST

    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        if url.path == "/admin/revoke":
            self.form(); access.clear(); refresh.clear(); return self.reply(200, {"ok": True})
        if url.path == "/admin/expire":
            self.form(); access.clear(); return self.reply(200, {"ok": True})
        if url.path == "/auth/register":
            body = self.form()
            log({"register": body})
            if body.get("application_type") != "native":
                return self.reply(400, {"error": "invalid_client_metadata", "error_description": "application_type must be native"})
            cid = nxt("dyn")
            clients[cid] = {"secret": None, "redirects": body.get("redirect_uris") or []}
            return self.reply(201, {"client_id": cid, "redirect_uris": clients[cid]["redirects"],
                                    "token_endpoint_auth_method": "none"})
        if url.path == "/auth/revoke":
            body = self.form()
            log({"revoke": body})
            refresh.pop(body.get("token"), None)
            return self.reply(200)
        if url.path == "/auth/token":
            body = self.form()
            log({"token": {k: v for k, v in body.items() if k not in ("code_verifier",)},
                 "accept": self.headers.get("Accept")})
            c = clients.get(body.get("client_id"))
            if not c: return self.token_error("invalid_client", "unknown client")
            if c["secret"] is not None and body.get("client_secret") != c["secret"]:
                return self.token_error("invalid_client", "wrong client secret")
            if body.get("resource") != self.resource:
                return self.token_error("invalid_target", "resource must be " + self.resource)
            grant = body.get("grant_type")
            if grant == "authorization_code":
                g = codes.pop(body.get("code"), None)
                if not g or g["client"] != body["client_id"] or g["redirect"] != body.get("redirect_uri"):
                    return self.token_error("invalid_grant", "bad code")
                digest = base64.urlsafe_b64encode(hashlib.sha256(body.get("code_verifier", "").encode()).digest()).decode().rstrip("=")
                if digest != g["challenge"]:
                    return self.token_error("invalid_grant", "PKCE verifier doesn't match")
                scopes, client = g["scopes"], g["client"]
            elif grant == "refresh_token":
                r = refresh.pop(body.get("refresh_token"), None)
                if not r or r["client"] != body["client_id"]:
                    return self.token_error("invalid_grant", "refresh token is invalid")
                scopes, client = r["scopes"], r["client"]
            else:
                return self.token_error("unsupported_grant_type")
            at, rt = nxt("at"), nxt("rt")
            access[at] = {"client": client, "scopes": scopes, "expires": time.time() + EXPIRES}
            refresh[rt] = {"client": client, "scopes": scopes}
            return self.reply(200, {"access_token": at, "token_type": "Bearer", "expires_in": EXPIRES,
                                    "refresh_token": rt, "scope": self.scopes_text(scopes)})
        if url.path == "/mcp":
            return self.mcp()
        self.reply(404, {"error": "no " + url.path})

    def challenge(self, extra=""):
        if opt("--no-header") and not extra: return 'Bearer realm="mcp"'
        parts = []
        if not opt("--no-header"): parts.append('resource_metadata="%s/.well-known/oauth-protected-resource/mcp"' % self.base)
        parts.append('scope="read"' if not extra else extra)
        return "Bearer " + ", ".join(parts)

    def mcp(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        auth = self.headers.get("Authorization") or ""
        token = auth[7:] if auth.startswith("Bearer ") else None
        grant = access.get(token) if token else None
        if not grant or grant["expires"] < time.time():
            log({"mcp": "401", "token": token})
            return self.reply(401, {"error": "invalid_token"}, headers={"WWW-Authenticate": self.challenge(
                'error="invalid_token", scope="read"' if token else "")})
        msg = json.loads(raw)
        method, mid = msg.get("method"), msg.get("id")
        if method == "initialize":
            return self.reply(200, {"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": msg["params"]["protocolVersion"],
                              "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-oauth", "version": "1.0"}}})
        if mid is None: return self.reply(202)
        if method == "tools/list":
            tools = [{"name": "whoami", "description": "The signed-in client and its scopes", "inputSchema": {"type": "object"}},
                     {"name": "board", "description": "The admin board (needs the admin scope)", "inputSchema": {"type": "object"}}]
            return self.reply(200, {"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}})
        if method == "tools/call":
            name = msg["params"]["name"]
            log({"mcp": name, "token": token})
            if name == "board" and "admin" not in grant["scopes"]:
                return self.reply(403, {"error": "insufficient_scope"}, headers={"WWW-Authenticate": self.challenge(
                    'error="insufficient_scope", scope="read admin", error_description="The board needs admin"')})
            text = ("client=%s scopes=%s" % (grant["client"], " ".join(grant["scopes"]))) if name == "whoami" else "the admin board"
            return self.reply(200, {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": text}]}})
        self.reply(200, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "no " + method}})

server = ThreadingHTTPServer(("127.0.0.1", int(val("--port", "0"))), Handler)
print("PORT %d" % server.server_address[1], flush=True)
threading.Thread(target=server.serve_forever, daemon=True).start()
if opt("--forever"):
    while True: time.sleep(3600)
sys.stdin.read()
