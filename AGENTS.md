# Repository guidance

Read `CLAUDE.md` before planning or changing this repository.

## Shared PhotoCafe knowledge

Before issue work or exploring or changing the shared domain or cross-repository architecture, locate the shared KB. Run `git rev-parse --path-format=absolute --git-common-dir`: when it is `<owning-checkout>/.git`, the KB is `<owning-checkout>/../clickclick-kb`. This also works from linked worktrees.

Verify the KB is a readable Git checkout whose `origin` identifies `github.com/Click-Click-Cafe/clickclick-kb` (HTTPS or SSH, with or without `.git`). Read its `AGENTS.md` and follow its relevant pointers. If the location or identity cannot be verified, stop that work and tell the user what is missing.
