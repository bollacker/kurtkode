#!/usr/bin/env python3 -I
"""Stands in for the browser in the U5 scenarios (KURTKODE_OPEN_URL): loads the URL, following redirects, so a fake
authorization server's approval reaches kurtkode's loopback callback. Appends each URL to fakebrowser.log beside it."""
import os, sys, threading, urllib.request
url = sys.argv[1]
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fakebrowser.log"), "a") as f: f.write(url + "\n")
if os.fork() == 0:           # kurtkode doesn't wait for the browser; neither should this
    try: urllib.request.urlopen(url, timeout=20).read()
    except Exception as e: print("fakebrowser:", e, file=sys.stderr)
