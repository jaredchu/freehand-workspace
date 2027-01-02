# Daily script scheduler CLI

The current source includes an experimental Swift CLI for one trusted Mac
owner. It runs a daily foreground script without Workspace or Python. It
is separate from Native disabled drafts, Registered schedules and the legacy
engine. It does not install anything or import existing timers.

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

Only the latest due slot is considered; there is no backlog. Up to ten
minutes late can still run; later than that is recorded as missed. Expect
no execution while asleep, shut down or logged out. Read the last exit or
hold in `status`; a claim left behind by an interruption is not proof the
script is still running, and is never replayed automatically. This is
at-most-once with intact state, not exactly-once. Script output is the
script's responsibility. See [FW-022](../tickets/022-native-schedules.md#single-owner-script-pilot)
for verified limits and rollout status.
