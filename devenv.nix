{ pkgs, lib, ... }:
{
  # The fork's fast existing checks need these on the PATH.
  packages = [
    pkgs.bash
    pkgs.coreutils
    pkgs.diffutils
    pkgs.git
    pkgs.jq
    pkgs.shellcheck
  ];

  # Recorded deviation (gap G10): cd-pipeline at stable always adds ci:commit:forge-workflows,
  # which runs `cd-forge-workflows check` for forge.kind "forgejo" and refuses because this
  # repository has no .forgejo/workflows callers. This repository is on GitHub, which
  # cd-pipeline cannot render callers for yet (gap G1), and the module offers no opt-out.
  # Replace the task, not delete it, so ci:commit still waits on a named, explained step.
  # Remove this override when cd-pipeline supports forge.kind "github" or an opt-out.
  tasks."ci:commit:forge-workflows".exec = lib.mkForce ''
    echo "ci:commit:forge-workflows: SKIPPED. This repository is on GitHub; cd-pipeline renders Forgejo callers only (G1, G10)."
  '';

  cd-pipeline.verbs = {
    # Step 1 of the brownfield adoption: ci:commit wraps only the fast checks the
    # existing CI already runs (ci.yml jobs test-coverage and invariants). The lint
    # and behaviour lanes stay in ci.yml until a later step moves them under a verb.
    commit.tasks = {
      coverage-guard.exec = "bin/fm-test-run.sh --check-coverage";

      # Same checks as ci.yml job invariants, step "Compatibility pointers must stay intact".
      compatibility-pointers.exec = ''
        set -eu
        [ ! -L CLAUDE.md ] || { echo "CLAUDE.md must be a real @AGENTS.md pointer file, not a symlink" >&2; exit 1; }
        tmp=$(mktemp)
        trap 'rm -f "$tmp"' EXIT
        printf '%s\n' \
          '<!-- Points Claude at AGENTS.md via import; edit AGENTS.md, not this file. -->' \
          '@AGENTS.md' >"$tmp"
        cmp -s CLAUDE.md "$tmp" || { echo "CLAUDE.md must be the canonical @AGENTS.md pointer" >&2; exit 1; }
        [ "$(readlink .claude/skills)" = "../.agents/skills" ] || { echo ".claude/skills must be a symlink to ../.agents/skills" >&2; exit 1; }
      '';

      # Same check as ci.yml job invariants, step "Personal fleet paths must not be tracked".
      untracked-fleet-paths.exec = ''
        set -eu
        tracked=$(git ls-files -- data state config projects .no-mistakes)
        if [ -n "$tracked" ]; then
          echo "Personal fleet paths are tracked in git:" >&2
          printf '%s\n' "$tracked" >&2
          exit 1
        fi
      '';
    };

    artifact = null;
    deploy = null;
    acceptance = null;
    non-functional-requirements = null;
  };
}
