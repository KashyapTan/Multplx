import Darwin
import HostBridge

do { try BackgroundService.run() }
catch { exit(EXIT_FAILURE) }
