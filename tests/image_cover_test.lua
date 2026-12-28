-- Images keep clear of the floats drawn over them
-- Run: nvim --headless -u NONE --noplugin -l tests/image_cover_test.lua

package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local cover = require "md-render.cover"
local display_utils = require "md-render.display_utils"
local image = require "md-render.image"

local pass_count = 0
local fail_count = 0

local function assert_eq(actual, expected, msg)
  if vim.deep_equal(actual, expected) then
    pass_count = pass_count + 1
  else
    fail_count = fail_count + 1
    print("FAIL: " .. msg)
    print("  expected: " .. vim.inspect(expected))
    print("  actual:   " .. vim.inspect(actual))
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if not ok then
    fail_count = fail_count + 1
    print("ERROR: " .. name .. ": " .. tostring(err))
  end
end

local function rect(top, left, bottom, right)
  return { top = top, left = left, bottom = bottom, right = right }
end

test("subtract leaves the parts around a cover", function()
  local r = rect(1, 1, 10, 20)
  assert_eq(cover.subtract(r, {}), { r }, "nothing over it")
  assert_eq(cover.subtract(r, { rect(11, 1, 12, 20) }), { r }, "a cover beside it")
  assert_eq(cover.subtract(r, { rect(1, 1, 10, 20) }), {}, "covered entirely")
  assert_eq(
    cover.subtract(r, { rect(4, 5, 6, 8) }),
    { rect(1, 1, 3, 20), rect(4, 1, 6, 4), rect(4, 9, 6, 20), rect(7, 1, 10, 20) },
    "a hole in the middle"
  )
  local seen, total = {}, 0
  for _, p in ipairs(cover.subtract(r, { rect(4, 5, 6, 8), rect(5, 7, 9, 25) })) do
    for row = p.top, p.bottom do
      for col = p.left, p.right do
        assert(not seen[row .. ":" .. col], "pieces overlap")
        seen[row .. ":" .. col] = true
        total = total + 1
      end
    end
  end
  -- 200 cells, less 12 and 70, plus the 4 the covers share
  assert_eq(total, 122, "two covers that overlap")
end)

local sent = {}
vim.api.nvim_ui_send = function(data)
  table.insert(sent, data)
end
image.supports_kitty = function()
  return true
end
image._set_kitty_supported(true)

--- The placements in what was sent since the last call.
local function placed()
  local out = {}
  local data = table.concat(sent)
  sent = {}
  for row, col, params in data:gmatch "\27%[(%d+);(%d+)H\27_G([^;\27]*)" do
    local p = { row = tonumber(row), col = tonumber(col) }
    for k, v in params:gmatch "(%w+)=([^,]*)" do
      p[k] = tonumber(v) or v
    end
    if p.a == "p" then table.insert(out, p) end
  end
  return out
end

vim.o.lines, vim.o.columns = 40, 100
local buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ "" }, 30))
local win = vim.api.nvim_get_current_win()

local function float(row, col, width, height, opts)
  return vim.api.nvim_open_win(
    vim.api.nvim_create_buf(false, true),
    false,
    vim.tbl_extend("force", { relative = "editor", row = row, col = col, width = width, height = height }, opts or {})
  )
end

-- 20x10 cells at the top-left corner, 10 source pixels to a cell
local function put()
  sent = {}
  image.put_image(7, win, 0, 0, 20, 10, nil, 200, 100)
  return placed()
end

test("an image with nothing over it goes out whole", function()
  local p = put()
  assert_eq(#p, 1, "one placement")
  assert_eq({ p[1].c, p[1].r, p[1].x, p[1].p }, { 20, 10 }, "full size, no crop, no placement ID")
end)

test("the part behind a float is left out", function()
  local f = float(3, 4, 4, 3)
  local p = put()
  local got = {}
  local ids = {}
  for _, x in ipairs(p) do
    table.insert(got, { x.row, x.col, x.c, x.r, x.x, x.y, x.w, x.h })
    ids[x.p] = true
  end
  assert_eq(got, {
    { 1, 1, 20, 3, 0, 0, 200, 30 },
    { 4, 1, 4, 3, 0, 30, 40, 30 },
    { 4, 9, 12, 3, 80, 30, 120, 30 },
    { 7, 1, 20, 4, 0, 60, 200, 40 },
  }, "position, size and source of each piece")
  assert_eq(vim.tbl_count(ids), 4, "each piece has a placement ID of its own")
  vim.api.nvim_win_close(f, true)
end)

test("the border of a float counts, a hidden float does not", function()
  local f = float(3, 0, 20, 1, { border = "single" })
  assert_eq(#put(), 2, "above and below")
  local rows = 0
  for _, p in ipairs(put()) do
    rows = rows + p.r
  end
  assert_eq(rows, 7, "three rows are left out")
  vim.api.nvim_win_set_config(f, { hide = true })
  assert_eq(#put(), 1, "whole again")
  vim.api.nvim_win_close(f, true)
end)

test("an image that is covered entirely is not placed", function()
  local f = float(0, 0, 40, 20)
  assert_eq(put(), {}, "no placement")
  vim.api.nvim_win_close(f, true)
end)

test("images follow a float that opens, moves and closes under 'eventignore'", function()
  local path = vim.fn.getcwd() .. "/tests/fixtures/test_4x4.png"
  local state = display_utils.setup_images(win, {
    image_placements = { { path = path, line = 0, col = 0, cols = 20, rows = 10, img_w = 4, img_h = 4 } },
  }, vim.api.nvim_create_namespace "cover_test")
  assert(state, "images are set up")
  vim.wait(2000, function()
    return state.image_ids[path] ~= nil
  end, 10)
  vim.wait(200)

  --- Redraw, and return the number of pieces placed because of it.
  local function after_redraw()
    sent = {}
    vim.cmd "redraw"
    vim.wait(30)
    return #placed()
  end
  after_redraw()
  assert_eq(after_redraw(), 0, "nothing is sent while nothing changes")

  vim.o.eventignore = "all"
  local f = float(3, 4, 4, 3)
  assert_eq(after_redraw(), 4, "cut out when it opens")
  assert_eq(after_redraw(), 0, "and left alone afterwards")
  vim.api.nvim_win_set_config(f, { relative = "editor", row = 3, col = 0 })
  assert_eq(after_redraw(), 3, "cut out where it moved to")
  vim.api.nvim_win_close(f, true)
  assert_eq(after_redraw(), 1, "whole again when it closes")
  vim.o.eventignore = ""
  display_utils.cleanup_images(state)
end)

print(string.format("\nimage_cover_test: %d passed, %d failed", pass_count, fail_count))
if fail_count > 0 then os.exit(1) end
