-- "Man Page helo": the Ghostty theme of the same name, for 'termguicolors'.
-- Keep the colors below in sync with the Ghostty theme file.
--
-- Uses the builtin 'vim' colorscheme, but replaces its GUI colors with what
-- its terminal colors look like in the Ghostty theme. So it looks the same as
-- 'notermguicolors' in Ghostty does.
local M = {}

local background = "#fef4a1"
local foreground = "#000000"

local palette = {
  [0] = "#000000",
  [1] = "#bb0000",
  [2] = "#007a00",
  [3] = "#7a6a00",
  [4] = "#0000bb",
  [5] = "#bb00bb",
  [6] = "#036fa8",
  [7] = "#e8de90",
  [8] = "#666666",
  [9] = "#c22b2b",
  [10] = "#006622",
  [11] = "#6b4a00",
  [12] = "#5555ff",
  [13] = "#920098",
  [14] = "#976500",
  [15] = "#fffbe0",
  -- "Brown" in the 'vim' colorscheme, used for Statement, LineNr etc.
  [130] = "#6b3500",
}

-- RGB of a 256-color index: the theme's color, else the xterm default.
local function index_to_rgb(index)
  if palette[index] then return palette[index] end
  if index >= 232 then
    local grey = 8 + (index - 232) * 10
    return string.format("#%02x%02x%02x", grey, grey, grey)
  end
  local levels = { [0] = 0, 95, 135, 175, 215, 255 }
  local cube = index - 16
  return string.format("#%02x%02x%02x", levels[math.floor(cube / 36)],
    levels[math.floor(cube / 6) % 6], levels[cube % 6])
end

-- Copy of a highlight where the GUI look is the same as the terminal look.
local function with_gui_from_cterm(hl)
  local result = vim.tbl_extend("force", {}, hl.cterm or {})
  result.cterm = hl.cterm
  result.ctermfg = hl.ctermfg
  result.ctermbg = hl.ctermbg
  result.fg = hl.ctermfg and index_to_rgb(hl.ctermfg)
  result.bg = hl.ctermbg and index_to_rgb(hl.ctermbg)
  result.sp = hl.sp
  result.blend = hl.blend
  return result
end

local function apply()
  for name, hl in pairs(vim.api.nvim_get_hl(0, {})) do
    local has_color = hl.ctermfg or hl.ctermbg
    if not hl.link and (has_color or hl.cterm) then
      vim.api.nvim_set_hl(0, name, with_gui_from_cterm(hl))
    end
  end
  vim.api.nvim_set_hl(0, "Normal", { fg = foreground, bg = background })
  -- Colors of programs running in :terminal
  for index = 0, 15 do
    vim.g["terminal_color_" .. index] = palette[index]
  end
end

function M.setup()
  vim.o.background = "light"
  vim.o.termguicolors = true
  -- An autocmd, so that it also applies if the colorscheme is reloaded.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("man_page_helo", { clear = true }),
    pattern = "vim",
    callback = apply,
  })
  vim.cmd.colorscheme("vim")
end

return M
