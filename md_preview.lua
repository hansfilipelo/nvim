-- Markdown preview as real rendered pages in a side pane:
--   buffer -> pandoc (HTML) -> headless Chrome (PDF) -> pdftoppm (PNG) -> snacks.image
-- The source buffer is never touched. Pages are sized to fit the pane.
local M = {}

local PAGE_WIDTH = 800   -- CSS px. Lower = larger text in the preview.
local DEBOUNCE_MS = 400
local group = vim.api.nvim_create_augroup("md_preview", { clear = true })
local state = nil        -- only one preview at a time

-- Renamed in Neovim 0.14.
local from_fname = type(vim.uri) == "table" and vim.uri.from_fname or vim.uri_from_fname

local CSS = [[
@page { size: %dpx %dpx; margin: 0; }
html { -webkit-print-color-adjust: exact; }
body { font: 16px/1.5 -apple-system, "Segoe UI", "Noto Sans", Helvetica, Arial, sans-serif;
  color: #1f2328; max-width: none; margin: 0; padding: 24px 32px;
  box-decoration-break: clone; -webkit-box-decoration-break: clone; }
h1, h2 { border-bottom: 1px solid #d1d9e0; padding-bottom: .3em; }
h1, h2, h3, h4 { line-height: 1.25; margin: 1.2em 0 .6em; break-after: avoid; }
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
tr { break-inside: avoid; }
tr:nth-child(even) td { background: #f6f8fa; }
blockquote { color: #59636e; border-left: .25em solid #d1d9e0; margin: 1em 0; padding: 0 1em; }
img { max-width: 100%%; }
.md-line { position: absolute; font-size: 1px; color: transparent; }
]]

-- Puts an invisible "@@<source line>@@" in each block, so that pdftotext can
-- tell which page a source line ended up on.
local JS = [[
// pandoc writes task list boxes as plain characters before the item's block.
for (const li of document.querySelectorAll('li')) {
  if (/^\s*[\u2610\u2612]/.test(li.firstChild?.nodeValue ?? '')) li.classList.add('task');
}
for (const e of document.querySelectorAll('[data-pos]')) {
  const m = e.dataset.pos.match(/(\d+):\d+-/);
  if (!m || (e.tagName !== 'DIV' && getComputedStyle(e).display === 'inline')) continue;
  const t = e.querySelector('h1,h2,h3,h4,h5,h6,p,li,pre,td,th') || e;
  const s = document.createElement('span');
  s.className = 'md-line'; s.textContent = '@@' + m[1] + '@@';
  t.prepend(s);
}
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

-- Pane size in terminal pixels.
local function pane_pixels(win)
  local cell = Snacks.image.terminal.size()
  return math.floor(vim.api.nvim_win_get_width(win) * cell.cell_width),
    math.floor(vim.api.nvim_win_get_height(win) * cell.cell_height)
end

local function show(s, page)
  page = math.max(1, math.min(page, #s.pages))
  s.page = page
  vim.wo[s.win].winbar = (" %s  %d/%d"):format(vim.fs.basename(s.name), page, #s.pages)
  if s.shown == s.pages[page] then return end
  s.shown = s.pages[page]
  Snacks.image.buf.attach(s.buf, { src = s.shown })
end

local function page_for_line(s, line)
  local best, best_line = 1, 0
  for _, m in ipairs(s.marks) do
    if m.line <= line and m.line >= best_line then best, best_line = m.page, m.line end
  end
  return best
end

local function follow_cursor()
  local s = state
  if not s or #s.pages == 0 or vim.api.nvim_get_current_buf() ~= s.src then return end
  show(s, page_for_line(s, vim.api.nvim_win_get_cursor(0)[1]))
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

render = function(s)
  if s.busy then s.dirty = true; return end
  s.busy, s.dirty = true, false
  local w, h = pane_pixels(s.win)
  h = h - Snacks.image.terminal.size().cell_height -- winbar
  local page_h = math.floor(PAGE_WIDTH * h / w)
  -- Scripts in the document itself are blocked, only ours has the nonce.
  local nonce = vim.fn.sha256(tostring(vim.uv.hrtime()) .. s.dir)
  local dir = vim.fs.dirname(s.name)
  write(s.dir .. "/head.html", table.concat({
    ([[<meta http-equiv="Content-Security-Policy" content="script-src 'nonce-%s'">]]):format(nonce),
    ('<base href="%s/">'):format(from_fname(dir)),
    "<style>", CSS:format(PAGE_WIDTH, page_h), "</style>" }, "\n"))
  write(s.dir .. "/tail.html", ('<script nonce="%s">%s</script>'):format(nonce, JS))
  local html, pdf = s.dir .. "/out.html", s.dir .. "/out.pdf"
  local text = table.concat(vim.api.nvim_buf_get_lines(s.src, 0, -1, false), "\n") .. "\n"
  for _, f in ipairs(vim.fn.glob(s.dir .. "/p-*.png", true, true)) do os.remove(f) end
  run({
    { cmd = { "pandoc", "-f", "gfm+sourcepos", "-t", "html", "-s", "--metadata", "pagetitle=preview",
      "-V", "document-css=false", "-H", s.dir .. "/head.html", "-A", s.dir .. "/tail.html", "-o", html },
      stdin = text, cwd = dir },
    { cmd = { s.chrome, "--headless=new", "--disable-gpu", "--no-first-run", "--no-pdf-header-footer",
      "--user-data-dir=" .. s.dir .. "/chrome", "--print-to-pdf=" .. pdf, from_fname(html) } },
    { cmd = { "pdftoppm", "-png", "-scale-to-x", tostring(w), "-scale-to-y", "-1", pdf, s.dir .. "/p" } },
    { cmd = { "pdftotext", "-raw", pdf, "-" } },
  }, function(err, out)
    if state ~= s then return end
    if err then return finish(s, err) end
    s.pages, s.marks = {}, {}
    local files = vim.fn.glob(s.dir .. "/p-*.png", true, true)
    table.sort(files)
    for i, f in ipairs(files) do
      -- Named by content, so an unchanged page is not redrawn.
      local name = s.dir .. "/" .. vim.fn.sha256(read(f)):sub(1, 16) .. ".png"
      os.rename(f, name)
      s.pages[i] = name
    end
    for i, page in ipairs(vim.split(out[4], "\f")) do
      for line in page:gmatch("@@(%d+)@@") do
        table.insert(s.marks, { line = tonumber(line), page = i })
      end
    end
    local src_win = vim.fn.bufwinid(s.src)
    local line = src_win ~= -1 and vim.api.nvim_win_get_cursor(src_win)[1] or 1
    if #s.pages > 0 then show(s, page_for_line(s, line)) end
    finish(s)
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
  if vim.api.nvim_buf_is_valid(s.buf) then vim.api.nvim_buf_delete(s.buf, { force = true }) end
  vim.fn.delete(s.dir, "rf")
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
    pages = {}, marks = {}, timer = vim.uv.new_timer() }
  state = s
  vim.wo[win].winbar = " rendering…"
  for key, step in pairs({ ["<Space>"] = 1, J = 1, ["<BS>"] = -1, K = -1 }) do
    vim.keymap.set("n", key, function() if #s.pages > 0 then show(s, s.page + step) end end, { buffer = buf })
  end
  vim.keymap.set("n", "q", M.close, { buffer = buf })
  vim.keymap.set("n", "<leader>m", M.toggle, { buffer = buf, desc = "Toggle markdown preview" })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { group = group, buffer = src, callback = schedule_render })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, { group = group, buffer = src, callback = follow_cursor })
  vim.api.nvim_create_autocmd("WinResized", { group = group, callback = function()
    if vim.tbl_contains(vim.v.event.windows, win) then schedule_render() end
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
