#!/usr/bin/env bash
# Deploy the semantic-twins skill and agent into ~/.claude.
# The repo stays the source of truth in both modes.
set -euo pipefail
shopt -s nullglob
# With CDPATH exported, `cd` looks up an operand that does not start with /,
# ./ or ../ in it and prints where it landed -- into whatever command
# substitution surrounds it. REPO, computed from a script path like
# scripts/install.sh, would become two lines long, or name another directory.
unset CDPATH

: "${HOME:?HOME must be set and non-empty}"

REPO="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# The repository is a Claude Code plugin: the skill lives under
# skills/semantic-twins/, the agent at the plugin root's agents/.
SKILL_SRC="$REPO/skills/semantic-twins"
AGENT_SRC="$REPO/agents/semantic-twin-hunter.md"
SKILL_DEST="$HOME/.claude/skills/semantic-twins"
AGENT_DEST="$HOME/.claude/agents/semantic-twin-hunter.md"
DEFAULT_MODE=symlink
# The single source of truth for what copy mode deploys under scripts/.
# Both the copy step and the --check comparison read this list, so there is
# only ever one place that says what belongs there.
DEPLOYED_SCRIPTS=(inventory.py)
# Same idea, one level up: what a copy-mode deployment puts directly under
# $SKILL_DEST. Without this, a leftover top-level entry from an older
# version (a stale references2/, say) is invisible to --check.
DEPLOYED_TOP_LEVEL=(SKILL.md references scripts)

usage() {
    echo "usage: install.sh [--mode symlink|copy] [--check]" >&2
    exit 2
}

