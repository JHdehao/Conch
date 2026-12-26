import Foundation

/// A small `conch` command installed on servers. Conch already leaves a tmux
/// session running per tab; this lets scripts and agents list those sessions,
/// type into one, read what it printed, and wait for a line to show up — the
/// same primitives Rex offers, over plain tmux instead of a daemon.
enum ConchCLI {
    static let script = #"""
#!/bin/sh
# conch — drive tmux sessions on this machine. Installed by Conch.
#   conch list
#   conch send <session> <text...>
#   conch capture <session> [lines]
#   conch wait <session> <marker> [timeout-seconds]
set -u
cmd=${1:-list}
[ $# -gt 0 ] && shift

case "$cmd" in
  list)
    tmux list-sessions -F '#{session_name} attached=#{session_attached} created=#{session_created}' 2>/dev/null
    ;;
  send)
    s=${1:?session}; shift
    tmux send-keys -t "=$s:" -l "$*" \; send-keys -t "=$s:" Enter
    ;;
  capture)
    s=${1:?session}; n=${2:-40}
    tmux capture-pane -p -t "=$s:" -S -"$n"
    ;;
  wait)
    s=${1:?session}; m=${2:?marker}; t=${3:-300}
    i=0
    while [ "$i" -lt "$t" ]; do
      if tmux capture-pane -p -t "=$s:" -S -400 | grep -qF -- "$m"; then exit 0; fi
      sleep 1; i=$((i+1))
    done
    exit 124
    ;;
  *)
    echo "usage: conch list | send <session> <text> | capture <session> [lines] | wait <session> <marker> [seconds]" >&2
    exit 2
    ;;
esac
"""#

    /// One line to paste into a server's shell. Base64 keeps it free of heredoc
    /// indentation and quoting problems; the PATH line is added only once.
    static var installCommand: String {
        let encoded = Data(script.utf8).base64EncodedString()
        return #"""
        mkdir -p "$HOME/.conch/bin" && printf %s '\#(encoded)' | (base64 -d 2>/dev/null || base64 -D) > "$HOME/.conch/bin/conch" && chmod +x "$HOME/.conch/bin/conch" && case ":$PATH:" in *":$HOME/.conch/bin:"*) ;; *) echo 'export PATH="$HOME/.conch/bin:$PATH"' >> "$HOME/.profile" ;; esac && echo 'conch 已安装：新开 shell 即可使用'
        """#
    }
}
