"""Adds the launch probe to a checkout of the client sources."""
import re, shutil, sys, pathlib
root = pathlib.Path(sys.argv[1])
shutil.copy(pathlib.Path(__file__).with_name('LaunchProbe.swift'), root / 'Sources/App/LaunchProbe.swift')
app = root / 'Sources/App/CloudStreamMacApp.swift'
s = app.read_text()
anchor = 'ProfileStore.shared.activateStoredProfile()\n'
assert anchor in s
app.write_text(s.replace(anchor, anchor + '            LaunchProbe.launched()\n', 1))
state = root / 'Sources/ViewModels/AppState.swift'
s = state.read_text()
anchor = 'return Set(providers.flatMap { ($0.providerIds ?? []) + $0.providers })'
assert anchor in s
state.write_text(s.replace(anchor, anchor + '.union(LaunchProbe.faked ? ["preview"] : [])', 1))
d = root / 'Sources/ViewModels/DiscoverStore.swift'
s = d.read_text()
anchor = 'static let shared = DiscoverStore(homeStream: { DaemonClient.shared.homeStream(provider: $0) })'
assert anchor in s
d.write_text(s.replace(anchor, '''static let shared = LaunchProbe.faked
        ? DiscoverStore(homeStream: { _ in LaunchProbe.home() }, PROVIDERS)
        : DiscoverStore(homeStream: { DaemonClient.shared.homeStream(provider: $0) })''', 1)
  .replace(', PROVIDERS)', ')')
  .replace('try await DaemonClient.shared.providerInfo()', 'try await LaunchProbe.providers()'))
names = 'RootView SidebarView LibrarySidebarRows DownloadsSidebarRow PageSidebarRows PagesSectionHeader GallerySidebarRow HomeView HomeLibraryRow HomeHero HeroBackdrop HomeHeroPlaceholder DiscoverSection ProfileSwitcher SidebarUpdateRow HeroTitle HomeSuggestionRow SkeletonShelves GlobalSearchModifier LockView HomeHeroSlot ProblemBanners NoticeBanners SuggestionsRefresh'.split()
found = []
for f in (root / 'Sources').rglob('*.swift'):
    s = old = f.read_text()
    for n in names:
        m = re.search(r'struct %s\b[^{]*\{' % n, s)
        if not m: continue
        b = re.compile(r'(\n    (?:var body: some View|func body\(content: Content\) -> some View) \{\n)').search(s, m.end())
        if not b: continue
        s = s[:b.end()] + '        let _ = LaunchProbe.hit("%s")\n        let _ = LaunchProbe.on ? Self._printChanges() : ()\n' % n + s[b.end():]
        found.append(n)
    if s != old: f.write_text(s)
print('probed', sorted(found))
