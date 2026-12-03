local M = {}
local api = vim.api
local async = require "plenary.async"
local diff = require "snacks.picker.util.diff"
local highlight = Snacks.picker.highlight
local ns = api.nvim_create_namespace "branch_review"
local reviews = {}
local recent

local function start_git(root, args, max_exit)
  local send, receive = async.control.channel.oneshot()
  local cmd = vim.list_extend({ "git", "--no-pager" }, args)
  vim.system(cmd, { cwd = root, env = { LC_ALL = "C" } }, vim.schedule_wrap(send))
  return function()
    local result = receive()
    if result.code > (max_exit or 0) then error(vim.trim(result.stderr), 0) end
    return result.stdout
  end
end

local function default_branch(root)
  local candidates = {
    "refs/remotes/origin/HEAD",
    "refs/remotes/origin/main",
    "refs/heads/main",
    "refs/remotes/origin/master",
    "refs/heads/master",
  }
  local args = { "for-each-ref", "--format=%(refname)\t%(refname:short)\t%(symref:short)" }
  local refs = start_git(root, vim.list_extend(args, candidates))
  local output = refs()
  local names = {}
  for ref, short, target in output:gmatch "([^\t\n]+)\t([^\t\n]+)\t([^\n]*)\n" do
    names[ref] = target ~= "" and target or short
  end
  for _, ref in ipairs(candidates) do
    if names[ref] then return ref, names[ref] end
  end
  error("No default branch found (origin/HEAD, main or master)", 0)
end

local function patches(root, active)
  local others = start_git(root, { "ls-files", "--others", "--exclude-standard", "-z" })
  local ref, base = default_branch(root)
  if not active() then return end
  local function patch(args, max_exit)
    local options = { "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--numstat", "-z", "--patch" }
    return start_git(root, vim.list_extend(options, args), max_exit)
  end
  local changes = {}
  local jobs = { patch { "--find-renames", "--merge-base", ref, "--" } }
  local function collect()
    for _, result in ipairs(jobs) do
      table.insert(changes, result())
    end
    jobs = {}
  end
  for file in others():gmatch "[^%z]+" do
    if not active() then return end
    local stat = vim.uv.fs_lstat(vim.fs.joinpath(root, file))
    if stat and (stat.type == "file" or stat.type == "link") then
      -- --no-index exits with 1 when it finds a difference; it never stages the file.
      table.insert(jobs, patch({ "--no-index", "--", "/dev/null", file }, 1))
      if #jobs == 4 then collect() end
    elseif stat then
      table.insert(changes, { file = file, kind = stat.type })
    end
  end
  collect()
  return base, changes
end

local function changed_files(changes)
  local files = {}
  for _, change in ipairs(changes) do
    if type(change) == "table" then
      table.insert(files, { file = change.file, kind = change.kind, hunks = {} })
    elseif change ~= "" then
      -- With -z --numstat --patch, Git separates the literal paths from the patch with two NULs.
      local boundary = assert(change:find("\0\0", 1, true), "Missing Git diff statistics")
      local stats = vim.split(change:sub(1, boundary - 1), "\0", { plain = true })
      local patch = change:sub(boundary + 2):gsub("\r\n", "\n"):gsub("\n\\ No newline at end of file\n", "\n")
      local i = 1
      for _, block in ipairs(diff.get_diff(patch).blocks) do
        local added, removed, file = stats[i]:match "^([^\t]+)\t([^\t]+)\t(.*)$"
        assert(file, "Invalid Git diff statistics")
        i = i + 1
        if file == "" then
          -- Renames, copies and no-index diffs have separate old and new paths.
          if block.rename or block.copy then block.from = stats[i] end
          file, i = stats[i + 1], i + 2
        end
        block.file, block.added, block.removed = file, tonumber(added), tonumber(removed)
        table.insert(files, block)
      end
    end
  end
  table.sort(files, function(a, b) return a.file < b.file end)
  return files
end

