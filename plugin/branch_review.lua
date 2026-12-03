vim.api.nvim_create_user_command("BranchReview", function()
  local root = vim.fs.root(0, ".git")
  if not root then return vim.notify("Not in a Git repository", vim.log.levels.WARN) end

  require("branch_review").open(root)
end, { desc = "Review changes since the default branch" })
