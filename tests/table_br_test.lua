-- <br> in a table cell breaks the line inside the cell
-- Run: nvim --headless -u NONE --noplugin -l tests/table_br_test.lua
--
-- A GFM table row is a single source line, so a cell cannot hold a hard
-- break; <br> is the way to break a line in a cell, and GitHub draws it as one.

package.path = vim.fn.getcwd() .. "/lua/?.lua;" .. vim.fn.getcwd() .. "/lua/?/init.lua;" .. package.path

local ContentBuilder = require("md-render.content_builder").ContentBuilder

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

---@param lines string[]
---@param opts? { max_width?: integer, expanded?: boolean }
---@return MdRender.Content
local function render(lines, opts)
  opts = opts or {}
  local b = ContentBuilder.new()
  b:render_document(lines, {
    max_width = opts.max_width or 60,
    indent = "",
    -- The table starts on source line 1
    expand_state = opts.expanded and { [1] = true } or nil,
  })
  return b:result()
end

--- The text covered by each highlight with group `hl` on 0-based `line`.
---@param content MdRender.Content
---@param line integer
---@param hl string
---@return string[]
local function spans(content, line, hl)
  local out = {}
  local text = content.lines[line + 1]
  for _, h in ipairs(content.highlights) do
    if h.line == line then
      for _, g in ipairs(h.groups) do
        if g.hl == hl then table.insert(out, text:sub(g.col + 1, g.end_col)) end
      end
    end
  end
  return out
end

test("each <br> starts a new line in the cell", function()
  local c = render { "| a | b |", "|---|---|", "| x<br>yy | p |", "| q | r |" }
  assert_eq(c.lines, {
    "│ a  │ b │",
    "│────│───│",
    "│ x  │ p │",
    "│ yy │   │",
    "│────│───│",
    "│ q  │ r │",
  }, "the row is two lines high, and a separator keeps it apart from the next row")
end)

test("<br/>, <br /> and <BR> break the line too", function()
  local c = render { "| a |", "|---|", "| 1<br/>2<br />3<BR>4 |" }
  assert_eq(c.lines, {
    "│ a │",
    "│───│",
    "│ 1 │",
    "│ 2 │",
    "│ 3 │",
    "│ 4 │",
  }, "all the spellings of the void element")
end)

test("a <br> in the header row breaks the header", function()
  local c = render { "| first<br>line | b |", "|---|---|", "| 1 | 2 |" }
  assert_eq(c.lines, {
    "│ first │ b │",
    "│ line  │   │",
    "│───────│───│",
    "│ 1     │ 2 │",
  }, "the header is two lines high")
  assert_eq(spans(c, 1, "Bold"), { "line" }, "both header lines are bold")
end)

test("a table without <br> keeps rows on single lines", function()
  local c = render { "| a | b |", "|---|---|", "| x | y |", "| p | q |" }
  assert_eq(c.lines, {
    "│ a │ b │",
    "│───│───│",
    "│ x │ y │",
    "│ p │ q │",
  }, "no separators between rows")
end)

test("<br> inside a code span stays as text", function()
  local c = render { "| a |", "|---|", "| `x<br>y` |" }
  assert_eq(c.lines, {
    "│ a      │",
    "│────────│",
    "│ x<br>y │",
  }, "the code span is kept on one line")
  -- A span opened by a longer run of backticks is not closed by a single one.
  -- (Only the line count is checked: drawing ``…`` spans is a separate matter.)
  c = render { "| a |", "|---|", "| ``a ` <br> b`` |" }
  assert_eq(#c.lines, 3, "the ``…`` span is kept on one line")
end)

test("an escaped \\<br> stays as text", function()
  local c = render { "| a |", "|---|", "| x\\<br>y |" }
  assert_eq(#c.lines, 3, "the row stays on one line")
end)

test("inline formatting carries across a <br>", function()
  local c = render { "| a |", "|---|", "| **bold<br>text** |" }
  assert_eq(c.lines[3], "│ bold │", "first line")
  assert_eq(c.lines[4], "│ text │", "second line")
  assert_eq(spans(c, 2, "Bold"), { "bold" }, "the first line is bold")
  assert_eq(spans(c, 3, "Bold"), { "text" }, "the second line is bold")
end)

test("a link after a <br> points at its own line", function()
  local c = render { "| a |", "|---|", "| intro<br>[docs](https://example.com) |" }
  assert_eq(c.lines[4], "│ docs  │", "the link text is on the second line")
  local found
  for _, l in ipairs(c.links or c.link_metadata or {}) do
    if l.url == "https://example.com" then found = l end
  end
  assert_eq(found and found.line, 3, "the link is on the second line")
  assert_eq(found and c.lines[4]:sub(found.col_start + 1, found.col_end), "docs", "the link covers the text")
end)

test("a collapsed table truncates each line of a cell on its own", function()
  local c = render({ "| a | b |", "|---|---|", "| " .. ("x"):rep(30) .. "<br>" .. ("y"):rep(30) .. " | c |" }, {
    max_width = 20,
  })
  assert_eq(c.lines, {
    "│ a            │ b │",
    "│──────────────│───│",
    "│ xxxxxxxxxxx… │ c │",
    "│ yyyyyyyyyyy… │   │",
  }, "both lines are cut at the column width")
  assert_eq(spans(c, 3, "Underlined"), { "…" }, "the ellipsis shows the table expands")
end)

test("an expanded table wraps each line of a cell on its own", function()
  local c = render({ "| a | b |", "|---|---|", "| " .. ("x"):rep(15) .. "<br>yy | c |" }, {
    max_width = 20,
    expanded = true,
  })
  assert_eq(c.lines, {
    "│ a            │ b  │",
    "│──────────────│────│",
    "│ xxxxxxxxxxxx │ c  │",
    "│ xxx          │    │",
    "│ yy           │    │",
  }, "the first line wraps, and yy still starts a line of its own")
end)

test("<br> in an HTML table cell breaks the line", function()
  local c = render { "<table>", "<tr><th>A</th><th>B</th></tr>", "<tr><td>one<br>two</td><td>x</td></tr>", "</table>" }
  assert_eq(c.lines, {
    "│ A   │ B │",
    "│─────│───│",
    "│ one │ x │",
    "│ two │   │",
  }, "a <br> in a <td> is a line break as well")
end)

print(string.format("%d passed, %d failed", pass_count, fail_count))
if fail_count > 0 then os.exit(1) end
