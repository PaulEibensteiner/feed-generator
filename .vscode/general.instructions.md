---
description: Workspace related general instructions
# applyTo: 'ATProto related instructions' # when provided, instructions will automatically be added to the request context when the pattern matches an attached file
---

When writing code using atproto library or advising on atproto library usage, use the examples in ${workspaceFolder}/docs/atproto/examples and ${workspaceFolder}/docs/atproto/docs.

When changing rust code only dev build, do not release build yourself. Once it works advise me to release build if I'm happy with the changes.

Do not reference implementation plans in your code comments. Expect future readers to know nothing of any plan.

The SurrealDB MCP query tool rejects DEFINE FUNCTION statements outright (400 Bad Request). Work around this by validating the function + final SELECT via a direct Python surrealdb client against the same server (atp_test/atp_test on port 8000), while using the MCP for all other iterative prototyping.

When you come across an unexpected behavior in surreald, consult https://surrealdb.com/docs/build/migrating/from-old-surrealdb-versions/2x-to-3x using the firecrawl_scrape tool to find out if is a mismatch between surrealdb 3.x (the documentation) and 2.x (what we are currently running).