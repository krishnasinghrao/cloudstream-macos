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
probe = sys.argv[1] + "/client/Sources/App/SpeedProbe.swift"
text = open(probe).read()
if "func titles() throws" in open(sys.argv[1] + "/client/Sources/Services/LibraryStore.swift").read():
    old = "SpotlightIndexer.searchableItems(for: try store.allEntries() + store.favorites + store.continueWatching).count"
    assert old in text
    text = text.replace(old, "SpotlightIndexer.searchableItems(for: SpotlightIndexer.entries(for: try store.titles())).count")
    open(probe, "w").write(text)
store = open(sys.argv[1] + "/client/Sources/Services/LibraryStore.swift").read()
if "func isEmptyLibrary" not in store:
    text = open(probe).read()
    line = '        timed("isEmptyLibrary") { try store.isEmptyLibrary() ? 1 : 0 }\n'
    assert line in text
    open(probe, "w").write(text.replace(line, ""))
