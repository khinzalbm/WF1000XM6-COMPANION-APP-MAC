import CodecastBT
import Foundation

if CommandLine.arguments.dropFirst().first == "--bt-helper" { exit(CCHelperMain(CommandLine.arguments)) }
signal(SIGPIPE, SIG_IGN)
CodecastApp.main()
