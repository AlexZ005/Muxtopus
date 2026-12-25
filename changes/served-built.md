## served-built: is the served page really the built app

- New `served-built <url> [sha]` asks the page that is really served whether it is a built app, and of which
  commit. It prints one line for the log and stops with 9 when a dev server, nothing, or another commit answers.
- Use it as the first step inside a slot: `e2e-slot --dev` reuses a server already on the port and only says so in
  one line, and a dev server hands out version.json too.
