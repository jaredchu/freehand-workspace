import FreehandCore
import SwiftUI

/// A past failure and today's registration answer different questions.
struct FailureDiagnostic {
    let title: String
    let guidance: String

    init?(_ attempt: ScheduleSnapshot.Attempt) {
        guard attempt.status == .failed else { return nil }
        if let code = attempt.exitCode {
            title = "Exit status \(code)"
            guidance = "Check the script’s exit codes and its own input checks. This code alone doesn’t identify a cause."
            return
        }
        switch attempt.reason {
        case .timeout:
            title = "Script timed out"
            guidance = "Compare the run duration with the timeout and check for partial work before retrying."
        case .late:
            title = "Grace window ended before launch"
            guidance = "Compare the scheduled slot and start time with the grace window."
        case .scriptPin, .promptPin, .helperPin:
            let name = attempt.reason == .scriptPin ? "Script" : attempt.reason == .promptPin ? "Prompt" : "Evidence helper"
            title = "\(name) digest mismatch"
            guidance = "Compare the file with its approved version. Review changes before updating any pin."
        case .missingSource:
            title = "Missing read source"
            guidance = "Check the configured documents and skills for moved or renamed inputs."
        case .invalidInput:
            title = "Invalid input"
            guidance = "Review the configured inputs and required skills. The specific dependency isn’t verified."
        case .cursor:
            title = "Review checkpoint rejected"
            guidance = "Check for a missing or duplicate cursor against the review history. Don’t reset it blindly."
        case nil:
            title = "Cause unknown"
            guidance = "No recognized diagnostic. Check the last recorded milestone and the job’s local records."
        }
    }
}

extension ScheduleSnapshot.Job {
    var failureDiagnostic: FailureDiagnostic? { latest.flatMap(FailureDiagnostic.init) }

    var pinIssue: String? {
        switch mismatch {
        case .plist: return "LaunchAgent digest mismatch"
        case .config: return "Configuration digest mismatch"
        case .script: return "Script digest mismatch"
        case nil: return nil
        }
    }

    var uncheckedInputs: String {
        kind == .scheduler ? "Prompts, skills, helpers and other inputs not checked." : "Internal checks and external inputs not inspected."
    }

    var verificationLimits: String {
        guard configuration == .drift else { return uncheckedInputs }
        return "Only the first failed check is reported. Later registration checks may not have run. History withheld. " + uncheckedInputs
    }

    var registeredChecks: String {
        switch configuration {
        case .matched:
            switch kind {
            case .script: return "LaunchAgent, configuration and script matched"
            case .scheduler: return "LaunchAgent and configuration matched"
            case .localTimer: return "LaunchAgent matched"
            case .draft: return "Not installed"
            }
        case .drift: return pinIssue ?? "Registration verification failed"
        case .unknown: return "Registration not verified"
        }
    }
}

struct ScheduleDiagnostics: View {
    let job: ScheduleSnapshot.Job

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = job.failureDiagnostic, let attempt = job.latest {
                Label(failure.title, systemImage: "exclamationmark.circle.fill").font(.headline).foregroundStyle(.red)
                Text("Latest scheduled failure · \(job.localTime(attempt.started))").foregroundStyle(.secondary)
                Text(failure.guidance)
                Divider()
            }
            Text("Dependency health · at last check").font(.headline)
            switch job.configuration {
            case .matched:
                Label(job.registeredChecks, systemImage: "checkmark.circle").foregroundStyle(.green)
            case .drift:
                Label(job.registeredChecks, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("Compare against the approved registration before changing pins.")
            case .unknown:
                Label(job.registeredChecks, systemImage: "questionmark.circle")
            }
            Text(job.verificationLimits).foregroundStyle(.secondary)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
