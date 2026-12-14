// Retired: the custom launch splash and its coordinator were removed.
// Cold start now renders the main interface directly; the former
// start-up warm-up (player runtime, server connection, account and
// session restore, home preload, source check and search prefetch)
// runs asynchronously after the first frame from the root view's
// task. This file is excluded from the target in Package.swift and
// kept only because snapshot pushes cannot delete remote files.
