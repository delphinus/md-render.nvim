--- HTML tags in the middle of a line.
---
--- The rest of the renderer works on whole lines, and knows a tag by the line
--- it starts. CommonMark lets one appear anywhere in a paragraph, so the lines
--- are brought into that shape first.
local fence = require "md-render.fence"
local wrap = require "md-render.wrap"

local M = {}

--- Block elements that end the paragraph they are written in.
local BLOCK_TAGS = { p = true, div = true }

---@param line string
---@param pos integer
---@return boolean
local function in_code_span(line, pos)
  local _, backticks = line:sub(1, pos - 1):gsub("`", "")
  return backticks % 2 == 1
end

--- Whether the text of `line` belongs to a paragraph (or to a `<p>` / `<div>`)
--- of its own. The tags of a table, list item, quote or heading have to stay
--- on the line that makes it one.
---@param line string
---@return boolean
local function is_plain(line)
  if line:match "^    " or line:find("|", 1, true) then return false end
  if line:match "^%s*[>#]" or line:match "^%s*[-*+]%s" or line:match "^%s*%d+[.)]%s" then return false end
  local tag = line:match "^%s*</?(%a%w*)"
  return not line:match "^%s*<" or (tag ~= nil and (BLOCK_TAGS[tag:lower()] or tag:lower() == "picture"))
end

--- Whether a `<picture>` opens after the start of `line` and is not closed.
---@param line string
---@return boolean
local function leaves_picture_open(line)
  local lower = line:lower()
  local last
  local pos = 1
  while true do
    local s, e = lower:find("<picture[%s>]", pos)
    if not s then break end
    if not in_code_span(line, s) then last = s end
    pos = e + 1
  end
  return last ~= nil and lower:sub(1, last - 1):match "%S" ~= nil and not lower:find("</picture%s*>", last)
end

--- Break `line` before and after every `<p>` and `<div>` tag.
---@param line string
---@return string[]
local function split_blocks(line)
  -- `<p>…</p>` as the whole line is handled as it is.
  local lower = line:lower()
  for tag in pairs(BLOCK_TAGS) do
    local inner = lower:match("^%s*<" .. tag .. "[^>]*>(.*)</" .. tag .. ">%s*$")
    if inner and not inner:match "</?p[%s>]" and not inner:match "</?div[%s>]" then return { line } end
  end

  local out = {}
  local function add(text)
    if text:match "%S" then table.insert(out, #out > 0 and text:gsub("^%s+", "") or text) end
  end
  local from, pos = 1, 1
  while true do
    local s, e, tag = lower:find("</?(%a%w*)[^>]*>", pos)
    if not s then break end
    if BLOCK_TAGS[tag] and not in_code_span(line, s) then
      add(line:sub(from, s - 1))
      add(line:sub(s, e))
      from = e + 1
    end
    pos = e + 1
  end
  if from == 1 then return { line } end
  add(line:sub(from))
  return out
end

--- Give the tags inside paragraphs lines of their own.
---@param lines string[]
---@param src_indices integer[] original line of each of `lines`
---@return string[] lines
---@return integer[] src_indices
function M.normalize(lines, src_indices)
  local result, result_indices = {}, {}
  local open_fence = nil
  local idx = 1
  while idx <= #lines do
    local line = lines[idx]
    local src = src_indices[idx]
    open_fence = fence.step(open_fence, line)
    if not open_fence and line:find("<", 1, true) and is_plain(line) then
      if leaves_picture_open(line) then
        -- A blank line ends the paragraph, and the tag with it.
        local last = idx + 1
        while lines[last] and lines[last]:match "%S" and not lines[last]:lower():find "</picture%s*>" do
          last = last + 1
        end
        if lines[last] and lines[last]:match "%S" then
          line = wrap.join_soft_lines(vim.list_slice(lines, idx, last))
          idx = last
        end
      end
      for _, part in ipairs(split_blocks(line)) do
        table.insert(result, part)
        table.insert(result_indices, src)
      end
    else
      table.insert(result, line)
      table.insert(result_indices, src)
    end
    idx = idx + 1
  end
  return result, result_indices
end

return M
