import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#endif

enum ZshIntegration {
    static func install(in directory: URL) throws {
        #if canImport(Darwin)
        let directory = try IngressDirectory(directory, create: false)
        for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            let text = sourceUserFile(name, directory: directory.url.path)
                + (name == ".zshrc" ? integration : "")
                + (name == ".zlogin" ? startup : "")
            try directory.writePrivateFile(GeneratedFile(url: directory.url.appendingPathComponent(name), contents: Data(text.utf8)),
                                           until: .now + .seconds(1))
        }
        #else
        throw StatusIngressError.unsupportedPlatform
        #endif
    }

    static func validHook(_ hook: URL) -> Bool {
        #if canImport(Darwin)
        guard HarnessLaunchArguments.isLocalFileURL(hook), hook.path.hasPrefix("/"),
              !hook.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        var info = stat()
        return lstat(hook.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && (info.st_uid == geteuid() || info.st_uid == 0) && info.st_mode & 0o022 == 0
            && access(hook.path, X_OK) == 0
        #else
        return false
        #endif
    }

    static func environment(_ environment: [String: String], spec: TerminalLaunchSpec,
                            runtime: HostRuntime, terminalDirectory: URL) -> [String: String] {
        guard let hook = runtime.hookExecutable, validHook(hook), spec.harness == .shell,
              URL(fileURLWithPath: spec.executable).lastPathComponent == "zsh",
              spec.argv0?.hasPrefix("-") == true || spec.arguments.contains("-l") || spec.arguments.contains("-li") || spec.arguments.contains("--login"),
              spec.arguments.allSatisfy({ ["-l", "-i", "-li", "-il", "--login", "--interactive"].contains($0) }),
              ["TMUX", "STY", "ZELLIJ"].allSatisfy({ environment[$0, default: ""].isEmpty }),
              let home = environment["HOME"], home.hasPrefix("/") else { return [:] }
        let user = environment["ZDOTDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? home
        guard user.hasPrefix("/"), !user.utf8.contains(0) else { return [:] }
        return ["ZDOTDIR": runtime.zshDirectory.path, MuxHavenEnvironment.userZDOTDIR: user,
                "MUXHAVEN_USER_ZDOTDIR_UNSET": environment["ZDOTDIR"] == nil ? "1" : "0",
                MuxHavenEnvironment.hook: hook.path, MuxHavenEnvironment.terminalRuntime: terminalDirectory.path,
                MuxHavenEnvironment.statusSocket: runtime.socket.path,
                MuxHavenEnvironment.openCodeControlSocket: runtime.controlSocket.path,
                MuxHavenEnvironment.openCodeServiceSocket: runtime.openCodeServiceSocket.path]
    }

    private static func sourceUserFile(_ name: String, directory: String) -> String {
        // Source at top level so the user's typeset/path declarations retain their normal scope.
        let original = restoreUserDirectory
        let restore = name == ".zlogin" ? original : """
        if [[ -o rcs && \(supportedShell) ]]; then
          export ZDOTDIR=\(quote(directory))
        else
          \(original)
        fi
        """
        return """
        \(original)
        if [[ -f "${MUXHAVEN_USER_ZDOTDIR:-$HOME}/\(name)" ]]; then
          builtin source "${MUXHAVEN_USER_ZDOTDIR:-$HOME}/\(name)"
        fi
        \(restore)

        """
    }

    // The sourcing directory alone cannot distinguish an absent ZDOTDIR from an explicit HOME.
    private static let restoreUserDirectory = #"""
    if [[ "${MUXHAVEN_USER_ZDOTDIR_UNSET-0}" == 1 ]]; then
      unset ZDOTDIR
    else
      export ZDOTDIR="${MUXHAVEN_USER_ZDOTDIR:-$HOME}"
    fi
    """#

    private static let supportedShell = "-o interactive && -o login && -z \"${TMUX-}\" && -z \"${STY-}\" && -z \"${ZELLIJ-}\""

    private static var integration: String {
        var text = """
        [[ \(supportedShell) ]] || return 0

        """
        // Claude launches only as a dedicated managed terminal. A typed
        // `claude` in a normal shell must stay the user's own command and is
        // never adopted as a recoverable conversation.
        for name in ["codex", "opencode"] {
            let existingScope = name == "opencode" ? """
            elif [[ -n "${MUXHAVEN_OPENCODE_CONFIG-}" ]]; then
              functions[opencode]=\(quote(openCodeConfigurationScope))$'\\n'"${functions[opencode]}"
            """ : ""
            text += """
            if (( ! $+functions[\(name)] )); then
              functions[\(name)]=\(quotedFunction(name))
            \(existingScope)
            fi

            """
        }
        // Keep the pending launch private while later user startup files run children.
        text += #"""
        if [[ -n "${MUXHAVEN_STARTUP-}" ]]; then
          typeset -g +x MUXHAVEN_STARTUP
        else
          unset MUXHAVEN_STARTUP
        fi

        """#
        return text + "\n"
    }

    // Prompt plugins may temporarily redirect standard input/output during .zshrc.
    // Prompt plugins may restore descriptors only when the line editor initializes.
    // Queue a fixed command as editor input, so normal command dispatch runs it after
    // prompt initialization. Decoded arguments never become shell source.
    private static var startup: String {
        #"""
        [[ \#(supportedShell) && -n "${MUXHAVEN_STARTUP-}" ]] || return 0
        _muxhaven_startup_once() {
          emulate -L zsh
          unfunction _muxhaven_startup_once
          if [[ ! -t 0 || ! -t 1 ]]; then
            unset MUXHAVEN_STARTUP
            print -r -- 'MuxHaven: automatic startup requires terminal input and output.' >/dev/tty 2>/dev/null
            return 1
          fi
          local ZDOTDIR
          \#(restoreUserDirectory)
          local _muxhaven_response
          local -a _muxhaven_argv
          local _muxhaven_result=1
          if [[ -n "$MUXHAVEN_STARTUP" && -x "$MUXHAVEN_HOOK" ]]; then
            _muxhaven_response=$(MUXHAVEN_STARTUP="$MUXHAVEN_STARTUP" "$MUXHAVEN_HOOK" startup-argv 2>/dev/null)
            _muxhaven_result=$?
          fi
          local MUXHAVEN_OPENCODE_EXECUTABLE="${MUXHAVEN_OPENCODE_STARTUP_EXECUTABLE-}"
          unset MUXHAVEN_OPENCODE_STARTUP_EXECUTABLE
          unset MUXHAVEN_STARTUP
          if (( _muxhaven_result == 0 )) && [[ "$_muxhaven_response" == *$'\0' ]]; then
            _muxhaven_argv=("${(@0)_muxhaven_response}")
            _muxhaven_argv[-1]=()
            if (( ${#_muxhaven_argv} )) && [[ -n "${_muxhaven_argv[1]}" ]]; then
              "${_muxhaven_argv[@]}"
            fi
          fi
        }
        _muxhaven_queue_startup() {
          emulate -L zsh
          add-zle-hook-widget -d line-init _muxhaven_queue_startup
          zle -D _muxhaven_queue_startup
          unfunction _muxhaven_queue_startup
          zle -U $'_muxhaven_startup_once\n'
        }
        autoload -Uz add-zle-hook-widget
        # The ZLE option can be enabled before its module is loaded in .zlogin.
        if [[ -o zle ]] && zmodload zsh/zle && add-zle-hook-widget line-init _muxhaven_queue_startup; then
          :
        else
          _muxhaven_startup_once
        fi

        """#
    }

    private static func quotedFunction(_ name: String) -> String {
        if name == "opencode" { return quote(openCodeFunction) }
        let body = """
        emulate -L zsh
        local ZDOTDIR
        \(restoreUserDirectory)
        \(name == "opencode" ? openCodeConfigurationScope : "")
        # The kind-only lifetime protocol cannot identify overlapping subshell/background runs.
        if (( ZSH_SUBSHELL > 0 )); then
          command \(name) "$@"
          return $?
        fi
        local _muxhaven_response _muxhaven_port _muxhaven_status
        local -a _muxhaven_extra
        if [[ ! -x "$MUXHAVEN_HOOK" ]]; then
          command \(name) "$@"
          return $?
        fi
        if ! _muxhaven_response=$("$MUXHAVEN_HOOK" launch-args \(name) \(name == "opencode" ? "--tui-bridge-v1" : "") 2>/dev/null); then
          if ! _muxhaven_response=$("$MUXHAVEN_HOOK" launch-args \(name) 2>/dev/null); then
            command \(name) "$@"
            return $?
          fi
        fi
        if [[ "$_muxhaven_response" != *$'\\0' ]]; then
          command \(name) "$@"
          return $?
        fi
        _muxhaven_extra=("${(@0)_muxhaven_response}")
        _muxhaven_extra[-1]=()
        if [[ "${_muxhaven_extra[1]}" != port=* ]]; then
          command \(name) "$@"
          return $?
        fi
        _muxhaven_port="${_muxhaven_extra[1]#port=}"
        _muxhaven_extra[1]=()
        \(name == "opencode" ? openCodeBridgeScope : "")
        "$MUXHAVEN_HOOK" announce start \(name) ${_muxhaven_port:+"$_muxhaven_port"} 2>/dev/null
        {
          command \(name) "${_muxhaven_extra[@]}" "$@"
        } always {
          _muxhaven_status=$?
          "$MUXHAVEN_HOOK" announce end \(name) "$_muxhaven_status" 2>/dev/null
        }
        return $_muxhaven_status
        """
        return quote(body)
    }

    private static let openCodeConfigurationScope = #"""
    if [[ -n "${MUXHAVEN_OPENCODE_CONFIG-}" ]]; then
      if [[ ! -f "$MUXHAVEN_OPENCODE_CONFIG" || ! -r "$MUXHAVEN_OPENCODE_CONFIG" ]]; then
        print -u2 -r -- 'MuxHaven: selected OpenCode configuration is unavailable; reselect the file.'
        return 1
      fi
      local -x OPENCODE_CONFIG="$MUXHAVEN_OPENCODE_CONFIG"
    fi
    """#

    private static let openCodeBridgeScope = "" // Retained only in the generic legacy template.

    private static let openCodeFunction = #"""
    emulate -L zsh
    local ZDOTDIR
    \#(restoreUserDirectory)
    \#(openCodeConfigurationScope)
    if (( ZSH_SUBSHELL > 0 )) || [[ ! -x "$MUXHAVEN_HOOK" ]]; then
      command opencode "$@"
      return $?
    fi
    local _mh_executable="${MUXHAVEN_OPENCODE_EXECUTABLE:-${commands[opencode]-}}"
    if [[ "$_mh_executable" != /* || ! -x "$_mh_executable" ]]; then
      command opencode "$@"
      return $?
    fi
    local _mh_response _mh_status
    _mh_response=$("$MUXHAVEN_HOOK" opencode-launch-v3 "$_mh_executable" -- "$@")
    _mh_status=$?
    # Exit 2 alone is an explicit native/unmanaged invocation.
    if (( _mh_status == 2 )); then
      command "$_mh_executable" "$@"
      return $?
    fi
    if (( _mh_status != 0 )) || [[ -z "$_mh_response" ]]; then
      print -u2 -r -- 'MuxHaven: OpenCode shared service is unavailable; retry or update the background Host'
      return 3
    fi
    local -a _mh_fields _mh_argv
    [[ "$_mh_response" == *$'\0' ]] || return 1
    _mh_fields=("${(@0)_mh_response}")
    _mh_fields[-1]=()
    (( ${#_mh_fields} >= 9 )) || return 1
    [[ "${_mh_fields[1]}" == revision=3 && "${_mh_fields[2]}" == "executable=$_mh_executable" &&
       "${_mh_fields[3]}" == profile=* && "${_mh_fields[4]}" == version=* && "${_mh_fields[5]}" == port=* &&
       "${_mh_fields[6]}" == bridge=* && "${_mh_fields[7]}" == configuration-key=* &&
       "${_mh_fields[8]}" == configuration-value=* && "${_mh_fields[9]}" == -- ]] || return 1
    local -x MUXHAVEN_OPENCODE_PROFILE="${_mh_fields[3]#profile=}"
    local -x MUXHAVEN_OPENCODE_VERSION="${_mh_fields[4]#version=}"
    local -x MUXHAVEN_OPENCODE_BRIDGE_ID="${_mh_fields[6]#bridge=}"
    local -x MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE=
    local _mh_port="${_mh_fields[5]#port=}"
    case "${_mh_fields[7]}" in
      configuration-key=OPENCODE_TUI_CONFIG)
        [[ "$MUXHAVEN_OPENCODE_PROFILE" == v1 && "$MUXHAVEN_OPENCODE_VERSION" == 1.<->.<-> && "$_mh_port" == <1-65535> ]] || return 1
        local -x OPENCODE_TUI_CONFIG="${_mh_fields[8]#configuration-value=}" ;;
      configuration-key=OPENCODE_CLI_CONFIG_CONTENT)
        [[ "$MUXHAVEN_OPENCODE_PROFILE" == v2_1_4 &&
           ( "$MUXHAVEN_OPENCODE_VERSION" == 2.1.4 || "$MUXHAVEN_OPENCODE_VERSION" == 2.2.<-> ||
             "$MUXHAVEN_OPENCODE_VERSION" == 2.3.<-> || "$MUXHAVEN_OPENCODE_VERSION" == 2.4.<-> ) &&
           -z "$_mh_port" ]] || return 1
        local -x OPENCODE_CLI_CONFIG_CONTENT="${_mh_fields[8]#configuration-value=}" ;;
      *) return 1 ;;
    esac
    _mh_argv=("${_mh_fields[@]:9}")
    if [[ "$MUXHAVEN_OPENCODE_PROFILE" == v1 ]]; then
      "$MUXHAVEN_HOOK" announce start opencode "$_mh_port" 2>/dev/null
    fi
    {
      if [[ "$MUXHAVEN_OPENCODE_PROFILE" == v2_1_4 ]]; then
        /bin/sh -c 'export MUXHAVEN_OPENCODE_TUI_PID=$$; exec "$@"' muxhaven-opencode "$MUXHAVEN_HOOK" opencode-exec-v3 "$MUXHAVEN_OPENCODE_BRIDGE_ID" -- "$_mh_executable" "${_mh_argv[@]}"
      else
        "$MUXHAVEN_HOOK" opencode-exec-v2 "$MUXHAVEN_OPENCODE_BRIDGE_ID" -- "$_mh_executable" "${_mh_argv[@]}"
      fi
    } always {
      _mh_status=$?
      "$MUXHAVEN_HOOK" announce end opencode "$_mh_status" 2>/dev/null
    }
    return $_mh_status
    """#

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
