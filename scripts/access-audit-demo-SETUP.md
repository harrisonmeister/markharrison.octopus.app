# Access audit demo: subscription to webhook to runbook

This follows the pattern in Ben Pearce's "features to solutions" post. Octopus raises an audit event, a subscription posts it to a runbook's webhook trigger, and the runbook does something useful with it.

```
Scheduled trigger (weekdays, every 30 min, 08:00 to 17:30 London)
  -> Rotate CI service account API key   (rotate-service-account-key.ps1)
       -> audit event: API key created
  + anyone calling the webhook with a wrong or missing secret
       -> audit event: webhook call rejected (401, caller's IP recorded)
            -> Subscriptions "Access audit: ..." (webhook + shared secret header)
                 -> Webhook trigger on "Access audit digest"
                      -> access-audit-digest.ps1 prints the event and a 24 hour access digest
```

Both runbooks live in **Group infrastructure**. Key rotation is an infrastructure chore, so the project name works as it is.

## 1. Service accounts

1. **svc-demo-ci**: a new service account with no teams. It stands in for a CI pipeline, and its API key is what gets rotated.
2. **The service account behind `Project.markharrison.OIDC.Account`** needs these system permissions on top of what it already has: `UserView`, `UserEdit` (manage svc-demo-ci's keys) and `EventView` (read the audit log). The cleanest way is a custom system role, "Access audit demo", holding those three permissions, assigned through a system team that contains only this service account. If you'd rather not widen that account, create a separate one and point a new Generic OIDC account at it. Both scripts only reference the variable name, so you'd change that one line.
3. Add OIDC identities on that service account for the two new runbooks, in the same subject format as the ones you already use in this project.

## 2. Project variables (Group infrastructure)

| Name | Value |
|---|---|
| `Project.markharrison.OIDC.Account` | already there |
| `Project.KeyRotation.ServiceAccount` | `svc-demo-ci` |
| `Project.KeyRotation.KeepKeys` | `2` (optional) |
| `Project.KeyRotation.KeyLifetimeMinutes` | `50` (optional, 5 to 55: a key can't outlive the OIDC token that creates it) |
| `Project.AccessAudit.LookbackHours` | `24` (optional) |
| `Project.AccessAudit.IgnoreUsers` | the OIDC service account's username (optional, keeps its token exchanges out of the sign-in list) |
| `Project.AccessAudit.FailedLoginLimit` | `3` (optional) |
| `Project.AccessAudit.WorkingHours` | `07-19` (optional) |

## 3. Runbooks

Create both with a single **Run a script** step (PowerShell, on a worker), paste in the script, and scope them to whichever environment your other Group infrastructure runbooks use. **Publish both.** Webhook triggers only run published snapshots, and scheduled triggers run the published one too.

- **Rotate CI service account API key** runs `rotate-service-account-key.ps1`
- **Access audit digest** runs `access-audit-digest.ps1`

Run each once by hand before wiring anything up. The digest prints "No webhook body" and then the digest itself. That proves the OIDC sign-in and the EventView permission work.

## 4. Scheduled trigger

Group infrastructure > Runbook Triggers > Create trigger > **Scheduled**:

- Runbook: Rotate CI service account API key
- Schedule: Cron expression `0 0/30 8-17 * * Mon-Fri`
- Time zone: London

That works out at 20 runs a day on weekdays and nothing overnight or at weekends. Each key lasts 50 minutes, so during working hours there's always a valid key, with about 20 minutes of overlap between the old one and the new one. Outside those hours svc-demo-ci has no working key, which suits a demo. Octopus won't create a key that outlives the credential creating it, and the OIDC access token lasts about an hour, so longer-lived keys aren't possible with this setup.

## 5. Webhook trigger

Group infrastructure > Runbook Triggers > Create trigger > **Webhook**:

- Runbook: Access audit digest
- Environment: same as above
- Authentication: **Shared secret**. Generate a long random value and keep it handy for step 6.
- Save, then copy the endpoint URL (`https://markharrison.octopus.app/api/Spaces-x/webhook/...`).

## 6. Subscriptions

First, find out which audit events the two sources write. Trigger each one once:

- Run the rotation runbook by hand (if you haven't already in step 3).
- Call the webhook with a bad secret:

  ```bash
  curl -i -X POST "https://markharrison.octopus.app/api/Spaces-x/webhook/<trigger-id>" \
    -H "X-Octopus-Webhook-Secret: not-the-secret"
  ```

  You should get `401 Unauthorized` back.

Then open **Configuration > Audit**, filter to the last hour, and note the event category and document type of the "API key created" entry and of the rejected webhook call.

Create two subscriptions in the space, both with a **webhook** destination: the trigger's endpoint URL, with header `X-Octopus-Webhook-Secret` set to the real secret.

1. **Access audit: API keys**. Event category **Modified**, with the document type you noted (the user document). A new API key is audited as "User API key ... was generated", which is a *Modified* event on the user. Leave out **Deleted**, or every rotation runs the digest twice.
2. **Access audit: rejected webhook calls**. The event category you noted for the rejected call.

**Never add Created to either subscription.** Every OIDC token exchange is audited as a *Created* event ("OIDC token exchanged for access token..."), and the digest runbook does one each time it runs. A subscription on Created would call the digest, which would raise another Created event, and so on. Keep sign-in events out too. **Login succeeded** in particular would loop: the digest runbook signs in to Octopus itself, so a login subscription could call the digest again and again. The webhook rate limit (60 burst, then 1 a second) would slow that down without stopping it. Subscription 2 is safe because the subscription itself calls the webhook with the real secret.

## 7. Demo it

- Wait for the next half hour, or hit **Run now** on the scheduled trigger. A minute or so later an Access audit digest run appears, with the rotation event at the top.
- To show it live, run the `curl` command above a few times from your laptop. Each rejected call starts a digest run. It shows the rejected call at the top, lists every rejected call with its IP under "Rejected webhook calls", and raises a warning for your IP under "Worth a look".

On Octopus Cloud, people sign in through Octopus ID, so a wrong password is turned away before it reaches the instance. That's why the live demo uses the webhook rather than a failed sign-in. The digest still lists successful sign-ins, and any failed ones the instance does record.

## Things to check on the first run

I couldn't test these against a live instance. Each one fails loudly if it's wrong.

- That a space subscription receives system-level events such as API key events.
- The exact category for a rejected webhook call (step 6 handles this by looking first). API key creation is confirmed as Modified.
- That the rejected webhook call's audit message mentions "webhook" and a word like "unauthorized" or "invalid". The digest matches on that because the docs don't name the category. If the call shows up in Audit but not under "Rejected webhook calls", send me the message text and I'll tighten the match.
- That `UserEdit` is enough to manage another user's API keys. If the rotation gets a 403, the role needs more, and the System manager role is the quick test.
- That `/api/events` takes `includeSystem=true` as written. If the digest shows no sign-ins even though you've signed in today, that parameter is the first thing to look at.
