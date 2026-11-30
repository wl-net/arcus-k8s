# shellcheck shell=bash
# Update, history, and rollback functions

function update() {
  local do_apply=false
  if [[ "${1:-}" == "--apply" ]]; then
    do_apply=true
    shift
  fi

  local branch before after

  branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
  before=$(git -C "$ROOT" rev-parse HEAD)

  local last_applied=""
  if [[ -f "$ROOT/.cache/last-applied-rev" ]]; then
    last_applied=$(cat "$ROOT/.cache/last-applied-rev")
  fi

  if [[ -n "$last_applied" && "$last_applied" != "$before" ]]; then
    echo "Warning: current revision (${before:0:7}) has not been applied (last applied: ${last_applied:0:7})"
    echo ""
  fi

  if ! git -C "$ROOT" diff --quiet; then
    echo "Warning: you have uncommitted changes"
    git -C "$ROOT" --no-pager diff --stat
    echo ""
  fi

  if [[ "$branch" == HEAD ]]; then
    # rollback checks out an older commit, which detaches HEAD and leaves nothing
    # to pull. Go back to the branch it left; $before stays the rolled-back
    # commit, so the summary below covers everything this brings back.
    if [[ -s "$ROOT/.cache/rollback-branch" ]]; then
      branch=$(cat "$ROOT/.cache/rollback-branch")
    else
      branch=$(git -C "$ROOT" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || true
      branch=${branch#origin/}
    fi
    if [[ -z "$branch" ]]; then
      echo "Error: HEAD is detached at ${before:0:7} and there's no branch recorded to return to."
      echo "Check one out first, e.g.: git -C $ROOT checkout master"
      return 1
    fi
    echo "HEAD is detached at ${before:0:7} (rolled back); returning to ${branch}."
    if ! git -C "$ROOT" checkout --quiet "$branch"; then
      echo "Error: could not check out ${branch}."
      return 1
    fi
  fi
  rm -f "$ROOT/.cache/rollback-branch"

  git -C "$ROOT" pull --ff-only --quiet || {
    echo "Fast-forward failed. You may have local commits that diverge from the remote."
    echo "Resolve manually with: git -C $ROOT rebase origin/$branch"
    return 1
  }

  after=$(git -C "$ROOT" rev-parse HEAD)

  if [[ "$before" == "$after" ]]; then
    echo "Already up to date on $branch (${after:0:7})."
    _NOTIFY_HANDLED=1
    return 0
  fi

  mkdir -p "$ROOT/.cache"
  echo "$(date -Iseconds) $before $after" >> "$ROOT/.cache/update-history"

  echo "Updated $branch: ${before:0:7} -> ${after:0:7}"
  local commit_log
  commit_log=$(git -C "$ROOT" --no-pager log --oneline "${before}..${after}")
  echo "$commit_log"
  _notify_success "Pulled latest changes (${before:0:7} → ${after:0:7})"$'\n'"\`\`\`"$'\n'"$commit_log"$'\n'"\`\`\`"

  local config_changes
  config_changes=$(git -C "$ROOT" --no-pager diff --name-only "${before}..${after}" -- \
    'config/' 'overlays/' '*.yaml' ':!.github/')

  if [[ -n "$config_changes" ]]; then
    echo ""
    echo "Changed manifests/overlays:"
    echo "${config_changes//$'\n'/$'\n'  }" | sed '1s/^/  /'
    echo ""
    local show_diff
    prompt show_diff "Show full diff of manifest changes? [yes/no]:"
    if [[ "$show_diff" == "yes" ]]; then
      git -C "$ROOT" --no-pager diff "${before}..${after}" -- \
        'config/' 'overlays/' '*.yaml' ':!.github/'
    fi
  fi

  if [[ "$do_apply" == true ]]; then
    echo ""
    echo "Applying configuration..."
    # Run the pulled arcuscmd.sh: this shell still has the pre-pull apply loaded
    "$ROOT/arcuscmd.sh" apply
  else
    echo ""
    echo "Run './arcuscmd.sh apply' to deploy the new configuration."
    echo "Run './arcuscmd.sh update --apply' to pull and apply in one step."
  fi
  echo "Run './arcuscmd.sh rollback' to revert to the previous version."
}

function update_history() {
  local history_file="$ROOT/.cache/update-history"
  if [[ ! -f "$history_file" ]]; then
    echo "No update history found."
    return 0
  fi

  local last_applied=""
  if [[ -f "$ROOT/.cache/last-applied-rev" ]]; then
    last_applied=$(cat "$ROOT/.cache/last-applied-rev")
  fi

  echo "Update history (most recent first):"
  echo ""
  local ts prev_rev new_rev status
  while read -r ts prev_rev new_rev; do
    if [[ -n "$last_applied" ]]; then
      if git -C "$ROOT" merge-base --is-ancestor "$new_rev" "$last_applied" 2>/dev/null; then
        status="[applied]"
      else
        status="[pending]"
      fi
    else
      status=""
    fi
    echo "  $ts  ${prev_rev:0:7} -> ${new_rev:0:7}  $status"
  done < <(tail -10 "$history_file" | tac)
}

# Check out commit $1 for rollback. That detaches HEAD, so remember the branch
# for update to return to (a second rollback keeps the one the first left).
function _rollback_checkout() {
  local rev=$1 branch back=""
  branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
  git -C "$ROOT" checkout "$rev"
  if [[ "$branch" != HEAD ]]; then
    mkdir -p "$ROOT/.cache"
    echo "$branch" > "$ROOT/.cache/rollback-branch"
  fi
  if [[ -s "$ROOT/.cache/rollback-branch" ]]; then
    back=$(cat "$ROOT/.cache/rollback-branch")
  fi
  echo "Rolled back. Run './arcuscmd.sh apply' to deploy."
  echo "'./arcuscmd.sh update' returns to ${back:-the branch} and pulls the latest."
}

function rollback() {
  local history_file="$ROOT/.cache/update-history"
  if [[ ! -f "$history_file" ]]; then
    echo "No update history found. Nothing to roll back to."
    return 1
  fi

  local count
  count=$(wc -l < "$history_file")

  if [[ "$count" -eq 1 ]]; then
    local ts prev_rev new_rev
    read -r ts prev_rev new_rev < "$history_file"
    echo "Rolling back to ${prev_rev:0:7} (before update at $ts)"
    _rollback_checkout "$prev_rev"
    return 0
  fi

  echo "Recent updates (most recent first):"
  echo ""
  local i=0
  local -a revs timestamps
  while read -r ts prev_rev new_rev; do
    revs+=("$prev_rev")
    timestamps+=("$ts")
    echo "  $((i + 1))) $ts  ${prev_rev:0:7} -> ${new_rev:0:7}"
    i=$((i + 1))
  done < <(tail -10 "$history_file" | tac)

  echo ""
  local choice
  prompt choice "Roll back to which version? [1-$i]:"
  if [[ ! "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 ]] || [[ "$choice" -gt "$i" ]]; then
    echo "Invalid selection."
    return 1
  fi

  local target="${revs[$((choice - 1))]}"
  echo "Rolling back to ${target:0:7} (before update at ${timestamps[$((choice - 1))]})"
  _rollback_checkout "$target"
}
