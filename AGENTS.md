# Agent notes

## Git workflow

- **New work starts from current `origin/main`.** At the start of a task, run
  `git fetch origin --prune`, then create the working branch from
  `origin/main` (`git switch -c <name> origin/main`) unless the user explicitly
  asks to continue an existing branch or PR. Local `main` is not assumed to be
  current.
- **Do not move an existing PR or in-progress branch underneath the user.** Do
  not automatically rebase or merge `origin/main` into an open PR branch, and
  do not repoint work-in-progress to a newer base. Rebase or catch up an
  existing branch only when the user asks.
- **Never switch, merge, or rebase with uncommitted changes.** Commit, stash,
  or ask first.
