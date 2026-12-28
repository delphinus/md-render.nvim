-- The highlight groups follow the colorscheme and 'background'
-- Run: nvim --headless -u NONE --noplugin -l tests/colorscheme_test.lua

package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local M = require "md-render"

local pass_count = 0
local fail_count = 0

local function assert_true(val, msg)
  if val then
    pass_count = pass_count + 1
  else
    fail_count = fail_count + 1
    print("FAIL: " .. msg)
  end
end

local GROUPS = {
  "MdRenderH1",
  "MdRenderAlertNote",
  "MdRenderAlertNoteBg",
  "MdRenderDetailsBg",
  "MdRenderDetailsBar",
  "MdRenderHighlight",
  "MdRenderImagePlaceholder",
  "MdRenderImageError",
  "MdRenderInlineCode",
}

local function snapshot()
  local ret = {}
  for _, name in ipairs(GROUPS) do
    ret[name] = vim.api.nvim_get_hl(0, { name = name, link = false })
    ret[name].default = nil
  end
  return ret
end

--- Let the scheduled refresh run
local function settle()
  vim.wait(50, function()
    return false
  end, 10)
end

local function assert_defined(msg)
  for name, hl in pairs(snapshot()) do
    assert_true(next(hl) ~= nil, msg .. ": " .. name .. " is defined")
  end
end

vim.o.background = "dark"
M.setup_highlights()
local dark = snapshot()
assert_defined "at first"

-- Without a colorscheme, 'background' changes the built-in colors and nothing
-- clears the groups
vim.o.background = "light"
settle()
local light = snapshot()
assert_defined "built-in, light"
for _, name in ipairs { "MdRenderAlertNoteBg", "MdRenderDetailsBg", "MdRenderInlineCode" } do
  assert_true(not vim.deep_equal(dark[name], light[name]), name .. " differs between dark and light")
end
vim.o.background = "dark"
settle()
assert_true(vim.deep_equal(dark, snapshot()), "back to the first colors on dark")

-- A colorscheme runs :hi clear
vim.cmd.colorscheme "habamax"
settle()
assert_defined "after :colorscheme"
assert_true(
  vim.api.nvim_get_hl(0, { name = "MdRenderInlineCode" }).fg
    == vim.api.nvim_get_hl(0, { name = "String", link = false }).fg,
  "the colors come from the new colorscheme"
)

-- A handler registered later than ours is still seen
vim.api.nvim_create_autocmd("ColorScheme", {
  callback = function()
    vim.api.nvim_set_hl(0, "@markup.heading.1.markdown", { fg = 0x123456 })
    vim.api.nvim_set_hl(0, "MdRenderDetailsBg", { bg = 0x654321 })
  end,
})
vim.cmd.colorscheme "habamax"
settle()
assert_true(
  vim.api.nvim_get_hl(0, { name = "MdRenderH1" }).fg == 0x123456,
  "headings follow the group set in a later handler"
)
assert_true(
  vim.api.nvim_get_hl(0, { name = "MdRenderDetailsBg" }).bg == 0x654321,
  "a group the user defines is left alone"
)

-- A colorscheme that gives headings no color, then one that does
vim.api.nvim_create_autocmd("ColorScheme", {
  callback = function()
    vim.api.nvim_set_hl(0, "@markup.heading.1.markdown", { fg = vim.g.test_heading })
  end,
})
vim.cmd.colorscheme "habamax"
settle()
assert_true(vim.api.nvim_get_hl(0, { name = "MdRenderH1" }).link == "Title", "headings without a color use Title")
vim.g.test_heading = 0xabcdef
vim.cmd.colorscheme "habamax"
settle()
assert_true(vim.api.nvim_get_hl(0, { name = "MdRenderH1" }).fg == 0xabcdef, "and take a color again")

print(string.format("\ncolorscheme_test: %d passed, %d failed", pass_count, fail_count))
if fail_count > 0 then os.exit(1) end
