-- HTML tags in the middle of a line
-- Run: nvim --headless -u NONE --noplugin -l tests/inline_html_test.lua

package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local ContentBuilder = require("md-render.content_builder").ContentBuilder
local image = require "md-render.image"
local inline_html = require "md-render.inline_html"

image.supports_kitty = function()
  return true
end
vim.o.background = "dark"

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

local function normalize(lines)
  local src = {}
  for i = 1, #lines do
    src[i] = i
  end
  return inline_html.normalize(lines, src)
end

--- The text (without blank and image rows) and the image titles of `lines`.
local function render(lines)
  local b = ContentBuilder.new()
  b:render_document(lines, { max_width = 80, indent = "", buf_dir = vim.fn.getcwd() .. "/tests/fixtures" })
  local content = b:result()
  local images, image_rows = {}, {}
  for _, p in ipairs(content.image_placements) do
    table.insert(images, p.title)
    image_rows[p.line] = true -- the caption, 1-indexed
  end
  local text = {}
  for i, l in ipairs(content.lines) do
    if l:match "%S" and not image_rows[i] and not l:find("Loading image", 1, true) then
      table.insert(text, vim.trim(l))
    end
  end
  return text, images, content
end

test("a paragraph is broken at <p> and <div>", function()
  local lines, src = normalize { "one", 'two <p align="center"> three </p> four', "<div>five</div>" }
  assert_eq(lines, { "one", "two ", '<p align="center">', "three ", "</p>", "four", "<div>five</div>" }, "lines")
  assert_eq(src, { 1, 2, 2, 2, 2, 2, 3 }, "source lines")
  assert_eq((render { "two <p>three</p> four" }), { "two", "three", "four" }, "no tag is left")
end)

test("text on the line that opens or closes a <p> is kept", function()
  assert_eq((render { "<p>one", "two</p>", "", "three" }), { "one two", "three" }, "both ends")
end)

test("lines whose tags must stay on them are left alone", function()
  for _, line in ipairs {
    "| a <p>b</p> |",
    "- item <p>b</p>",
    "1. item <p>b</p>",
    "> quote <p>b</p>",
    "# heading <p>b</p>",
    "    code <p>b</p>",
    "code `<p>` span",
    "<td><p>b</p></td>",
    "<pre> <p> <param>",
    "a < b <param> c",
  } do
    assert_eq((normalize { line }), { line }, line)
  end
  local fenced = { "```html", "a <p>b</p>", "a <picture>", "</picture>", "```" }
  assert_eq((normalize(fenced)), fenced, "fenced code")
end)

test("a <picture> that starts in the middle of a line", function()
  local text, images = render {
    'before <p align="center"> <picture> <source media="(prefers-color-scheme: dark)" srcset="test_4x4.png">',
    '    <img src="missing.png" alt="pic">',
    "  </picture>",
    "</p>",
    "",
    "after",
  }
  assert_eq(images, { "pic" }, "the image is placed")
  assert_eq(text, { "before", "after" }, "no tag is left")
end)

test("a <picture> within a sentence becomes a link in it", function()
  local text, images = render { "see <picture>", '<img src="test_4x4.png" alt="pic">', "</picture> here" }
  assert_eq(images, {}, "no block image, as for ![](…) in a sentence")
  assert_eq(#text, 1, "one line")
  assert_eq(text[1]:match "^see .*pic here$" ~= nil, true, "the alt text stands in for it")
end)

test("a <picture> that is never closed swallows nothing", function()
  local lines = { "see <picture>", "one", "", "two </picture>" }
  assert_eq((normalize(lines)), lines, "the blank line ends it")
end)

test("several <img> on one line are all shown, in order", function()
  local text, images = render {
    "<img src=\"test_4x4.png\" alt=\"a\"> ![b](test_4x4.png) <img alt='c' src='test_4x4.png' />",
  }
  assert_eq(images, { "a", "b", "c" }, "three images")
  assert_eq(text, {}, "and nothing else")
  local _, pictures =
    render { '<picture><img src="test_4x4.png" alt="a"></picture> <picture><img src="test_4x4.png" alt="b"></picture>' }
  assert_eq(pictures, { "a", "b" }, "two pictures")
end)

print(string.format("\ninline_html_test: %d passed, %d failed", pass_count, fail_count))
if fail_count > 0 then os.exit(1) end
