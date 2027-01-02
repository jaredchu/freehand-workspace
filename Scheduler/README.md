# Scheduler reference source

Headless Python 3.11+ source, imported under the [MIT license](LICENSE) from
[Freehand Scheduler 0.5.2](https://github.com/jaredchu/freehand-scheduler/tree/ac1b814e27483dc87d17b214afcd2690f5fc023e).
The package, packaging metadata and seven test modules at source commit
`94ba5041c2f9f8d7d6081ff1a92b4b4db0b7bb31` matched that tag. Workspace's
`0.5.2+workspace.1` added scheduled milestones. `0.5.2+workspace.2` also
records optional [runner evidence](../tickets/019-runner-health.md) on macOS.
The source CLI and Python entry point remain independent of SwiftUI.
This is not a separate release or a migration of existing installations.

The [offline confirmation tests](../tickets/014-schedules-demo.md#offline-engine-check)
exercise the toggle functions with simulated launchd. They do not enable
controls in the app or add a registry command.

Workspace uses Swift for scheduling. Only the demo validator subset ships in
[Preview packaging](../tickets/020-engine-package.md).

From this directory, in a disposable environment without real profiles:

```sh
python3 -B -m freehand_scheduler --help
python3 -B -m unittest discover -s tests
```

See the [0.5.2 job and execution contract](https://github.com/jaredchu/freehand-scheduler/blob/ac1b814e27483dc87d17b214afcd2690f5fc023e/README.md)
and [Workspace run events](../tickets/018-engine-events.md). Keep real job
files, prompts, output and state outside this tree. Do not install alongside
another timer for the same work. No registration, migration, activation or
CLI replacement is part of this source change.
