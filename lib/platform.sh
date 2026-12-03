# shellcheck shell=bash
# OS, package manager and service detection. Sourced, not executed.

tussh_os() {
    case "$(uname -s)" in
        Linux)  echo linux ;;
        Darwin) echo macos ;;
        *)      echo other ;;
    esac
}

# First supported package manager found on PATH.
tussh_pkg_manager() {
    case "$(tussh_os)" in
        macos) command -v brew >/dev/null 2>&1 && echo brew ;;
        linux)
            if command -v apt-get >/dev/null 2>&1; then echo apt
            elif command -v dnf >/dev/null 2>&1; then echo dnf
            elif command -v pacman >/dev/null 2>&1; then echo pacman
            fi ;;
    esac
}

# Name of the init system that will run the boot service.
tussh_service_manager() {
    case "$(tussh_os)" in
        linux)  echo systemd ;;
        macos)  echo launchd ;;
        *)      echo none ;;
    esac
}

# "pkg install …" arguments for one package, per detected manager.
tussh_pkg_install_args() {
    local pkg="$1"
    case "$(tussh_pkg_manager)" in
        apt)    echo apt-get install -y "$pkg" ;;
        dnf)    echo dnf install -y "$pkg" ;;
        pacman) echo pacman -S --noconfirm "$pkg" ;;
        brew)   echo brew install "$pkg" ;;
        *)      return 1 ;;
    esac
}
