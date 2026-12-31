"""Reviewed control transactions through the real registry, verifier and toggle functions."""
import unittest
from datetime import timedelta
from pathlib import Path
from unittest.mock import patch

from control_fixture import fixture, ls
from test_local_script import digest, write


class ControlTests(unittest.TestCase):
    def test_aliased_script_cycle_and_single_use(self):
        with fixture("catalog") as (fake, _):
            target = f"{ls.domain()}/{fake.label}"
            pause = ls.review_change("catalog", "pause")
            self.assertEqual(fake.mutations(), [])
            self.assertEqual(pause(), ls.ChangeResult("verified", ls.Probe(False, None, False, True)))
            self.assertEqual(pause().outcome, "refused")
            self.assertIn(("bootout", target), fake.calls)
            resume = ls.review_change("catalog", "resume")
            self.assertEqual(resume().outcome, "verified")
            self.assertIn(("bootstrap", ls.domain(), str(fake.path)), fake.calls)
            self.assertEqual(fake.mutations(), ["disable", "bootout", "enable", "bootstrap"])
            self.assertFalse((Path.home() / ".local-script-state").exists())

    def test_busy_or_unknown_without_ledger_refuses_pause(self):
        with fixture("snapshot") as (fake, _):
            self.assertEqual(ls.review_change("snapshot", "resume")().outcome, "verified")
            pause = ls.review_change("snapshot", "pause")
            fake.running = True
            self.assertEqual(pause().outcome, "refused")
            with self.assertRaises(ValueError):
                ls.review_change("snapshot", "pause")
            fake.running = False
            with patch.object(ls, "launchctl", return_value=(-1, "")), self.assertRaises(ValueError):
                ls.review_change("snapshot", "pause")
            self.assertEqual(fake.mutations(), ["enable", "bootstrap"])

    def test_idle_requires_consistent_process_evidence_and_identity(self):
        for old, new in (("active count = 0", "active count = 1"), ("active count", "unknown"),
                         ("gui/501/", "gui/502/"), ("not running", "not running\n\tpid = 42")):
            with self.subTest(new=new), fixture("catalog") as (fake, _):
                confirm = ls.review_change("catalog", "pause")
                def inconsistent(*args):
                    code, text = fake(*args)
                    return code, text.replace(old, new)
                with patch.object(ls, "launchctl", inconsistent):
                    self.assertEqual(confirm().outcome, "refused")
                self.assertEqual(fake.mutations(), [])

    def test_expired_monotonic_deadline_before_first_mutation(self):
        with fixture("catalog") as (fake, _), patch.object(ls, "monotonic", side_effect=[0, 0, 1, 60]):
            self.assertEqual(ls.review_change("catalog", "pause")().outcome, "refused")
            self.assertEqual(fake.mutations(), [])

    def test_changes_during_review_consume_approval_without_dispatch(self):
        for scenario in ("busy", "unloaded", "different-path", "unknown", "config", "script", "repin", "registry"):
            with self.subTest(scenario=scenario), fixture("catalog") as (fake, _):
                confirm = ls.review_change("catalog", "pause")
                if scenario == "busy":
                    fake.running = True
                elif scenario == "unloaded":
                    fake.loaded = False
                elif scenario == "different-path":
                    fake.path = Path.home() / "other.plist"
                elif scenario == "unknown":
                    fake.disabled_output = "ambiguous"
                elif scenario == "registry":
                    ls.registry_path().unlink()
                elif scenario == "repin":
                    old = digest(fake.path)
                    write(fake.path, fake.path.read_bytes() + b"\n")
                    write(ls.registry_path(), ls.registry_path().read_text().replace(old, digest(fake.path)))
                    ls.checked_entry("catalog")  # Still valid, but no longer the approved pin.
                else:
                    write(Path.home() / ("job.sh" if scenario == "script" else "script.toml"), "# changed")
                self.assertEqual(confirm().outcome, "refused")
                fake.running = False
                self.assertEqual(confirm().outcome, "refused")
                self.assertEqual(fake.mutations(), [])

    def test_expiry_clock_reversal_and_crossing_window(self):
        for seconds in (-1, 60, 1):
            with self.subTest(seconds=seconds), fixture("snapshot") as (fake, clock):
                if seconds == 1:
                    clock.return_value = clock.return_value.replace(day=13, hour=22, minute=57, second=59)
                confirm = ls.review_change("snapshot", "resume")
                clock.return_value += timedelta(seconds=seconds)
                self.assertEqual(confirm().outcome, "refused")
                self.assertEqual(fake.mutations(), [])

    def test_busy_between_override_and_unload(self):
        with fixture("catalog") as (fake, _):
            confirm = ls.review_change("catalog", "pause")
            def dispatch(*args):
                reply = fake(*args)
                if args[0] == "disable":
                    fake.running = True
                return reply
            with patch.object(ls, "launchctl", dispatch):
                result = confirm()
            self.assertEqual(result.outcome, "partial")
            self.assertTrue(result.observed.running)
            self.assertEqual(fake.mutations(), ["disable"])

    def test_registry_change_or_expiry_before_bootstrap(self):
        for scenario in ("replace", "expire"):
            with self.subTest(scenario=scenario), fixture("snapshot") as (fake, clock):
                confirm = ls.review_change("snapshot", "resume")
                def change():
                    if scenario == "replace":
                        registry = ls.registry_path()
                        write(registry, registry.read_text().replace('at = "06:00"', 'at = "06:01"'))
                    else:
                        clock.return_value += timedelta(minutes=1)
                fake.on_enable = change
                self.assertEqual(confirm().outcome, "unverified" if scenario == "replace" else "partial")
                self.assertEqual(fake.mutations(), ["enable"])

    def test_interrupted_resume_needs_separate_recovery_never_retries(self):
        with fixture("snapshot") as (fake, _):
            confirm = ls.review_change("snapshot", "resume")
            def interrupt():
                raise InterruptedError()
            fake.on_enable = interrupt
            self.assertEqual(confirm().outcome, "partial")
            self.assertEqual(confirm().outcome, "refused")
            with self.assertRaises(ValueError):
                ls.review_change("snapshot", "resume")
            self.assertEqual(fake.mutations(), ["enable"])
            # Explicit operator recovery via the existing CLI operation, not a side effect of confirm.
            self.assertEqual(ls.disable("snapshot"), 0)
            self.assertEqual(fake.mutations(), ["enable", "disable"])
            self.assertEqual(ls.classify(ls.probe(ls.checked_entry("snapshot"))), "disabled")

    def test_return_code_alone_or_target_without_dispatch_cannot_verify(self):
        with fixture("snapshot") as (fake, _):
            confirm = ls.review_change("snapshot", "resume")
            original = ls.enable
            def change_after_success(*args, **kwargs):
                code = original(*args, **kwargs)
                self.assertEqual(code, 0)
                fake.loaded, fake.disabled = False, True
                return code
            with patch.object(ls, "enable", change_after_success):
                result = confirm()
            self.assertEqual(result, ls.ChangeResult("unverified", ls.Probe(False, None, False, True)))
            confirm = ls.review_change("snapshot", "resume")
            fake.loaded, fake.disabled = True, False
            self.assertEqual(confirm().outcome, "refused")
            self.assertEqual(fake.mutations(), ["enable", "bootstrap"])

    def test_interrupt_escapes_after_enable_and_consumes_confirmation(self):
        with fixture("snapshot") as (fake, _):
            confirm = ls.review_change("snapshot", "resume")

            def interrupt():
                raise KeyboardInterrupt()

            fake.on_enable = interrupt
            with self.assertRaises(KeyboardInterrupt):
                confirm()
            self.assertEqual(confirm().outcome, "refused")
            self.assertEqual(fake.mutations(), ["enable"])
            self.assertEqual(ls.probe(ls.checked_entry("snapshot")), ls.Probe(False, None, False, False))

    def test_enable_error_with_observed_override_is_not_retried(self):
        with fixture("snapshot") as (fake, _):
            confirm = ls.review_change("snapshot", "resume")

            def lose_reply(*args):
                reply = fake(*args)
                return (-1, "") if args[0] == "enable" else reply

            with patch.object(ls, "launchctl", lose_reply):
                result = confirm()
            self.assertEqual(result, ls.ChangeResult("verified", ls.Probe(True, True, False, False)))
            self.assertEqual(fake.mutations(), ["enable", "bootstrap"])

    def test_unload_failure_leaves_disabled_but_loaded(self):
        with fixture("catalog") as (fake, _):
            confirm = ls.review_change("catalog", "pause")

            def reject_unload(*args):
                if args[0] == "bootout":
                    fake.calls.append(args)
                    return 5, ""
                return fake(*args)

            with patch.object(ls, "launchctl", reject_unload):
                result = confirm()
            self.assertEqual(result, ls.ChangeResult("partial", ls.Probe(True, True, False, True)))
            self.assertEqual(confirm().outcome, "refused")
            self.assertEqual(fake.mutations(), ["disable", "bootout"])

    def test_lost_service_readback_blocks_bootstrap(self):
        with fixture("snapshot") as (fake, _):
            confirm = ls.review_change("snapshot", "resume")

            def lose_service(*args):
                reply = fake(*args)
                return (-1, "") if args[0] == "print" and fake.mutations() else reply

            with patch.object(ls, "launchctl", lose_service):
                result = confirm()
            self.assertEqual(result, ls.ChangeResult("unverified", ls.Probe(None)))
            self.assertEqual(confirm().outcome, "refused")
            self.assertEqual(fake.mutations(), ["enable"])

    def test_interruption_at_bootstrap_before_and_after_loading(self):
        for loaded in (False, True):
            with self.subTest(loaded=loaded), fixture("snapshot") as (fake, _):
                confirm = ls.review_change("snapshot", "resume")

                def interrupt(*args):
                    if args[0] == "bootstrap":
                        if loaded:
                            fake(*args)
                        raise InterruptedError()
                    return fake(*args)

                with patch.object(ls, "launchctl", interrupt):
                    result = confirm()
                self.assertEqual(result.outcome, "unverified" if loaded else "partial")
                self.assertEqual(result.observed.loaded, loaded)
                self.assertEqual(confirm().outcome, "refused")
                self.assertEqual(fake.mutations(), ["enable", "bootstrap"] if loaded else ["enable"])
