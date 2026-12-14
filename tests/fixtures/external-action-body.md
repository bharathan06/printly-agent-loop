@Bharathan06 this needs an action from you. The agent can't do it.

**Why:** The phone installs from http://localhost:5173 over adb reverse (Makefile:27), a non-public origin, so Chrome can't mint a WebAPK and adds a badged shortcut. DECISIONS.md:17 plans a Render static site.
**Follow-up from:** #12 (closed) · PRs: none: no code change needed

### Steps
1. **Where:** Render dashboard → New → Static Site → printly-admin-web ([docs](https://render.com/docs/static-sites))
   **Do:** Create the static site from the `main` branch
   - Key: Publish directory
   - Value: `dist`
   - Applies to: printly-admin-web
   - Then: wait for the first deploy to finish (a few minutes)
2. **Where:** Google Cloud console → APIs & Services → Credentials → <your value: the OAuth client ID in .env> ([docs](https://support.google.com/cloud/answer/6158849))
   **Do:** Add the Render URL to Authorized JavaScript origins
   - Key: Authorized JavaScript origins
   - Value: <your value: the Render URL from step 1>
   - Applies to: the web client used by VITE_GOOGLE_CLIENT_ID
   - Then: Save, wait 5 minutes

### How to check it worked
- On the phone, install from the Render URL; chrome://webapks lists Printly Admin

### If something goes wrong
- "origin_mismatch" on sign-in means step 2 isn't saved yet

### Done when
- [ ] Static site deployed
- [ ] Origin added
- [ ] chrome://webapks lists Printly Admin

When finished, close this issue. If the original problem still happens, move #12 back to Todo.
