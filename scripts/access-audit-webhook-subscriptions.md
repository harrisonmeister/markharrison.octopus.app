# Access audit: subscriptions that trigger a runbook

## The aim

Octopus records everything that happens to it in the audit log. Subscriptions let you react to those audit events, and since 2026.3 a subscription can call a runbook directly through the runbook's webhook trigger. So Octopus can respond to its own events with a runbook, without a separate service listening for webhooks.

This scenario uses that to keep an eye on access to the instance. When something security-relevant happens, a runbook runs and writes a short access report to its task log.

## The moving parts

All of it lives in the **Group infrastructure** project in the harrison-group space, and both runbooks run in the **Sync** environment.

| Part | What it does |
|---|---|
| **Rotate CI service account API key** (runbook) | Gives the `svc-demo-ci` service account a new API key and deletes its older ones, keeping the newest two. It stands in for the routine credential rotation a platform team would run. |
| **Rotate CI key (Mon, Thu, Fri)** (scheduled trigger) | Runs the rotation every 30 minutes, 08:00 to 17:30 London time, on Mondays, Thursdays and Fridays. This keeps a steady trickle of audit events coming without filling the task list every day. |
| **Access audit: API keys** (subscription) | Watches for *Document modified* events on users. Generating an API key is audited as a change to the user that owns it, so every rotation sets this off. |
| **Access audit: rejected webhook calls** (subscription) | Watches for *Webhook trigger rejected* events. Octopus logs one whenever someone calls a webhook trigger with a wrong or missing secret, along with the caller's IP address and user agent. |
| **Access audit digest** (webhook trigger) | The endpoint both subscriptions call, protected by a shared secret in the `X-Octopus-Webhook-Secret` header. |
| **Access audit digest** (runbook) | Prints the event that set it off, then reads the audit log and reports on sign-ins, rejected webhook calls, OIDC token exchanges, and changes to users, teams, roles and API keys. Anything unusual is raised as a warning. |

## What happens

```
Scheduled rotation ──> API key generated ──> "Document modified" ───────┐
                                                                         ├──> subscription ──> webhook ──> Access audit digest
Webhook called with a bad secret ──> "Webhook trigger rejected" ─────────┘
```

Two things can start a digest:

- **A key rotation.** This happens on its own on the scheduled days, or straight away if you run the rotation runbook or use **Run now** on its trigger.
- **A webhook call with the wrong secret.** Anyone can do this on demand, so it's the easiest way to show the flow live:

  ```bash
  curl -i -X POST "https://markharrison.octopus.app/api/Spaces-430/webhook/68f49ed6-a8a9-4711-b8ba-ef146b7c7646" \
    -H "X-Octopus-Webhook-Secret: not-the-secret"
  ```

  The caller gets a 401. About a minute later a digest run appears, listing the rejected call with the caller's IP address and warning about it.

The subscriptions themselves are processed in a **Process subscriptions** task, which shows how many webhook notifications each subscription sent. That's useful for showing the link between the audit event and the runbook run.

## Features it brings together

- Subscriptions with webhook destinations and custom headers
- Runbook webhook triggers, with the request body available as `Octopus.WebhookTrigger.RequestBody`
- Scheduled runbook triggers
- Generic OIDC accounts: both runbooks sign in to this instance's API through an OIDC token exchange, so neither stores an API key
- The audit log and the events API
- Scripts loaded from Git (`scripts/` in this repo)

## Things worth knowing

- **The keys only last 50 minutes.** Octopus won't create an API key that outlives the credential creating it, and the OIDC access token lasts about an hour. With a run every 30 minutes, there's always a valid key during the scheduled hours, with some overlap. On other days and overnight, `svc-demo-ci` has no working key. Any key you add to it by hand is deleted at the next rotation.
- **Never subscribe to *Document created*.** Every OIDC token exchange is audited as a created event, and the digest does one each time it runs, so it would keep triggering itself. Sign-in events are left out for the same reason.
- **Sign-ins are sparse on Octopus Cloud.** People sign in through Octopus ID, so failed passwords never reach the instance and normal sign-ins don't show up as login events. That's why rejected webhook calls are the live example, rather than failed sign-ins.
- **The digest looks back 96 hours** (`Project.AccessAudit.LookbackHours`), so the first run on a Monday or Thursday still covers the previous run day.
- **Expiry warnings are expected.** Short-lived keys set off Octopus's API key expiry warnings almost as soon as they're created, and those show up in the digest.

## Permissions

The service account behind `Project.markharrison.OIDC.Account` is in the **Access audit system team**, which has the **Access audit demo** role: `UserView`, `UserEdit` (manage `svc-demo-ci`'s keys) and `EventView` (read the audit log). It has an OIDC identity for each runbook.

## Settings

| Variable | Value |
|---|---|
| `Project.KeyRotation.ServiceAccount` | `svc-demo-ci` |
| `Project.KeyRotation.KeepKeys` | `2` (default) |
| `Project.KeyRotation.KeyLifetimeMinutes` | `50` (5 to 55) |
| `Project.AccessAudit.LookbackHours` | `96` |
| `Project.AccessAudit.IgnoreUsers` | usernames left out of the sign-in summary (optional) |
| `Project.AccessAudit.FailedLoginLimit` | `3` (default) |
| `Project.AccessAudit.WorkingHours` | `07-19` (default) |

Scripts: `rotate-service-account-key.ps1` and `access-audit-digest.ps1` in this folder.
