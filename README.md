# branch-review.nvim

A fullscreen, unified Git diff for Neovim. Review the current branch and your saved local changes together, then jump from a diff line to the working file.

Color marks the `+` and `-` lines in the gutter; the code keeps your theme's background and syntax colors.

The comparison starts at the common ancestor of `HEAD` and the default branch. The plugin uses the local `origin/HEAD` ref when available and falls back to `main` or `master`. It includes staged and unstaged changes, plus untracked files that Git doesn't ignore.

## Install with lazy.nvim

```lua
{
  "LaureanoOlocco/branch-review.nvim",
  dependencies = { "folke/snacks.nvim", "nvim-lua/plenary.nvim" },
  cmd = "BranchReview",
  keys = {
    { "<Leader>gD", "<Cmd>BranchReview<CR>", desc = "Review branch changes" },
  },
}
```

Run `:BranchReview` in a Git working tree, or press `Space g D` if Space is your leader. Tested with Neovim 0.12 on Linux.

## Inside the review

| Key | Action |
| --- | --- |
| `<Leader>o` | Open the working file at the selected line |
| `h` / `l` (Normal mode) | Fold / unfold the current file. In Visual mode these keys move the selection as usual. |
| `<Leader>z` or `za` | Fold or unfold the file under the cursor |
| `r` | Recheck Git and update the diff |
| `q` or `Esc` | Close the review and return to the editor |

Reopening the review can show the last diff for that repository immediately. The title shows `checking Git…` until the background check finishes. Refresh reads the working tree from disk; it doesn't save buffers, stage files, or fetch from a remote.