local function file_header(block)
  local file = vim.fn.strtrans(block.file)
  local dir = vim.fs.dirname(file)
  local first = block.hunks[1]
  local badge = { " M ", "Changed" }
  if block.new then
    badge = { " A ", "Added" }
  elseif block.delete then
    badge = { " D ", "Removed" }
  elseif block.from then
    badge = { " R ", "Special" }
  end
  local row = {
    badge,
    { " " .. vim.fs.basename(file) .. "  ", "Title" },
    { dir ~= "." and dir .. "/" or "", "Comment" },
    { "", meta = { diff = { file = block.file, line = first and first.right.line or 1 } } },
    { col = 0, line_hl_group = "SnacksDiffHeader" },
  }
  if block.from then table.insert(row, { "  ← " .. vim.fn.strtrans(block.from), "Comment" }) end
  local stats = { { "  " .. (block.kind or "Binary") .. "  ", "Comment" } }
  if block.added then stats = { { "  +" .. block.added, "Added" }, { "  -" .. block.removed .. "  ", "Removed" } } end
  table.insert(row, { col = 0, virt_text = stats, virt_text_pos = "eol_right_align" })
  return row
end

local function append_row(view, chunks)
  local text, marks, meta = highlight.to_text(chunks)
  local row = #view.lines + 1
  view.lines[row] = text
  view.locations[row] = meta and meta.diff
  for _, mark in ipairs(marks) do
    local col = mark.col
    mark.col, mark.field = nil, nil
    table.insert(view.marks, { row - 1, col, mark })
  end
end