# Succeeds when $1 is the path $2 or lies below it; a $2 that does not exist
# never matches, and $2 is followed if it is a symlink. Compares by file
# identity (`-ef`: same device and inode), not by spelling: one directory has
# many spellings -- in another letter case on a case-insensitive filesystem,
# through a symlinked parent -- and `pwd -P` resolves only the symlinks. The
# walk up is lexical, so $1 must be a physical absolute path (from `pwd -P`).
# It trims with a parameter expansion, not `dirname`: called from `if`
# conditions, a failing command would not stop the script under `set -e`,
# and the walk would end early with the answer "not below".
is_at_or_below() {
    local path="$1"
    case "$path" in
        /*) ;;
        *)
            echo "install.sh: internal error: $path is not an absolute path" >&2
            exit 1
            ;;
    esac
    while ! [ "$path" -ef "$2" ]; do
        [ "$path" != / ] || return 1
        path="${path%/*}"
        path="${path:-/}"
    done
}

# A wrong REPO must never reach rm -rf. Invoked through a symlink to the
# checkout, a logical `cd` would make REPO the symlink path instead of the
# repository; `cd -P` resolves through it. A checkout under ~/.claude -- cloned
# to $SKILL_DEST by hand, say -- is refused here in every mode, --check
# included, before any argument is parsed. What this cannot see, a checkout
# outside ~/.claude that a destination still reaches through a symlinked
# directory, the overlap check before the first deletion refuses.
if is_at_or_below "$REPO" "$HOME/.claude"; then
    echo "install.sh must be run from the repository checkout outside $HOME/.claude, not from $REPO" >&2
    exit 1
fi

mode="$DEFAULT_MODE"
mode_given=0
check_only=0
while [ $# -gt 0 ]; do
    case "$1" in
        --mode) [ $# -ge 2 ] || usage; mode="$2"; mode_given=1; shift 2 ;;
        --check) check_only=1; shift ;;
        *) usage ;;
    esac
done

if [ "$mode" != symlink ] && [ "$mode" != copy ]; then
    usage
fi

resolve_file_symlink() {
    # Physically resolve a one-hop symlink to a regular file, without
    # depending on GNU-only `readlink -f` (unavailable on stock macOS).
    # Directory symlinks (SKILL_DEST) are resolved with `cd -P`/`pwd -P`
    # instead, since you cannot `cd` into a file.
    #
    # Both branches below run the target's directory through `cd -P`/`pwd -P`
    # -- the same physical resolution $REPO already went through. An absolute
    # target left as found (the previous behaviour) can name the same
    # directory as $REPO through a different path (e.g. /tmp/... vs.
    # /private/tmp/... on macOS) and compare unequal, reporting drift against
    # a link that is not actually wrong.
    link="$1"
    target="$(readlink "$link")"
    case "$target" in
        /*) target_dir="$(dirname "$target")" ;;
        *) target_dir="$(dirname "$link")/$(dirname "$target")" ;;
    esac
    printf '%s/%s\n' \
        "$(cd -P "$target_dir" && pwd -P)" \
        "$(basename "$target")"
}

check_diff() {
    # Compare two paths with `diff`, distinguishing "differs" (exit 1) from
    # "diff itself could not compare them" (any other exit -- an unreadable
    # file, a file compared against a directory, ...), so a real comparison
    # failure is never silently reported as ordinary drift. Prints nothing
    # and returns 0 when the paths match; otherwise prints the appropriate
    # message, sets `status=1`, and returns 1.
    # $1 = diff flags (e.g. "-q" or "-rq"), $2 = left path, $3 = right path,
    # $4 = name to use in messages (e.g. "SKILL.md", "scripts/inventory.py")
    #
    # `diff_rc=$?` must be captured via `cmd || diff_rc=$?`, not read back
    # after a plain `if cmd; then ... fi`: per POSIX, an `if` whose condition
    # is false and has no matching branch exits 0 itself, not with the
    # condition's own exit status.
    diff_rc=0
    diff "$1" "$2" "$3" >/dev/null 2>&1 || diff_rc=$?
    if [ "$diff_rc" -eq 0 ]; then
        return 0
    fi
    if [ "$diff_rc" -eq 1 ]; then
        echo "drift: $4 differs from the deployed copy" >&2
    else
        echo "check failed: could not compare $4 ($2 vs $3)" >&2
    fi
    status=1
    return 1
}

if [ "$check_only" -eq 1 ]; then
    skill_present=0
    [ -e "$SKILL_DEST" ] || [ -L "$SKILL_DEST" ] && skill_present=1
    agent_present=0
    [ -e "$AGENT_DEST" ] || [ -L "$AGENT_DEST" ] && agent_present=1

    if [ "$skill_present" -eq 0 ] && [ "$agent_present" -eq 0 ]; then
        echo "not installed" >&2
        exit 1
    fi

    status=0

    # Each destination is judged on its own: a symlinked skill must not vouch
    # for a stale agent copy. A symlink cannot drift in content, but it can
    # break or point somewhere else; a copy can drift.
    if [ -L "$SKILL_DEST" ] && [ ! -e "$SKILL_DEST" ]; then
        echo "drift: the skill directory is a broken symlink" >&2
        status=1
    elif [ -L "$SKILL_DEST" ] && [ "$mode_given" -eq 1 ] && [ "$mode" = copy ]; then
        echo "drift: skill deployed as symlink, copy requested" >&2
        status=1
    elif [ -L "$SKILL_DEST" ]; then
        skill_target="$(cd -P "$SKILL_DEST" && pwd -P)"
        if [ "$skill_target" = "$SKILL_SRC" ]; then
            echo "skill: symlink, cannot drift"
        else
            echo "drift: skill symlink points to $skill_target, expected $SKILL_SRC" >&2
            status=1
        fi
    elif [ ! -e "$SKILL_DEST" ]; then
        echo "missing: skill not deployed" >&2
        status=1
    elif [ "$mode_given" -eq 1 ] && [ "$mode" = symlink ]; then
        echo "drift: skill deployed as copy, symlink requested" >&2
        status=1
    else
        if check_diff "-rq" "$SKILL_SRC/SKILL.md" "$SKILL_DEST/SKILL.md" "SKILL.md"; then
            echo "skill: copy in sync"
        fi

        if check_diff "-rq" "$SKILL_SRC/references" "$SKILL_DEST/references" "references/"; then
            echo "references: copy in sync"
        fi

        # Compare exactly the deploy list (DEPLOYED_SCRIPTS), then separately
        # confirm the deployed scripts/ directory has nothing beyond it --
        # a leftover from an older version would otherwise go unnoticed.
        scripts_ok=1
        for script_name in "${DEPLOYED_SCRIPTS[@]}"; do
            if ! check_diff "-q" "$SKILL_SRC/scripts/$script_name" "$SKILL_DEST/scripts/$script_name" "scripts/$script_name"; then
                scripts_ok=0
            fi
        done
        # dotglob for both globs below, restored right after -- a hidden
        # leftover (e.g. .leftover.py) must count as unexpected too, but the
        # rest of the script must not start matching dotfiles elsewhere.
        # `shopt -p dotglob` itself exits 1 when the option is currently
        # unset (the common case), which would trip `set -e` right here --
        # the `|| true` keeps the captured value and discards the nonzero
        # status, which `set -e` would otherwise act on.
        dotglob_previously="$(shopt -p dotglob)" || true
        shopt -s dotglob
        # Same sweep, one level up: a stray entry directly under $SKILL_DEST
        # (a references2/ left by an older version, say) sits outside every
        # comparison above and would otherwise go unnoticed.
        for deployed_entry in "$SKILL_DEST"/*; do
            entry_name="$(basename "$deployed_entry")"
            entry_known=0
            for top_level_name in "${DEPLOYED_TOP_LEVEL[@]}"; do
                if [ "$entry_name" = "$top_level_name" ]; then
                    entry_known=1
                    break
                fi
            done
            if [ "$entry_known" -eq 0 ]; then
                echo "drift: unexpected entry in deployed skill directory: $entry_name" >&2
                status=1
            fi
        done
        for deployed_entry in "$SKILL_DEST/scripts"/*; do
            entry_name="$(basename "$deployed_entry")"
            entry_known=0
            for script_name in "${DEPLOYED_SCRIPTS[@]}"; do
                if [ "$entry_name" = "$script_name" ]; then
                    entry_known=1
                    break
                fi
            done
            if [ "$entry_known" -eq 0 ]; then
                echo "drift: unexpected file in deployed scripts/: $entry_name" >&2
                status=1
                scripts_ok=0
            fi
        done
        eval "$dotglob_previously"
        if [ "$scripts_ok" -eq 1 ]; then
            echo "scripts: copy in sync"
        fi
    fi

    if [ -L "$AGENT_DEST" ] && [ ! -e "$AGENT_DEST" ]; then
        echo "drift: semantic-twin-hunter.md is a broken symlink" >&2
        status=1
    elif [ -L "$AGENT_DEST" ] && [ "$mode_given" -eq 1 ] && [ "$mode" = copy ]; then
        echo "drift: agent deployed as symlink, copy requested" >&2
        status=1
    elif [ -L "$AGENT_DEST" ]; then
        agent_target="$(resolve_file_symlink "$AGENT_DEST")"
        expected_agent_target="$AGENT_SRC"
        if [ "$agent_target" = "$expected_agent_target" ]; then
            echo "agent: symlink, cannot drift"
        else
            echo "drift: agent symlink points to $agent_target, expected $expected_agent_target" >&2
            status=1
        fi
    elif [ ! -e "$AGENT_DEST" ]; then
        echo "missing: agent not deployed" >&2
        status=1
    elif [ "$mode_given" -eq 1 ] && [ "$mode" = symlink ]; then
        echo "drift: agent deployed as copy, symlink requested" >&2
        status=1
    elif check_diff "-q" "$AGENT_SRC" "$AGENT_DEST" "semantic-twin-hunter.md"; then
        echo "agent: copy in sync"
    fi

    exit "$status"
fi

# Symlink mode links to whatever path it is handed, so a checkout lacking a
# file it deploys would replace a working deployment with one that lacks it.
for source in "$SKILL_SRC/SKILL.md" "$AGENT_SRC"; do
    if [ ! -f "$source" ]; then
        echo "install.sh refuses to deploy from $REPO: $source is missing" >&2
        exit 1
    fi
done

mkdir -p "$HOME/.claude/skills" "$HOME/.claude/agents"

# Before anything is deleted, make sure no `rm -rf` below reaches into the
# checkout, in either direction: a checkout at or below a destination goes
# with that destination, and a destination inside the checkout is part of it
# -- as when ~/.claude/agents links into the checkout's agents/. A symlink at
# the destination itself does not count as what it points to: `rm -rf`
# removes the link without following it, so an earlier symlink-mode
# deployment into REPO -- or, from before the plugin layout, onto REPO
# itself -- is no overlap. A bind mount, finally, makes a destination one of
# the checkout's own directories with no path between them -- walking up from
# the mount point never meets the checkout -- so a destination that is one of
# the sources overlaps as well.
for dest in "$SKILL_DEST" "$AGENT_DEST"; do
    # An assignment of its own, so a failing `cd` stops the script: sharing
    # one with another command substitution, the last one's status decides,
    # and the check would go on with a made-up path.
    dest_parent="$(cd -P "$(dirname "$dest")" && pwd -P)" || {
        echo "install.sh cannot resolve $(dirname "$dest"), so it cannot rule out that replacing $dest deletes the checkout; nothing was deleted" >&2
        exit 1
    }
    if is_at_or_below "$dest_parent" "$REPO" || {
        [ ! -L "$dest" ] && {
            is_at_or_below "$REPO" "$dest" ||
                [ "$dest" -ef "$SKILL_SRC" ] || [ "$dest" -ef "$AGENT_SRC" ]
        }
    }; then
        echo "install.sh refuses to replace $dest: it overlaps the checkout at $REPO" >&2
        exit 1
    fi
done

# Build the new deployment in a staging directory beside the real
# destinations, entirely before either of them is touched. A failing `cp` or
# `ln` aborts here (via `set -e`) with the previous deployment -- if any --
# still completely intact; only replace it once the new tree is known-good.
# The trap cleans up the staging directory on both the success and the
# failure path: on success its contents have already been moved out from
# under it (mv, not cp), so there is nothing left to remove.
stage="$(mktemp -d "$HOME/.claude/.semantic-twins-install.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

if [ "$mode" = symlink ]; then
    ln -sfn "$SKILL_SRC" "$stage/skill"
    ln -sfn "$AGENT_SRC" "$stage/agent"
else
    mkdir -p "$stage/skill/scripts"
    cp "$SKILL_SRC/SKILL.md" "$stage/skill/SKILL.md"
    cp -R "$SKILL_SRC/references" "$stage/skill/references"
    for script_name in "${DEPLOYED_SCRIPTS[@]}"; do
        cp "$SKILL_SRC/scripts/$script_name" "$stage/skill/scripts/$script_name"
    done
    cp "$AGENT_SRC" "$stage/agent"
fi

# The new tree is complete. Swap each destination individually so a failure
# on the second swap does not undo a successful first one.
rm -rf "$SKILL_DEST"
mv "$stage/skill" "$SKILL_DEST"
rm -rf "$AGENT_DEST"
mv "$stage/agent" "$AGENT_DEST"

echo "installed in $mode mode"

if [ "$mode" = symlink ]; then
    echo "add /agents/semantic-twin-hunter.md to ~/.claude/.gitignore: ~/.claude/agents/ is tracked, and this symlink is machine-specific"
fi

echo "restart Claude Code, then run /semantic-twins"
