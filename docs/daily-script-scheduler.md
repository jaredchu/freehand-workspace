# Script schedules in Workspace

A staged **Freehand Workspace Preview** on your Mac's internal disk can manage
multiple enabled scripts, each with its own status and controls. The app does not have to stay
open. You do not need a separate CLI or a Python scheduler to use this path.

1. Open **Schedules** and save or select a **Script** draft with daily or
   selected-weekday recurrence. Use a trusted executable, a listed project as
   the working folder, and a timeout of 1–43200 seconds.
2. Choose **Review and enable…**. Confirm the exact executable, arguments,
   working folder and time, then click **Enable script**. Saving the
   draft alone never starts anything. The script runs as you, not in a sandbox.
   Don't put secrets in its arguments: the enabled plan is stored locally
   without the draft library's encryption.
3. Choose **Scripts** in the toolbar to jump to registration status, the next
   slot and the last outcome. The refresh icon there checks scripts only;
   **Refresh** in the header also reopens the draft library. Script controls
   remain available even if the draft is edited, deleted or locked. An edit does not change an enabled
   plan; changes to the executable at its path do take effect.
4. **Disable** stops future claims and does not interrupt a claimed run. If a
   run is still pending, check again after it ends and choose **Finish
   disabling**. A different script can be enabled independently. To replace a revision of
   the same draft, wait until its previous run settles and its registration is gone. If no result was recorded after interruption,
   Workspace shows that state rather than automatically running it again.

Before replacing a Preview, check enabled commands for dependencies on
helpers inside the old bundle. Disable affected scripts first: registration
alone does not mean a replacement still supports the old command.

Use a stable path for the Preview while the script is enabled; launchd
starts the bundled runner at that path. A bare source build, an external
volume or a staged app in the system temporary folder is not an activation
build. See [how to stage a Preview](../tickets/020-engine-package.md#offline-checks).
Scripts should stay in the foreground. The panel reports the outcome, not
script output. This path is intended for an awake, logged-in Mac. There is no
bulk catch-up or generic AI activation on the script-draft path. Existing passphrase-based libraries can still be
browsed but cannot enable a script in this version.

## Script options

The editor and `schedules preview`, `create` and `update` accept two optional
script settings. Use strings in the CLI JSON, for example
`"graceMinutes":"5","jobID":"daily-summary"`. Updates replace the whole
proposal. Leave both out for the original defaults.

- **Allowed delay** (`graceMinutes`): 0–60 whole minutes, default 10.
  Zero permits only the first 60 seconds of the scheduled minute. Only the
  latest due slot is eligible. This does not extend the execution timeout.
- **Job ID** (`jobID`): 1–64 lowercase ASCII letters, digits or hyphens,
  no leading hyphen. When set, the script receives `SCHEDULED_JOB` (this ID)
  and `SCHEDULED_SLOT` (the scheduled UTC minute, not the launch time).
  Neither variable grants permission. Do not use a secret or assume the ID is unique.

Check both settings before saving and again before enabling. Older Workspace
builds cannot open a library containing a revision with either option. Keep
such drafts in a separate profile if you need the old reader. The old format
is still used for libraries with no extended revisions.

## Monitor scripts

**Scripts** shows the last recorded slot. Expand **Run history** when there
are earlier records. The Swift runner keeps up to ten slots per activation,
newest first, including missed slots. History starts on the first claim.
Existing activations with a latest-only record stay latest-only. Re-enabling
starts a new history. Earlier runners can drop the extra records when writing
state. A pending claim is not proof of a live process.

**Watch** polls script status every five seconds after the previous read,
not the draft library. **Watch in Projects** opts into continued checks after
leaving Schedules. Stop Watch or close the window to end polling; an in-flight
check may finish. A failed refresh stops Watch. Review errors manually.
Counts during checks refer to the last sample. Wait for a check to finish
before disabling a script. [Ask](../tickets/021-ask-freehand.md)
pins a sample for review and never sends automatically. Script status is
account-wide, not isolated by `FREEHAND_HOME`. Activity still refers to saved
sessions; script exits are not sessions or proof of delivery.

## Standalone runner for development

The same Swift executable also supports isolated CLI testing. The manual
registration below is not needed when using the Workspace UI.

1. Build `swift build -c release --product freehand-script-scheduler`. For
   launchd, put the resulting binary at a stable, absolute path on your Mac's
   internal, ownership-enabled volume. Keep that path until the job is unloaded.
2. Prepare a JSON file describing the exact command you intend to run. For
   a harmless first check, use:

   ```json
   {
     "time": "09:00",
     "zone": "Asia/Ho_Chi_Minh",
     "executable": "/usr/bin/true",
     "arguments": [],
     "workingDirectory": "/",
     "timeoutSeconds": 60
   }
   ```

   `time` uses 24-hour time. Use a zone supported by the
   [native calendar](../Sources/FreehandCore/NativeSchedule.swift). For real
   scripts choose absolute paths and literal arguments. The command runs as
   you; the runner does not insert a shell or load an interactive environment. It must stay in
   the foreground. Don't put secrets in the plan; it is saved locally but not
   encrypted. The executable's contents can still change at the approved path.
3. Set `RUNNER` to the installed absolute binary path and `STATE` to an
   absolute path for a **new** state directory under a private parent.
   Run `"$RUNNER" enable "$STATE" /absolute/path/to/plan.json` to approve and
   copy the plan. Editing the incoming JSON later will not change it. Enabling
   alone does not start anything. If an enable error leaves a partial state
   directory, inspect it and use a fresh path rather than resetting it. `"$RUNNER" status "$STATE"` prints the
   state and outcome; `"$RUNNER" tick "$STATE"` checks if a slot is due and
   can run the approved command. Don't manually tick a plan you do not want
   to run.
4. For automatic wakes, pick a **new** label and plist location:

   ```sh
   LABEL=local.freehand-workspace.daily-example
   PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
   mkdir -p "$HOME/Library/LaunchAgents"
   (umask 077; set -C; "$RUNNER" agent-plist "$STATE" "$LABEL" > "$PLIST")
   ```

   Check the generated plist. Only after the export succeeds, load it for your
   logged-in user with `launchctl bootstrap "gui/$(id -u)" "$PLIST"`.
   Do not overwrite or load an existing label. The plist wakes the runner
   at login/load and approximately every minute. The runner decides what is due.
5. Stop future claims with `"$RUNNER" disable "$STATE"`. This does not stop
   a run already claimed. Once no run is in progress, unload the exact label
   with `launchctl bootout "gui/$(id -u)/$LABEL"`, then remove only your own
   plist if you no longer need it. Retain the old state for diagnosis.

Only the latest due slot is considered; there is no backlog. The default
late window is ten minutes; slots beyond the configured window are missed. Expect
no execution while asleep, shut down or logged out. Read the last exit or
hold in `status`; a claim left behind by an interruption is not proof the
script is still running, and is never replayed automatically. This is
at-most-once with intact state, not exactly-once. Script output is the
script's responsibility. See [FW-022](../tickets/022-native-schedules.md#single-owner-script-pilot)
for verified limits and rollout status.
