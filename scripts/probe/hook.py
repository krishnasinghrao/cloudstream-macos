"""Adds the two probe calls to a checkout's app delegate. usage: hook.py <checkout>"""
import sys
path = sys.argv[1] + "/client/Sources/App/CloudStreamMacApp.swift"
text = open(path).read()
if "SpeedProbe" not in text:
    a = "        MainActor.assumeIsolated {\n            #if DEBUG\n            // App-scoped visual tests"
    b = "            MCPBridgeService.shared.startIfEnabled()\n        }\n    }\n"
    assert a in text and b in text
    text = text.replace(a, a.replace("{\n", "{\n            if SpeedProbe.seedIfAsked() { exit(0) }\n", 1), 1)
    text = text.replace(b, b.replace("Enabled()\n", "Enabled()\n            SpeedProbe.startIfAsked()\n", 1), 1)
    open(path, "w").write(text)
