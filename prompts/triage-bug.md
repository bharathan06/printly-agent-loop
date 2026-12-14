Classify, conservatively, how hard it will be to find and fix the ROOT CAUSE of this bug in the Printly Admin
workspace (printly-admin-web: React PWA; printly-admin-api: Go API on Postgres). Don't try to fix it.
simple: one obvious place, the cause is visible from the report, one repo.
moderate: needs a reproduction and tracing through a few files or layers, or one external behaviour to check.
complex: crosses both repos or several layers, depends on browser/OS/platform/library behaviour,
can't be reproduced directly on a Linux server, involves data or concurrency, or the report is vague.
Higher classes cost much more to run: choose complex only when the report clearly shows it, and
when torn between two classes, choose the lower one. A failed attempt is retried one level up.

Issue #{{N}}: {{TITLE}}
{{ISSUE}}

Tracked files:
{{FILES}}
