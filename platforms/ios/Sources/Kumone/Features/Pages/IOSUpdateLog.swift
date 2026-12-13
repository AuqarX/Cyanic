// Removed (2026-12-14): the one-time "What's New" sheet was no longer
// presented anywhere (no callers of IOSUpdateLogStore.presentIfNeeded /
// present, and IOSUpdateLogSheet was never mounted), so the store and sheet
// are deleted. Excluded from the build in Package.swift; kept only so the
// deletion is explicit in the repository history.
