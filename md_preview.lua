-- Markdown preview as real rendered pages in a side pane:
--   buffer -> pandoc (Typst) -> typst (PDF) -> pdftoppm (PNG) -> snacks.image
-- The source buffer is never touched. The document is typeset as one tall page and
-- cut into pane-sized images at exact pixel rows. These are stacked in a buffer of
-- empty lines, so it looks continuous and scrolls like any other window.
local M = {}

local PAGE_WIDTH = 800   -- Points, where one image pixel is one point. Lower = larger text in the preview.
local DEBOUNCE_MS = 400
local WORKERS = math.min(8, vim.uv.available_parallelism()) -- parallel pdftoppm processes
local group = vim.api.nvim_create_augroup("md_preview", { clear = true })
local state = nil        -- only one preview at a time

-- Typst code before the document. PAGE_WIDTH is filled in by render().
local PREAMBLE = [==[
#set page(width: PAGE_WIDTHpt, height: auto, margin: (x: 32pt, y: 24pt), fill: white)
// Not Helvetica Neue, which gets far too small superscripts.
#set text(size: 16pt, fill: rgb("#1f2328"),
  font: ("Helvetica", "Noto Sans", "Liberation Sans", "DejaVu Sans"))
#set par(leading: 0.7em, spacing: 1.1em)
#set smartquote(enabled: false)
#let border = rgb("#d1d9e0")
#let shade = rgb("#f6f8fa")

#show heading: set block(above: 1.4em, below: 0.9em)
#show heading.where(level: 1): set text(size: 1.4em)
#show heading.where(level: 2): set text(size: 1.2em)
#let underlined(it) = block(width: 100%, stroke: (bottom: 1pt + border), inset: (bottom: 0.4em), it.body)
#show heading.where(level: 1): underlined
#show heading.where(level: 2): underlined

#show raw: set text(font: ("Menlo", "DejaVu Sans Mono"), size: 13.6pt)
#show raw.where(block: false): it => box(fill: rgb("#eff1f3"), inset: (x: 0.3em), outset: (y: 0.3em), radius: 4pt, it)
#show raw.where(block: true): it => block(width: 100%, fill: shade, inset: 16pt, radius: 6pt, it)

#set table(inset: (x: 13pt, y: 8pt), stroke: 1pt + border,
  fill: (_, y) => if y > 0 and calc.even(y) { shade })
#set table.hline(stroke: 1pt + border)
#show table.cell.where(y: 0): strong
#show table: it => block(width: 100%, align(left, it))
#show quote.where(block: true): it => block(width: 100%, stroke: (left: 4pt + border),
  inset: (left: 16pt, y: 4pt), text(fill: rgb("#59636e"), it.body))

// Names that pandoc uses for "---", depending on its version.
#let divider() = line(length: 100%, stroke: 2pt + border)
#let horizontalrule = divider()
#let horizontalRule = divider()

// An invisible "@@<source line>@@", so that pdftotext can tell where a source
// line ended up.
#let mdline(n) = box(width: 0pt, height: 0pt, place(top + left, dy: -0.8em,
  text(size: 1pt, fill: rgb(0, 0, 0, 0), font: "DejaVu Sans Mono", weight: "regular", "@@" + str(n) + "@@")))
#let mdlink(it) = text(fill: rgb("#0969da"), it)
#let mdtask(done) = box(width: 0.8em, height: 0.8em, baseline: 0.05em, radius: 2pt,
  stroke: 1pt + if done { rgb("#0969da") } else { rgb("#818b98") },
  fill: if done { rgb("#0969da") },
  if done { place(curve(stroke: 1.5pt + white, curve.move((0.17em, 0.42em)),
    curve.line((0.34em, 0.58em)), curve.line((0.64em, 0.22em)))) })
#let mdbullets = ([•], [◦], [▪])
#set list(marker: mdbullets)

]==]

-- Typst code after the document. Pads the page to a whole number of slices.
local POSTAMBLE = [==[

#context {
  let slice = SLICE_HEIGHTpt
  let y = here().position().y + 24pt
  block(above: 0pt, below: 0pt, height: calc.ceil(y / slice) * slice - y)
}
]==]

