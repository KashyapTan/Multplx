import Foundation

/// Closed set of system actions. Never accepts commands, file paths, program
/// names, environment variables or display strings from a caller.
enum PowerRequest {
    // Repeat both checks *after* authorization. The kernel and saved preference
    // can temporarily disagree while powerd is applying a change.
    private static let probe = #"""
    state() {
      live=$(/usr/sbin/ioreg -r -c IOPMrootDomain -d 1 -a | /usr/bin/plutil -extract 0.SleepDisabled raw -) || return 1
      report=$(/usr/bin/pmset -g) || return 1
      saved=$(printf '%s\n' "$report" | /usr/bin/awk '
        /^System-wide power settings:$/ {h++;next}
        /^Currently in use:$/ {if (h!=1) bad=1;c++;next}
        /SleepDisabled/ {if (h!=1 || c || n++ || NF!=2 || $1!="SleepDisabled" || $2!~/^[01]$/) bad=1; v=$2}
        END {if (h!=1 || c!=1 || bad) exit 1; print (v==1 ? "true" : "false")}') || return 1
      [ "$saved" = "$live" ] && [ "$live" = "$1" ]
    }
    """#

    private static func authorized(_ body: String) -> String {
        let shell = (probe + "\n" + body)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        with timeout of 86700 seconds
           do shell script "\(shell)" with administrator privileges
        end timeout
        """
    }

    enum Action {
        case start(Int)
        case restore

        var seconds: Int {
            switch self {
            case .start(let seconds): return seconds
            case .restore: return 120 // Discard stale consent after two minutes.
            }
        }
    }

    static func make(_ action: Action, parent: Int32, child: Int32, token: UUID, now: Date) -> String? {
        let seconds = action.seconds
        guard (1...86_340).contains(seconds), parent > 1, child > 1, child != parent else { return nil }
        let end = Int(now.timeIntervalSince1970) + seconds
        let guardrails = #"""
        present() {
          [ "$(/usr/bin/notifyutil -q -g com.kashyaptan.multplx.awake.\#(token.uuidString))" = "com.kashyaptan.multplx.awake.\#(token.uuidString) $1" ] || return 1
          /bin/ps -p \#(child) -o ppid=,comm= | /usr/bin/awk '$1==\#(parent) && ($2=="/bin/cat" || $2=="cat") {ok=1} END {exit !ok}'
        }
        budget() {
          stamp=$(/bin/date +%s) || return 1
          left=$((\#(end) - stamp))
          [ "$left" -gt 0 ] && [ "$left" -le \#(seconds) ]
        }
        """#
        if case .restore = action {
            return authorized(guardrails + "\nstate true && present 1 && budget || exit 1\n/usr/bin/pmset disablesleep 0")
        }
        return authorized(guardrails + "\n" + #"""
        state false && present 1 && budget || exit 1
        /usr/bin/pmset disablesleep 1 || exit 1
        release() {
          trap - EXIT HUP INT TERM
          state true || { /bin/sleep 1; state true; } || return 1
          /usr/bin/pmset disablesleep 0
        }
        trap release EXIT
        trap 'exit 1' HUP INT TERM
        present 1 && budget || exit 1
        result=$(/usr/bin/notifyutil -p com.kashyaptan.multplx.awake.\#(token.uuidString)) || exit 1
        [ -z "$result" ] || exit 1
        present 2 || { /bin/sleep 1; present 2; } || exit 1
        budget || exit 1
        /usr/bin/caffeinate -i -w \#(child) -t "$left"
        """#)
    }
}
