-- Markdown preview as real rendered pages in a side pane:
--   buffer -> pandoc (HTML) -> headless Chrome (PDF) -> pdftoppm (PNG) -> snacks.image
-- The source buffer is never touched. The document is printed as one tall page and
-- cut into pane-sized images at exact pixel rows. These are stacked in a buffer of
-- empty lines, so it looks continuous and scrolls like any other window.
local M = {}

local PAGE_WIDTH = 800   -- CSS px. Lower = larger text in the preview.
local DEBOUNCE_MS = 400
local WORKERS = math.min(8, vim.uv.available_parallelism()) -- parallel pdftoppm processes
local group = vim.api.nvim_create_augroup("md_preview", { clear = true })
local state = nil        -- only one preview at a time

-- Renamed in Neovim 0.14.
local from_fname = type(vim.uri) == "table" and vim.uri.from_fname or vim.uri_from_fname

local CSS = [[
* { break-before: auto !important; break-after: auto !important; break-inside: auto !important; }
html { -webkit-print-color-adjust: exact; }
body { font: 16px/1.5 -apple-system, "Segoe UI", "Noto Sans", Helvetica, Arial, sans-serif;
  color: #1f2328; box-sizing: border-box; width: %dpx; max-width: none;
  margin: 0; padding: 24px 32px; display: flow-root; }
h1, h2 { border-bottom: 1px solid #d1d9e0; padding-bottom: .3em; }
h1, h2, h3, h4 { line-height: 1.25; margin: 1.2em 0 .6em; }
a { color: #0969da; text-decoration: none; }
code { font: 85%% ui-monospace, "DejaVu Sans Mono", monospace; background: #eff1f3;
  padding: .2em .4em; border-radius: 6px; }
pre { background: #f6f8fa !important; padding: 16px !important; border-radius: 6px; white-space: pre-wrap; }
pre code { background: none; padding: 0; }
pre > code.sourceCode > span { padding-left: 0 !important; text-indent: 0 !important; }
li.task { list-style: none; margin-left: -1.2em; }
li.task > div:first-of-type { display: inline; }
table { border-collapse: collapse; margin: 1em 0; }
th, td { border: 1px solid #d1d9e0; padding: 6px 13px; }
tr:nth-child(even) td { background: #f6f8fa; }
blockquote { color: #59636e; border-left: .25em solid #d1d9e0; margin: 1em 0; padding: 0 1em; }
img { max-width: 100%%; }
.md-line { position: absolute; font-size: 1px; color: transparent; }
]]

-- Puts an invisible "@@<source line>@@" in each block, so that pdftotext can
-- tell where a source line ended up.
local JS = [[
// pandoc writes task list boxes as plain characters before the item's block.
for (const li of document.querySelectorAll('li')) {
  if (/^\s*[\u2610\u2612]/.test(li.firstChild?.nodeValue ?? '')) li.classList.add('task');
}
function mark(target, pos) {
  const m = pos.match(/(\d+):\d+-/);
  if (!m) return;
  const s = document.createElement('span');
  s.className = 'md-line'; s.textContent = '@@' + m[1] + '@@';
  target.prepend(s);
}
for (const e of document.querySelectorAll('[data-pos]')) {
  if (e.tagName === 'TABLE') continue; // marked by row, below
  if (e.tagName !== 'DIV' && getComputedStyle(e).display === 'inline') continue;
  mark(e.querySelector('h1,h2,h3,h4,h5,h6,p,li,pre,td,th') || e, e.dataset.pos);
}
for (const tr of document.querySelectorAll('tr')) {
  const e = tr.querySelector('[data-pos]');
  if (e) mark(tr.cells[0], e.dataset.pos);
}
// One page for the whole document, rounded up to a whole number of slices. The
// few extra pixels make sure that rounding never spills over to a second page.
addEventListener('load', () => {
  const slice = SLICE_HEIGHT;
  const height = Math.ceil((document.body.getBoundingClientRect().height + 4) / slice) * slice;
  const style = document.createElement('style');
  style.textContent = `@page { size: PAGE_WIDTHpx ${height}px; margin: 0; }`;
  document.head.append(style);
});
]]

local function find_chrome()
  for _, name in ipairs({ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" }) do
    if vim.fn.executable(name) == 1 then return name end
  end
end

local function write(path, text)
  local fd = assert(io.open(path, "wb")); fd:write(text); fd:close()
end

local function read(path)
  local fd = assert(io.open(path, "rb")); local s = fd:read("*a"); fd:close(); return s
end

pcall(require("ffi").cdef, [[
  struct md_preview_winsize { unsigned short row, col, xpixel, ypixel; };
  int ioctl(int, int, ...);
]])

-- Size in pixels of the terminal that process pid runs in, as cell width, height.
local function tty_cell_size(pid)
  local tty = vim.trim(vim.fn.system({ "ps", "-o", "tty=", "-p", tostring(pid) }))
  local fd = tty:match("^[%w/]+$") and vim.uv.fs_open("/dev/" .. tty, "r", 0)
  if not fd then return end
  local ffi = require("ffi")
  local ok, w, h = pcall(function()
    local sz = ffi.new("struct md_preview_winsize")
    local TIOCGWINSZ = vim.fn.has("mac") == 1 and 0x40087468 or 0x5413
    if ffi.C.ioctl(fd, TIOCGWINSZ, sz) ~= 0 or sz.col == 0 or sz.row == 0 then return end
    -- Cells are whole pixels, what remains is padding around the grid.
    return math.floor(sz.xpixel / sz.col), math.floor(sz.ypixel / sz.row)
  end)
  vim.uv.fs_close(fd)
  if ok and w and w > 0 and h > 0 then return w, h end
end

-- snacks measures the terminal of this process. A detached server (--listen) has
-- none, and snacks then guesses. With the wrong proportions the terminal adds
-- blank bands around each image, so ask the terminal of the attached UI instead.
local function cell_size()
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    local client = vim.api.nvim_get_chan_info(ui.chan).client
    local pid = client and client.attributes and client.attributes.pid
    if pid then
      local w, h = tty_cell_size(pid)
      if w then return w, h end
    end
  end
  local size = Snacks.image.terminal.size()
  return size.cell_width, size.cell_height
end

-- Pages are exactly as large as the pane, in cells (the winbar takes one row).
local function pane_cells(win)
  return vim.api.nvim_win_get_width(win), math.max(1, vim.api.nvim_win_get_height(win) - 1)
end

local function close_page(page)
  for _, p in ipairs(page.stale) do p:close() end
  page.placement:close()
end

-- Draws page i over its own rows of the buffer. The page it replaces stays until
-- the new one is drawn, to avoid flicker.
local function place_page(s, i, path)
  local old = s.placed[i]
  if old and old.path == path then return end
  local page = { path = path, stale = {} }
  if old then
    vim.list_extend(page.stale, old.stale)
    table.insert(page.stale, old.placement)
  end
  local cols, rows = s.cols, s.rows
  local first = (i - 1) * rows + 1
  page.placement = Snacks.image.placement.new(s.buf, path, {
    inline = true,
    conceal = true,
    pos = { first, 0 },
    range = { first, 0, first + rows - 1, 0 },
    on_update = function()
      for _, p in ipairs(page.stale) do p:close() end
      page.stale = {}
    end,
  })
  -- snacks picks a size from the image's DPI, but it must fill its rows exactly.
  local state_of = page.placement.state
  page.placement.state = function(self)
    local st = state_of(self)
    st.loc.width, st.loc.height, st.wins = cols, rows, { s.win }
    return st
  end
  s.placed[i] = page
end

local function show_pages(s, paths, cols, rows)
  if cols ~= s.cols or rows ~= s.rows then
    for _, page in ipairs(s.placed) do close_page(page) end
    s.placed, s.cols, s.rows = {}, cols, rows
  end
  for i = #s.placed, #paths + 1, -1 do
    close_page(s.placed[i])
    s.placed[i] = nil
  end
  -- Only add or remove lines at the end, to leave the drawn pages alone.
  local have, want = vim.api.nvim_buf_line_count(s.buf), #paths * rows
  vim.bo[s.buf].modifiable = true
  if want > have then
    vim.api.nvim_buf_set_lines(s.buf, have, have, false, vim.split(("\n"):rep(want - have - 1), "\n"))
  elseif want < have then
    vim.api.nvim_buf_set_lines(s.buf, want, have, false, {})
  end
  vim.bo[s.buf].modifiable = false
  for i, path in ipairs(paths) do place_page(s, i, path) end
end

local function row_for_line(s, line)
  local best, best_line = 1, 0
  for _, m in ipairs(s.marks) do
    if m.line <= line and m.line > best_line then best, best_line = m.row, m.line end
  end
  return best
end

-- The source line of the block drawn at (or last above) a preview row.
local function line_for_row(s, row)
  local best, best_row = 1, 0
  for _, m in ipairs(s.marks) do
    if m.row <= row and m.row > best_row then best, best_row = m.line, m.row end
  end
  return best
end

local function jump_to_source(s, row)
  local src_win = vim.fn.bufwinid(s.src)
  if src_win == -1 or #s.marks == 0 then return end
  local line = math.min(line_for_row(s, row), vim.api.nvim_buf_line_count(s.src))
  s.line = line -- keeps follow_cursor from scrolling the preview
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(src_win)
  vim.cmd("normal! m'") -- so that <C-o> goes back
  vim.api.nvim_win_set_cursor(src_win, { line, 0 })
  vim.cmd("normal! zv")
end

-- Scrolls the preview to the source cursor, unless that part is already visible.
local function follow(s)
  local src_win = vim.fn.bufwinid(s.src)
  if src_win == -1 or not s.rows or not vim.api.nvim_win_is_valid(s.win) then return end
  s.line = vim.api.nvim_win_get_cursor(src_win)[1]
  local row = row_for_line(s, s.line)
  vim.api.nvim_win_call(s.win, function()
    local top = vim.fn.winsaveview().topline
    if row >= top and row < top + s.rows - 3 then return end
    local last_top = math.max(1, vim.api.nvim_buf_line_count(s.buf) - s.rows + 1)
    top = math.min(math.max(1, row - math.floor(s.rows / 4)), last_top)
    vim.fn.winrestview({ topline = top, lnum = row, col = 0, leftcol = 0 })
  end)
end

-- Only on line changes, so that sideways movement keeps a manual scroll position.
local function follow_cursor()
  local s = state
  if not s or vim.api.nvim_get_current_buf() ~= s.src then return end
  if vim.api.nvim_win_get_cursor(0)[1] ~= s.line then follow(s) end
end

local render

local function finish(s, err)
  if state ~= s then return end
  s.busy = false
  if err then vim.notify("md_preview: " .. err, vim.log.levels.ERROR) end
  if s.dirty then render(s) end
end

-- Runs cmds in sequence; done(err, outputs) is called on the main loop.
local function run(cmds, done, i, outputs)
  i, outputs = i or 1, outputs or {}
  if i > #cmds then return done(nil, outputs) end
  local c = cmds[i]
  vim.system(c.cmd, { stdin = c.stdin, cwd = c.cwd, timeout = 20000 }, vim.schedule_wrap(function(r)
    if r.code ~= 0 then return done(c.cmd[1] .. " failed: " .. (r.stderr or ""), outputs) end
    outputs[i] = r.stdout or ""
    run(cmds, done, i + 1, outputs)
  end))
end

-- Cuts the PDF page into count PNGs of w x h pixels; done(err, paths).
local function rasterize(s, pdf, count, w, h, done)
  local jobs, left, failed = {}, math.min(WORKERS, count), nil
  for i = 1, count do
    local worker = (i - 1) % left + 1
    jobs[worker] = jobs[worker] or {}
    table.insert(jobs[worker], { cmd = { "pdftoppm", "-png", "-singlefile", "-scale-to-x", tostring(w),
      "-scale-to-y", tostring(count * h), "-x", "0", "-y", tostring((i - 1) * h),
      "-W", tostring(w), "-H", tostring(h), pdf, s.dir .. "/p-" .. i } })
  end
  local function worker_done(err)
    failed = failed or err
    left = left - 1
    if left > 0 or state ~= s then return end
    if failed then return done(failed) end
    local paths = {}
    for i = 1, count do
      local f = s.dir .. "/p-" .. i .. ".png"
      -- Named by content, so an unchanged slice is not redrawn.
      paths[i] = s.dir .. "/" .. vim.fn.sha256(read(f)):sub(1, 16) .. ".png"
      os.rename(f, paths[i])
    end
    done(nil, paths)
  end
  for _, cmds in ipairs(jobs) do run(cmds, worker_done) end
end

render = function(s)
  if s.busy then s.dirty = true; return end
  s.busy, s.dirty = true, false
  local cols, rows = pane_cells(s.win)
  local cell_w, cell_h = cell_size()
  local w, h = math.floor(cols * cell_w), math.floor(rows * cell_h)
  -- Scripts in the document itself are blocked, only ours has the nonce.
  local nonce = vim.fn.sha256(tostring(vim.uv.hrtime()) .. s.dir)
  local dir = vim.fs.dirname(s.name)
  write(s.dir .. "/head.html", table.concat({
    ([[<meta http-equiv="Content-Security-Policy" content="script-src 'nonce-%s'">]]):format(nonce),
    ('<base href="%s/">'):format(from_fname(dir)),
    "<style>", CSS:format(PAGE_WIDTH), "</style>" }, "\n"))
  local js = JS:gsub("SLICE_HEIGHT", ("%.4f"):format(PAGE_WIDTH * h / w)):gsub("PAGE_WIDTH", PAGE_WIDTH)
  write(s.dir .. "/tail.html", ('<script nonce="%s">%s</script>'):format(nonce, js))
  local html, pdf = s.dir .. "/out.html", s.dir .. "/out.pdf"
  local text = table.concat(vim.api.nvim_buf_get_lines(s.src, 0, -1, false), "\n") .. "\n"
  run({
    { cmd = { "pandoc", "-f", "gfm+sourcepos", "-t", "html", "-s", "--metadata", "pagetitle=preview",
      "-V", "document-css=false", "-H", s.dir .. "/head.html", "-A", s.dir .. "/tail.html", "-o", html },
      stdin = text, cwd = dir },
    { cmd = { s.chrome, "--headless=new", "--disable-gpu", "--no-first-run", "--no-pdf-header-footer",
      "--user-data-dir=" .. s.dir .. "/chrome", "--print-to-pdf=" .. pdf, from_fname(html) } },
    { cmd = { "pdftotext", "-bbox", pdf, "-" } },
  }, function(err, out)
    if state ~= s then return end
    if err then return finish(s, err) end
    local page_w, page_h, words = out[3]:match('<page width="([%d.]+)" height="([%d.]+)">(.-)</page>')
    if not page_w then return finish(s, "could not read the PDF") end
    local count = math.max(1, math.floor(page_h / page_w * w / h + 0.5))
    rasterize(s, pdf, count, w, h, function(slice_err, paths)
      if state ~= s then return end
      if slice_err then return finish(s, slice_err) end
      s.marks = {}
      for y, word in words:gmatch('yMin="([%d.-]+)"[^>]*>([^<]*)</word>') do
        for line in word:gmatch("@@(%d+)@@") do
          local row = math.floor(y / page_h * count * rows) + 1
          table.insert(s.marks, { line = tonumber(line), row = math.max(1, math.min(row, count * rows)) })
        end
      end
      show_pages(s, paths, cols, rows)
      vim.wo[s.win].winbar = " " .. vim.fs.basename(s.name):gsub("%%", "%%%%") .. "  %P"
      follow(s)
      finish(s)
    end)
  end)
end

local function schedule_render()
  local s = state
  if not s then return end
  s.timer:stop()
  s.timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(function()
    if state == s then render(s) end
  end))
end

function M.close()
  local s = state
  if not s then return end
  state = nil
  vim.api.nvim_clear_autocmds({ group = group })
  s.timer:stop(); s.timer:close()
  for _, page in ipairs(s.placed) do close_page(page) end
  if vim.api.nvim_buf_is_valid(s.buf) then vim.api.nvim_buf_delete(s.buf, { force = true }) end
  -- snacks may still be loading the images. Neovim removes those on exit, as they
  -- are in its temp directory.
  vim.fn.delete(s.dir .. "/chrome", "rf")
end

function M.open()
  local chrome = find_chrome()
  for name, ok in pairs({ ["Chrome/Chromium"] = chrome ~= nil, pandoc = vim.fn.executable("pandoc") == 1,
    ["pdftoppm (poppler)"] = vim.fn.executable("pdftoppm") == 1 }) do
    if not ok then return vim.notify("md_preview: missing " .. name, vim.log.levels.ERROR) end
  end
  local src = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(src)
  if name == "" then name = vim.fn.getcwd() .. "/untitled.md" end
  local buf = vim.api.nvim_create_buf(false, true)
  local win = vim.api.nvim_open_win(buf, false, { split = "right", style = "minimal" })
  vim.bo[buf].bufhidden = "wipe"
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  local s = { src = src, name = name, buf = buf, win = win, dir = dir, chrome = chrome,
    placed = {}, marks = {}, timer = vim.uv.new_timer() }
  state = s
  vim.wo[win].winbar = " rendering…"
  vim.wo[win].wrap = false
  vim.wo[win].scrolloff = 0
  -- The <C-…> keys are mapped to themselves to get past global mappings.
  for key, rhs in pairs({ j = "<C-e>", k = "<C-y>", ["<Down>"] = "<C-e>", ["<Up>"] = "<C-y>",
    ["<C-d>"] = "<C-d>", ["<C-u>"] = "<C-u>", ["<C-f>"] = "<C-f>", ["<C-b>"] = "<C-b>",
    ["<Space>"] = "<C-f>", J = "<C-f>", ["<BS>"] = "<C-b>", K = "<C-b>" }) do
    vim.keymap.set("n", key, rhs, { buffer = buf, nowait = true })
  end
  vim.keymap.set("n", "<CR>", function()
    jump_to_source(s, vim.api.nvim_win_get_cursor(0)[1])
  end, { buffer = buf, desc = "Jump to source" })
  -- Also in insert mode, which is kept when clicking over from the source window.
  vim.keymap.set({ "n", "i" }, "<2-LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos.winid == s.win and pos.line > 0 then jump_to_source(s, pos.line) end
  end, { buffer = buf, desc = "Jump to source" })
  vim.keymap.set("n", "q", M.close, { buffer = buf })
  vim.keymap.set("n", "<leader>m", M.toggle, { buffer = buf, desc = "Toggle markdown preview" })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { group = group, buffer = src, callback = schedule_render })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, { group = group, buffer = src, callback = follow_cursor })
  vim.api.nvim_create_autocmd("WinResized", { group = group, callback = function()
    if vim.tbl_contains(vim.v.event.windows, win) then schedule_render() end
  end })
  -- A newly attached terminal has none of the images, so send them again.
  vim.api.nvim_create_autocmd("UIEnter", { group = group, callback = function()
    for _, page in ipairs(s.placed) do
      close_page(page)
      page.placement.img.sent = false
    end
    s.placed = {}
    schedule_render()
  end })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = vim.schedule_wrap(M.close) })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, buffer = src, callback = vim.schedule_wrap(M.close) })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = M.close })
  render(s)
end

function M.toggle()
  if state then M.close() else M.open() end
end

vim.api.nvim_create_user_command("MarkdownPreview", M.toggle, { desc = "Toggle rendered markdown preview" })
return M
