# A stand-in for Brave's Web Search API (U1): answers every GET with fixed results in Brave's shape, and logs each
# request's query and key header. Usage: brave_mock.py PORT LOG
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

RESULTS = {"type": "search", "web": {"type": "search", "results": [
    {"title": "Swift Testing | Apple Developer Documentation", "url": "https://developer.apple.com/documentation/testing",
     "description": "<strong>Swift Testing</strong> was introduced at WWDC 2024 alongside Xcode 16. Create and run tests with @Test and #expect.",
     "page_age": "2024-06-10T00:00:00"},
    {"title": "swiftlang/swift-testing on GitHub", "url": "https://github.com/swiftlang/swift-testing",
     "description": "A modern, open source testing library for Swift, first released in 2024 &amp; shipped with Swift 6.", "age": "June 11, 2024"},
]}}

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        with open(sys.argv[2], "a") as f:
            f.write(json.dumps({"path": u.path, "q": parse_qs(u.query), "token": self.headers.get("X-Subscription-Token")}) + "\n")
        body = json.dumps(RESULTS).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass

HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
