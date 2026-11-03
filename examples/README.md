# jom examples

Three applications demonstrating the jom Managed Object Runtime:

| Example | UI | Mode | Features demonstrated |
|---|---|---|---|
| [todo-tui](todo-tui/) | Terminal (REPL) | Embedded | Typed classes, relationships (cascade delete), member-key dictionaries, freeze/thaw, named roots, event log, database inspection |
| [kanban-web](kanban-web/) | Browser (single-binary web app) | Embedded (HTTP API) | Persistent dictionaries per column, HTTP server on jom's TCP stack, form-encoded JSON API, live polling, persistence across restarts |
| [remote-monitor](remote-monitor/) | Terminal (live dashboard) | Remote (TCP client) | jom.Client with authentication, change-stream subscription with long-poll, batched reads with edition-certificate caching, wire statistics, live-updating ANSI dashboard |

Run any example:
```sh
zig build run-todo      # terminal task manager
zig build run-kanban    # web kanban board (open http://127.0.0.1:8787)
zig build run-monitor   # live remote dashboard
```

Or build all three: `zig build examples`