-- Pandoc filter, runs in the directory of the document.
local FILTER = [==[
local function typst(code) return pandoc.RawInline("typst", code) end

-- Marks the first element of each source line.
local seen = {}
local function mark(el)
  local line = (el.attributes["data-pos"] or ""):match("(%d+):%d+%-")
  if not line or seen[line] then return end
  seen[line] = true
  return typst("#mdline(" .. line .. ");")
end

-- Typst has no HTML support, but pandoc can convert the simple parts.
local html = {
  RawBlock = function(el)
    if el.format ~= "html" then return end
    -- Plain text would run into the next paragraph.
    return pandoc.read(el.text, "html").blocks:map(function(b)
      return b.t == "Plain" and pandoc.Para(b.content) or b
    end)
  end,
  RawInline = function(el)
    if el.format ~= "html" then return end
    if el.text:match("^<[bB][rR]%W") then return pandoc.LineBreak() end
    if el.text:match("^<[iI][mM][gG]%W") then
      return pandoc.utils.blocks_to_inlines(pandoc.read(el.text, "html").blocks)
    end
  end,
}

-- Footnotes go last in the document rather than at the bottom of the page.
local notes = {}
local footnotes = {
  Note = function(el)
    table.insert(notes, el.content)
    return pandoc.Superscript(tostring(#notes))
  end,
  Pandoc = function(doc)
    if #notes == 0 then return end
    doc.blocks:insert(pandoc.HorizontalRule())
    doc.blocks:insert(pandoc.OrderedList(notes))
    return doc
  end,
}

local formats = { png = true, jpg = true, jpeg = true, gif = true, svg = true, webp = true }

-- A path that typst can load, or nil. It gives up on the document otherwise.
local function image_path(src)
  if src:match("^%a[%w+.-]+:") then return end
  src = src:gsub("[?#].*$", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
  if not formats[(src:match("%.(%w+)$") or ""):lower()] then return end
  if src:sub(1, 1) ~= "/" then src = pandoc.system.get_working_directory() .. "/" .. src end
  local fd = io.open(src, "rb")
  if fd then fd:close(); return src end
end

local TASKS = { ["\u{2610}"] = "false", ["\u{2612}"] = "true" }

-- Replaces the check box character that starts a task list item.
local function task(item)
  local first = item[1]
  if first and first.t == "Div" then return task(first.content) end
  if not first or (first.t ~= "Plain" and first.t ~= "Para") then return false end
  local inlines = first.content
  local el = inlines[1]
  local done = el and TASKS[pandoc.utils.stringify(el)]
  if not done then return false end
  inlines[1] = typst("#mdtask(" .. done .. ");")
  first.content = inlines
  item[1] = first
  return true
end

local convert = {
  traverse = "topdown",
  Div = function(el)
    -- Alerts, "> [!NOTE]".
    local title = el.content[1]
    if title and title.t == "Div" and title.classes:includes("title") then
      title = pandoc.Para(pandoc.Strong(pandoc.utils.blocks_to_inlines(title.content)))
      el.content[1] = title
      return pandoc.BlockQuote(el.content)
    end
    return el.content
  end,
  Span = function(el)
    local m = mark(el)
    if m then el.content:insert(1, m) end
    return el.content
  end,
  Code = function(el)
    local m = mark(el)
    el = pandoc.Code(el.text)
    return m and { m, el } or el, false
  end,
  CodeBlock = function(el)
    local m = mark(el)
    el.attributes["data-pos"] = nil
    if m then return { pandoc.RawBlock("typst", "#place(" .. m.text:sub(2, -2) .. ")"), el }, false end
  end,
  Header = function(el) el.attr = pandoc.Attr(); return el end,
  -- Links cannot be clicked in an image, and typst rejects unknown targets.
  Link = function(el)
    el.content:insert(1, typst("#mdlink["))
    el.content:insert(typst("];"))
    return el.content
  end,
  Image = function(el)
    local path = image_path(el.src)
    if path then
      el.src = path
      return el, false
    end
    local alt = pandoc.utils.stringify(el.caption)
    return pandoc.Emph({ pandoc.Str("[image: " .. (alt ~= "" and alt or el.src) .. "]") }), false
  end,
  Figure = function(el) return el.content end,
}

local tasks = {
  BulletList = function(el)
    local items, all = el.content, true
    for i, item in ipairs(items) do
      all = task(item) and all
      items[i] = item
    end
    if not all then el.content = items; return el end
    for _, item in ipairs(items) do item:insert(1, pandoc.RawBlock("typst", "#set list(marker: mdbullets)")) end
    el.content = items
    return { pandoc.RawBlock("typst", "#[\n#set list(marker: none, body-indent: 0pt)"), el, pandoc.RawBlock("typst", "]") }
  end,
}

-- sourcepos splits text such as "//", which pandoc then fails to escape, and
-- typst takes it for a comment.
local merge = {
  Inlines = function(list)
    local out = pandoc.Inlines({})
    for _, el in ipairs(list) do
      local last = out[#out]
      if el.t == "Str" and last and last.t == "Str" then
        out[#out] = pandoc.Str(last.text .. el.text)
      else
        out:insert(el)
      end
    end
    return out
  end,
}

return { html, footnotes, tasks, convert, merge }
]==]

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

-- Runs cmds in sequence. stdin may be a function of the outputs so far.
-- done(err, outputs) is called on the main loop.
local function run(cmds, done, i, outputs)
  i, outputs = i or 1, outputs or {}
  if i > #cmds then return done(nil, outputs) end
  local c = cmds[i]
  local stdin = c.stdin
  if type(stdin) == "function" then stdin = stdin(outputs) end
  vim.system(c.cmd, { stdin = stdin, cwd = c.cwd, timeout = 20000 }, vim.schedule_wrap(function(r)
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
  local dir = vim.fs.dirname(s.name)
  local filter, pdf = s.dir .. "/filter.lua", s.dir .. "/out.pdf"
  write(filter, FILTER)
  local before = PREAMBLE:gsub("PAGE_WIDTH", PAGE_WIDTH)
  local after = POSTAMBLE:gsub("SLICE_HEIGHT", ("%.4f"):format(PAGE_WIDTH * h / w))
  local text = table.concat(vim.api.nvim_buf_get_lines(s.src, 0, -1, false), "\n") .. "\n"
  run({
    -- One pixel is one point, see PAGE_WIDTH.
    { cmd = { "pandoc", "-f", "gfm+sourcepos", "-t", "typst", "--dpi=72", "--wrap=none", "--lua-filter", filter },
      stdin = text, cwd = dir },
    -- Images have absolute paths, which typst takes as relative to the root.
    { cmd = { "typst", "compile", "--diagnostic-format", "short", "--root", "/", "-", pdf },
      stdin = function(outputs) return before .. outputs[1] .. after end },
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
  -- The images are left, as snacks may still be loading them. Neovim removes its
  -- temp directory on exit.
end

function M.open()
  for name, ok in pairs({ typst = vim.fn.executable("typst") == 1, pandoc = vim.fn.executable("pandoc") == 1,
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
  local s = { src = src, name = name, buf = buf, win = win, dir = dir,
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
