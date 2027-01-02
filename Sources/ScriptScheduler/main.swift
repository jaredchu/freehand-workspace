import Foundation

// An inherited "ignore SIGCHLD" would discard the child's exit status before it can be read.
signal(SIGCHLD, SIG_DFL)

// Always the current clock and the real foreground worker. Nothing on the command line replaces either.
let result = SchedulerCLI.run(Array(CommandLine.arguments.dropFirst()))
FileHandle.standardError.write(Data(result.err.utf8))
FileHandle.standardOutput.write(Data(result.out.utf8))
exit(result.code)
