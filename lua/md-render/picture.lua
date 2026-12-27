--- `<picture>` support: pick one source and leave a plain `<img>` behind.
local M = {}

--- Read a quoted attribute out of an HTML tag.
---@param tag string
---@param name string lower-case attribute name
---@return string?
local function attribute(tag, name)
  -- The leading space keeps `src` from matching inside `data-src`.
  local _, open_quote = tag:lower():find("%s" .. name .. "%s*=%s*[\"']")
  if not open_quote then return nil end
  local close_quote = tag:find(tag:sub(open_quote, open_quote), open_quote + 1, true)
  return close_quote and tag:sub(open_quote + 1, close_quote - 1)
end

--- First URL of a `srcset`, without its `2x` / `480w` descriptor.
---@param srcset string
---@return string?
local function first_candidate(srcset)
  local url = srcset:match "^%s*(%S+)"
  url = url and url:gsub(",+$", "")
  return url ~= "" and url or nil
end

--- Whether a `<source>` applies. Only the color scheme is evaluated: a source
--- that depends on anything else (a width, a MIME type) is passed over, and
--- the `<img>` every `<picture>` carries stands in for it.
---@param tag string
---@param background string "dark" or "light"
---@return boolean
local function applies(tag, background)
  if attribute(tag, "type") then return false end
  local media = attribute(tag, "media")
  if not media then return true end
  return media:lower():match "^%s*%(%s*prefers%-color%-scheme%s*:%s*(%a+)%s*%)%s*$" == background
end

--- Reduce the inside of a `<picture>` to its `<img>`, pointed at the source
--- that applies.
---@param body string
---@param background string
---@return string? img nil when there is no `<img>`
local function choose(body, background)
  local img = body:match "<[iI][mM][gG]%s[^>]*>"
  if not img then return nil end
  for tag in body:gmatch "<[sS][oO][uU][rR][cC][eE]%s[^>]*>" do
    local srcset = attribute(tag, "srcset")
    local url = srcset and applies(tag, background) and first_candidate(srcset)
    if url then
      -- Drop the original src first, so that only the chosen one is left.
      local rest = img:sub(5):gsub("%s[sS][rR][cC]%s*=%s*([\"']).-%1", "", 1)
      return ('<img src="%s"%s'):format(url, rest)
    end
  end
  return img
end

--- Replace every `<picture>…</picture>` in a line with the `<img>` to show.
--- One inside a code span, or without an `<img>`, is left as written.
---@param line string
---@param background? string "dark" or "light" (default: 'background')
---@return string
function M.resolve(line, background)
  local lower = line:lower()
  if not lower:find("<picture", 1, true) then return line end
  background = background or vim.o.background

  local out = {}
  local pos = 1
  while true do
    local open_start, open_end = lower:find("<picture[^>]*>", pos)
    if not open_start then break end
    local close_start, close_end = lower:find("</picture%s*>", open_end + 1)
    if not close_start then break end

    local _, backticks = line:sub(1, open_start - 1):gsub("`", "")
    local img = backticks % 2 == 0 and choose(line:sub(open_end + 1, close_start - 1), background)
    table.insert(out, line:sub(pos, open_start - 1))
    table.insert(out, img or line:sub(open_start, close_end))
    pos = close_end + 1
  end
  table.insert(out, line:sub(pos))
  return table.concat(out)
end

return M
