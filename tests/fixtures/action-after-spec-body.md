@Bharathan06 this needs an action from you. The agent can't do it.

**Why:** The phone installs from http://localhost:5173 (Makefile:27), which Google can't reach.
**Follow-up from:** #20 (closed) · PRs: none: no code change needed

### Steps
1. **Where:** Android phone → Chrome → <your value: the Render URL, Render dashboard → printly-admin-web → URL>
   **Do:** Menu ⋮ → Install app
   - Key: none
   - Value: none
   - Applies to: the phone
   - Then: wait for the install notification

### How to check it worked
- chrome://webapks lists Printly Admin

### If something goes wrong
- Remove the icon and install again

### Done when
- [ ] Installed from the Render URL
- [ ] chrome://webapks lists Printly Admin

When finished, close this issue. If the original problem still happens, move #20 back to Todo.
