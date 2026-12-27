-- <picture>: the image for the current 'background' is shown
-- Run: nvim --headless -u NONE --noplugin -l tests/picture_test.lua

package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local ContentBuilder = require("md-render.content_builder").ContentBuilder
local image = require "md-render.image"
local picture = require "md-render.picture"
local preview = require "md-render.preview"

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

local DARK = '<source media="(prefers-color-scheme: dark)" srcset="dark.png">'
local LIGHT = '<source media="(prefers-color-scheme: light)" srcset="light.png">'

local function pic(sources, img)
  return "<picture>" .. sources .. (img or '<img src="base.png" alt="x">') .. "</picture>"
end

--- The src of the image `line` is reduced to.
local function src(line, background)
  return picture.resolve(line, background):match '^<img%s[^>]*src="([^"]*)"[^>]*>$'
end

test("the source for the background is chosen", function()
  assert_eq(src(pic(DARK), "dark"), "dark.png", "dark source on dark")
  assert_eq(src(pic(DARK), "light"), "base.png", "img on light")
  assert_eq(src(pic(DARK .. LIGHT), "light"), "light.png", "light source on light")
  assert_eq(src(pic "", "dark"), "base.png", "no source at all")
end)

test("the other attributes of the img are kept", function()
  assert_eq(
    picture.resolve(pic(DARK, '<img data-src="lazy.png" alt="x" src=\'base.png\' width="10" />'), "dark"),
    '<img src="dark.png" data-src="lazy.png" alt="x" width="10" />',
    "only src is replaced"
  )
end)

test("tags and quotes may be written in other ways", function()
  local line = "<PICTURE><Source srcset='d.png' media='( Prefers-Color-Scheme:DARK )'/><IMG src=\"b.png\"></PICTURE>"
  assert_eq(src(line, "dark"), "d.png", "case, quotes and spacing")
end)

test("the first srcset candidate is used", function()
  local media = '<source media="(prefers-color-scheme: dark)" srcset="%s">'
  assert_eq(src(pic(media:format "a.png 1x, b.png 2x"), "dark"), "a.png", "with a descriptor")
  assert_eq(src(pic(media:format "a.png, b.png 2x"), "dark"), "a.png", "without a descriptor")
  assert_eq(src(pic(media:format ""), "dark"), "base.png", "empty srcset")
end)

test("sources with other conditions are passed over", function()
  for _, attrs in ipairs {
    'media="(min-width: 600px)"',
    'media="(prefers-color-scheme: dark) and (min-width: 600px)"',
    'type="image/avif"',
  } do
    assert_eq(src(pic("<source " .. attrs .. ' srcset="other.png">'), "dark"), "base.png", attrs)
  end
end)

test("what cannot be resolved is left as written", function()
  for _, line in ipairs {
    "write `" .. pic(DARK) .. "` in the README",
    "<picture>" .. DARK .. "</picture>",
    "<picture>" .. DARK,
  } do
    assert_eq(picture.resolve(line, "dark"), line, line)
  end
end)

test("several pictures and the text around them", function()
  assert_eq(
    picture.resolve("a " .. pic(DARK, '<img src="1.png">') .. " b " .. pic("", '<img src="2.png">') .. " c", "dark"),
    'a <img src="dark.png"> b <img src="2.png"> c',
    "each one is replaced in place"
  )
end)

local fixtures = vim.fn.getcwd() .. "/tests/fixtures"

local function build(lines)
  local original = image.supports_kitty
  image.supports_kitty = function()
    return true
  end
  local b = ContentBuilder.new()
  local ok, err = pcall(b.render_document, b, lines, { max_width = 80, indent = "  ", buf_dir = fixtures })
  image.supports_kitty = original
  if not ok then error(err) end
  return b:result()
end

test("a picture over several lines becomes an image placement", function()
  vim.o.background = "dark"
  local content = build {
    '<p align="center">',
    "  <picture>",
    '    <source media="(prefers-color-scheme: dark)" srcset="test_4x4.png">',
    '    <img src="missing.png" alt="first" width="280">',
    "  </picture>",
    "  <picture>",
    '    <source media="(prefers-color-scheme: light)" srcset="missing.png">',
    '    <img src="test_4x4.png" alt="second" width="280">',
    "  </picture>",
    "</p>",
    "",
    "after",
  }
  local titles = vim.tbl_map(function(p)
    return p.title
  end, content.image_placements)
  assert_eq(titles, { "first", "second" }, "both pictures are placed")
  local text = table.concat(content.lines, "\n")
  assert_eq(text:find("<", 1, true), nil, "no tag is left in the text")
  assert_eq(content.source_line_map[#content.source_line_map], 12, "the text after keeps its source line")
end)

test("a picture in a fenced code block is shown as code", function()
  local text = table.concat(build({ "```html", pic(DARK), "```" }).lines, "\n")
  assert_eq(text:find("<picture>", 1, true) ~= nil, true, "the tag is still there")
end)

test("the preview follows 'background'", function()
  vim.o.background = "dark"
  vim.cmd "enew"
  vim.api.nvim_buf_set_lines(0, 0, -1, false, {
    "text " .. pic('<source media="(prefers-color-scheme: dark)" srcset="d.png">', '<img src="l.png">'),
  })
  vim.bo.filetype = "markdown"
  preview.show_tab()
  local buf = vim.api.nvim_get_current_buf()
  assert_eq(vim.b[buf].md_render, true, "the preview is open")
  local function shows(needle)
    return vim.wait(2000, function()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find(needle, 1, true) ~= nil
    end, 10)
  end
  assert_eq(shows "d.png", true, "dark image first")
  vim.o.background = "light"
  assert_eq(shows "l.png", true, "light image after the change")
end)

print(string.format("\npicture_test: %d passed, %d failed", pass_count, fail_count))
if fail_count > 0 then os.exit(1) end
