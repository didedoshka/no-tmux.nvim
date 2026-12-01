# no-tmux client: per-project nvim servers instead of tmux sessions.
# One verb -- `nt [dir]` starts-or-attaches, the tmux new/attach analogue (see
# notes/nvim-as-tmux.md) -- plus `nt --ls`, which is rare enough not to earn a
# subcommand. The ssh entry point is a raw line in the iTerm profile
# (readme.md), not a function here: the laptop holds no checkout.
#
# The server is detached from this login session (setsid) so ssh death never
# reaches it; the TUI client here is disposable: :detach or a dropped ssh
# leaves the server running.
function nt --description "attach to the project nvim server, starting it if needed"
    set -l launcher (status dirname)/../bin/nt-server
    if test "$argv[1]" = --ls
        $launcher --ls
        return
    end

    __nt_link_agent

    set -l dir .
    if set -q argv[1]
        set dir "$argv[1]"
    end
    set -l sock ($launcher "$dir"); or return 1

    # One UI per server (tmux attach -d): nvim sizes the shared grid to the
    # smallest attached UI, so a stale client (dead ssh, forgotten window)
    # shrinks every later one. chanclose detaches the UI and its client exits
    # 0 like :detach (measured), so an old window just ends its ssh session.
    # Skipped when the target is this terminal's own host -- the UI rendering
    # us is attached there, and killing it would kill us.
    if test "$sock" != "$NVIM"
        nvim --server $sock --remote-expr 'map(nvim_list_uis(), "chanclose(v:val.chan)")' >/dev/null 2>&1
    end

    if set -q NVIM
        # Inside a server's :terminal a nested TUI is useless -- swing the host's
        # UI to the target instead.
        set -l quoted (string replace -a "'" "''" -- "$sock")
        nvim --server $NVIM --remote-expr "execute('connect ' .. fnameescape('$quoted'))" >/dev/null
    else
        nice -n -10 nvim --server $sock --remote-ui
    end
end

# Refresh the link the servers pin SSH_AUTH_SOCK to (server.lua) -- no-tmux's
# own, so the user's agent setup outside the servers is untouched. Only from a
# real login with a live agent: inside a :terminal SSH_AUTH_SOCK is the link
# itself or a stale inherited path, and either would clobber it.
function __nt_link_agent
    set -l link ~/.ssh/no-tmux-agent.sock
    if not set -q NVIM; and test "$SSH_AUTH_SOCK" != $link; and test -S "$SSH_AUTH_SOCK"
        mkdir -p -m 700 ~/.ssh
        ln -sf $SSH_AUTH_SOCK $link
    end
end