local function append_hunk(view, block, hunk)
  if hunk.parents then
    for _, row in ipairs(diff.format_hunk { block = block, hunk = hunk, opts = { hunk_header = false } }) do
      append_row(view, row)
    end
    return false
  end

  local first, long = #view.lines + 1, false
  local old, new = hunk.left.line, hunk.right.line
  local width = #tostring(math.max(old + hunk.left.count - 1, new + hunk.right.count - 1))
  local gutter = " %" .. width .. "s  %" .. width .. "s  %s "
  for i = 2, #hunk.diff do
    local line = hunk.diff[i]
    local sign = line:sub(1, 1)
    if sign == "+" or sign == "-" or sign == " " then
      local left, right = sign ~= "+", sign ~= "-"
      local hl = sign == "+" and "SnacksDiffAdd" or sign == "-" and "SnacksDiffDelete" or "SnacksDiffContext"
      local numbers = gutter:format(left and old or "", right and new or "", sign)
      local row = #view.lines + 1
      view.lines[row] = line:sub(2)
      view.locations[row] = { file = block.file, side = right and "right" or "left", line = right and new or old }
      local mark = { line_hl_group = hl, virt_text = { { numbers, hl .. "LineNr" } }, virt_text_pos = "inline" }
      table.insert(view.marks, { row - 1, 0, mark })
      long = long or (view.syntax_limit > 0 and #line > view.syntax_limit)
      if left then old = old + 1 end
      if right then new = new + 1 end
    end
  end
  if not long and #view.lines >= first then
    table.insert(view.hunks, { first = first, last = #view.lines, file = block.file, context = hunk.context or "" })
  end
  return long
end

local function build_view(root, base, changes, syntax_limit)
  local view = {
    root = root,
    base = base,
    changes = changes,
    syntax_limit = syntax_limit,
    lines = {},
    locations = {},
    marks = {},
    folds = {},
    hunks = {},
  }
  local files = changed_files(changes)
  local added, removed = 0, 0
  for _, block in ipairs(files) do
    local first, long_lines = #view.lines + 1, false
    append_row(view, file_header(block))
    for i, hunk in ipairs(block.hunks) do
      if i > 1 then
        local next_line = { file = block.file, line = hunk.right.line }
        append_row(view, { { "  ⋯", "Comment", meta = { diff = next_line } } })
      end
      local long = append_hunk(view, block, hunk)
      long_lines = long_lines or long
    end
    if #view.lines > first then
      table.insert(view.folds, { file = block.file, first = first, last = #view.lines, closed = long_lines })
    end
    added, removed = added + (block.added or 0), removed + (block.removed or 0)
  end
  if #files == 0 then append_row(view, { { "  No changes since " .. base, "Comment" } }) end
  view.title = {
    { " Changes since ", "FloatTitle" },
    { base, "Title" },
    { ("  ·  %d %s  "):format(#files, #files == 1 and "file" or "files"), "Comment" },
    { "+" .. added, "Added" },
    { "  -" .. removed .. " ", "Removed" },
  }
  return view
end

local function apply_marks(buf, marks)
  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, ns, mark[1], mark[2], mark[3])
  end
end

local function syntax_marks(view, hunk)
  local code = hunk.context .. "\n" .. table.concat(view.lines, "\n", hunk.first, hunk.last)
  local ft = vim.filetype.match { filename = hunk.file, contents = { view.lines[hunk.first] } }
  local captures = highlight.get_highlights { code = code, ft = ft or "" }
  local marks = {}
  -- The first input line supplies parser context; it is not displayed.
  for line = 2, hunk.last - hunk.first + 2 do
    local row = hunk.first + line - 2
    for _, capture in ipairs(captures[line] or {}) do
      local finish = math.min(capture.end_col, #view.lines[row])
      if finish > capture.col then
        local opts = { end_col = finish, hl_group = capture.hl_group, priority = capture.priority }
        table.insert(marks, { row - 1, capture.col, opts })
      end
    end
  end
  return marks
end

local function color_visible(panel)
  local view = panel.meta.view
  if panel.meta.queued or not view or not panel:on_current_tab() then return end
  local pending = {}
  api.nvim_win_call(panel.win, function()
    local top, bottom = vim.fn.line "w0", vim.fn.line "w$"
    for i, hunk in ipairs(view.hunks) do
      if hunk.first > bottom then break end
      if hunk.last >= top and not panel.meta.colored[i] and vim.fn.foldclosed(hunk.first) == -1 then
        table.insert(pending, i)
      end
    end
  end)
  if #pending == 0 then return end
  panel.meta.queued = true
  vim.schedule(function()
    panel.meta.queued = false
    if not panel:valid() or not panel:on_current_tab() then return end
    if panel.meta.view ~= view then return color_visible(panel) end
    for _, i in ipairs(pending) do
      local hunk = view.hunks[i]
      if not hunk.marks then
        local ok, marks = pcall(syntax_marks, view, hunk)
        hunk.marks = ok and marks or {}
      end
      apply_marks(panel.buf, hunk.marks)
      panel.meta.colored[i] = true
    end
  end)
end

local function display(panel, view)
  local win, buf = panel.win, panel.buf
  local closed = api.nvim_win_call(win, function()
    local states = {}
    for _, fold in ipairs(panel.meta.view and panel.meta.view.folds or {}) do
      states[fold.file] = vim.fn.foldclosed(fold.first) ~= -1
    end
    return states
  end)
  local cursor = api.nvim_win_get_cursor(win)
  vim.bo[buf].modifiable = true
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  api.nvim_buf_set_lines(buf, 0, -1, false, view.lines)
  vim.bo[buf].modified, vim.bo[buf].modifiable = false, false
  apply_marks(buf, view.marks)
  panel.meta.view, panel.meta.colored = view, {}
  api.nvim_win_call(win, function()
    vim.cmd "silent! normal! zE"
    for _, fold in ipairs(view.folds) do
      vim.cmd(("%d,%dfold"):format(fold.first, fold.last))
    end
    vim.cmd "silent! normal! zR"
    for _, fold in ipairs(view.folds) do
      if closed[fold.file] == true or (closed[fold.file] == nil and fold.closed) then
        vim.cmd(("%dfoldclose"):format(fold.first))
      end
    end
  end)
  api.nvim_win_set_cursor(win, { math.min(cursor[1], #view.lines), cursor[2] })
  panel:set_title(view.title)
  color_visible(panel)
end

local function open_file(panel, root)
  local row = api.nvim_win_get_cursor(0)[1]
  local locations = panel.meta.view and panel.meta.view.locations or {}
  local target = locations[row]
  if not target then return end
  local path = vim.fs.joinpath(root, target.file)
  if vim.fn.filereadable(path) == 0 then return vim.notify("No working file: " .. target.file, vim.log.levels.INFO) end
  -- A removed line has no position in the working file. Jump to its nearest surviving neighbor.
  while target.side == "left" and locations[row - 1] and locations[row - 1].file == target.file do
    row = row - 1
    target = locations[row]
  end
  panel:close()
  local existing = vim.fn.bufwinid(path)
  if existing ~= -1 and api.nvim_win_get_config(existing).relative == "" then
    api.nvim_set_current_win(existing)
  else
    vim.cmd("hide edit " .. vim.fn.fnameescape(path))
  end
  api.nvim_win_set_cursor(0, { math.max(1, math.min(target.line, api.nvim_buf_line_count(0))), 0 })
end

function M.open(root)
  local previous = reviews[root]
  if previous and previous:valid() then
    previous:focus()
    return
  end

  local title = " Branch changes "
  local panel = Snacks.win {
    enter = true,
    border = "top_bottom",
    width = 0,
    height = 0,
    backdrop = false,
    title = title,
    title_pos = "left",
    footer = {
      { " q/Esc ", "Special" },
      { "close  ", "Comment" },
      { "Space o ", "Special" },
      { "open file  ", "Comment" },
      { "h/l ", "Special" },
      { "fold/unfold  ", "Comment" },
      { "Space z ", "Special" },
      { "toggle  ", "Comment" },
      { "r ", "Special" },
      { "refresh ", "Comment" },
    },
    footer_pos = "left",
    bo = { filetype = "branch_review", bufhidden = "wipe", modifiable = false },
    wo = {
      foldmethod = "manual",
      foldcolumn = "1",
      foldtext = "",
      foldminlines = 0,
      winhighlight = {
        FloatBorder = "NonText",
        FloatTitle = "Normal",
        SnacksDiffAdd = "Normal",
        SnacksDiffDelete = "Normal",
        SnacksDiffContext = "Normal",
        SnacksDiffAddLineNr = "Added",
        SnacksDiffDeleteLineNr = "Removed",
        SnacksDiffContextLineNr = "LineNr",
      },
    },
    text = "  Loading changes…",
    keys = {
      ["<Esc>"] = "close",
      h = { function() return vim.fn.foldlevel "." > 0 and "zc" or "h" end, expr = true, desc = "Fold file" },
      l = { function() return vim.fn.foldclosed "." ~= -1 and "zo" or "l" end, expr = true, desc = "Unfold file" },
      ["<Leader>o"] = { function(view) open_file(view, root) end, desc = "Open file at this line" },
      ["<Leader>z"] = { function() vim.cmd "silent! normal! za" end, desc = "Toggle file fold" },
    },
    on_close = function(view)
      if reviews[root] == view then reviews[root] = nil end
    end,
  }
  reviews[root] = panel
  local buf = panel.buf

  local generation = 0
  local function refresh()
    generation = generation + 1
    local request = generation
    local function active() return request == generation and panel:valid() end
    if panel.meta.view then
      local pending = vim.list_slice(panel.meta.view.title)
      table.insert(pending, { " · checking Git… ", "Comment" })
      panel:set_title(pending)
    end
    async.run(function()
      local ok, err = pcall(function()
        local base, changes = patches(root, active)
        if not active() then return end
        local view = panel.meta.view
        local limit = vim.bo[buf].synmaxcol
        if not view or view.base ~= base or view.syntax_limit ~= limit or not vim.deep_equal(view.changes, changes) then
          view = build_view(root, base, changes, limit)
          display(panel, view)
        else
          panel:set_title(view.title)
        end
        recent = view
      end)
      if not ok and active() then
        if recent and recent.root == root then recent = nil end
        panel.meta.view = nil
        panel:set_title(title)
        highlight.render(buf, ns, { { { "  " .. vim.fn.strtrans(tostring(err)), "DiagnosticError" } } })
      end
    end)
  end
  api.nvim_create_autocmd({ "BufEnter", "FocusGained" }, { buffer = buf, callback = refresh })
  api.nvim_create_autocmd("WinScrolled", {
    group = panel.augroup,
    pattern = tostring(panel.win),
    callback = function() color_visible(panel) end,
  })
  api.nvim_create_autocmd({ "CursorMoved", "SafeState" }, {
    group = panel.augroup,
    buffer = buf,
    callback = function() color_visible(panel) end,
  })
  vim.keymap.set("n", "r", refresh, { buffer = buf, desc = "Refresh branch review" })
  vim.keymap.set("n", "<Leader>gD", refresh, { buffer = buf, desc = "Refresh branch review" })
  if recent and recent.root == root then display(panel, recent) end
  refresh()
end

return M
