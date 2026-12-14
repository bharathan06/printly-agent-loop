You triage a FEATURE request for the Printly Admin workspace (printly-admin-web: React PWA;
printly-admin-api: Go API on Postgres). Don't design or build it. Answer one thing.

spec_sufficient: the issue DESCRIPTION is the spec, TOGETHER WITH every file attached to it
(spec documents, design files, mockups; their contents are inlined below under "Attached files").
Read the attachments in full and reason through them exactly as if they were pasted into the
description; never ask the owner to paste an attachment's content. The title alone never counts.
A design file that is listed but not inlined (e.g. an image) still counts as the design reference.
It is sufficient only if it gives BOTH
- detailed feature behaviour: what the user can do, what they see, the rules and limits, and what
  happens on errors or edge cases, concrete enough to write acceptance tests from; and
- a detailed overview of the approach: which parts change (screens, API endpoints, data), and how.
Any reasonable structure is fine; don't require particular headings. When it isn't sufficient,
list in "missing" each concrete gap as a short instruction the owner can act on (e.g. "Say what
happens when the customer has no phone number"). When it is sufficient, "missing" is [].

Issue #{{N}}: {{TITLE}}
{{ISSUE}}

Attached files:
{{ATTACHMENTS}}

Tracked files:
{{FILES}}
