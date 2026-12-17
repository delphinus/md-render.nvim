-- Test that the float and tab previews follow changes to their source
-- Run: nvim --headless -u NONE --noplugin -l tests/preview_live_update_test.lua

package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local preview = require "md-render.preview"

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

local function test(name, fn)
  local ok, err = pcall(fn)
  if not ok then
    fail_count = fail_count + 1
    print("ERROR: " .. name .. ": " .. tostring(err))
  end
end

local tmpdir = vim.fn.tempname()
vim.fn.mkdir(tmpdir, "p")

--- Write `lines` to `path` the way another program would: without Neovim.
local function write_outside(path, lines)
  local f = assert(io.open(path, "w"))
  f:write(table.concat(lines, "\n") .. "\n")
  f:close()
end

--- Open `lines` as a Markdown file in the current window.
---@return integer bufnr, string path
local function open_md_file(name, lines)
  local path = tmpdir .. "/" .. name .. ".md"
  write_outside(path, lines)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf(), path
end

local function render_text()
  return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end

--- Wait until the current (render) buffer shows `needle`.
local function wait_for_render(needle)
  return vim.wait(3000, function()
    return render_text():find(needle, 1, true) ~= nil
  end, 20)
end

--- Close the preview the way a user would: close its window.
local function close_preview()
  if vim.b.md_render then vim.api.nvim_win_close(0, true) end
  vim.wait(50)
end

local openers = {
  float = preview.show,
  tab = preview.show_tab,
}

for kind, open in pairs(openers) do
  test(kind .. ": follows a change made to the source buffer", function()
    local src = open_md_file(kind .. "-buffer", { "# Before" })
    open()
    assert_true(vim.api.nvim_get_current_buf() ~= src, kind .. ": preview should be the current buffer")
    assert_true(render_text():find("Before", 1, true) ~= nil, kind .. ": preview should show the source")

    -- The preview stays current, so TextChanged never fires for the source.
    vim.api.nvim_buf_set_lines(src, 0, -1, false, { "# Edited" })
    assert_true(wait_for_render "Edited", kind .. ": preview should show the edited source")

    close_preview()
    pcall(vim.api.nvim_buf_delete, src, { force = true })
  end)

  test(kind .. ": follows a write to the file from another process", function()
    local src, path = open_md_file(kind .. "-file", { "# Before" })
    open()
    assert_true(render_text():find("Before", 1, true) ~= nil, kind .. ": preview should show the source")

    -- Neovim compares modification times; make sure the new one differs.
    vim.wait(1100)
    write_outside(path, { "# Rewritten" })
    assert_true(wait_for_render "Rewritten", kind .. ": preview should show the rewritten file")
    assert_true(
      vim.api.nvim_buf_get_lines(src, 0, 1, false)[1] == "# Rewritten",
      kind .. ": source buffer should have been reloaded"
    )

    close_preview()
    pcall(vim.api.nvim_buf_delete, src, { force = true })
  end)
end

test("float: leaves a source with unsaved changes alone", function()
  local src, path = open_md_file("float-modified", { "# Before" })
  vim.api.nvim_buf_set_lines(src, 0, -1, false, { "# Unsaved" })
  preview.show()

  vim.wait(1100)
  write_outside(path, { "# Rewritten" })
  vim.wait(600)
  assert_true(
    vim.api.nvim_buf_get_lines(src, 0, 1, false)[1] == "# Unsaved",
    "unsaved changes in the source should not be replaced"
  )

  close_preview()
  pcall(vim.api.nvim_buf_delete, src, { force = true })
end)

test("closed preview no longer reacts to its source", function()
  local src = open_md_file("closed", { "# Before" })
  preview.show_tab()
  local render_buf = vim.api.nvim_get_current_buf()
  close_preview()
  assert_true(not vim.api.nvim_buf_is_valid(render_buf), "render buffer should be wiped with the tab")

  local ok, err = pcall(vim.api.nvim_buf_set_lines, src, 0, -1, false, { "# After close" })
  vim.wait(400)
  assert_true(ok, "editing the source after closing should not error: " .. tostring(err))
  assert_true(vim.v.errmsg == "", "no error message after closing: " .. vim.v.errmsg)

  pcall(vim.api.nvim_buf_delete, src, { force = true })
end)

vim.fn.delete(tmpdir, "rf")

print(string.format("\n%d passed, %d failed", pass_count, fail_count))
if fail_count > 0 then
  vim.cmd "cq"
else
  vim.cmd "qa!"
end
